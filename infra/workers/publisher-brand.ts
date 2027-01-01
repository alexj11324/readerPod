/**
 * Publisher Brand Registry V2 — Firecrawl + Edge SVG->PNG Rasterization & Permanent R2 Cache
 *
 * Strict compliance invariants (ADR-0021 & AGENTS.md D6, D7, D9):
 *   - ZERO Brandfetch API Key / Client ID dependency (completely decoupled from Brandfetch Logo API).
 *   - ZERO hardcoded publisher domain lists or color palettes.
 *   - ZERO LLM calls — Brandfetch Markdown is parsed 100% deterministically with regex + structure.
 *   - Edge Worker SVG->PNG rasterization via `@resvg/resvg-wasm` converts every archived vector SVG
 *     into a crisp transparent Retina PNG ONCE at the Edge and persists BOTH `.svg` and `.png`
 *     permanently in Cloudflare R2 so native iOS/iPadOS/Widgets render Frame-0 `UIImage` directly.
 *   - Permanent R2 cache layout:
 *       - `publishers/by-domain/<domain>.json` — canonical `PublisherBrandRecord` (`schema_version: 1`)
 *       - `publishers/assets/<sha256>.<ext>`   — permanent content-addressed PNG/SVG/WebP/JPG/GIF/AVIF assets
 *       - `publishers/locks/<domain>.json`     — 15-min dedup lock preventing duplicate Firecrawl scrapes
 *       - `publishers/enqueue-dedup/<domain>.json` — 15-min queue enqueue deduplication marker
 *   - 2-Layer Waterfall:
 *       - Layer 0 ($0): First-party HTML `theme-color` + `og:site_name` hints (chromaticity-validated).
 *       - Layer 1 (1 Firecrawl Credit, ONLY when chromatic `brand_color_hex` OR logo is missing):
 *                       Firecrawl Cloud `/v2/scrape` on `https://brandfetch.com/<domain>` via
 *                       CF AI Gateway BYOK (`custom-firecrawl`) first -> direct `FIRECRAWL_API_KEY` fallback;
 *                       permanently archives SVG/PNG assets + converts SVGs to Retina PNG in R2.
 *   - Security:
 *       - Raster assets: magic-byte verified, `<= 2MB` cap.
 *       - SVG assets: UTF-8 `<svg` / `<?xml` + `<svg` verified, `<= 512KB` cap, XSS vectors rejected
 *                     (`<script`, `javascript:`, `<foreignObject`, inline `on[a-z]+=`), served with
 *                     `Content-Security-Policy: sandbox; default-src 'none'; style-src 'unsafe-inline'`.
 */

import { rssOnly, rssOnlyOrigins } from "./rss-only";
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import { initWasm, Resvg } from "@resvg/resvg-wasm";
import resvgWasm from "@resvg/resvg-wasm/index_bg.wasm";
import { resolveFirecrawlTransport, type FirecrawlEnv } from "./author-firecrawl";
import { detectImageMagicBytes } from "./author-registry";
import {
  drainContainerResponseBody,
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "./django-container";
import { scheduleR2Write } from "./r2-cache";
import { IsolateSingleFlightCoordinator } from "./single-flight";

export const PUBLISHER_BRAND_SCHEMA_VERSION = 1 as const;
export const PUBLISHER_BRAND_LOCK_TTL_MS = 15 * 60 * 1000; // 15 minutes
export const PUBLISHER_BRAND_ENQUEUE_DEDUP_TTL_MS = 15 * 60 * 1000; // 15 minutes
export const PUBLISHER_BRAND_NEGATIVE_COOLDOWN_MS = 30 * 24 * 60 * 60 * 1000; // 30 days
export const PUBLISHER_ASSET_RASTER_MAX_BYTES = 2 * 1024 * 1024; // 2 MB
export const PUBLISHER_ASSET_SVG_MAX_BYTES = 512 * 1024; // 512 KB
export const PUBLISHER_ASSET_CACHE_CONTROL = "public, max-age=31536000, immutable";
export const PUBLISHER_SVG_CSP = "sandbox; default-src 'none'; style-src 'unsafe-inline'";
export const PUBLISHER_BRAND_ENRICH_MAX_ATTEMPTS = 3;

const DEFAULT_PUBLIC_API_ORIGIN = "https://getreaderpod.app";
const ASSET_FETCH_TIMEOUT_MS = 5_000;
const FIRECRAWL_BRANDFETCH_TIMEOUT_MS = 12_000;
const DJANGO_SYNC_TIMEOUT_MS = 4_500;
const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";

export const VALID_PUBLISHER_ASSET_KEY_RE = /^[a-f0-9]{64}\.(?:png|svg|webp|jpg|gif|avif)$/;
const DOMAIN_RE =
  /^(?!\d+\.\d+\.\d+\.\d+$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/;

const SOCIAL_HOST_ALLOWLIST = new Set<string>([
  "x.com",
  "twitter.com",
  "instagram.com",
  "youtube.com",
  "linkedin.com",
  "facebook.com",
  "github.com",
  "threads.net",
  "tiktok.com",
  "bsky.app",
  "mastodon.social",
  "pinterest.com",
  "crunchbase.com",
]);

export type PublisherBrandColorRole = "accent" | "dark" | "light" | "neutral";

export interface PublisherBrandColorSwatch {
  hex: string;
  name: string | null;
  rgb: [number, number, number] | null;
  role: PublisherBrandColorRole;
  is_chromatic: boolean;
}

export type PublisherBrandColorSource =
  | "first_party_html"
  | "svg_fill"
  | "firecrawl_brandfetch"
  | "none";

export type PublisherLogoSource = "brandfetch_logo_api" | "firecrawl_brandfetch" | "none";

export type PublisherBrandStatus = "complete" | "partial" | "not_found";

export interface PublisherBrandRecord {
  schema_version: 1;
  domain: string;
  site_name: string | null;
  brand_color_hex: string | null;
  brand_color_source: PublisherBrandColorSource;
  brand_colors: PublisherBrandColorSwatch[];
  logo_light_r2_key: string | null;
  logo_dark_r2_key: string | null;
  logo_light_svg_r2_key: string | null;
  logo_dark_svg_r2_key: string | null;
  symbol_svg_r2_key: string | null;
  icon_r2_key: string | null;
  logo_source: PublisherLogoSource;
  brand_description: string | null;
  brand_industry: string | null;
  social_links: string[];
  status: PublisherBrandStatus;
  firecrawl_used: boolean;
  firecrawl_attempted_at: string | null;
  svg_style_verified?: boolean;
  updated_at: string;
}

export interface PublisherBrandResponse {
  schema_version: 1;
  domain: string;
  site_name: string | null;
  brand_color_hex: string | null;
  brand_color_source: PublisherBrandColorSource;
  brand_colors: PublisherBrandColorSwatch[];
  logo_light_url: string | null;
  logo_dark_url: string | null;
  logo_light_svg_url: string | null;
  logo_dark_svg_url: string | null;
  symbol_svg_url: string | null;
  icon_url: string | null;
  logo_source: PublisherLogoSource;
  brand_description: string | null;
  brand_industry: string | null;
  social_links: string[];
  status: PublisherBrandStatus;
  cache_status: "hit" | "miss";
  firecrawl_used: boolean;
  updated_at: string;
}

export interface PublisherBrandEnv extends FirecrawlEnv {
  CONTENT_BUCKET?: R2Bucket;
  IMPORT_QUEUE?: Queue<unknown>;
  DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  READERPOD_ENVIRONMENT?: string;
  BACKEND_ORIGIN?: string;
  PUBLIC_API_ORIGIN?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
  PUBLISHER_BRAND_FIRECRAWL_ENABLED?: string;
}

export interface PublisherBrandEnrichQueueMessage {
  kind: "publisher_brand_enrich";
  domain: string;
  siteName?: string | null;
  themeColorHex?: string | null;
  trigger: "discover_refresh" | "discover_feed" | "extract" | "manual_enrich";
  forceRefresh?: boolean;
  idempotencyKey: string;
  enqueuedAt: string;
}

export interface ParsedBrandfetchMarkdown {
  site_name: string | null;
  brand_description: string | null;
  brand_industry: string | null;
  brand_color_hex: string | null;
  brand_colors: PublisherBrandColorSwatch[];
  logo_light_svg_url: string | null;
  logo_dark_svg_url: string | null;
  logo_light_png_url: string | null;
  logo_dark_png_url: string | null;
  symbol_svg_url: string | null;
  symbol_png_url: string | null;
  icon_url: string | null;
  social_links: string[];
}

export interface PublisherAssetMirrorResult {
  mirrored: boolean;
  r2Key: string | null;
  assetKey: string | null;
  contentType: string | null;
  byteLength: number;
  svgText?: string;
  reason?: string;
}

interface PublisherBrandLockRecord {
  domain: string;
  locked_at: number;
  status?: "in_progress" | "completed" | "failed";
  locked_at_iso?: string;
}

export interface PublisherCardBrandFields {
  publisher_site_name: string | null;
  publisher_brand_color: string | null;
  publisher_dark_surface_color: string | null;
  publisher_logo_url: string | null;
  publisher_logo_dark_url: string | null;
  publisher_logo_svg_url: string | null;
  publisher_icon_url: string | null;
}

// ============================================================================
// Normalization, Key Builders & Color Utilities
// ============================================================================

/**
 * Sanctioned third-party protocol/platform host aliases (AGENTS.md D9) whose subdomain or
 * legacy host would otherwise roll up to an unrelated parent company on Brandfetch
 * (e.g. `mp.weixin.qq.com` rolls up to `qq.com` / Tencent QQ instead of WeChat `wechat.com`).
 */
const PROTOCOL_BRAND_HOST_ALIASES: Readonly<Record<string, string>> = {
  "mp.weixin.qq.com": "wechat.com",
  "weixin.qq.com": "wechat.com",
  "youtu.be": "youtube.com",
  "m.youtube.com": "youtube.com",
  "twitter.com": "x.com",
  "mobile.twitter.com": "x.com",
  "m.twitter.com": "x.com",
};

/**
 * Multi-tenant UGC / newsletter hosting roots where user subdomains (e.g. `foo.substack.com`,
 * `user.github.io`) or distinct product subdomains (`podcasts.apple.com`) would be mis-attributed
 * to the generic host company by Brandfetch's parent-domain rollup.
 */
const BRANDFETCH_ROLLUP_UNSAFE_EXACT_HOSTS = new Set<string>([
  "podcasts.apple.com",
  "open.spotify.com",
  "podcasts.beehiiv.com",
]);

const BRANDFETCH_ROLLUP_UNSAFE_SUBDOMAIN_ROOTS: readonly string[] = [
  "substack.com",
  "github.io",
  "medium.com",
  "wordpress.com",
  "blogspot.com",
  "notion.site",
  "ghost.io",
  "beehiiv.com",
  "pages.dev",
  "vercel.app",
  "netlify.app",
];

export function isBrandfetchParentRollupUnsafeHost(domain: string): boolean {
  const lower = domain.trim().toLowerCase();
  if (!lower) return false;
  if (BRANDFETCH_ROLLUP_UNSAFE_EXACT_HOSTS.has(lower)) return true;
  for (const root of BRANDFETCH_ROLLUP_UNSAFE_SUBDOMAIN_ROOTS) {
    if (lower.endsWith(`.${root}`)) return true;
  }
  return false;
}

export function normalizePublisherDomain(
  domainParam?: string | null,
  urlParam?: string | null
): string | null {
  let candidate = (domainParam ?? "").trim().toLowerCase();

  if (!candidate && urlParam) {
    const raw = urlParam.trim();
    try {
      const parsed = new URL(
        raw.startsWith("http://") || raw.startsWith("https://") ? raw : `https://${raw}`
      );
      candidate = parsed.hostname.toLowerCase();
    } catch {
      return null;
    }
  } else if (candidate.includes("://") || candidate.includes("/")) {
    try {
      const parsed = new URL(
        candidate.startsWith("http://") || candidate.includes("://")
          ? candidate
          : `https://${candidate}`
      );
      candidate = parsed.hostname.toLowerCase();
    } catch {
      return null;
    }
  }

  candidate = candidate.replace(/^www\./, "").replace(/\.$/, "");
  if (
    !candidate ||
    candidate.length > 253 ||
    candidate === "localhost" ||
    candidate.endsWith(".local") ||
    candidate.endsWith(".internal") ||
    !DOMAIN_RE.test(candidate)
  ) {
    return null;
  }

  if (candidate.endsWith(".weixin.qq.com")) {
    return "wechat.com";
  }
  return PROTOCOL_BRAND_HOST_ALIASES[candidate] ?? candidate;
}

export function publisherBrandByDomainKey(domain: string): string {
  return `publishers/by-domain/${domain}.json`;
}

export function publisherBrandAssetR2Key(assetKey: string): string {
  return `publishers/assets/${assetKey}`;
}

export function publisherBrandLockKey(domain: string): string {
  return `publishers/locks/${domain}.json`;
}

function publisherBrandEnqueueDedupKey(domain: string): string {
  return `publishers/enqueue-dedup/${domain}.json`;
}

async function sha256HexBytes(data: Uint8Array | ArrayBuffer): Promise<string> {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
  const digest = await crypto.subtle.digest("SHA-256", bytes as BufferSource);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

export function normalizeHexColor(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  const match = /^#?([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.exec(trimmed);
  if (!match) return null;
  const digits =
    match[1].length === 3
      ? match[1]
          .split("")
          .map((ch) => `${ch}${ch}`)
          .join("")
          .toLowerCase()
      : match[1].toLowerCase();
  return `#${digits}`;
}

export function hexToRgb(hex: string): [number, number, number] | null {
  const normalized = normalizeHexColor(hex);
  if (!normalized) return null;
  const r = Number.parseInt(normalized.slice(1, 3), 16);
  const g = Number.parseInt(normalized.slice(3, 5), 16);
  const b = Number.parseInt(normalized.slice(5, 7), 16);
  return [r, g, b];
}

export function isChromaticHexColor(raw: string | null | undefined): boolean {
  const normalized = normalizeHexColor(raw);
  if (!normalized) return false;
  const rgb = hexToRgb(normalized);
  if (!rgb) return false;
  const r = rgb[0] / 255;
  const g = rgb[1] / 255;
  const b = rgb[2] / 255;
  const maxC = Math.max(r, g, b);
  const minC = Math.min(r, g, b);
  const delta = maxC - minC;
  const saturation = maxC > 0 ? delta / maxC : 0;
  return maxC >= 0.12 && saturation >= 0.18 && !(maxC > 0.92 && saturation < 0.16);
}

export function normalizeChromaticHexColor(raw: string | null | undefined): string | null {
  const normalized = normalizeHexColor(raw);
  if (!normalized) return null;
  return isChromaticHexColor(normalized) ? normalized : null;
}

export function classifyColorSwatch(
  rawHex: string,
  name: string | null = null,
  explicitRgb: [number, number, number] | null = null
): PublisherBrandColorSwatch | null {
  const hex = normalizeHexColor(rawHex);
  if (!hex) return null;
  const computedRgb = hexToRgb(hex);
  if (!computedRgb) return null;
  const rgb = explicitRgb ?? computedRgb;
  const r = computedRgb[0] / 255;
  const g = computedRgb[1] / 255;
  const b = computedRgb[2] / 255;
  const isChromatic = isChromaticHexColor(hex);
  const luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  const role: PublisherBrandColorRole = isChromatic
    ? "accent"
    : luminance <= 0.25
      ? "dark"
      : luminance >= 0.8
        ? "light"
        : "neutral";
  return {
    hex,
    name: name?.trim() ? name.trim().slice(0, 64) : null,
    rgb,
    role,
    is_chromatic: isChromatic,
  };
}

function sanitizeSiteName(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const cleaned = raw.replace(/\s+/g, " ").trim();
  if (cleaned.length < 2 || cleaned.length > 120) return null;
  return cleaned;
}

export function extractPublisherAssetKeyFromR2Key(
  r2Key: string | null | undefined
): string | null {
  if (!r2Key) return null;
  const prefix = "publishers/assets/";
  const basename = r2Key.startsWith(prefix) ? r2Key.slice(prefix.length) : r2Key;
  return VALID_PUBLISHER_ASSET_KEY_RE.test(basename) ? basename : null;
}

function resolvePublicOrigin(
  requestUrl?: string | null,
  env?: PublisherBrandEnv
): string {
  const configured = (env?.PUBLIC_API_ORIGIN || "").trim().replace(/\/+$/, "");
  if (configured) {
    try {
      const parsed = new URL(configured);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        return parsed.origin;
      }
    } catch {
      // ignore invalid configured origin
    }
  }
  if (requestUrl) {
    try {
      const parsed = new URL(requestUrl);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        const host = parsed.hostname.toLowerCase();
        if (!host.endsWith(".internal") && !host.endsWith(".local")) {
          return parsed.origin;
        }
      }
    } catch {
      // ignore invalid request URL
    }
  }
  return DEFAULT_PUBLIC_API_ORIGIN;
}

export function resolvePublicPublisherAssetUrl(
  r2Key: string | null | undefined,
  requestUrl?: string | null,
  env?: PublisherBrandEnv
): string | null {
  const assetKey = extractPublisherAssetKeyFromR2Key(r2Key);
  if (!assetKey) return null;
  const origin = resolvePublicOrigin(requestUrl, env);
  return `${origin}/v1/publishers/asset/${assetKey}`;
}

export function formatPublisherBrandResponse(
  record: PublisherBrandRecord,
  cacheStatus: "hit" | "miss",
  requestUrl?: string | null,
  env?: PublisherBrandEnv
): PublisherBrandResponse {
  return {
    schema_version: 1,
    domain: record.domain,
    site_name: record.site_name ?? null,
    brand_color_hex: record.brand_color_hex ?? null,
    brand_color_source: record.brand_color_source || "none",
    brand_colors: Array.isArray(record.brand_colors) ? record.brand_colors : [],
    logo_light_url: resolvePublicPublisherAssetUrl(record.logo_light_r2_key, requestUrl, env),
    logo_dark_url: resolvePublicPublisherAssetUrl(record.logo_dark_r2_key, requestUrl, env),
    logo_light_svg_url: resolvePublicPublisherAssetUrl(
      record.logo_light_svg_r2_key,
      requestUrl,
      env
    ),
    logo_dark_svg_url: resolvePublicPublisherAssetUrl(
      record.logo_dark_svg_r2_key,
      requestUrl,
      env
    ),
    symbol_svg_url: resolvePublicPublisherAssetUrl(record.symbol_svg_r2_key, requestUrl, env),
    icon_url: resolvePublicPublisherAssetUrl(record.icon_r2_key, requestUrl, env),
    logo_source: record.logo_source || "none",
    brand_description: record.brand_description ?? null,
    brand_industry: record.brand_industry ?? null,
    social_links: Array.isArray(record.social_links) ? record.social_links : [],
    status: record.status || computePublisherBrandStatus(record),
    cache_status: cacheStatus,
    firecrawl_used: Boolean(record.firecrawl_used),
    updated_at: record.updated_at || new Date().toISOString(),
  };
}

function srgbRelativeLuminance(hex: string | null | undefined): number | null {
  const rgb = hex ? hexToRgb(hex) : null;
  if (!rgb) return null;
  const linear = (channel: number): number => {
    const c = channel / 255;
    return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * linear(rgb[0]) + 0.7152 * linear(rgb[1]) + 0.0722 * linear(rgb[2]);
}

export function resolvePublisherDarkSurfaceColor(
  record: Pick<PublisherBrandRecord, "brand_color_hex" | "brand_colors">
): string | null {
  const primaryHex = normalizeHexColor(record.brand_color_hex);
  const primaryLum = srgbRelativeLuminance(primaryHex);
  if (primaryHex && primaryLum !== null && primaryLum <= 0.055) {
    return primaryHex;
  }
  if (Array.isArray(record.brand_colors)) {
    let neutralDarkFallback: string | null = null;
    for (const swatch of record.brand_colors) {
      const hex = normalizeHexColor(swatch?.hex);
      const lum = srgbRelativeLuminance(hex);
      if (!hex || lum === null || lum > 0.055) continue;
      if (swatch?.is_chromatic) {
        return hex;
      }
      if (!neutralDarkFallback && swatch?.role === "dark") {
        neutralDarkFallback = hex;
      }
    }
    if (neutralDarkFallback) {
      return neutralDarkFallback;
    }
  }
  return null;
}

export function resolvePublisherBrandSummaryForCard(
  record: PublisherBrandRecord,
  requestUrl?: string | null,
  env?: PublisherBrandEnv
): PublisherCardBrandFields {
  return {
    publisher_site_name: record.site_name ?? null,
    publisher_brand_color: record.brand_color_hex ?? null,
    publisher_dark_surface_color: resolvePublisherDarkSurfaceColor(record),
    publisher_logo_url: resolvePublicPublisherAssetUrl(
      record.logo_light_r2_key || record.logo_dark_r2_key,
      requestUrl,
      env
    ),
    publisher_logo_dark_url: resolvePublicPublisherAssetUrl(
      record.logo_dark_r2_key,
      requestUrl,
      env
    ),
    publisher_logo_svg_url: resolvePublicPublisherAssetUrl(
      record.logo_light_svg_r2_key || record.logo_dark_svg_r2_key,
      requestUrl,
      env
    ),
    publisher_icon_url: resolvePublicPublisherAssetUrl(record.icon_r2_key, requestUrl, env),
  };
}

function hasAnyArchivedLogo(record: Partial<PublisherBrandRecord> | null | undefined): boolean {
  if (!record) return false;
  return Boolean(
    record.logo_light_r2_key ||
      record.logo_dark_r2_key ||
      record.logo_light_svg_r2_key ||
      record.logo_dark_svg_r2_key
  );
}

function computePublisherBrandStatus(record: Partial<PublisherBrandRecord>): PublisherBrandStatus {
  const hasColor = Boolean(record.brand_color_hex && isChromaticHexColor(record.brand_color_hex));
  const hasLogo = hasAnyArchivedLogo(record);
  const hasAnyAsset = hasLogo || Boolean(record.symbol_svg_r2_key || record.icon_r2_key);
  if (hasColor && (hasLogo || Boolean(record.icon_r2_key))) {
    return "complete";
  }
  if (
    hasColor ||
    hasAnyAsset ||
    Boolean(record.brand_description) ||
    Boolean(record.brand_industry) ||
    (Array.isArray(record.social_links) && record.social_links.length > 0)
  ) {
    return "partial";
  }
  return "not_found";
}

export function isWithinNegativeCooldown(
  record: Pick<PublisherBrandRecord, "firecrawl_attempted_at"> | null | undefined,
  nowMs: number = Date.now()
): boolean {
  const attempted = record?.firecrawl_attempted_at;
  if (!attempted) return false;
  const ts = Date.parse(attempted);
  if (!Number.isFinite(ts) || ts <= 0) return false;
  return nowMs - ts < PUBLISHER_BRAND_NEGATIVE_COOLDOWN_MS;
}

export function isPublisherBrandEnrichmentConfigured(env?: PublisherBrandEnv): boolean {
  const firecrawlEnabled =
    (env?.PUBLISHER_BRAND_FIRECRAWL_ENABLED ?? "true").trim().toLowerCase() !== "false";
  return firecrawlEnabled && resolveFirecrawlTransport(env).mode !== "unconfigured";
}

export function needsPublisherBrandEnrichment(
  record: PublisherBrandRecord | null | undefined,
  nowMs: number = Date.now()
): boolean {
  if (!record) return true;
  const hasColor = Boolean(record.brand_color_hex && isChromaticHexColor(record.brand_color_hex));
  const hasLogo = hasAnyArchivedLogo(record);
  if (hasColor && hasLogo) return false;
  if (isWithinNegativeCooldown(record, nowMs)) return false;
  return true;
}

// ============================================================================
// Strict SVG & Raster Asset Validation + Permanent R2 Archiving
// ============================================================================

export function validateSafeSvgMarkup(rawSvg: string): { ok: boolean; reason?: string } {
  const cleaned = rawSvg.replace(/^\uFEFF/, "").trim();
  if (!cleaned) {
    return { ok: false, reason: "empty_svg" };
  }
  if (!/^(?:<\?xml\b[\s\S]*?<svg\b|<svg\b)/i.test(cleaned)) {
    return { ok: false, reason: "invalid_svg_root" };
  }
  if (/<script\b/i.test(cleaned)) {
    return { ok: false, reason: "svg_xss_script" };
  }
  if (/javascript\s*:/i.test(cleaned) || /vbscript\s*:/i.test(cleaned)) {
    return { ok: false, reason: "svg_xss_javascript_uri" };
  }
  if (/<foreignObject\b/i.test(cleaned)) {
    return { ok: false, reason: "svg_xss_foreign_object" };
  }
  if (/(?:^|[\s<"'/])on[a-z]+\s*=/i.test(cleaned)) {
    return { ok: false, reason: "svg_xss_event_handler" };
  }
  if (/data\s*:\s*text\/html/i.test(cleaned)) {
    return { ok: false, reason: "svg_xss_html_data_uri" };
  }
  return { ok: true };
}

const SVG_NON_EXPLICIT_PAINT_VALUES = new Set<string>([
  "",
  "none",
  "currentcolor",
  "inherit",
  "transparent",
  "initial",
  "unset",
  "context-fill",
  "context-stroke",
]);

/**
 * Returns `true` when an SVG has NO embedded `<style>` block with CSS rules, NO explicit
 * inline color paint (`fill` / `stroke` / `stop-color` attribute or inline `style` paint
 * other than `none`/`currentColor`/`inherit`/`transparent`), AND at least 2 distinct
 * canonicalized CSS `class` signatures across child elements inside `<svg>`.
 *
 * Such SVGs (typically scraped inline navbar marks) depend on the host page's external CSS
 * stylesheet to distinguish overlapping layers; rasterizing them standalone with
 * `@resvg/resvg-wasm` paints every shape solid `#000000` black.
 */
export function isCssDependentUnstyledSvg(svgText: string): boolean {
  if (!svgText || typeof svgText !== "string") return false;
  const cleaned = svgText
    .replace(/^\uFEFF/, "")
    .replace(/<!--[\s\S]*?-->/g, "")
    .trim();
  if (!cleaned) return false;

  const svgOpenMatch = /<svg\b[^>]*>/i.exec(cleaned);
  if (!svgOpenMatch) return false;

  // 1. Embedded <style> block containing CSS rules styles the SVG's own classes.
  const styleBlockRe = /<style\b[^>]*>([\s\S]*?)<\/style>/gi;
  let styleMatch: RegExpExecArray | null;
  while ((styleMatch = styleBlockRe.exec(cleaned)) !== null) {
    const cssBody = styleMatch[1]
      .replace(/<!\[CDATA\[|\]\]>/g, "")
      .replace(/\/\*[\s\S]*?\*\//g, "")
      .trim();
    if (cssBody.length > 0) {
      return false;
    }
  }

  // 2. Explicit inline color paint (attribute or inline style) carries its own colors.
  const tagRe = /<([a-zA-Z][\w:-]*)(\s[^>]*?)?\/?>/g;
  const paintAttrRe =
    /(?:^|\s)(?:fill|stroke|stop-color)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/gi;
  const inlineStyleAttrRe = /(?:^|\s)style\s*=\s*(?:"([^"]*)"|'([^']*)')/gi;
  const inlineStylePaintRe = /(?:^|;)\s*(?:fill|stroke|stop-color)\s*:\s*([^;]+)/gi;
  const classAttrRe = /(?:^|\s)class\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/gi;

  const isExplicitPaint = (rawVal: string | undefined): boolean => {
    if (!rawVal) return false;
    const normalized = rawVal
      .replace(/\s*!important\s*$/i, "")
      .trim()
      .toLowerCase();
    return !SVG_NON_EXPLICIT_PAINT_VALUES.has(normalized);
  };

  const childClassSignatures = new Set<string>();
  const svgOpenEnd = svgOpenMatch.index + svgOpenMatch[0].length;
  let tagMatch: RegExpExecArray | null;
  while ((tagMatch = tagRe.exec(cleaned)) !== null) {
    const attrs = tagMatch[2] || "";
    if (!attrs) continue;

    paintAttrRe.lastIndex = 0;
    let paintMatch: RegExpExecArray | null;
    while ((paintMatch = paintAttrRe.exec(attrs)) !== null) {
      const value = paintMatch[1] ?? paintMatch[2] ?? paintMatch[3];
      if (isExplicitPaint(value)) {
        return false;
      }
    }

    inlineStyleAttrRe.lastIndex = 0;
    let inlineStyleMatch: RegExpExecArray | null;
    while ((inlineStyleMatch = inlineStyleAttrRe.exec(attrs)) !== null) {
      const styleText = inlineStyleMatch[1] ?? inlineStyleMatch[2] ?? "";
      inlineStylePaintRe.lastIndex = 0;
      let stylePaintMatch: RegExpExecArray | null;
      while ((stylePaintMatch = inlineStylePaintRe.exec(styleText)) !== null) {
        if (isExplicitPaint(stylePaintMatch[1])) {
          return false;
        }
      }
    }

    if (tagMatch.index >= svgOpenEnd) {
      const elementTokens = new Set<string>();
      classAttrRe.lastIndex = 0;
      let classMatch: RegExpExecArray | null;
      while ((classMatch = classAttrRe.exec(attrs)) !== null) {
        const rawClasses = (classMatch[1] ?? classMatch[2] ?? classMatch[3] ?? "").trim();
        if (!rawClasses) continue;
        for (const token of rawClasses.split(/\s+/)) {
          if (token) elementTokens.add(token);
        }
      }
      if (elementTokens.size > 0) {
        childClassSignatures.add(Array.from(elementTokens).sort().join(" "));
      }
    }
  }

  // 3. >= 2 distinct canonical child class signatures indicates multi-layer external styling.
  return childClassSignatures.size >= 2;
}

/**
 * Free SVG Color Bonus: scans `fill=`, `stroke=`, and `stop-color=` hex attributes/styles.
 * Returns the single chromatic brand color (`#rrggbb`) if exactly one chromatic hex is present;
 * monochrome black/white/gray SVGs or multi-color illustrations return `null`.
 */
export function extractSingleChromaticColorFromSvg(svgText: string): string | null {
  if (!svgText) return null;
  const chromaticColors = new Set<string>();
  const colorAttrRe =
    /(?:\b(?:fill|stroke|stop-color)\s*=\s*["']?\s*|\b(?:fill|stroke|stop-color)\s*:\s*)(#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{3}))(?![0-9a-fA-F])/gi;
  let match: RegExpExecArray | null;
  while ((match = colorAttrRe.exec(svgText)) !== null) {
    const chromatic = normalizeChromaticHexColor(match[1]);
    if (chromatic) {
      chromaticColors.add(chromatic);
      if (chromaticColors.size > 1) {
        return null;
      }
    }
  }
  if (chromaticColors.size === 1) {
    return Array.from(chromaticColors)[0];
  }
  return null;
}

export async function mirrorPublisherAssetToR2(
  env: PublisherBrandEnv | undefined,
  assetUrl: string | null | undefined,
  expectedKind: "raster" | "svg" | "auto",
  options: { timeoutMs?: number } = {}
): Promise<PublisherAssetMirrorResult> {
  const bucket = env?.CONTENT_BUCKET;
  const cleanUrl = (assetUrl || "").trim();
  if (
    !bucket ||
    !cleanUrl ||
    (!cleanUrl.startsWith("http://") && !cleanUrl.startsWith("https://"))
  ) {
    return {
      mirrored: false,
      r2Key: null,
      assetKey: null,
      contentType: null,
      byteLength: 0,
      reason: !bucket ? "no_bucket" : "invalid_url",
    };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? ASSET_FETCH_TIMEOUT_MS);

  try {
    const requestHeaders: Record<string, string> = {
      "User-Agent": USER_AGENT,
      Accept:
        expectedKind === "svg"
          ? "image/svg+xml,application/xml;q=0.8,*/*;q=0.1"
          : "image/png,image/webp,image/avif,image/jpeg,image/gif,image/svg+xml;q=0.5,*/*;q=0.1",
    };
    try {
      const assetHost = new URL(cleanUrl).hostname.toLowerCase();
      if (assetHost === "cdn.brandfetch.io" || assetHost === "asset.brandfetch.io") {
        requestHeaders.Referer = "https://brandfetch.com/";
      }
    } catch {
      // ignore URL parse error (already validated above)
    }
    const resp = await fetch(cleanUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: requestHeaders,
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return {
        mirrored: false,
        r2Key: null,
        assetKey: null,
        contentType: null,
        byteLength: 0,
        reason: `http_${resp.status}`,
      };
    }

    const headerType = (resp.headers.get("content-type") || "").toLowerCase().split(";")[0].trim();
    const isLikelySvg =
      expectedKind === "svg" ||
      headerType === "image/svg+xml" ||
      (expectedKind === "auto" && /\.svg(?:[?#]|$)/i.test(cleanUrl));
    const maxBytes = isLikelySvg ? PUBLISHER_ASSET_SVG_MAX_BYTES : PUBLISHER_ASSET_RASTER_MAX_BYTES;

    const declaredLength = Number.parseInt(resp.headers.get("content-length") || "", 10);
    if (Number.isFinite(declaredLength) && declaredLength > maxBytes) {
      await resp.body?.cancel().catch(() => {});
      return {
        mirrored: false,
        r2Key: null,
        assetKey: null,
        contentType: headerType || null,
        byteLength: declaredLength,
        reason: "exceeds_max_bytes",
      };
    }

    const buf = await resp.arrayBuffer();
    if (buf.byteLength === 0) {
      return {
        mirrored: false,
        r2Key: null,
        assetKey: null,
        contentType: headerType || null,
        byteLength: 0,
        reason: "empty_body",
      };
    }

    const bytes = new Uint8Array(buf);
    const detectedRaster = detectImageMagicBytes(bytes);

    if (expectedKind === "svg" || (!detectedRaster && isLikelySvg)) {
      if (buf.byteLength > PUBLISHER_ASSET_SVG_MAX_BYTES) {
        return {
          mirrored: false,
          r2Key: null,
          assetKey: null,
          contentType: headerType || "image/svg+xml",
          byteLength: buf.byteLength,
          reason: "exceeds_svg_max_bytes",
        };
      }
      const svgText = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      const validation = validateSafeSvgMarkup(svgText);
      if (!validation.ok) {
        return {
          mirrored: false,
          r2Key: null,
          assetKey: null,
          contentType: headerType || "image/svg+xml",
          byteLength: buf.byteLength,
          reason: validation.reason || "invalid_svg",
        };
      }
      if (isCssDependentUnstyledSvg(svgText)) {
        return {
          mirrored: false,
          r2Key: null,
          assetKey: null,
          contentType: headerType || "image/svg+xml",
          byteLength: buf.byteLength,
          reason: "svg_css_dependent_unstyled",
        };
      }
      const hash = await sha256HexBytes(bytes);
      const assetKey = `${hash}.svg`;
      const r2Key = publisherBrandAssetR2Key(assetKey);
      await bucket.put(r2Key, buf, {
        httpMetadata: {
          contentType: "image/svg+xml; charset=utf-8",
          cacheControl: PUBLISHER_ASSET_CACHE_CONTROL,
        },
        customMetadata: {
          sourceUrl: cleanUrl.slice(0, 500),
        },
      });
      return {
        mirrored: true,
        r2Key,
        assetKey,
        contentType: "image/svg+xml; charset=utf-8",
        byteLength: buf.byteLength,
        svgText,
      };
    }

    // Raster path
    if (buf.byteLength > PUBLISHER_ASSET_RASTER_MAX_BYTES) {
      return {
        mirrored: false,
        r2Key: null,
        assetKey: null,
        contentType: headerType || null,
        byteLength: buf.byteLength,
        reason: "exceeds_max_bytes",
      };
    }
    if (!detectedRaster) {
      return {
        mirrored: false,
        r2Key: null,
        assetKey: null,
        contentType: headerType || null,
        byteLength: buf.byteLength,
        reason: "invalid_magic_bytes",
      };
    }

    const hash = await sha256HexBytes(bytes);
    const assetKey = `${hash}.${detectedRaster.ext}`;
    const r2Key = publisherBrandAssetR2Key(assetKey);
    await bucket.put(r2Key, buf, {
      httpMetadata: {
        contentType: detectedRaster.contentType,
        cacheControl: PUBLISHER_ASSET_CACHE_CONTROL,
      },
      customMetadata: {
        sourceUrl: cleanUrl.slice(0, 500),
      },
    });

    return {
      mirrored: true,
      r2Key,
      assetKey,
      contentType: detectedRaster.contentType,
      byteLength: buf.byteLength,
    };
  } catch (err) {
    return {
      mirrored: false,
      r2Key: null,
      assetKey: null,
      contentType: null,
      byteLength: 0,
      reason: err instanceof Error ? err.message.slice(0, 120) : "mirror_error",
    };
  } finally {
    clearTimeout(timer);
  }
}

// ============================================================================
// Edge Worker SVG -> Retina PNG Rasterization (`@resvg/resvg-wasm`)
// ============================================================================

let resvgInitialized = false;
const resvgInitFlight = new IsolateSingleFlightCoordinator<void>(10_000);

async function ensureResvgInitialized(): Promise<void> {
  if (resvgInitialized) return;
  await resvgInitFlight.run("resvg-wasm-init", async () => {
    if (resvgInitialized) return;
    try {
      await initWasm(resvgWasm);
    } catch (err) {
      // `@resvg/resvg-wasm` throws if already initialized in the same isolate; tolerate idempotently
      if (!(err instanceof Error && /already\s+initialized/i.test(err.message))) {
        throw err;
      }
    }
    resvgInitialized = true;
  });
}

/**
 * Converts a validated, sanitized SVG document into a crisp transparent Retina PNG (`Uint8Array`)
 * directly inside the Cloudflare Worker isolate using `@resvg/resvg-wasm` (zero external services,
 * zero Brandfetch Client ID required).
 */
export async function rasterizeSvgToPng(
  svgText: string,
  options: { mode: "wordmark" | "icon"; targetHeight?: number; targetWidth?: number } = {
    mode: "wordmark",
  }
): Promise<Uint8Array | null> {
  const validation = validateSafeSvgMarkup(svgText);
  if (!validation.ok || isCssDependentUnstyledSvg(svgText)) {
    return null;
  }
  try {
    await ensureResvgInitialized();
    const fitTo =
      options.mode === "icon"
        ? ({ mode: "width", value: Math.max(64, Math.min(512, options.targetWidth ?? 256)) } as const)
        : ({ mode: "height", value: Math.max(48, Math.min(240, options.targetHeight ?? 120)) } as const);

    const resvg = new Resvg(svgText, {
      fitTo,
      font: {
        loadSystemFonts: false,
      },
    });
    const rendered = resvg.render();
    const pngBytes = rendered.asPng();
    if (!pngBytes || pngBytes.byteLength === 0 || pngBytes.byteLength > PUBLISHER_ASSET_RASTER_MAX_BYTES) {
      return null;
    }
    const detected = detectImageMagicBytes(pngBytes);
    if (!detected || detected.ext !== "png") {
      return null;
    }
    return pngBytes;
  } catch {
    return null;
  }
}

/**
 * Rasterizes a validated SVG into a Retina PNG and stores it permanently in Cloudflare R2 under
 * `publishers/assets/<sha256>.png` for instant native iOS/iPadOS/Widget `UIImage` rendering.
 */
export async function persistRasterizedSvgPngToR2(
  env: PublisherBrandEnv | undefined,
  svgText: string,
  mode: "wordmark" | "icon",
  sourceRef?: string | null
): Promise<PublisherAssetMirrorResult> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) {
    return {
      mirrored: false,
      r2Key: null,
      assetKey: null,
      contentType: null,
      byteLength: 0,
      reason: "no_bucket",
    };
  }

  const pngBytes = await rasterizeSvgToPng(svgText, { mode });
  if (!pngBytes) {
    return {
      mirrored: false,
      r2Key: null,
      assetKey: null,
      contentType: null,
      byteLength: 0,
      reason: "svg_rasterize_failed",
    };
  }

  const hash = await sha256HexBytes(pngBytes);
  const assetKey = `${hash}.png`;
  const r2Key = publisherBrandAssetR2Key(assetKey);
  await bucket.put(r2Key, pngBytes, {
    httpMetadata: {
      contentType: "image/png",
      cacheControl: PUBLISHER_ASSET_CACHE_CONTROL,
    },
    customMetadata: {
      sourceUrl: (sourceRef || "resvg-wasm").slice(0, 500),
      rasterizedFrom: "svg",
    },
  });

  return {
    mirrored: true,
    r2Key,
    assetKey,
    contentType: "image/png",
    byteLength: pngBytes.byteLength,
  };
}

async function readArchivedSvgFromR2(
  env: PublisherBrandEnv | undefined,
  r2Key: string | null | undefined
): Promise<string | null> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket || !r2Key || !r2Key.endsWith(".svg")) return null;
  try {
    const obj = await bucket.get(r2Key);
    if (!obj) return null;
    const text = await obj.text();
    return validateSafeSvgMarkup(text).ok && !isCssDependentUnstyledSvg(text) ? text : null;
  } catch {
    return null;
  }
}

// ============================================================================
// Deterministic Brandfetch Markdown Parser (ZERO LLM)
// ============================================================================

const BOILERPLATE_NAME_RE =
  /^(?:brandfetch|colors?|color\s+palette|brand\s+colors?|palette|logos?|brand\s+assets?|fonts?|typography|copy|copied|download|hex|rgb|hsl|cmyk|pms|pantone|view\s+all|show\s+more|sign\s+(?:in|up)|log\s+in|get\s+api|claim\s+this\s+brand|primary|secondary|accent|dark|light|neutral)$/i;

function stripMarkdownFormatting(raw: string): string {
  return raw
    .replace(/!\[([^\]]*)\]\([^)]+\)/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/[`*_~]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function cleanColorNameCandidate(rawLine: string): string | null {
  const cleaned = stripMarkdownFormatting(
    rawLine
      .replace(/^#{1,6}\s+/, "")
      .replace(/^[-*+•|>\s]+/, "")
      .replace(/[|]+$/g, "")
      .replace(/\b(?:rgb|rgba|hsl|hsla|cmyk|hex|pms|pantone)\b[\s:(-]*[\d.,%\s)]*/gi, " ")
      .replace(/#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{3})\b/g, " ")
      .replace(/[|—–:/()[\]]+/g, " ")
  )
    .replace(/^[-–—:.,\s]+|[-–—:.,\s]+$/g, "")
    .trim();

  if (!cleaned || cleaned.length < 2 || cleaned.length > 42) return null;
  if (BOILERPLATE_NAME_RE.test(cleaned)) return null;
  if (!/[a-zA-Z]/.test(cleaned)) return null;
  if (/\d{3,}/.test(cleaned)) return null;
  if (cleaned.split(/\s+/).length > 5) return null;
  if (/https?:\/\//i.test(cleaned)) return null;
  return cleaned;
}

function parseRgbFromLine(line: string): [number, number, number] | null {
  const match = /\brgb\s*(?::|\()\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*\)?/i.exec(line);
  if (!match) return null;
  const r = Number.parseInt(match[1], 10);
  const g = Number.parseInt(match[2], 10);
  const b = Number.parseInt(match[3], 10);
  if (r > 255 || g > 255 || b > 255) return null;
  return [r, g, b];
}

function extractMarkdownSection(markdown: string, headingPattern: RegExp): string | null {
  const lines = markdown.split(/\r?\n/);
  let startIdx = -1;
  let startLevel = 0;

  for (let i = 0; i < lines.length; i += 1) {
    const hMatch = /^(#{1,6})\s+(.+)$/.exec(lines[i].trim());
    if (!hMatch) continue;
    const level = hMatch[1].length;
    const title = stripMarkdownFormatting(hMatch[2]);
    if (startIdx === -1) {
      if (headingPattern.test(title)) {
        startIdx = i + 1;
        startLevel = level;
      }
    } else if (level <= startLevel) {
      return lines.slice(startIdx, i).join("\n");
    }
  }

  if (startIdx !== -1) {
    return lines.slice(startIdx).join("\n");
  }
  return null;
}

function maskMarkdownUrls(text: string): string {
  return text
    .replace(/\]\((https?:\/\/[^)\s]+)\)/gi, "]()")
    .replace(/https?:\/\/[^\s)>"']+/gi, "");
}

function parseColorSwatchesFromText(sectionText: string): PublisherBrandColorSwatch[] {
  const masked = maskMarkdownUrls(sectionText);
  const lines = masked.split(/\r?\n/);
  const swatches: PublisherBrandColorSwatch[] = [];
  const seenHex = new Set<string>();
  const claimedNameLines = new Set<number>();

  const lineHasHex = (line: string): boolean => {
    const stripped = line.trim().replace(/^#{1,6}\s+/, "");
    return /(?:^|[\s|`*(:,-])#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{3})(?=$|[\s|`*),;.-])/.test(stripped);
  };

  for (let i = 0; i < lines.length; i += 1) {
    const rawLine = lines[i];
    const withoutHeading = rawLine.trim().replace(/^#{1,6}\s+/, "");
    if (!withoutHeading) continue;

    const hexRe = /(?:^|[\s|`*(:,-])(#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{3}))(?=$|[\s|`*),;.-])/g;
    const hexMatches: string[] = [];
    let m: RegExpExecArray | null;
    while ((m = hexRe.exec(withoutHeading)) !== null) {
      hexMatches.push(m[1]);
    }
    if (hexMatches.length === 0) continue;

    for (const rawHex of hexMatches) {
      const normalized = normalizeHexColor(rawHex);
      if (!normalized || seenHex.has(normalized)) continue;
      seenHex.add(normalized);

      let explicitRgb = parseRgbFromLine(withoutHeading);
      if (!explicitRgb && hexMatches.length === 1) {
        for (const offset of [1, 2, 3]) {
          const idx = i + offset;
          if (idx >= lines.length) break;
          if (lineHasHex(lines[idx])) break;
          if (/^#{1,2}\s+/.test(lines[idx].trim())) break;
          const parsedRgb = parseRgbFromLine(lines[idx]);
          if (parsedRgb) {
            explicitRgb = parsedRgb;
            break;
          }
        }
        if (!explicitRgb) {
          for (const offset of [-1, -2]) {
            const idx = i + offset;
            if (idx < 0) break;
            if (lineHasHex(lines[idx])) break;
            if (/^#{1,2}\s+/.test(lines[idx].trim())) break;
            const parsedRgb = parseRgbFromLine(lines[idx]);
            if (parsedRgb) {
              explicitRgb = parsedRgb;
              break;
            }
          }
        }
      }

      let name: string | null = null;
      if (hexMatches.length === 1) {
        name = cleanColorNameCandidate(withoutHeading);
        if (!name) {
          // Look backwards (up to 2 lines across blank line), stopping at another hex, RGB, or major heading
          for (const offset of [-1, -2]) {
            const idx = i + offset;
            if (idx < 0) break;
            const trimmedNeighbor = lines[idx].trim();
            if (!trimmedNeighbor) continue;
            if (lineHasHex(lines[idx]) || parseRgbFromLine(lines[idx]) || /^#{1,2}\s+/.test(trimmedNeighbor)) {
              break;
            }
            if (claimedNameLines.has(idx)) break;
            const prevCandidate = cleanColorNameCandidate(lines[idx]);
            if (prevCandidate) {
              name = prevCandidate;
              claimedNameLines.add(idx);
            }
            break;
          }
        }
        if (!name) {
          // Look forwards (up to 2 lines across blank line), stopping at another hex, RGB, or major heading
          for (const offset of [1, 2]) {
            const idx = i + offset;
            if (idx >= lines.length) break;
            const trimmedNeighbor = lines[idx].trim();
            if (!trimmedNeighbor) continue;
            if (lineHasHex(lines[idx]) || parseRgbFromLine(lines[idx]) || /^#{1,2}\s+/.test(trimmedNeighbor)) {
              break;
            }
            if (claimedNameLines.has(idx)) break;
            const nextCandidate = cleanColorNameCandidate(lines[idx]);
            if (nextCandidate) {
              name = nextCandidate;
              claimedNameLines.add(idx);
            }
            break;
          }
        }
      }

      const swatch = classifyColorSwatch(normalized, name, explicitRgb);
      if (swatch) {
        swatches.push(swatch);
      }
    }
  }

  return swatches;
}

function cleanSiteNameFromHeading(rawHeading: string): string | null {
  const cleaned = stripMarkdownFormatting(rawHeading)
    .replace(/\s*[|—–-]\s*brandfetch\b.*$/i, "")
    .replace(/\s+(?:brand\s+(?:assets?|guidelines?|kit|colors?|identity)|logos?(?:\s*(?:&|and)\s*brand\s+assets?)?)\s*$/i, "")
    .trim();
  if (!cleaned || cleaned.length < 2 || cleaned.length > 80) return null;
  if (/^brandfetch$/i.test(cleaned)) return null;
  return cleaned;
}

function isBrandfetchOwnChrome(label: string, domain: string): boolean {
  if (domain === "brandfetch.com") return false;
  const lower = label.trim().toLowerCase();
  return lower === "brandfetch" || lower === "brandfetch logo" || lower === "brandfetch icon";
}

function sanitizeHttpUrl(raw: string): string | null {
  const trimmed = raw.trim().replace(/[)>.,;]+$/, "");
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.hash = "";
    return parsed.toString();
  } catch {
    return null;
  }
}

export function parseBrandfetchMarkdown(
  markdown: string,
  domain: string
): ParsedBrandfetchMarkdown {
  const cleanDomain = normalizePublisherDomain(domain) || domain.trim().toLowerCase();
  const lines = (markdown || "").split(/\r?\n/);

  // 1. Site Name from first meaningful H1/H2 heading
  let siteName: string | null = null;
  let titleLineIdx = -1;
  for (let i = 0; i < lines.length; i += 1) {
    const h1 = /^#\s+(.+)$/.exec(lines[i].trim());
    if (h1) {
      const candidate = cleanSiteNameFromHeading(h1[1]);
      if (candidate) {
        siteName = candidate;
        titleLineIdx = i;
        break;
      }
    }
  }

  // 2. Brand Industry
  let brandIndustry: string | null = null;
  const industryInlineRe =
    /(?:^|\|\s*|\*\*)(?:industry|category)\*?\*?\s*(?::|\|)\s*([^\n|]{2,120})/im;
  const industryMatch = industryInlineRe.exec(markdown);
  if (industryMatch?.[1]) {
    const cleaned = stripMarkdownFormatting(industryMatch[1]).replace(/^[-:\s]+/, "").trim();
    if (cleaned && cleaned.length >= 2 && cleaned.length <= 120 && !/^n\/a$/i.test(cleaned)) {
      brandIndustry = cleaned;
    }
  }
  if (!brandIndustry) {
    const industrySection = extractMarkdownSection(markdown, /^industry$/i);
    if (industrySection) {
      const firstLine = industrySection
        .split(/\r?\n/)
        .map((l) => stripMarkdownFormatting(l))
        .find((l) => l.length >= 2 && l.length <= 120);
      if (firstLine) brandIndustry = firstLine;
    }
  }

  // 3. Brand Description (About/Description section or intro paragraph right after H1)
  let brandDescription: string | null = null;
  const aboutSection = extractMarkdownSection(markdown, /^(?:about|description|overview)\b/i);
  const pickDescriptionParagraph = (textLines: string[]): string | null => {
    for (const line of textLines) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      if (/^#{1,6}\s/.test(trimmed)) break;
      if (/^!\[/.test(trimmed) || /^\[[^\]]+\]\([^)]+\)$/.test(trimmed)) continue;
      if (/^(?:industry|category|founded|headquarters|website|domain)\s*:/i.test(trimmed)) continue;
      const plain = stripMarkdownFormatting(trimmed);
      if (plain.length < 20) continue;
      if (BOILERPLATE_NAME_RE.test(plain)) continue;
      if (/claim this brand|brandfetch api|download all assets/i.test(plain)) continue;
      return plain.length > 500 ? `${plain.slice(0, 497).trimEnd()}...` : plain;
    }
    return null;
  };
  if (aboutSection) {
    brandDescription = pickDescriptionParagraph(aboutSection.split(/\r?\n/));
  }
  if (!brandDescription && titleLineIdx >= 0) {
    brandDescription = pickDescriptionParagraph(lines.slice(titleLineIdx + 1, titleLineIdx + 12));
  }

  // 4. Color Swatches (prefer explicit Colors section, fall back to full markdown)
  const colorSection = extractMarkdownSection(markdown, /\b(?:brand\s+)?colors?\b|\bcolor\s+palette\b/i);
  const brandColors = parseColorSwatchesFromText(colorSection ?? markdown);
  const primaryChromatic = brandColors.find((c) => c.is_chromatic) ?? null;

  // 5. Logo / Symbol / Icon URLs from cdn.brandfetch.io & asset.brandfetch.io
  let logoLightSvgUrl: string | null = null;
  let logoDarkSvgUrl: string | null = null;
  let logoLightPngUrl: string | null = null;
  let logoDarkPngUrl: string | null = null;
  let symbolSvgUrl: string | null = null;
  let symbolPngUrl: string | null = null;
  let iconUrl: string | null = null;

  let currentHeadingContext = "";
  const seenAssetUrls = new Set<string>();

  const considerBrandfetchAsset = (rawUrl: string, label: string, lineText: string) => {
    const cleanUrl = sanitizeHttpUrl(rawUrl);
    if (!cleanUrl || seenAssetUrls.has(cleanUrl)) return;
    let parsed: URL;
    try {
      parsed = new URL(cleanUrl);
    } catch {
      return;
    }
    const host = parsed.hostname.toLowerCase();
    if (host !== "cdn.brandfetch.io" && host !== "asset.brandfetch.io") return;
    if (isBrandfetchOwnChrome(label, cleanDomain)) return;
    seenAssetUrls.add(cleanUrl);

    const urlPath = `${parsed.pathname}${parsed.search}`.toLowerCase();
    const labelLower = label.toLowerCase();
    const contextLower = `${currentHeadingContext} ${lineText}`.toLowerCase();

    const isSvg =
      /\.svg(?:[?#]|$)/i.test(urlPath) ||
      (/\bsvg\b/.test(labelLower) && !/\.(?:png|webp|jpe?g|gif|avif)(?:[?#]|$)/i.test(urlPath));
    const isRaster =
      /\.(?:png|webp|jpe?g|gif|avif)(?:[?#]|$)/i.test(urlPath) ||
      (/\b(?:png|jpg|jpeg|webp)\b/.test(labelLower) && !isSvg);

    if (!isSvg && !isRaster) return;

    const isIcon =
      /\/icon(?:\.[a-z]+)?(?:[?#]|$)/i.test(urlPath) ||
      /\bicon\b/.test(labelLower) ||
      (/\bicon\b/.test(currentHeadingContext.toLowerCase()) &&
        !/\blogo\b|\bsymbol\b/.test(labelLower) &&
        !/\/logo\b|\/symbol\b/.test(urlPath));
    const isSymbol =
      !isIcon &&
      (/\/symbol(?:\.[a-z]+)?(?:[?#]|$)/i.test(urlPath) ||
        /\bsymbol\b|\blogomark\b|\bbrand\s*mark\b/.test(labelLower) ||
        (/\bsymbol\b|\blogomark\b/.test(currentHeadingContext.toLowerCase()) &&
          !/\blogo\b/.test(labelLower) &&
          !/\/logo\b/.test(urlPath)));

    if (isIcon) {
      if (!iconUrl || (isRaster && /\.svg(?:[?#]|$)/i.test(iconUrl))) {
        iconUrl = cleanUrl;
      }
      return;
    }

    if (isSymbol) {
      if (isSvg) {
        if (!symbolSvgUrl) symbolSvgUrl = cleanUrl;
      } else if (!symbolPngUrl) {
        symbolPngUrl = cleanUrl;
      }
      return;
    }

    // Logo classification: light vs dark theme
    const isDarkTheme =
      /\/theme\/dark\b|[/_-]dark(?:[/_.-]|$)/i.test(urlPath) ||
      /\bdark\b|\bon\s+dark\b/.test(labelLower) ||
      (/\bdark\b/.test(contextLower) && !/\/theme\/light\b|\blight\b/.test(`${urlPath} ${labelLower}`));
    const isLightTheme =
      /\/theme\/light\b|[/_-]light(?:[/_.-]|$)/i.test(urlPath) ||
      /\blight\b|\bon\s+light\b/.test(labelLower) ||
      /\blight\b/.test(contextLower);

    if (isSvg) {
      if (isDarkTheme && !logoDarkSvgUrl) {
        logoDarkSvgUrl = cleanUrl;
      } else if (isLightTheme && !logoLightSvgUrl) {
        logoLightSvgUrl = cleanUrl;
      } else if (!logoLightSvgUrl) {
        logoLightSvgUrl = cleanUrl;
      } else if (!logoDarkSvgUrl) {
        logoDarkSvgUrl = cleanUrl;
      }
    } else if (isRaster) {
      if (isDarkTheme && !logoDarkPngUrl) {
        logoDarkPngUrl = cleanUrl;
      } else if (isLightTheme && !logoLightPngUrl) {
        logoLightPngUrl = cleanUrl;
      } else if (!logoLightPngUrl) {
        logoLightPngUrl = cleanUrl;
      } else if (!logoDarkPngUrl) {
        logoDarkPngUrl = cleanUrl;
      }
    }
  };

  // 6. Social links extraction
  const socialLinksSet = new Set<string>();
  const considerSocialUrl = (rawUrl: string) => {
    const clean = sanitizeHttpUrl(rawUrl);
    if (!clean) return;
    try {
      const parsed = new URL(clean);
      const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
      if (!SOCIAL_HOST_ALLOWLIST.has(host)) return;
      const segments = parsed.pathname.split("/").filter(Boolean);
      if (segments.length === 0) return;
      // Exclude Brandfetch's own social handles on non-brandfetch domains
      if (cleanDomain !== "brandfetch.com" && segments[0].toLowerCase() === "brandfetch") return;
      // Exclude generic share/intent endpoints
      if (/^(?:share|intent|sharer|hashtag|home|explore|login|signup)$/i.test(segments[0])) return;
      socialLinksSet.add(clean);
    } catch {
      // ignore invalid URL
    }
  };

  for (const line of lines) {
    const headingMatch = /^#{1,6}\s+(.+)$/.exec(line.trim());
    if (headingMatch) {
      currentHeadingContext = stripMarkdownFormatting(headingMatch[1]);
    }

    // Markdown images & links: ![alt](url) and [text](url)
    const mdLinkRe = /!?\[([^\]]*)\]\((https?:\/\/[^)\s]+)\)/gi;
    let linkMatch: RegExpExecArray | null;
    while ((linkMatch = mdLinkRe.exec(line)) !== null) {
      const label = linkMatch[1] || "";
      const href = linkMatch[2];
      considerBrandfetchAsset(href, label, line);
      considerSocialUrl(href);
    }

    // Bare URLs
    const bareUrlRe = /https?:\/\/[^\s)>"']+/gi;
    let bareMatch: RegExpExecArray | null;
    while ((bareMatch = bareUrlRe.exec(line)) !== null) {
      considerBrandfetchAsset(bareMatch[0], "", line);
      considerSocialUrl(bareMatch[0]);
    }
  }

  return {
    site_name: siteName,
    brand_description: brandDescription,
    brand_industry: brandIndustry,
    brand_color_hex: primaryChromatic?.hex ?? null,
    brand_colors: brandColors,
    logo_light_svg_url: logoLightSvgUrl,
    logo_dark_svg_url: logoDarkSvgUrl,
    logo_light_png_url: logoLightPngUrl,
    logo_dark_png_url: logoDarkPngUrl,
    symbol_svg_url: symbolSvgUrl,
    symbol_png_url: symbolPngUrl,
    icon_url: iconUrl,
    social_links: Array.from(socialLinksSet).slice(0, 12),
  };
}

// ============================================================================
// R2 Read/Write, Batch Lookup & Best-Effort Django Postgres Sync
// ============================================================================

export const PUBLISHER_BRAND_BATCH_MAX_SVG_HEALS = 8;
export const PUBLISHER_BRAND_CACHE_MAX_ENTRIES = 512;
export const PUBLISHER_BRAND_CACHE_HIT_TTL_MS = 5 * 60_000;
export const PUBLISHER_BRAND_CACHE_MISS_TTL_MS = 60_000;

interface CachedPublisherBrandEntry {
  expiresAt: number;
  record: PublisherBrandRecord | null;
}

let publisherBrandBatchCaches = new WeakMap<R2Bucket, Map<string, CachedPublisherBrandEntry>>();

function getPublisherBrandBatchCache(bucket: R2Bucket): Map<string, CachedPublisherBrandEntry> {
  let cache = publisherBrandBatchCaches.get(bucket);
  if (!cache) {
    cache = new Map();
    publisherBrandBatchCaches.set(bucket, cache);
  }
  return cache;
}

function readCachedPublisherBrand(
  bucket: R2Bucket,
  domain: string,
  nowMs: number
): { hit: true; record: PublisherBrandRecord | null } | { hit: false } {
  const cache = publisherBrandBatchCaches.get(bucket);
  if (!cache) return { hit: false };
  const entry = cache.get(domain);
  if (!entry) return { hit: false };
  if (nowMs >= entry.expiresAt) {
    cache.delete(domain);
    return { hit: false };
  }
  // Touch entry for bounded LRU retention.
  cache.delete(domain);
  cache.set(domain, entry);
  return { hit: true, record: entry.record };
}

function writeCachedPublisherBrand(
  bucket: R2Bucket,
  domain: string,
  record: PublisherBrandRecord | null,
  nowMs: number
): void {
  const cache = getPublisherBrandBatchCache(bucket);
  if (cache.has(domain)) {
    cache.delete(domain);
  } else if (cache.size >= PUBLISHER_BRAND_CACHE_MAX_ENTRIES) {
    const oldestKey = cache.keys().next().value;
    if (oldestKey !== undefined) {
      cache.delete(oldestKey);
    }
  }
  const ttlMs = record ? PUBLISHER_BRAND_CACHE_HIT_TTL_MS : PUBLISHER_BRAND_CACHE_MISS_TTL_MS;
  cache.set(domain, { expiresAt: nowMs + ttlMs, record });
}

export function invalidatePublisherBrandCache(
  bucket: R2Bucket | undefined,
  domain?: string
): void {
  if (!bucket) return;
  const cache = publisherBrandBatchCaches.get(bucket);
  if (!cache) return;
  if (!domain) {
    cache.clear();
    return;
  }
  const norm = normalizePublisherDomain(domain);
  if (norm) cache.delete(norm);
}

export function resetPublisherBrandCacheForTests(): void {
  publisherBrandBatchCaches = new WeakMap();
}

type ArchivedSvgInspectionResult = "unstyled" | "valid" | "error";

async function inspectArchivedSvgStyle(
  bucket: R2Bucket,
  r2Key: string | null | undefined
): Promise<ArchivedSvgInspectionResult> {
  if (!r2Key || !r2Key.endsWith(".svg")) return "valid";
  try {
    const obj = await bucket.get(r2Key);
    if (!obj) return "valid";
    const text = await obj.text();
    return isCssDependentUnstyledSvg(text) ? "unstyled" : "valid";
  } catch {
    return "error";
  }
}

async function healUnstyledSvgLogosIfNeeded(
  env: PublisherBrandEnv | undefined,
  record: PublisherBrandRecord,
  ctx?: ExecutionContext
): Promise<PublisherBrandRecord> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket || record.svg_style_verified) {
    return record;
  }
  if (!record.logo_dark_svg_r2_key && !record.logo_light_svg_r2_key) {
    return record;
  }

  const [darkResult, lightResult] = await Promise.all([
    inspectArchivedSvgStyle(bucket, record.logo_dark_svg_r2_key),
    inspectArchivedSvgStyle(bucket, record.logo_light_svg_r2_key),
  ]);

  let mutated = false;
  if (darkResult === "unstyled") {
    record.logo_dark_svg_r2_key = null;
    record.logo_dark_r2_key = null;
    mutated = true;
  }
  if (lightResult === "unstyled") {
    record.logo_light_svg_r2_key = null;
    record.logo_light_r2_key = null;
    mutated = true;
  }

  const hasInspectionError = darkResult === "error" || lightResult === "error";
  if (!mutated && hasInspectionError) {
    return record;
  }

  record.svg_style_verified = !hasInspectionError;
  if (mutated) {
    if (!hasAnyArchivedLogo(record) && !record.symbol_svg_r2_key && !record.icon_r2_key) {
      record.logo_source = "none";
    }
    record.status = computePublisherBrandStatus(record);
    record.updated_at = new Date().toISOString();
    await savePublisherBrandRecord(env, record);
    scheduleDjangoPublisherSync(env, record, ctx);
  } else {
    await savePublisherBrandRecord(env, record, ctx);
  }
  return record;
}

export function normalizePublisherBrandRecord(
  cleanDomain: string,
  parsed: Partial<PublisherBrandRecord> | null | undefined
): PublisherBrandRecord | null {
  if (!parsed || typeof parsed.domain !== "string") return null;
  return {
    schema_version: 1,
    domain: cleanDomain,
    site_name: parsed.site_name ?? null,
    brand_color_hex: parsed.brand_color_hex ?? null,
    brand_color_source: parsed.brand_color_source || "none",
    brand_colors: Array.isArray(parsed.brand_colors) ? parsed.brand_colors : [],
    logo_light_r2_key: parsed.logo_light_r2_key ?? null,
    logo_dark_r2_key: parsed.logo_dark_r2_key ?? null,
    logo_light_svg_r2_key: parsed.logo_light_svg_r2_key ?? null,
    logo_dark_svg_r2_key: parsed.logo_dark_svg_r2_key ?? null,
    symbol_svg_r2_key: parsed.symbol_svg_r2_key ?? null,
    icon_r2_key: parsed.icon_r2_key ?? null,
    logo_source: parsed.logo_source || "none",
    brand_description: parsed.brand_description ?? null,
    brand_industry: parsed.brand_industry ?? null,
    social_links: Array.isArray(parsed.social_links) ? parsed.social_links : [],
    status: parsed.status || computePublisherBrandStatus(parsed),
    firecrawl_used: Boolean(parsed.firecrawl_used),
    firecrawl_attempted_at: parsed.firecrawl_attempted_at ?? null,
    svg_style_verified: Boolean(parsed.svg_style_verified),
    updated_at: parsed.updated_at || new Date().toISOString(),
  };
}

export function readCachedPublisherBrands(
  bucket: R2Bucket | undefined,
  domains: ReadonlyArray<string>,
  nowMs: number = Date.now()
): Map<string, PublisherBrandRecord | null> {
  const results = new Map<string, PublisherBrandRecord | null>();
  if (!bucket || domains.length === 0) return results;
  for (const raw of domains) {
    const norm = normalizePublisherDomain(raw);
    if (!norm || results.has(norm)) continue;
    const cached = readCachedPublisherBrand(bucket, norm, nowMs);
    if (cached.hit) {
      results.set(norm, cached.record);
    }
  }
  return results;
}

export function seedPublisherBrandsIntoCache(
  bucket: R2Bucket | undefined,
  records: ReadonlyMap<string, PublisherBrandRecord | null>,
  nowMs: number = Date.now()
): void {
  if (!bucket || records.size === 0) return;
  for (const [dom, record] of records) {
    const norm = normalizePublisherDomain(dom);
    if (norm) {
      writeCachedPublisherBrand(bucket, norm, record, nowMs);
    }
  }
}

async function readPublisherBrandFromR2(
  bucket: R2Bucket,
  cleanDomain: string
): Promise<
  | { status: "hit"; record: PublisherBrandRecord }
  | { status: "miss" }
  | { status: "error" }
> {
  try {
    const obj = await bucket.get(publisherBrandByDomainKey(cleanDomain));
    if (!obj) return { status: "miss" };
    const parsed = (await obj.json()) as Partial<PublisherBrandRecord>;
    const record = normalizePublisherBrandRecord(cleanDomain, parsed);
    if (!record) return { status: "miss" };
    return { status: "hit", record };
  } catch {
    return { status: "error" };
  }
}

export async function lookupPublisherBrand(
  env: PublisherBrandEnv | undefined,
  domain: string,
  ctx?: ExecutionContext,
  options?: { skipSvgSelfHeal?: boolean }
): Promise<PublisherBrandRecord | null> {
  const bucket = env?.CONTENT_BUCKET;
  const cleanDomain = normalizePublisherDomain(domain);
  if (!bucket || !cleanDomain) return null;
  const outcome = await readPublisherBrandFromR2(bucket, cleanDomain);
  if (outcome.status !== "hit") return null;
  if (options?.skipSvgSelfHeal) {
    return outcome.record;
  }
  return await healUnstyledSvgLogosIfNeeded(env, outcome.record, ctx);
}

export async function lookupPublisherBrandBatch(
  env: PublisherBrandEnv | undefined,
  domains: ReadonlyArray<string>,
  ctx?: ExecutionContext,
  options?: {
    maxSvgHeals?: number;
    nowMs?: number;
    deferredTasks?: Array<() => Promise<unknown>>;
    onSvgHealed?: (healed: ReadonlyMap<string, PublisherBrandRecord>) => void;
  }
): Promise<Map<string, PublisherBrandRecord>> {
  const out = new Map<string, PublisherBrandRecord>();
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket || domains.length === 0) return out;

  const nowMs = options?.nowMs ?? Date.now();
  const uniqueDomains: string[] = [];
  const seen = new Set<string>();
  for (const raw of domains) {
    const norm = normalizePublisherDomain(raw);
    if (!norm || seen.has(norm)) continue;
    seen.add(norm);
    uniqueDomains.push(norm);
  }

  let remainingSvgHeals = Math.max(
    0,
    options?.maxSvgHeals ?? PUBLISHER_BRAND_BATCH_MAX_SVG_HEALS
  );

  const uncachedDomains: string[] = [];
  const fetchedByDomain = new Map<string, PublisherBrandRecord>();
  for (const dom of uniqueDomains) {
    const cached = readCachedPublisherBrand(bucket, dom, nowMs);
    if (cached.hit) {
      if (cached.record) {
        fetchedByDomain.set(dom, cached.record);
      }
    } else {
      uncachedDomains.push(dom);
    }
  }

  if (uncachedDomains.length > 0) {
    const CONCURRENCY = 16;
    let next = 0;
    async function drain() {
      while (next < uncachedDomains.length) {
        const dom = uncachedDomains[next++];
        const outcome = await readPublisherBrandFromR2(bucket!, dom);
        if (outcome.status === "hit") {
          writeCachedPublisherBrand(bucket!, dom, outcome.record, nowMs);
          fetchedByDomain.set(dom, outcome.record);
        } else if (outcome.status === "miss") {
          writeCachedPublisherBrand(bucket!, dom, null, nowMs);
        }
        // Never cache transient R2 errors as negative hits.
      }
    }
    await Promise.all(Array.from({ length: Math.min(CONCURRENCY, uncachedDomains.length) }, drain));
  }

  const toHeal: PublisherBrandRecord[] = [];
  for (const dom of uniqueDomains) {
    const rec = fetchedByDomain.get(dom);
    if (!rec) continue;
    out.set(dom, rec);
    if (
      remainingSvgHeals > 0 &&
      !rec.svg_style_verified &&
      (rec.logo_dark_svg_r2_key || rec.logo_light_svg_r2_key)
    ) {
      remainingSvgHeals -= 1;
      toHeal.push({ ...rec });
    }
  }

  if (toHeal.length > 0) {
    if (options?.deferredTasks) {
      const onSvgHealed = options.onSvgHealed;
      options.deferredTasks.push(async () => {
        const results = await Promise.allSettled(
          toHeal.map((rec) => healUnstyledSvgLogosIfNeeded(env, rec, ctx))
        );
        if (onSvgHealed) {
          const healedMap = new Map<string, PublisherBrandRecord>();
          for (const outcome of results) {
            if (outcome.status === "fulfilled" && outcome.value.svg_style_verified) {
              healedMap.set(outcome.value.domain, outcome.value);
            }
          }
          if (healedMap.size > 0) {
            onSvgHealed(healedMap);
          }
        }
      });
    } else {
      await Promise.all(
        toHeal.map(async (rec) => {
          const healed = await healUnstyledSvgLogosIfNeeded(env, rec, ctx);
          out.set(healed.domain, healed);
        })
      );
    }
  }

  return out;
}

export async function savePublisherBrandRecord(
  env: PublisherBrandEnv | undefined,
  record: PublisherBrandRecord,
  ctx?: ExecutionContext
): Promise<void> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return;
  const norm = normalizePublisherDomain(record.domain);
  if (norm) {
    writeCachedPublisherBrand(bucket, norm, { ...record, domain: norm }, Date.now());
  }
  await scheduleR2Write(
    ctx,
    bucket.put(publisherBrandByDomainKey(record.domain), JSON.stringify(record), {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    })
  );
}

export function scheduleDjangoPublisherSync(
  env: PublisherBrandEnv | undefined,
  record: PublisherBrandRecord,
  ctx?: ExecutionContext
): void {
  const hasContainer = Boolean(env?.DJANGO_BACKEND);
  const backendOrigin = (env?.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  if (!hasContainer && !backendOrigin) return;

  const workerSecret = (env?.WORKER_SHARED_SECRET || env?.INTERNAL_WORKER_SECRET || "").trim();
  const payload = {
    domain: record.domain,
    site_name: record.site_name,
    display_name: record.site_name || record.domain,
    brand_color_hex: record.brand_color_hex,
    brand_color_source: record.brand_color_source,
    brand_colors: record.brand_colors,
    logo_r2_key: record.logo_light_r2_key,
    logo_dark_r2_key: record.logo_dark_r2_key,
    logo_svg_r2_key: record.logo_light_svg_r2_key,
    logo_dark_svg_r2_key: record.logo_dark_svg_r2_key,
    symbol_svg_r2_key: record.symbol_svg_r2_key,
    icon_r2_key: record.icon_r2_key,
    logo_source: record.logo_source,
    brand_description: record.brand_description,
    brand_industry: record.brand_industry,
    social_links: record.social_links,
    firecrawl_attempted_at: record.firecrawl_attempted_at,
    updated_at: record.updated_at,
  };

  const task = (async () => {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), DJANGO_SYNC_TIMEOUT_MS);
    try {
      const headers: Record<string, string> = {
        "Content-Type": "application/json",
        Accept: "application/json",
      };
      if (workerSecret) {
        headers["X-Worker-Secret"] = workerSecret;
      }

      if (backendOrigin) {
        const resp = await fetch(`${backendOrigin}/v1/publishers/upsert`, {
          method: "POST",
          signal: controller.signal,
          headers,
          body: JSON.stringify(payload),
        });
        await drainContainerResponseBody(resp);
        return;
      }

      if (env?.DJANGO_BACKEND) {
        const backendBinding = env.DJANGO_BACKEND;
        const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
        const body = JSON.stringify(payload);
        const resp = await fetchDjangoWithCapacityFallback({
          primaryInstance,
          fallbackInstance,
          makeRequest: () =>
            new Request("https://django.readerpod.internal/v1/publishers/upsert", {
              method: "POST",
              signal: controller.signal,
              headers,
              body,
            }),
          getStub: (name) => getDjangoContainerStub(backendBinding, name),
          isTimeoutError: isUpstreamTimeoutError,
        });
        await drainContainerResponseBody(resp);
      }
    } catch {
      // Best-effort sync only; never fail or stall Edge Worker responses
    } finally {
      clearTimeout(timer);
    }
  })();

  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(task);
  }
}

// ============================================================================
// 3-Layer Enrichment Orchestrator (Layer 0 -> Layer 1 -> Layer 2 -> R2 + Django)
// ============================================================================

async function scrapeBrandfetchViaFirecrawl(
  env: PublisherBrandEnv | undefined,
  domain: string
): Promise<{ ok: boolean; markdown: string | null; httpStatus: number; error?: string }> {
  const transport = resolveFirecrawlTransport(env);
  if (transport.mode === "unconfigured" || !transport.baseUrl) {
    return { ok: false, markdown: null, httpStatus: 0, error: "unconfigured" };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FIRECRAWL_BRANDFETCH_TIMEOUT_MS);

  try {
    const headers = { ...transport.headers };
    if (transport.mode === "cf_ai_gateway_byok") {
      headers["cf-aig-metadata"] = edgeAIGatewayMetadata(
        "publishers:firecrawl_brandfetch_scrape",
        "system_publisher_brand_enrichment"
      );
    }
    const resp = await fetch(`${transport.baseUrl}/scrape`, {
      method: "POST",
      signal: controller.signal,
      headers,
      body: JSON.stringify({
        url: `https://brandfetch.com/${domain}`,
        formats: ["markdown"],
        proxy: "basic",
        maxAge: 0,
      }),
    });
    if (!resp.ok) {
      const errText = await resp.text().catch(() => "");
      return {
        ok: false,
        markdown: null,
        httpStatus: resp.status,
        error: errText.slice(0, 200) || `HTTP ${resp.status}`,
      };
    }

    const json = (await resp.json().catch(() => null)) as {
      data?: { markdown?: unknown };
      markdown?: unknown;
    } | null;
    const rawMd = json?.data?.markdown ?? json?.markdown;
    const markdown = typeof rawMd === "string" ? rawMd : "";
    return { ok: true, markdown, httpStatus: resp.status };
  } catch (err) {
    return {
      ok: false,
      markdown: null,
      httpStatus: 0,
      error: err instanceof Error ? err.message.slice(0, 200) : String(err),
    };
  } finally {
    clearTimeout(timer);
  }
}

async function checkAndAcquireFirecrawlLock(
  bucket: R2Bucket | undefined,
  domain: string,
  forceRefresh: boolean,
  nowMs: number
): Promise<{ acquired: boolean; reason?: string }> {
  if (!bucket) return { acquired: true };
  const lockKey = publisherBrandLockKey(domain);
  try {
    const existingObj = await bucket.get(lockKey);
    if (existingObj) {
      const existing = (await existingObj.json()) as Partial<PublisherBrandLockRecord>;
      const lockedAt = typeof existing.locked_at === "number" ? existing.locked_at : 0;
      const isFreshLock = lockedAt > 0 && nowMs - lockedAt < PUBLISHER_BRAND_LOCK_TTL_MS;
      if (isFreshLock) {
        const status = existing.status;
        // Active in-flight lock (or legacy/test lock without status) blocks concurrent Firecrawl calls
        if (!status || status === "in_progress") {
          return { acquired: false, reason: "lock_in_progress" };
        }
        if (!forceRefresh) {
          return { acquired: false, reason: `lock_${status}` };
        }
      }
    }
  } catch {
    // Proceed to acquire lock on malformed existing lock
  }

  const lockPayload: PublisherBrandLockRecord = {
    domain,
    locked_at: nowMs,
    status: "in_progress",
    locked_at_iso: new Date(nowMs).toISOString(),
  };
  await bucket
    .put(lockKey, JSON.stringify(lockPayload), {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    })
    .catch(() => {});

  return { acquired: true };
}

export interface EnrichPublisherBrandInput {
  domain: string;
  themeColorHex?: string | null;
  siteName?: string | null;
  forceRefresh?: boolean;
  nowMs?: number;
}

export async function enrichPublisherBrand(
  env: PublisherBrandEnv | undefined,
  input: EnrichPublisherBrandInput,
  ctx?: ExecutionContext
): Promise<PublisherBrandRecord> {
  const cleanDomain = normalizePublisherDomain(input.domain);
  if (!cleanDomain) {
    throw new Error("Invalid publisher domain");
  }

  const nowMs = input.nowMs ?? Date.now();
  const nowIso = new Date(nowMs).toISOString();
  const forceRefresh = Boolean(input.forceRefresh);
  const existing = await lookupPublisherBrand(env, cleanDomain, ctx);

  // Initialize merged record preserving existing verified fields
  const record: PublisherBrandRecord = existing
    ? {
        ...existing,
        brand_colors: [...(existing.brand_colors || [])],
        social_links: [...(existing.social_links || [])],
      }
    : {
        schema_version: 1,
        domain: cleanDomain,
        site_name: null,
        brand_color_hex: null,
        brand_color_source: "none",
        brand_colors: [],
        logo_light_r2_key: null,
        logo_dark_r2_key: null,
        logo_light_svg_r2_key: null,
        logo_dark_svg_r2_key: null,
        symbol_svg_r2_key: null,
        icon_r2_key: null,
        logo_source: "none",
        brand_description: null,
        brand_industry: null,
        social_links: [],
        status: "not_found",
        firecrawl_used: false,
        firecrawl_attempted_at: null,
        updated_at: nowIso,
      };

  // --- Layer 0 (Free First-Party HTML hints) ---
  const hintedSiteName = sanitizeSiteName(input.siteName);
  if (hintedSiteName && !record.site_name) {
    record.site_name = hintedSiteName;
  }
  const hintedChromaticColor = normalizeChromaticHexColor(input.themeColorHex);
  if (hintedChromaticColor && !record.brand_color_hex) {
    record.brand_color_hex = hintedChromaticColor;
    record.brand_color_source = "first_party_html";
    if (!record.brand_colors.some((c) => c.hex === hintedChromaticColor)) {
      const swatch = classifyColorSwatch(hintedChromaticColor, null);
      if (swatch) record.brand_colors.push(swatch);
    }
  }

  // --- Layer 1 (Firecrawl Scrape https://brandfetch.com/<domain> + Edge SVG->PNG -> Permanent R2) ---
  // Completely decoupled from Brandfetch Logo API / Client ID: scrapes brandfetch.com/<domain> once
  // via Firecrawl (1 Credit, Basic Proxy, Markdown), archives lossless SVGs AND rasterizes them into
  // crisp transparent Retina PNGs inside the Worker via `@resvg/resvg-wasm` for native iOS `UIImage`.
  const capturedSvgTexts: string[] = [];
  let lightSvgTextForRaster: string | null = null;
  let darkSvgTextForRaster: string | null = null;
  let symbolSvgTextForRaster: string | null = null;
  let iconSvgTextForRaster: string | null = null;

  const hasChromaticColor = Boolean(
    record.brand_color_hex && isChromaticHexColor(record.brand_color_hex)
  );
  const hasLogo = hasAnyArchivedLogo(record);
  const rollupUnsafeHost = isBrandfetchParentRollupUnsafeHost(cleanDomain);
  const needsFirecrawl = !rollupUnsafeHost && (forceRefresh || !hasChromaticColor || !hasLogo);
  const firecrawlKillSwitchOpen =
    (env?.PUBLISHER_BRAND_FIRECRAWL_ENABLED ?? "true").trim().toLowerCase() !== "false";
  const inNegativeCooldown = !forceRefresh && isWithinNegativeCooldown(record, nowMs);
  const firecrawlConfigured = resolveFirecrawlTransport(env).mode !== "unconfigured";

  if (needsFirecrawl && firecrawlKillSwitchOpen && !inNegativeCooldown && firecrawlConfigured) {
    const lock = await checkAndAcquireFirecrawlLock(
      env?.CONTENT_BUCKET,
      cleanDomain,
      forceRefresh,
      nowMs
    );

    if (lock.acquired) {
      const scrape = await scrapeBrandfetchViaFirecrawl(env, cleanDomain);
      const lockStatus: "completed" | "failed" = scrape.ok ? "completed" : "failed";

      if (scrape.ok) {
        record.firecrawl_used = true;
        record.firecrawl_attempted_at = nowIso;

        if (scrape.markdown && scrape.markdown.trim().length > 0) {
          const parsed = parseBrandfetchMarkdown(scrape.markdown, cleanDomain);

          if (parsed.site_name) {
            record.site_name = parsed.site_name;
          }
          if (parsed.brand_description && (!record.brand_description || forceRefresh)) {
            record.brand_description = parsed.brand_description;
          }
          if (parsed.brand_industry && (!record.brand_industry || forceRefresh)) {
            record.brand_industry = parsed.brand_industry;
          }
          if (parsed.social_links.length > 0) {
            record.social_links = Array.from(
              new Set([...record.social_links, ...parsed.social_links])
            ).slice(0, 12);
          }

          if (parsed.brand_colors.length > 0) {
            const byHex = new Map<string, PublisherBrandColorSwatch>();
            for (const sw of parsed.brand_colors) {
              byHex.set(sw.hex, sw);
            }
            for (const prev of record.brand_colors) {
              if (!byHex.has(prev.hex)) {
                byHex.set(prev.hex, prev);
              }
            }
            record.brand_colors = Array.from(byHex.values());
          }

          // Domain-wide Brandfetch brand color is authoritative over single-article HTML `theme-color`
          // hints (many publishers like Aeon assign per-section essay theme colors that differ from
          // the publication's canonical brand identity).
          const shouldUpgradeColorFromBrandfetch =
            !hasChromaticColor ||
            forceRefresh ||
            record.brand_color_source === "first_party_html";
          if (parsed.brand_color_hex && shouldUpgradeColorFromBrandfetch) {
            record.brand_color_hex = parsed.brand_color_hex;
            record.brand_color_source = "firecrawl_brandfetch";
          }

          // Mirror any missing assets discovered in Brandfetch Markdown into permanent R2
          if (env?.CONTENT_BUCKET) {
            const [mLightPng, mDarkPng, mLightSvg, mDarkSvg, mSymSvg, mIcon] = await Promise.all([
              !record.logo_light_r2_key && parsed.logo_light_png_url
                ? mirrorPublisherAssetToR2(env, parsed.logo_light_png_url, "raster")
                : Promise.resolve(null),
              !record.logo_dark_r2_key && parsed.logo_dark_png_url
                ? mirrorPublisherAssetToR2(env, parsed.logo_dark_png_url, "raster")
                : Promise.resolve(null),
              !record.logo_light_svg_r2_key && parsed.logo_light_svg_url
                ? mirrorPublisherAssetToR2(env, parsed.logo_light_svg_url, "svg")
                : Promise.resolve(null),
              !record.logo_dark_svg_r2_key && parsed.logo_dark_svg_url
                ? mirrorPublisherAssetToR2(env, parsed.logo_dark_svg_url, "svg")
                : Promise.resolve(null),
              !record.symbol_svg_r2_key && parsed.symbol_svg_url
                ? mirrorPublisherAssetToR2(env, parsed.symbol_svg_url, "svg")
                : Promise.resolve(null),
              !record.icon_r2_key && parsed.icon_url
                ? mirrorPublisherAssetToR2(env, parsed.icon_url, "auto")
                : Promise.resolve(null),
            ]);

            let archivedViaFirecrawl = false;
            if (mLightPng?.mirrored && mLightPng.r2Key) {
              record.logo_light_r2_key = mLightPng.r2Key;
              archivedViaFirecrawl = true;
            }
            if (mDarkPng?.mirrored && mDarkPng.r2Key) {
              record.logo_dark_r2_key = mDarkPng.r2Key;
              archivedViaFirecrawl = true;
            }
            if (mLightSvg?.mirrored && mLightSvg.r2Key) {
              record.logo_light_svg_r2_key = mLightSvg.r2Key;
              archivedViaFirecrawl = true;
              if (mLightSvg.svgText) {
                capturedSvgTexts.push(mLightSvg.svgText);
                lightSvgTextForRaster = mLightSvg.svgText;
              }
            }
            if (mDarkSvg?.mirrored && mDarkSvg.r2Key) {
              record.logo_dark_svg_r2_key = mDarkSvg.r2Key;
              archivedViaFirecrawl = true;
              if (mDarkSvg.svgText) {
                capturedSvgTexts.push(mDarkSvg.svgText);
                darkSvgTextForRaster = mDarkSvg.svgText;
              }
            }
            if (mSymSvg?.mirrored && mSymSvg.r2Key) {
              record.symbol_svg_r2_key = mSymSvg.r2Key;
              archivedViaFirecrawl = true;
              if (mSymSvg.svgText) {
                capturedSvgTexts.push(mSymSvg.svgText);
                symbolSvgTextForRaster = mSymSvg.svgText;
              }
            }
            if (mIcon?.mirrored && mIcon.r2Key) {
              if (mIcon.svgText) {
                // Keep icon_r2_key strictly raster PNG for native UIImage; rasterize SVG icon below
                iconSvgTextForRaster = mIcon.svgText;
                capturedSvgTexts.push(mIcon.svgText);
              } else {
                record.icon_r2_key = mIcon.r2Key;
              }
              archivedViaFirecrawl = true;
            }
            if (archivedViaFirecrawl && record.logo_source === "none") {
              record.logo_source = "firecrawl_brandfetch";
            }

            if (!record.brand_color_hex) {
              for (const svgText of capturedSvgTexts) {
                const svgColor = extractSingleChromaticColorFromSvg(svgText);
                if (svgColor) {
                  record.brand_color_hex = svgColor;
                  record.brand_color_source = "svg_fill";
                  if (!record.brand_colors.some((c) => c.hex === svgColor)) {
                    const swatch = classifyColorSwatch(svgColor, null);
                    if (swatch) record.brand_colors.push(swatch);
                  }
                  break;
                }
              }
            }
          }
        }
      } else if (scrape.httpStatus === 404 || scrape.httpStatus === 410) {
        // Brandfetch explicitly does not have this domain -> start 30-day negative cooldown
        record.firecrawl_attempted_at = nowIso;
      }

      if (env?.CONTENT_BUCKET) {
        const updatedLock: PublisherBrandLockRecord = {
          domain: cleanDomain,
          locked_at: nowMs,
          status: lockStatus,
          locked_at_iso: nowIso,
        };
        await env.CONTENT_BUCKET.put(publisherBrandLockKey(cleanDomain), JSON.stringify(updatedLock), {
          httpMetadata: { contentType: "application/json; charset=utf-8" },
        }).catch(() => {});
      }
    }
  }

  // --- Edge SVG -> Retina PNG Rasterization (`@resvg/resvg-wasm` -> Permanent R2) ---
  // Guarantees every archived SVG wordmark/icon also has a permanent ready-to-render PNG in R2
  // so native iOS/iPadOS/Widgets never need SVG decoding or Brandfetch Logo API Client IDs.
  if (env?.CONTENT_BUCKET) {
    if (!record.logo_light_r2_key && (lightSvgTextForRaster || record.logo_light_svg_r2_key)) {
      const svgSrc =
        lightSvgTextForRaster || (await readArchivedSvgFromR2(env, record.logo_light_svg_r2_key));
      if (svgSrc) {
        const raster = await persistRasterizedSvgPngToR2(
          env,
          svgSrc,
          "wordmark",
          record.logo_light_svg_r2_key
        );
        if (raster.mirrored && raster.r2Key) {
          record.logo_light_r2_key = raster.r2Key;
          if (record.logo_source === "none") record.logo_source = "firecrawl_brandfetch";
        }
      }
    }
    if (!record.logo_dark_r2_key && (darkSvgTextForRaster || record.logo_dark_svg_r2_key)) {
      const svgSrc =
        darkSvgTextForRaster || (await readArchivedSvgFromR2(env, record.logo_dark_svg_r2_key));
      if (svgSrc) {
        const raster = await persistRasterizedSvgPngToR2(
          env,
          svgSrc,
          "wordmark",
          record.logo_dark_svg_r2_key
        );
        if (raster.mirrored && raster.r2Key) {
          record.logo_dark_r2_key = raster.r2Key;
          if (record.logo_source === "none") record.logo_source = "firecrawl_brandfetch";
        }
      }
    }
    if (
      !record.icon_r2_key &&
      (iconSvgTextForRaster || symbolSvgTextForRaster || record.symbol_svg_r2_key)
    ) {
      const svgSrc =
        iconSvgTextForRaster ||
        symbolSvgTextForRaster ||
        (await readArchivedSvgFromR2(env, record.symbol_svg_r2_key));
      if (svgSrc) {
        const raster = await persistRasterizedSvgPngToR2(
          env,
          svgSrc,
          "icon",
          record.symbol_svg_r2_key || "icon.svg"
        );
        if (raster.mirrored && raster.r2Key) {
          record.icon_r2_key = raster.r2Key;
          if (record.logo_source === "none") record.logo_source = "firecrawl_brandfetch";
        }
      }
    }
  }

  const unverifiedExistingLightSvgKey =
    existing && !existing.svg_style_verified ? existing.logo_light_svg_r2_key : null;
  const unverifiedExistingDarkSvgKey =
    existing && !existing.svg_style_verified ? existing.logo_dark_svg_r2_key : null;
  const hasRemainingUnverifiedSvg = Boolean(
    (unverifiedExistingLightSvgKey &&
      record.logo_light_svg_r2_key === unverifiedExistingLightSvgKey &&
      !lightSvgTextForRaster) ||
      (unverifiedExistingDarkSvgKey &&
        record.logo_dark_svg_r2_key === unverifiedExistingDarkSvgKey &&
        !darkSvgTextForRaster)
  );
  record.svg_style_verified = !hasRemainingUnverifiedSvg;
  record.status = computePublisherBrandStatus(record);
  record.updated_at = nowIso;

  await savePublisherBrandRecord(env, record, ctx);
  scheduleDjangoPublisherSync(env, record, ctx);

  return record;
}

// ============================================================================
// Lazy Extract Hook (Path B — non-blocking seed + enqueue for user links)
// ============================================================================

export async function seedOrEnqueuePublisherBrandFromExtract(
  env: PublisherBrandEnv | undefined,
  input: {
    domain: string;
    themeColorHex?: string | null;
    siteName?: string | null;
  },
  ctx?: ExecutionContext
): Promise<void> {
  if (!env?.CONTENT_BUCKET) return;
  const cleanDomain = normalizePublisherDomain(input.domain);
  if (!cleanDomain || isBrandfetchParentRollupUnsafeHost(cleanDomain)) return;

  const existing = await lookupPublisherBrand(env, cleanDomain, ctx);
  if (existing && existing.status === "complete") {
    return;
  }

  const chromaticHint = normalizeChromaticHexColor(input.themeColorHex);
  const siteNameHint = sanitizeSiteName(input.siteName);
  let effectiveRecord = existing;

  if (
    (chromaticHint && !existing?.brand_color_hex) ||
    (siteNameHint && !existing?.site_name)
  ) {
    const nowIso = new Date().toISOString();
    const baseColors = [...(existing?.brand_colors || [])];
    if (chromaticHint && !baseColors.some((c) => c.hex === chromaticHint)) {
      const swatch = classifyColorSwatch(chromaticHint, null);
      if (swatch) baseColors.push(swatch);
    }
    const merged: PublisherBrandRecord = existing
      ? {
          ...existing,
          site_name: existing.site_name || siteNameHint,
          brand_color_hex: existing.brand_color_hex || chromaticHint,
          brand_color_source: existing.brand_color_hex
            ? existing.brand_color_source
            : chromaticHint
              ? "first_party_html"
              : existing.brand_color_source,
          brand_colors: baseColors,
          updated_at: nowIso,
        }
      : {
          schema_version: 1,
          domain: cleanDomain,
          site_name: siteNameHint,
          brand_color_hex: chromaticHint,
          brand_color_source: chromaticHint ? "first_party_html" : "none",
          brand_colors: baseColors,
          logo_light_r2_key: null,
          logo_dark_r2_key: null,
          logo_light_svg_r2_key: null,
          logo_dark_svg_r2_key: null,
          symbol_svg_r2_key: null,
          icon_r2_key: null,
          logo_source: "none",
          brand_description: null,
          brand_industry: null,
          social_links: [],
          status: "partial",
          firecrawl_used: false,
          firecrawl_attempted_at: null,
          updated_at: nowIso,
        };
    merged.status = computePublisherBrandStatus(merged);
    await savePublisherBrandRecord(env, merged, ctx);
    effectiveRecord = merged;
  }

  if (
    env.IMPORT_QUEUE &&
    isPublisherBrandEnrichmentConfigured(env) &&
    needsPublisherBrandEnrichment(effectiveRecord)
  ) {
    await enqueuePublisherBrandEnrichJob(
      env,
      {
        domain: cleanDomain,
        siteName: siteNameHint ?? effectiveRecord?.site_name ?? null,
        themeColorHex: chromaticHint ?? effectiveRecord?.brand_color_hex ?? null,
        trigger: "extract",
      },
      ctx
    ).catch(() => {});
  }
}

// ============================================================================
// Queue Producer & Consumer (`kind: "publisher_brand_enrich"`)
// ============================================================================

export async function enqueuePublisherBrandEnrichJob(
  env: PublisherBrandEnv | undefined,
  input: {
    domain: string;
    siteName?: string | null;
    themeColorHex?: string | null;
    trigger: PublisherBrandEnrichQueueMessage["trigger"];
    forceRefresh?: boolean;
  },
  ctx?: ExecutionContext
): Promise<{ enqueued: boolean; reason: string; idempotencyKey?: string }> {
  const queue = env?.IMPORT_QUEUE;
  const cleanDomain = normalizePublisherDomain(input.domain);
  if (!queue) {
    return { enqueued: false, reason: "no_queue_binding" };
  }
  if (!cleanDomain) {
    return { enqueued: false, reason: "invalid_domain" };
  }

  const bucket = env?.CONTENT_BUCKET;
  const dedupKey = publisherBrandEnqueueDedupKey(cleanDomain);
  if (bucket && !input.forceRefresh) {
    try {
      const existing = await bucket.get(dedupKey);
      if (existing) {
        const parsed = (await existing.json()) as { enqueued_at?: number };
        if (
          typeof parsed.enqueued_at === "number" &&
          Date.now() - parsed.enqueued_at < PUBLISHER_BRAND_ENQUEUE_DEDUP_TTL_MS
        ) {
          return { enqueued: false, reason: "dedup_cooldown" };
        }
      }
    } catch {
      // Proceed to enqueue
    }
  }

  const nowIso = new Date().toISOString();
  const hourBucket = nowIso.slice(0, 13);
  const idempotencyKey = `publisher-brand:${cleanDomain}:${hourBucket}`;
  const message: PublisherBrandEnrichQueueMessage = {
    kind: "publisher_brand_enrich",
    domain: cleanDomain,
    ...(input.siteName ? { siteName: input.siteName } : {}),
    ...(input.themeColorHex ? { themeColorHex: input.themeColorHex } : {}),
    trigger: input.trigger,
    ...(input.forceRefresh ? { forceRefresh: true } : {}),
    idempotencyKey,
    enqueuedAt: nowIso,
  };

  try {
    await queue.send(message);
    if (bucket) {
      await scheduleR2Write(
        ctx,
        bucket.put(
          dedupKey,
          JSON.stringify({ enqueued_at: Date.now(), idempotency_key: idempotencyKey }),
          { httpMetadata: { contentType: "application/json; charset=utf-8" } }
        )
      );
    }
    return { enqueued: true, reason: "enqueued", idempotencyKey };
  } catch (err) {
    return {
      enqueued: false,
      reason: err instanceof Error ? err.message.slice(0, 120) : "queue_send_error",
    };
  }
}

export async function handlePublisherBrandEnrichQueue(
  messages: ReadonlyArray<Message<PublisherBrandEnrichQueueMessage>>,
  env: PublisherBrandEnv,
  ctx?: ExecutionContext
): Promise<{ processed: number; succeeded: number; retried: number; dropped: number }> {
  let processed = 0;
  let succeeded = 0;
  let retried = 0;
  let dropped = 0;

  for (const message of messages) {
    processed += 1;
    const body = message.body;
    const cleanDomain = body ? normalizePublisherDomain(body.domain) : null;
    if (!body || body.kind !== "publisher_brand_enrich" || !cleanDomain) {
      message.ack();
      dropped += 1;
      continue;
    }

    try {
      if ((body.trigger === "discover_refresh" || body.trigger === "discover_feed") &&
          rssOnly(cleanDomain, await rssOnlyOrigins(env.CONTENT_BUCKET))) {
        message.ack();
        dropped++;
        continue;
      }
      if (!body.forceRefresh && env.CONTENT_BUCKET) {
        const existing = await lookupPublisherBrand(env, cleanDomain, ctx);
        if (existing && !needsPublisherBrandEnrichment(existing)) {
          message.ack();
          succeeded += 1;
          continue;
        }
      }

      await enrichPublisherBrand(
        env,
        {
          domain: cleanDomain,
          siteName: body.siteName ?? null,
          themeColorHex: body.themeColorHex ?? null,
          forceRefresh: body.forceRefresh,
        },
        ctx
      );
      message.ack();
      succeeded += 1;
    } catch {
      const attempts = typeof message.attempts === "number" ? message.attempts : 1;
      if (attempts >= PUBLISHER_BRAND_ENRICH_MAX_ATTEMPTS) {
        message.ack();
        dropped += 1;
      } else {
        message.retry({ delaySeconds: Math.min(300, 30 * attempts) });
        retried += 1;
      }
    }
  }

  return { processed, succeeded, retried, dropped };
}

// ============================================================================
// HTTP Handlers (`GET /v1/publishers/brand`, `POST /v1/publishers/brand/enrich`, `GET/HEAD /v1/publishers/asset/:key`)
// ============================================================================

function isRecordReadyForPureCacheHit(
  record: PublisherBrandRecord,
  env?: PublisherBrandEnv
): boolean {
  // If an archived SVG hasn't been converted to PNG in R2 yet, allow a zero-Firecrawl raster backfill pass.
  if (
    env?.CONTENT_BUCKET &&
    ((record.logo_light_svg_r2_key && !record.logo_light_r2_key) ||
      (record.logo_dark_svg_r2_key && !record.logo_dark_r2_key))
  ) {
    return false;
  }
  if (record.status === "complete") return true;
  if (record.firecrawl_attempted_at) return true;
  const firecrawlReady =
    (env?.PUBLISHER_BRAND_FIRECRAWL_ENABLED ?? "true").trim().toLowerCase() !== "false" &&
    resolveFirecrawlTransport(env).mode !== "unconfigured";
  if (!firecrawlReady) return true;
  if (record.logo_source !== "none" && record.brand_color_hex && isChromaticHexColor(record.brand_color_hex)) {
    return true;
  }
  return false;
}

export async function handlePublisherBrandGet(
  request: Request,
  env?: PublisherBrandEnv,
  ctx?: ExecutionContext,
  options: { checkMissRateLimit?: () => Response | null } = {}
): Promise<Response> {
  if (request.method !== "GET") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use GET /v1/publishers/brand" },
      { status: 405, headers: { Allow: "GET" } }
    );
  }

  const reqUrl = new URL(request.url);
  const rawDomain = reqUrl.searchParams.get("domain");
  const rawUrl = reqUrl.searchParams.get("url");
  const themeColorHint = reqUrl.searchParams.get("theme_color");
  const siteNameHint = reqUrl.searchParams.get("site_name");
  const forceRefresh = reqUrl.searchParams.get("refresh") === "1";

  const domain = normalizePublisherDomain(rawDomain, rawUrl);
  if (!domain) {
    return Response.json(
      { code: "INVALID_DOMAIN", message: "A valid public domain query parameter is required." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  // Fast R2 permanent cache read-through (ZERO outbound fetches on hit)
  if (!forceRefresh && env?.CONTENT_BUCKET) {
    const existing = await lookupPublisherBrand(env, domain, ctx);
    if (existing && isRecordReadyForPureCacheHit(existing, env)) {
      const payload = formatPublisherBrandResponse(existing, "hit", request.url, env);
      return Response.json(payload, {
        status: 200,
        headers: {
          "Cache-Control": "public, max-age=3600, stale-while-revalidate=86400",
          "X-ReaderPod-Cache": "HIT",
        },
      });
    }
  }

  // Rate-limit on cache miss / fill-on-miss only
  if (options.checkMissRateLimit) {
    const limited = options.checkMissRateLimit();
    if (limited) return limited;
  }

  const enriched = await enrichPublisherBrand(
    env,
    {
      domain,
      themeColorHex: themeColorHint,
      siteName: siteNameHint,
      forceRefresh,
    },
    ctx
  );
  const payload = formatPublisherBrandResponse(enriched, "miss", request.url, env);
  return Response.json(payload, {
    status: 200,
    headers: {
      "Cache-Control": "public, max-age=600, stale-while-revalidate=86400",
      "X-ReaderPod-Cache": "MISS",
    },
  });
}

export async function handlePublisherBrandEnrichPost(
  request: Request,
  env?: PublisherBrandEnv,
  ctx?: ExecutionContext
): Promise<Response> {
  if (request.method !== "POST") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use POST /v1/publishers/brand/enrich" },
      { status: 405, headers: { Allow: "POST" } }
    );
  }

  let body: {
    domain?: string;
    url?: string;
    theme_color?: string;
    site_name?: string;
    async?: boolean;
    force_refresh?: boolean;
  };
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json(
      { code: "INVALID_JSON", message: "Request body must be valid JSON." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const domain = normalizePublisherDomain(body.domain, body.url);
  if (!domain) {
    return Response.json(
      { code: "INVALID_DOMAIN", message: "A valid public domain or url is required." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (body.async === true && env?.IMPORT_QUEUE) {
    const result = await enqueuePublisherBrandEnrichJob(
      env,
      {
        domain,
        siteName: body.site_name ?? null,
        themeColorHex: body.theme_color ?? null,
        trigger: "manual_enrich",
        forceRefresh: body.force_refresh !== false,
      },
      ctx
    );
    return Response.json(
      {
        ok: true,
        queued: result.enqueued,
        reason: result.reason,
        domain,
        idempotency_key: result.idempotencyKey ?? null,
      },
      { status: 202, headers: { "Cache-Control": "no-store" } }
    );
  }

  const enriched = await enrichPublisherBrand(
    env,
    {
      domain,
      themeColorHex: body.theme_color ?? null,
      siteName: body.site_name ?? null,
      forceRefresh: body.force_refresh !== false,
    },
    ctx
  );
  const payload = formatPublisherBrandResponse(enriched, "miss", request.url, env);
  return Response.json(payload, {
    status: 200,
    headers: { "Cache-Control": "no-store" },
  });
}

function contentTypeForPublisherAssetExt(ext: string): string {
  switch (ext.toLowerCase()) {
    case "svg":
      return "image/svg+xml; charset=utf-8";
    case "png":
      return "image/png";
    case "webp":
      return "image/webp";
    case "gif":
      return "image/gif";
    case "avif":
      return "image/avif";
    default:
      return "image/jpeg";
  }
}

export async function handlePublisherAssetServe(
  request: Request,
  rawKey: string,
  env?: PublisherBrandEnv
): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use GET or HEAD /v1/publishers/asset/:key" },
      { status: 405, headers: { Allow: "GET, HEAD" } }
    );
  }

  // Reject raw path-traversal or encoded separators before decoding
  if (
    !rawKey ||
    rawKey.includes("..") ||
    rawKey.includes("/") ||
    rawKey.includes("\\") ||
    /%2f|%5c|%00/i.test(rawKey)
  ) {
    return Response.json(
      { code: "INVALID_ASSET_KEY", message: "Malformed publisher asset key." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  let decodedKey: string;
  try {
    decodedKey = decodeURIComponent(rawKey).trim().toLowerCase();
  } catch {
    return Response.json(
      { code: "INVALID_ASSET_KEY", message: "Malformed publisher asset key." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (!VALID_PUBLISHER_ASSET_KEY_RE.test(decodedKey)) {
    return Response.json(
      { code: "INVALID_ASSET_KEY", message: "Malformed publisher asset key." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) {
    return Response.json(
      { code: "ASSET_STORAGE_UNAVAILABLE", message: "Publisher asset storage is unavailable." },
      { status: 503, headers: { "Cache-Control": "no-store" } }
    );
  }

  const r2Key = publisherBrandAssetR2Key(decodedKey);
  const etag = `"${decodedKey}"`;
  const ifNoneMatch = request.headers.get("If-None-Match");
  const ifNoneMatchMatched = Boolean(
    ifNoneMatch &&
      ifNoneMatch
        .split(",")
        .map((part) => part.trim())
        .some((tag) => tag === "*" || tag === etag || tag === `W/${etag}`)
  );
  const isHead = request.method === "HEAD";
  const ext = decodedKey.split(".").pop() || "png";
  const isSvg = ext === "svg";

  if (isHead || ifNoneMatchMatched) {
    let metaObj: { size?: number; httpMetadata?: { contentType?: string } } | null;
    if (typeof bucket.head === "function") {
      metaObj = (await bucket.head(r2Key)) as { size?: number; httpMetadata?: { contentType?: string } } | null;
    } else {
      const fallbackObj = await bucket.get(r2Key);
      if (fallbackObj?.body && typeof fallbackObj.body.cancel === "function") {
        await fallbackObj.body.cancel().catch(() => {});
      }
      metaObj = fallbackObj;
    }
    if (!metaObj) {
      return Response.json(
        { code: "ASSET_NOT_FOUND", message: "Publisher asset not found." },
        { status: 404, headers: { "Cache-Control": "no-store" } }
      );
    }
    const contentType = isSvg
      ? "image/svg+xml; charset=utf-8"
      : metaObj.httpMetadata?.contentType || contentTypeForPublisherAssetExt(ext);
    const headers = new Headers({
      "Content-Type": contentType,
      "Cache-Control": PUBLISHER_ASSET_CACHE_CONTROL,
      "X-Content-Type-Options": "nosniff",
      ETag: etag,
    });
    if (isSvg) {
      headers.set("Content-Security-Policy", PUBLISHER_SVG_CSP);
    }
    if (!ifNoneMatchMatched && typeof metaObj.size === "number" && metaObj.size > 0) {
      headers.set("Content-Length", String(metaObj.size));
    }
    return new Response(null, { status: ifNoneMatchMatched ? 304 : 200, headers });
  }

  const obj = await bucket.get(r2Key);
  if (!obj) {
    return Response.json(
      { code: "ASSET_NOT_FOUND", message: "Publisher asset not found." },
      { status: 404, headers: { "Cache-Control": "no-store" } }
    );
  }

  const contentType = isSvg
    ? "image/svg+xml; charset=utf-8"
    : obj.httpMetadata?.contentType || contentTypeForPublisherAssetExt(ext);
  const headers = new Headers({
    "Content-Type": contentType,
    "Cache-Control": PUBLISHER_ASSET_CACHE_CONTROL,
    "X-Content-Type-Options": "nosniff",
    ETag: etag,
  });
  if (isSvg) {
    headers.set("Content-Security-Policy", PUBLISHER_SVG_CSP);
  }
  if (typeof obj.size === "number" && obj.size > 0) {
    headers.set("Content-Length", String(obj.size));
  }

  if (obj.body) {
    return new Response(obj.body, { status: 200, headers });
  }
  const buf = await obj.arrayBuffer();
  return new Response(buf, { status: 200, headers });
}
