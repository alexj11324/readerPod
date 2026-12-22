import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { beforeEach, describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import worker, { resetEdgeRateLimitStoreForTests, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

function signedBrandReader(t) {
  const token = "fixture-signed-brand-reader";
  const headers = {Authorization:"Bearer " + token};
  setClerkJwtVerifierForTests(async value => ({ok:value===token,sub:"fixture-brand-reader"}));
  setContainerFetchForTests(async request =>
    existingOwnerReceipt(request,headers.Authorization) ?? assert.fail("Unexpected brand backend work"));
  t.after(() => {setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  return headers;
}
import {
  PUBLISHER_ASSET_CACHE_CONTROL,
  PUBLISHER_SVG_CSP,
  enrichPublisherBrand,
  extractSingleChromaticColorFromSvg,
  handlePublisherAssetServe,
  handlePublisherBrandGet,
  isBrandfetchParentRollupUnsafeHost,
  isChromaticHexColor,
  isCssDependentUnstyledSvg,
  lookupPublisherBrand,
  lookupPublisherBrandBatch,
  normalizePublisherDomain,
  parseBrandfetchMarkdown,
  rasterizeSvgToPng,
  resolvePublisherBrandSummaryForCard,
  resolvePublisherDarkSurfaceColor,
  validateSafeSvgMarkup,
} from "../publisher-brand.ts";
import {
  handleDiscoverFeed,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import { handleWebExtract } from "../extract.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WORKERS_DIR = path.resolve(__dirname, "..");

const VALID_PNG_BYTES = new Uint8Array([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
]);

const VALID_MONO_SVG =
  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 48"><path fill="#FFFFFF" d="M0 0h240v48H0z"/><path fill="#131313" d="M10 10h20v20H10z"/></svg>';

const VALID_CHROMATIC_SVG =
  '<?xml version="1.0" encoding="UTF-8"?><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 48"><path fill="#E21221" d="M0 0h240v48H0z"/><path fill="#FFFFFF" d="M12 12h16v16H12z"/></svg>';

const THE_VERGE_BRANDFETCH_MARKDOWN = `# The Verge Brand Assets

The Verge is an ambitious multimedia effort founded to examine how technology will change life in the future for a massive mainstream audience.

**Industry**: Media & Technology

## Logos

### Light Logo
![The Verge logo light](https://cdn.brandfetch.io/idVERGE123/theme/light/logo.svg?c=bf_test)
[Download PNG](https://cdn.brandfetch.io/idVERGE123/w/520/h/120/theme/light/logo.png?c=bf_test)

### Dark Logo
![The Verge logo dark](https://cdn.brandfetch.io/idVERGE123/theme/dark/logo.svg?c=bf_test)
[Download PNG](https://cdn.brandfetch.io/idVERGE123/w/520/h/120/theme/dark/logo.png?c=bf_test)

### Symbol
![The Verge symbol](https://cdn.brandfetch.io/idVERGE123/theme/light/symbol.svg?c=bf_test)

### Icon
![The Verge icon](https://cdn.brandfetch.io/idVERGE123/w/128/h/128/icon.png?c=bf_test)

![Brandfetch](https://cdn.brandfetch.io/idBRANDFETCH/theme/light/logo.svg)

## Colors

Aquamarine
#3CFFD0
RGB: 60, 255, 208

Cod Gray
#131313
RGB: 19, 19, 19

White
#FFFFFF
RGB: 255, 255, 255

## Social Links
- [X](https://x.com/verge)
- [YouTube](https://www.youtube.com/user/TheVerge)
- [Instagram](https://www.instagram.com/verge)
- [Brandfetch Twitter](https://x.com/brandfetch)
`;

function createMemoryR2() {
  const store = new Map();
  let sequence = 0;
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        size: entry.bytes.byteLength,
        body: null,
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
        async text() {
          return new TextDecoder("utf-8").decode(entry.bytes);
        },
        async json() {
          return JSON.parse(new TextDecoder("utf-8").decode(entry.bytes));
        },
        async arrayBuffer() {
          return entry.bytes.buffer.slice(
            entry.bytes.byteOffset,
            entry.bytes.byteOffset + entry.bytes.byteLength
          );
        },
      };
    },
    async put(key, value, options = {}) {
      const current = store.get(key);
      if (options.onlyIf?.etagMatches && options.onlyIf.etagMatches !== current?.etag) return null;
      if (options.onlyIf?.etagDoesNotMatch === "*" && current) return null;
      const etag = String(++sequence);
      let bytes;
      if (typeof value === "string") {
        bytes = new TextEncoder().encode(value);
      } else if (value instanceof Uint8Array) {
        bytes = value.slice();
      } else if (value instanceof ArrayBuffer) {
        bytes = new Uint8Array(value).slice();
      } else {
        bytes = new TextEncoder().encode(String(value));
      }
      store.set(key, {
        etag,
        bytes,
        httpMetadata: options.httpMetadata || {},
        customMetadata: options.customMetadata || {},
      });
      return { etag };
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

function createMemoryQueue() {
  const sent = [];
  return {
    sent,
    async send(message) {
      sent.push(message);
    },
    async sendBatch(messages) {
      for (const m of messages) sent.push(m.body);
    },
  };
}

function createWaitUntilCtx() {
  const promises = [];
  return {
    waitUntil(p) {
      promises.push(Promise.resolve(p));
    },
    async flush() {
      while (promises.length > 0) {
        const batch = promises.splice(0, promises.length);
        await Promise.all(batch);
      }
    },
  };
}

describe("Publisher Brand Registry V2 (Edge Worker)", () => {
  beforeEach(() => {
    resetDiscoverCacheForTests();
    resetEdgeRateLimitStoreForTests();
  });

  // 1. Deterministic Brandfetch Markdown Parser (The Verge + variants)
  it("parseBrandfetchMarkdown deterministically parses The Verge colors, logos, symbols, icon, description, industry, and social links with zero LLM calls", () => {
    const parsed = parseBrandfetchMarkdown(THE_VERGE_BRANDFETCH_MARKDOWN, "theverge.com");

    assert.equal(parsed.site_name, "The Verge");
    assert.equal(parsed.brand_industry, "Media & Technology");
    assert.ok(parsed.brand_description?.includes("ambitious multimedia effort"));

    // Color swatches & primary chromatic accent selection
    assert.equal(parsed.brand_color_hex, "#3cffd0");
    assert.equal(parsed.brand_colors.length, 3);
    assert.deepEqual(parsed.brand_colors[0], {
      hex: "#3cffd0",
      name: "Aquamarine",
      rgb: [60, 255, 208],
      role: "accent",
      is_chromatic: true,
    });
    assert.deepEqual(parsed.brand_colors[1], {
      hex: "#131313",
      name: "Cod Gray",
      rgb: [19, 19, 19],
      role: "dark",
      is_chromatic: false,
    });
    assert.deepEqual(parsed.brand_colors[2], {
      hex: "#ffffff",
      name: "White",
      rgb: [255, 255, 255],
      role: "light",
      is_chromatic: false,
    });

    // Logos, symbol, and icon (ignoring Brandfetch's own chrome logo)
    assert.equal(
      parsed.logo_light_svg_url,
      "https://cdn.brandfetch.io/idVERGE123/theme/light/logo.svg?c=bf_test"
    );
    assert.equal(
      parsed.logo_light_png_url,
      "https://cdn.brandfetch.io/idVERGE123/w/520/h/120/theme/light/logo.png?c=bf_test"
    );
    assert.equal(
      parsed.logo_dark_svg_url,
      "https://cdn.brandfetch.io/idVERGE123/theme/dark/logo.svg?c=bf_test"
    );
    assert.equal(
      parsed.logo_dark_png_url,
      "https://cdn.brandfetch.io/idVERGE123/w/520/h/120/theme/dark/logo.png?c=bf_test"
    );
    assert.equal(
      parsed.symbol_svg_url,
      "https://cdn.brandfetch.io/idVERGE123/theme/light/symbol.svg?c=bf_test"
    );
    assert.equal(
      parsed.icon_url,
      "https://cdn.brandfetch.io/idVERGE123/w/128/h/128/icon.png?c=bf_test"
    );

    // Social links (excluding Brandfetch's own handle)
    assert.deepEqual(parsed.social_links, [
      "https://x.com/verge",
      "https://www.youtube.com/user/TheVerge",
      "https://www.instagram.com/verge",
    ]);

    // Also supports hex-only & hex-first swatch layouts
    const compactMd = `## Colors\n- #FF4F00\n- #222222\n`;
    const compact = parseBrandfetchMarkdown(compactMd, "example.org");
    assert.equal(compact.brand_color_hex, "#ff4f00");
    assert.equal(compact.brand_colors.length, 2);
    assert.equal(compact.brand_colors[0].role, "accent");
    assert.equal(compact.brand_colors[1].role, "dark");

    // Chromaticity boundaries
    assert.equal(isChromaticHexColor("#3cffd0"), true);
    assert.equal(isChromaticHexColor("#131313"), false);
    assert.equal(isChromaticHexColor("#ffffff"), false);
    assert.equal(isChromaticHexColor("#f5f5f5"), false);
  });

  // 2. Edge Worker SVG -> Retina PNG rasterization via @resvg/resvg-wasm + XSS SVG rejection (ZERO Brandfetch Client ID)
  it("rasterizes SVG-only brand logos into crisp Retina PNGs inside the Worker via @resvg/resvg-wasm, archives BOTH SVG & PNG permanently to R2, and rejects XSS SVGs", async () => {
    // Unit-check XSS rejections directly
    assert.equal(validateSafeSvgMarkup('<svg><script>alert(1)</script></svg>').ok, false);
    assert.equal(validateSafeSvgMarkup('<svg onload="alert(1)"><rect/></svg>').ok, false);
    assert.equal(
      validateSafeSvgMarkup('<svg><a href="javascript:alert(1)"><rect/></a></svg>').ok,
      false
    );
    assert.equal(
      validateSafeSvgMarkup('<svg><foreignObject><body>bad</body></foreignObject></svg>').ok,
      false
    );
    assert.equal(validateSafeSvgMarkup(VALID_CHROMATIC_SVG).ok, true);

    // Direct real WASM SVG -> PNG verification (checks PNG magic bytes + IHDR height = 120px)
    const directPng = await rasterizeSvgToPng(VALID_CHROMATIC_SVG, { mode: "wordmark" });
    assert.ok(directPng instanceof Uint8Array && directPng.byteLength > 100);
    assert.deepEqual(Array.from(directPng.slice(0, 8)), [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const ihdrView = new DataView(directPng.buffer, directPng.byteOffset, directPng.byteLength);
    const pngHeight = ihdrView.getUint32(20, false);
    assert.equal(pngHeight, 120, "Wordmark PNG rasterized by resvg-wasm must target 120px height");

    // Malicious SVG must fail rasterization fail-closed
    assert.equal(await rasterizeSvgToPng('<svg onload="evil()"><rect/></svg>'), null);

    // End-to-end Firecrawl scrape returning SVG-only URLs (NO PNG URLs, NO BRANDFETCH_CLIENT_ID)
    const svgOnlyMarkdown = `
# Chromatic Journal

## Colors
#E21221
Crimson Red
RGB: 226, 18, 33

## Logos
- ![Light Logo SVG](https://cdn.brandfetch.io/chromatic-pub.example/theme/light/logo.svg)
- ![Dark Logo SVG](https://cdn.brandfetch.io/chromatic-pub.example/theme/dark/logo.svg)
- ![Symbol SVG](https://cdn.brandfetch.io/chromatic-pub.example/symbol.svg)
`;
    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const url = typeof input === "string" ? input : input.url;
      if (url.includes("/custom-firecrawl/v2/scrape")) {
        return Response.json({ data: { markdown: svgOnlyMarkdown } });
      }
      if (url.includes("/theme/light/logo.svg")) {
        return new Response(VALID_CHROMATIC_SVG, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      if (url.includes("/theme/dark/logo.svg")) {
        // Malicious XSS SVG -> must be rejected and NEVER rasterized!
        return new Response('<svg xmlns="http://www.w3.org/2000/svg" onload="evil()"><path/></svg>', {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      if (url.includes("/symbol.svg")) {
        return new Response(VALID_MONO_SVG, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const rec = await enrichPublisherBrand(
        {
          CONTENT_BUCKET: bucket,
          CF_AIG_TOKEN: "aig-token",
          CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        },
        { domain: "chromatic-pub.example" }
      );

      assert.equal(rec.logo_source, "firecrawl_brandfetch");
      assert.equal(rec.brand_color_hex, "#e21221");
      assert.ok(rec.logo_light_svg_r2_key?.endsWith(".svg"), "Lossless SVG archived permanently in R2");
      assert.ok(
        rec.logo_light_r2_key?.startsWith("publishers/assets/") && rec.logo_light_r2_key?.endsWith(".png"),
        "Worker must automatically convert SVG wordmark to Retina PNG in R2"
      );
      assert.equal(rec.logo_dark_svg_r2_key, null, "XSS SVG with onload= must be rejected");
      assert.equal(rec.logo_dark_r2_key, null, "Rejected XSS SVG must not produce a PNG");
      assert.ok(rec.symbol_svg_r2_key?.endsWith(".svg"));
      assert.ok(rec.icon_r2_key?.endsWith(".png"), "Symbol SVG must rasterize into a 256px PNG icon in R2");

      // Verify stored PNG bytes in R2 are genuinely valid PNGs
      const storedPng = await bucket.get(rec.logo_light_r2_key);
      assert.ok(storedPng);
      const storedBytes = new Uint8Array(await storedPng.arrayBuffer());
      assert.deepEqual(Array.from(storedBytes.slice(0, 4)), [0x89, 0x50, 0x4e, 0x47]);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 3. Free SVG Color extraction + zero-Firecrawl PNG backfill for already-archived R2 SVGs
  it("extracts chromatic SVG fill colors and backfills PNG from pre-archived R2 SVG with zero Firecrawl calls", async () => {
    assert.equal(extractSingleChromaticColorFromSvg(VALID_CHROMATIC_SVG), "#e21221");
    assert.equal(extractSingleChromaticColorFromSvg(VALID_MONO_SVG), null);

    // Seed an R2 record that already has a chromatic color & archived SVG, but no PNG yet
    const bucket = createMemoryR2();
    const existingSvgKey = `publishers/assets/${"e".repeat(64)}.svg`;
    await bucket.put(existingSvgKey, VALID_CHROMATIC_SVG, {
      httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
    });
    await bucket.put(
      "publishers/by-domain/svgonly.example.json",
      JSON.stringify({
        schema_version: 1,
        domain: "svgonly.example",
        site_name: "SVG Only Review",
        brand_color_hex: "#e21221",
        brand_color_source: "svg_fill",
        brand_colors: [{ hex: "#e21221", name: null, rgb: [226, 18, 33], role: "accent", is_chromatic: true }],
        logo_light_r2_key: null,
        logo_dark_r2_key: null,
        logo_light_svg_r2_key: existingSvgKey,
        logo_dark_svg_r2_key: null,
        symbol_svg_r2_key: null,
        icon_r2_key: null,
        logo_source: "firecrawl_brandfetch",
        brand_description: null,
        brand_industry: null,
        social_links: [],
        status: "complete",
        firecrawl_used: true,
        firecrawl_attempted_at: "2026-12-09T00:00:00.000Z",
        updated_at: "2026-12-09T00:00:00.000Z",
      }),
      { httpMetadata: { contentType: "application/json" } }
    );

    let outboundCalls = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => {
      outboundCalls += 1;
      throw new Error("Should not call network when backfilling PNG from pre-archived R2 SVG");
    };
    try {
      const resp = await handlePublisherBrandGet(
        new Request("https://api.readerpod.app/v1/publishers/brand?domain=svgonly.example"),
        {
          CONTENT_BUCKET: bucket,
          CF_AIG_TOKEN: "aig-token",
          CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        },
        createWaitUntilCtx()
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(outboundCalls, 0, "SVG->PNG backfill from R2 must make zero outbound calls");
      assert.ok(data.logo_light_url?.endsWith(".png"), "Must serve newly rasterized R2 PNG URL");
      assert.ok(data.logo_light_svg_url?.endsWith(".svg"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 4. Layer 2 CF AI Gateway BYOK + Permanent R2 Hit on 2nd request (ZERO outbound fetches!) + Django Sync
  it("Layer 2 calls Firecrawl via CF AI Gateway BYOK, persists permanently in R2, syncs to Django, and serves 2nd GET as pure R2 HIT with zero outbound fetches", async t => {
    const auth = signedBrandReader(t);
    const bucket = createMemoryR2();
    const ctx = createWaitUntilCtx();
    const outboundCalls = [];
    let djangoUpsertBody = null;
    let djangoSecretHeader = null;

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input.url;
      outboundCalls.push({ url, headers: init?.headers, body: init?.body });

      if (url.startsWith("https://django.test.internal/v1/publishers/upsert")) {
        djangoSecretHeader = new Headers(init?.headers).get("X-Worker-Secret");
        djangoUpsertBody = JSON.parse(String(init?.body || "{}"));
        return Response.json({ ok: true }, { status: 200 });
      }
      if (url.includes("/custom-firecrawl/v2/scrape")) {
        const hdrs = new Headers(init?.headers);
        assert.equal(hdrs.get("cf-aig-authorization"), "Bearer test-aig-token");
        assert.equal(hdrs.get("Authorization"), null, "BYOK must omit Authorization header");
        assert.deepEqual(JSON.parse(hdrs.get("cf-aig-metadata") || "{}"), {
          action: "publishers:firecrawl_brandfetch_scrape",
          trigger: "system_publisher_brand_enrichment",
          surface: "edge_worker",
        });
        const reqBody = JSON.parse(String(init?.body || "{}"));
        assert.equal(reqBody.url, "https://brandfetch.com/theverge.com");
        assert.deepEqual(reqBody.formats, ["markdown"]);
        assert.equal(reqBody.proxy, "basic");
        assert.equal(reqBody.maxAge, 0);
        return Response.json({ data: { markdown: THE_VERGE_BRANDFETCH_MARKDOWN } });
      }
      if (url.includes("logo.svg") || url.includes("symbol.svg")) {
        return new Response(VALID_MONO_SVG, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      if (url.includes("logo.png") || url.includes("icon.png")) {
        return new Response(VALID_PNG_BYTES, {
          status: 200,
          headers: { "Content-Type": "image/png" },
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const env = {
      CONTENT_BUCKET: bucket,
      CF_AIG_TOKEN: "test-aig-token",
      CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      CF_ACCOUNT_ID: "acct-123",
      CF_AIG_GATEWAY_ID: "gw-456",
      BACKEND_ORIGIN: "https://django.test.internal",
      WORKER_SHARED_SECRET: "shared-secret-xyz",
    };

    try {
      // 1st request -> MISS -> Layer 1 + Layer 2 Firecrawl BYOK -> permanent R2 save
      const firstResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/publishers/brand?domain=www.theverge.com", {headers:auth}),
        env,
        ctx
      );
      await ctx.flush();

      assert.equal(firstResp.status, 200);
      assert.equal(firstResp.headers.get("X-ReaderPod-Cache"), "MISS");
      const firstData = await firstResp.json();
      assert.equal(firstData.schema_version, 1);
      assert.equal(firstData.domain, "theverge.com");
      assert.equal(firstData.site_name, "The Verge");
      assert.equal(firstData.brand_color_hex, "#3cffd0");
      assert.equal(firstData.brand_color_source, "firecrawl_brandfetch");
      assert.equal(firstData.cache_status, "miss");
      assert.equal(firstData.firecrawl_used, true);
      assert.equal(firstData.status, "complete");
      assert.ok(firstData.logo_light_url?.startsWith("https://api.readerpod.app/v1/publishers/asset/"));
      assert.ok(firstData.logo_light_svg_url?.endsWith(".svg"));
      assert.ok(firstData.symbol_svg_url?.endsWith(".svg"));
      assert.ok(firstData.icon_url?.endsWith(".png"));

      // Verify async Django Postgres sync fired with X-Worker-Secret & mapped R2 keys
      assert.equal(djangoSecretHeader, "shared-secret-xyz");
      assert.equal(djangoUpsertBody?.domain, "theverge.com");
      assert.equal(djangoUpsertBody?.brand_color_hex, "#3cffd0");
      assert.ok(djangoUpsertBody?.logo_r2_key?.startsWith("publishers/assets/"));
      assert.ok(djangoUpsertBody?.logo_svg_r2_key?.startsWith("publishers/assets/"));

      // 2nd request -> PURE R2 HIT with ZERO outbound Brandfetch/Firecrawl fetches!
      outboundCalls.length = 0;
      const secondResp = await worker.fetch(
        new Request("https://api.readerpod.app/v1/publishers/brand?domain=theverge.com", {headers:auth}),
        env,
        ctx
      );
      await ctx.flush();

      assert.equal(secondResp.status, 200);
      assert.equal(secondResp.headers.get("X-ReaderPod-Cache"), "HIT");
      const secondData = await secondResp.json();
      assert.equal(secondData.cache_status, "hit");
      assert.equal(secondData.brand_color_hex, "#3cffd0");
      assert.equal(secondData.logo_light_url, firstData.logo_light_url);
      assert.equal(
        outboundCalls.length,
        0,
        `Expected ZERO outbound fetches on R2 hit, got: ${outboundCalls.map((c) => c.url).join(", ")}`
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 5. Dedup lock, 30-day negative cache cooldown, and kill-switch
  it("enforces 15-min R2 dedup lock, 30-day negative-cache cooldown, and PUBLISHER_BRAND_FIRECRAWL_ENABLED=false kill-switch", async () => {
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    globalThis.fetch = async (input) => {
      const url = typeof input === "string" ? input : input.url;
      if (url.includes("/scrape")) {
        firecrawlCalls += 1;
        return Response.json({ data: { markdown: THE_VERGE_BRANDFETCH_MARKDOWN } });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      // 5a. Kill-switch disabled -> zero Firecrawl calls
      {
        const bucket = createMemoryR2();
        firecrawlCalls = 0;
        const rec = await enrichPublisherBrand(
          {
            CONTENT_BUCKET: bucket,
            FIRECRAWL_API_KEY: "fc-direct-key",
            PUBLISHER_BRAND_FIRECRAWL_ENABLED: "false",
          },
          { domain: "killswitch.example" }
        );
        assert.equal(firecrawlCalls, 0);
        assert.equal(rec.firecrawl_used, false);
      }

      // 5b. Active 15-min R2 dedup lock -> skips Firecrawl
      {
        const bucket = createMemoryR2();
        firecrawlCalls = 0;
        await bucket.put(
          "publishers/locks/locked.example.json",
          JSON.stringify({ domain: "locked.example", locked_at: Date.now(), status: "in_progress" })
        );
        const rec = await enrichPublisherBrand(
          {
            CONTENT_BUCKET: bucket,
            FIRECRAWL_API_KEY: "fc-direct-key",
          },
          { domain: "locked.example" }
        );
        assert.equal(firecrawlCalls, 0, "Active 15-min R2 lock must prevent duplicate Firecrawl call");
        assert.equal(rec.firecrawl_used, false);
      }

      // 5c. 30-day negative-cache cooldown -> skips Firecrawl unless forceRefresh=true
      {
        const bucket = createMemoryR2();
        firecrawlCalls = 0;
        const tenDaysAgo = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString();
        await bucket.put(
          "publishers/by-domain/unknown-blog.example.json",
          JSON.stringify({
            schema_version: 1,
            domain: "unknown-blog.example",
            site_name: "Unknown Blog",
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
            firecrawl_used: true,
            firecrawl_attempted_at: tenDaysAgo,
            updated_at: tenDaysAgo,
          })
        );

        await enrichPublisherBrand(
          { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-direct-key" },
          { domain: "unknown-blog.example", forceRefresh: false }
        );
        assert.equal(firecrawlCalls, 0, "30-day negative cooldown must skip Firecrawl");

        await enrichPublisherBrand(
          { CONTENT_BUCKET: bucket, FIRECRAWL_API_KEY: "fc-direct-key" },
          { domain: "unknown-blog.example", forceRefresh: true }
        );
        assert.equal(firecrawlCalls, 1, "forceRefresh=true must override 30-day cooldown");
      }
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 6. Proactive Discover pre-build (JEV-vetted only, skips suppress_from_discover) + DiscoverCard hydration + Extract hook + Queue routing
  it("refreshDiscoverCatalog proactively enqueues publisher_brand_enrich for JEV-vetted domains (skipping suppressed junk) and hydrates DiscoverCards from R2", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();

    // Seed one domain already complete in R2 (quantamagazine.org)
    const cachedPngKey = `${"c".repeat(64)}.png`;
    const cachedSvgKey = `${"d".repeat(64)}.svg`;
    await bucket.put(
      "publishers/by-domain/vetted-cached.example.json",
      JSON.stringify({
        schema_version: 1,
        domain: "vetted-cached.example",
        site_name: "Vetted Cached Mag",
        brand_color_hex: "#ff6600",
        brand_color_source: "firecrawl_brandfetch",
        brand_colors: [],
        logo_light_r2_key: `publishers/assets/${cachedPngKey}`,
        logo_dark_r2_key: null,
        logo_light_svg_r2_key: `publishers/assets/${cachedSvgKey}`,
        logo_dark_svg_r2_key: null,
        symbol_svg_r2_key: null,
        icon_r2_key: `publishers/assets/${cachedPngKey}`,
        logo_source: "brandfetch_logo_api",
        brand_description: null,
        brand_industry: null,
        social_links: [],
        status: "complete",
        firecrawl_used: true,
        firecrawl_attempted_at: "2026-12-09T00:00:00.000Z",
        updated_at: "2026-12-09T00:00:00.000Z",
      })
    );

    const rssFor = (title, link, author) =>
      `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Feed</title><item>
        <title>${title}</title>
        <link>${link}</link>
        <dc:creator>${author}</dc:creator>
        <pubDate>Tue, 08 Dec 2026 09:00:00 GMT</pubDate>
        <description>Longform analytical essay covering technical depth and original ideas for readers.</description>
      </item></channel></rss>`;

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input.url;
      if (url === "https://vetted-cached.example/feed") {
        return new Response(
          rssFor("Deep Science Architecture", "https://vetted-cached.example/2026/science", "Ada Lovelace"),
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      if (url === "https://vetted-new.example/feed") {
        return new Response(
          rssFor("Distributed Systems Synthesis", "https://vetted-new.example/2026/systems", "Alan Turing"),
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      if (url === "https://suppressed-junk.example/feed") {
        return new Response(
          rssFor("Promo Coupon Sale Today", "https://suppressed-junk.example/2026/promo", "Promo Bot"),
          { status: 200, headers: { "Content-Type": "application/rss+xml" } }
        );
      }
      // Mock TypeSafe JEV batch endpoint to approve vetted-* and suppress suppressed-junk.example
      if (url.includes("typesafe.ai") || url.includes("custom-typesafe")) {
        const reqBody = JSON.parse(String(init?.body || "{}"));
        const questions = reqBody.questions || {};
        const stateArticles = reqBody.state?.articles || {};
        const answers = {};
        for (const [qKey, qDef] of Object.entries(questions)) {
          const idxMatch = /^(a\d+)_(.+)$/.exec(qKey);
          const itemKey = idxMatch ? idxMatch[1] : "a0";
          const field = idxMatch ? idxMatch[2] : qKey;
          const article = Array.isArray(stateArticles)
            ? stateArticles[Number.parseInt(itemKey.slice(1), 10)] || {}
            : stateArticles[itemKey] || {};
          const isSuppressed = String(article.domain || article.source_domain || "").includes(
            "suppressed-junk"
          );
          if (qDef.type === "noul") {
            const isNegativeMetric = /promo|seo|slop|clickbait/i.test(field);
            const val = isSuppressed
              ? isNegativeMetric
                ? 0.95
                : 0.05
              : isNegativeMetric
                ? 0.05
                : 0.92;
            answers[qKey] = { type: "noul", noul: val };
          } else if (qDef.type === "score") {
            answers[qKey] = {
              type: "score",
              score: isSuppressed ? 0.1 : 2.8,
              probabilities: isSuppressed
                ? { "0": 0.9, "1": 0.1, "2": 0, "3": 0 }
                : { "0": 0, "1": 0.05, "2": 0.15, "3": 0.8 },
            };
          } else if (field === "content_format") {
            const fmt = isSuppressed ? "promotional_or_ad" : "standalone_essay_or_report";
            answers[qKey] = {
              type: "choice",
              choice: fmt,
              probabilities: { [fmt]: 0.95 },
            };
          } else {
            answers[qKey] = {
              type: "choice",
              choice: "engineering",
              probabilities: { engineering: 0.9 },
            };
          }
        }
        return Response.json({ answers, usage: { total_tokens: 100 } });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const env = {
        CONTENT_BUCKET: bucket,
        IMPORT_QUEUE: queue,
        CF_AIG_TOKEN: "aig-token",
        CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        TYPESAFE_API_KEY: "ts-test-key",
        PUBLIC_API_ORIGIN: "https://api.readerpod.app",
      };

      const snapshot = await refreshDiscoverCatalog(
        env,
        ctx,
        [
          {
            slug: "vetted-cached",
            name: "Vetted Cached Mag",
            domain: "vetted-cached.example",
            feedUrl: "https://vetted-cached.example/feed",
            topics: ["science"],
            kind: "publisher",
            qualityWeight: 0.95,
            typicalReadMinutes: 12,
            isActive: true,
          },
          {
            slug: "vetted-new",
            name: "Vetted New Journal",
            domain: "vetted-new.example",
            feedUrl: "https://vetted-new.example/feed",
            topics: ["engineering"],
            kind: "publisher",
            qualityWeight: 0.95,
            typicalReadMinutes: 12,
            isActive: true,
          },
          {
            slug: "suppressed-junk",
            name: "Suppressed Junk",
            domain: "suppressed-junk.example",
            feedUrl: "https://suppressed-junk.example/feed",
            topics: ["tech"],
            kind: "publisher",
            qualityWeight: 0.5,
            typicalReadMinutes: 2,
            isActive: true,
          },
        ],
        { force: true, dailyRunDate: "2026-12-09", enrichCovers: false }
      );
      await ctx.flush();

      // Verify JEV triage suppressed the junk item
      const junkItem = snapshot.items.find((i) => i.source_domain === "suppressed-junk.example");
      assert.equal(junkItem?.jev_triage_action, "suppress_from_discover");

      // Verify cached domain was hydrated directly onto DiscoverCatalogArticle
      const cachedItem = snapshot.items.find((i) => i.source_domain === "vetted-cached.example");
      assert.equal(cachedItem?.publisher_site_name, "Vetted Cached Mag");
      assert.equal(cachedItem?.publisher_brand_color, "#ff6600");
      assert.equal(
        cachedItem?.publisher_logo_url,
        `https://api.readerpod.app/v1/publishers/asset/${cachedPngKey}`
      );
      assert.equal(
        cachedItem?.publisher_logo_svg_url,
        `https://api.readerpod.app/v1/publishers/asset/${cachedSvgKey}`
      );
      assert.equal(
        cachedItem?.publisher_icon_url,
        `https://api.readerpod.app/v1/publishers/asset/${cachedPngKey}`
      );

      // Verify queue received publisher_brand_enrich ONLY for vetted-new.example (NOT cached, NOT suppressed!)
      const brandEnrichMsgs = queue.sent.filter((m) => m.kind === "publisher_brand_enrich");
      assert.deepEqual(
        brandEnrichMsgs.map((m) => m.domain),
        ["vetted-new.example"],
        "Must enqueue publisher_brand_enrich ONLY for JEV-vetted uncached domains"
      );
      assert.equal(brandEnrichMsgs[0].trigger, "discover_refresh");
      assert.equal(brandEnrichMsgs[0].siteName, "Vetted New Journal");

      // Verify /v1/discover/feed hydrates DiscoverCard with R2 brand fields
      const feedResp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed?topics=science,engineering"),
        env,
        ctx
      );
      await ctx.flush();
      assert.equal(feedResp.status, 200);
      const feedData = await feedResp.json();
      const allCards = feedData.sections.flatMap((s) => s.cards);
      const hydratedCard = allCards.find((c) => c.source_domain === "vetted-cached.example");
      assert.ok(hydratedCard, "Expected vetted-cached card in Discover feed");
      assert.equal(hydratedCard.publisher_site_name, "Vetted Cached Mag");
      assert.equal(hydratedCard.publisher_brand_color, "#ff6600");
      assert.equal(
        hydratedCard.publisher_logo_url,
        `https://api.readerpod.app/v1/publishers/asset/${cachedPngKey}`
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 6b. Lazy extract hook + worker.queue() routing for publisher_brand_enrich
  it("POST /v1/extract seeds Layer 0 theme_color + enqueues publisher_brand_enrich, and worker.queue processes it", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();

    const html = `<!doctype html><html><head>
      <title>Modern Typography on the Web</title>
      <meta property="og:site_name" content="Type Foundry Weekly" />
      <meta name="theme-color" content="#0066CC" />
    </head><body><article><h1>Modern Typography on the Web</h1>
      <p>Readable web typography balances line measure, optical sizing, and contrast across devices and viewports.</p>
      <p>Publishers with strong brand identity reinforce editorial trust with crisp mastheads and restrained accent hues.</p>
    </article></body></html>`;

    const extractResp = await handleWebExtract(
      new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          url: "https://typefoundry.example/2026/typography",
          html,
        }),
      }),
      {
        CONTENT_BUCKET: bucket,
        IMPORT_QUEUE: queue,
        CF_AIG_TOKEN: "aig-token",
        CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      },
      ctx
    );
    await ctx.flush();

    assert.equal(extractResp.status, 200);
    // Layer 0 seeded immediately into R2
    const seededObj = await bucket.get("publishers/by-domain/typefoundry.example.json");
    assert.ok(seededObj, "Expected Layer 0 publisher brand seed in R2");
    const seeded = await seededObj.json();
    assert.equal(seeded.site_name, "Type Foundry Weekly");
    assert.equal(seeded.brand_color_hex, "#0066cc");
    assert.equal(seeded.brand_color_source, "first_party_html");

    const brandMsg = queue.sent.find((m) => m.kind === "publisher_brand_enrich");
    assert.ok(brandMsg, "Expected publisher_brand_enrich message queued from extract");
    assert.equal(brandMsg.domain, "typefoundry.example");
    assert.equal(brandMsg.trigger, "extract");

    // Process the queued message via worker.queue()
    let acked = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const url = typeof input === "string" ? input : input.url;
      if (url.includes("/custom-firecrawl/v2/scrape")) {
        return Response.json({
          data: {
            markdown: `# Type Foundry Weekly\n## Logos\n- ![Light Logo SVG](https://cdn.brandfetch.io/typefoundry.example/theme/light/logo.svg)\n`,
          },
        });
      }
      if (url.includes("logo.svg")) {
        return new Response(VALID_CHROMATIC_SVG, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      return new Response("Not Found", { status: 404 });
    };
    try {
      await worker.queue(
        {
          queue: "readerpod-import-jobs",
          messages: [
            {
              id: "msg-brand-1",
              timestamp: new Date(),
              attempts: 1,
              body: brandMsg,
              ack() {
                acked += 1;
              },
              retry() {
                assert.fail("Should ack cleanly, not retry");
              },
            },
          ],
          ackAll() {},
          retryAll() {},
        },
        {
          CONTENT_BUCKET: bucket,
          CF_AIG_TOKEN: "aig-token",
          CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        },
        ctx
      );
      await ctx.flush();
      assert.equal(acked, 1);
      const updated = await (await bucket.get("publishers/by-domain/typefoundry.example.json")).json();
      assert.equal(updated.status, "complete");
      assert.equal(updated.brand_color_hex, "#0066cc");
      assert.ok(updated.logo_light_r2_key?.endsWith(".png"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 7. GET/HEAD /v1/publishers/asset/:key immutable caching, SVG sandbox CSP, path traversal rejection
  it("GET/HEAD /v1/publishers/asset/:key serves PNG and SVG with immutable caching & SVG sandbox CSP and rejects path traversal", async t => {
    const auth = signedBrandReader(t);
    const bucket = createMemoryR2();
    const pngKey = `${"1".repeat(64)}.png`;
    const svgKey = `${"2".repeat(64)}.svg`;

    await bucket.put(`publishers/assets/${pngKey}`, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });
    await bucket.put(`publishers/assets/${svgKey}`, VALID_CHROMATIC_SVG, {
      httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
    });

    // PNG GET
    const pngResp = await worker.fetch(
      new Request(`https://api.readerpod.app/v1/publishers/asset/${pngKey}`, {headers:auth}),
      { CONTENT_BUCKET: bucket },
      createWaitUntilCtx()
    );
    assert.equal(pngResp.status, 200);
    assert.equal(pngResp.headers.get("Content-Type"), "image/png");
    assert.equal(pngResp.headers.get("Cache-Control"), PUBLISHER_ASSET_CACHE_CONTROL.replace("public","private"));
    assert.equal(pngResp.headers.get("Vary"), "Authorization");
    assert.equal(pngResp.headers.get("X-Content-Type-Options"), "nosniff");
    assert.equal(pngResp.headers.get("Content-Security-Policy"), null);
    const pngOut = new Uint8Array(await pngResp.arrayBuffer());
    assert.equal(pngOut.byteLength, VALID_PNG_BYTES.byteLength);

    // SVG GET + HEAD with mandatory sandbox CSP
    const svgResp = await worker.fetch(
      new Request(`https://api.readerpod.app/v1/publishers/asset/${svgKey}`, {headers:auth}),
      { CONTENT_BUCKET: bucket },
      createWaitUntilCtx()
    );
    assert.equal(svgResp.status, 200);
    assert.equal(svgResp.headers.get("Content-Type"), "image/svg+xml; charset=utf-8");
    assert.equal(svgResp.headers.get("Cache-Control"), PUBLISHER_ASSET_CACHE_CONTROL.replace("public","private"));
    assert.equal(svgResp.headers.get("Vary"), "Authorization");
    assert.equal(svgResp.headers.get("X-Content-Type-Options"), "nosniff");
    assert.equal(svgResp.headers.get("Content-Security-Policy"), PUBLISHER_SVG_CSP);

    const svgHeadResp = await worker.fetch(
      new Request(`https://api.readerpod.app/v1/publishers/asset/${svgKey}`, { method: "HEAD", headers: auth }),
      { CONTENT_BUCKET: bucket },
      createWaitUntilCtx()
    );
    assert.equal(svgHeadResp.status, 200);
    assert.equal(svgHeadResp.headers.get("Content-Security-Policy"), PUBLISHER_SVG_CSP);

    // Path traversal & invalid keys rejected with 400
    for (const badKey of [
      "../by-domain/theverge.com.json",
      "..%2Fby-domain%2Ftheverge.com.json",
      "not-a-sha256.png",
      `${"a".repeat(64)}.html`,
      `${"a".repeat(64)}.js`,
      "",
    ]) {
      const badResp = await handlePublisherAssetServe(
        new Request(`https://api.readerpod.app/v1/publishers/asset/${encodeURIComponent(badKey)}`),
        badKey,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(badResp.status, 400, `Expected 400 for bad asset key: ${badKey}`);
    }

    // Missing valid-format key -> 404
    const missingResp = await handlePublisherAssetServe(
      new Request(`https://api.readerpod.app/v1/publishers/asset/${"f".repeat(64)}.png`),
      `${"f".repeat(64)}.png`,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(missingResp.status, 404);
  });

  // 8. Domain-level Brandfetch color upgrades single-article first_party_html hint & exposes dual-logo/dark-surface card fields
  it("upgrades single-article first_party_html color hint with authoritative Brandfetch domain color and populates dual-logo/dark-surface summary fields", async () => {
    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;

    const domainMarkdown = `# Aeon Brand Assets

## Logos

### Dark Logo
![Aeon logo dark](https://cdn.brandfetch.io/idAEON123/theme/dark/logo.svg?c=bf_test)

## Colors

#9D1D20
Crimson
RGB: 157, 29, 32

#00262F
Deep Teal
RGB: 0, 38, 47

#FFFFFF
White
RGB: 255, 255, 255
`;

    globalThis.fetch = async (input) => {
      const url = typeof input === "string" ? input : input.url;
      const parsedUrl = new URL(url);
      if (
        parsedUrl.hostname === "api.firecrawl.dev" &&
        (parsedUrl.pathname === "/v2/scrape" || parsedUrl.pathname === "/v1/scrape")
      ) {
        return Response.json({ data: { markdown: domainMarkdown } });
      }
      if (parsedUrl.pathname.endsWith("/logo.svg")) {
        return new Response(VALID_CHROMATIC_SVG, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const env = {
        CONTENT_BUCKET: bucket,
        FIRECRAWL_API_KEY: "fc-test-key",
        PUBLIC_API_ORIGIN: "https://api.readerpod.app",
      };

      // Simulate an article-level section theme-color hint (#940b52) arriving before Brandfetch runs
      const record = await enrichPublisherBrand(env, {
        domain: "aeon.co",
        siteName: "Aeon",
        themeColorHex: "#940b52",
      });

      assert.equal(
        record.brand_color_hex,
        "#9d1d20",
        "Domain-level Brandfetch color must upgrade single-article first_party_html hint"
      );
      assert.equal(record.brand_color_source, "firecrawl_brandfetch");
      assert.ok(record.logo_dark_r2_key?.endsWith(".png"));

      const summary = resolvePublisherBrandSummaryForCard(record, "https://api.readerpod.app", env);
      assert.equal(summary.publisher_brand_color, "#9d1d20");
      assert.equal(summary.publisher_dark_surface_color, "#00262f");
      assert.ok(
        summary.publisher_logo_dark_url?.startsWith("https://api.readerpod.app/v1/publishers/asset/")
      );
      assert.equal(
        resolvePublisherDarkSurfaceColor({
          brand_color_hex: "#00262f",
          brand_colors: [],
        }),
        "#00262f"
      );
      assert.equal(
        resolvePublisherDarkSurfaceColor({
          brand_color_hex: "#ff8600",
          brand_colors: [],
        }),
        null,
        "Bright orange must never be classified as a dark masthead surface"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // 9. Cloudflare Durable Objects append-only migration guard (prevents code 10074 deploy failure)
  it("wrangler.jsonc preserves append-only Durable Object migrations v1 -> v2", () => {
    const wranglerPath = path.resolve(WORKERS_DIR, "..", "wrangler.jsonc");
    const raw = fs.readFileSync(wranglerPath, "utf8");
    const stripped = raw.replace(/^\s*\/\/.*$/gm, "");
    const config = JSON.parse(stripped);
    assert.ok(Array.isArray(config.migrations), "wrangler.jsonc must define migrations array");
    const tags = config.migrations.map((m) => m.tag);
    assert.ok(tags.includes("v1"), "v1 DjangoBackendContainer migration must remain append-only");
    assert.ok(tags.includes("v2"), "v2 RssHubContainer migration must remain append-only (prevents CF code 10074)");
    assert.ok(tags.indexOf("v1") < tags.indexOf("v2"), "v1 must precede v2");
    const hasActiveRssHubBinding = (config.durable_objects?.bindings || []).some(
      (b) => b.class_name === "RssHubContainer"
    );
    if (!hasActiveRssHubBinding) {
      const deleteMigration = config.migrations.find(
        (m) => Array.isArray(m.deleted_classes) && m.deleted_classes.includes("RssHubContainer")
      );
      assert.ok(
        deleteMigration,
        "When RssHubContainer is not bound, wrangler.jsonc must append a deleted_classes migration after v2"
      );
    }
  });

  // 10. Protocol-adapter canonical brand aliasing (WeChat mp.weixin.qq.com -> wechat.com) & parent-rollup subdomain guard
  it("aliases mp.weixin.qq.com to wechat.com (never qq.com Tencent QQ) and skips Firecrawl for rollup-unsafe user subdomains", async () => {
    assert.equal(normalizePublisherDomain("mp.weixin.qq.com"), "wechat.com");
    assert.equal(normalizePublisherDomain("https://mp.weixin.qq.com/s/abc123"), "wechat.com");
    assert.equal(normalizePublisherDomain("weixin.qq.com"), "wechat.com");
    assert.equal(normalizePublisherDomain("youtu.be"), "youtube.com");
    assert.equal(normalizePublisherDomain("mobile.twitter.com"), "x.com");

    assert.equal(isBrandfetchParentRollupUnsafeHost("podcasts.apple.com"), true);
    assert.equal(isBrandfetchParentRollupUnsafeHost("astralcodexten.substack.com"), true);
    assert.equal(isBrandfetchParentRollupUnsafeHost("karpathy.github.io"), true);
    assert.equal(isBrandfetchParentRollupUnsafeHost("wechat.com"), false);
    assert.equal(isBrandfetchParentRollupUnsafeHost("aeon.co"), false);

    // Ensure Firecrawl is NEVER called for rollup-unsafe subdomains like *.github.io / podcasts.apple.com
    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    globalThis.fetch = async () => {
      firecrawlCalls += 1;
      return new Response("Should not be called", { status: 500 });
    };
    try {
      const env = {
        CONTENT_BUCKET: bucket,
        FIRECRAWL_API_KEY: "fc-test-key",
      };
      const ghRecord = await enrichPublisherBrand(env, {
        domain: "karpathy.github.io",
        siteName: "Andrej Karpathy blog",
      });
      assert.equal(firecrawlCalls, 0, "Must never call Brandfetch Firecrawl on *.github.io user blogs");
      assert.equal(ghRecord.site_name, "Andrej Karpathy blog");

      const podcastRecord = await enrichPublisherBrand(env, {
        domain: "podcasts.apple.com",
        siteName: "Apple Podcasts",
      });
      assert.equal(firecrawlCalls, 0, "Must never roll podcasts.apple.com up to generic apple.com");
      assert.equal(podcastRecord.site_name, "Apple Podcasts");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  // Static D9 guard: ZERO hardcoded publisher domain lists or color palettes in publisher-brand.ts
  it("D9 static guard: publisher-brand.ts contains ZERO hardcoded publisher domain lists or color maps and ZERO LLM calls", () => {
    const src = fs.readFileSync(path.join(WORKERS_DIR, "publisher-brand.ts"), "utf8");
    const bannedTokens = [
      '"theverge.com"',
      '"theguardian.com"',
      '"nytimes.com"',
      '"theatlantic.com"',
      '"newyorker.com"',
      '"economist.com"',
      '"#3cffd0"',
      '"#3CFFD0"',
      "callVertexGemini",
      "generateContent",
    ];
    for (const token of bannedTokens) {
      assert.equal(
        src.includes(token),
        false,
        `publisher-brand.ts must not contain hardcoded publisher/color/LLM token: ${token}`
      );
    }
  });

  // 11. CSS-dependent unstyled multi-class SVG rejection & one-time R2 self-healing
  it("rejects CSS-dependent unstyled multi-class inline SVGs during ingestion while allowing valid monochrome/styled SVGs", async () => {
    const unstyledMultiClassSvg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32" fill="none">
      <path class="badge-outer" d="M2 2h28v28H2z"/>
      <path class="badge-symbol" fill="currentColor" d="M10 10h12v12H10z"/>
      <path class="wordmark-main" d="M40 8h40v16H40z"/>
      <path class="wordmark-sub" d="M84 8h28v16H84z"/>
    </svg>`;

    const unstyledEmptyStyleSvg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32"><style>/* empty */</style><path class="layer-a" d="M0 0h20v20H0z"/><path class="layer-b" d="M4 4h12v12H4z"/></svg>`;

    const validSingleLayerNoClassSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 48"><path d="M0 0h240v48H0z"/></svg>';

    const validSingleChildClassSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" class="navbar-brand logo-root" viewBox="0 0 240 48"><path class="ink" d="M0 0h100v48H0z"/><path class="ink" d="M120 0h100v48H120z"/></svg>';

    const validSingleMultiTokenChildSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 48"><path class="foo bar" d="M0 0h240v48H0z"/></svg>';

    const validIdenticalSiblingMultiTokenSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 48"><path class="foo bar" d="M0 0h100v48H0z"/><path class="bar foo" d="M120 0h100v48H120z"/></svg>';

    const validEmbeddedStyleSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32"><style>.badge{fill:#da282a}.glyph{fill:#ffffff}</style><path class="badge" d="M0 0h32v32H0z"/><path class="glyph" d="M8 8h16v16H8z"/></svg>';

    const validInlineStyleSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32"><path class="badge" style="fill: #da282a;" d="M0 0h32v32H0z"/><path class="glyph" style="fill: #fff" d="M8 8h16v16H8z"/></svg>';

    const validInlineFillAttrSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32"><path class="badge" fill="#da282a" d="M0 0h32v32H0z"/><path class="glyph" fill="#ffffff" d="M8 8h16v16H8z"/></svg>';

    // Direct helper assertions
    assert.equal(isCssDependentUnstyledSvg(unstyledMultiClassSvg), true);
    assert.equal(isCssDependentUnstyledSvg(unstyledEmptyStyleSvg), true);
    assert.equal(isCssDependentUnstyledSvg(validSingleLayerNoClassSvg), false);
    assert.equal(isCssDependentUnstyledSvg(validSingleChildClassSvg), false);
    assert.equal(isCssDependentUnstyledSvg(validSingleMultiTokenChildSvg), false);
    assert.equal(isCssDependentUnstyledSvg(validIdenticalSiblingMultiTokenSvg), false);
    assert.equal(isCssDependentUnstyledSvg(validEmbeddedStyleSvg), false);
    assert.equal(isCssDependentUnstyledSvg(validInlineStyleSvg), false);
    assert.equal(isCssDependentUnstyledSvg(validInlineFillAttrSvg), false);
    assert.equal(isCssDependentUnstyledSvg(VALID_MONO_SVG), false);
    assert.equal(isCssDependentUnstyledSvg(VALID_CHROMATIC_SVG), false);

    // Direct rasterization must refuse CSS-dependent unstyled SVG
    assert.equal(await rasterizeSvgToPng(unstyledMultiClassSvg, { mode: "wordmark" }), null);

    // End-to-end ingestion: unstyled multi-class dark SVG is rejected while valid single-layer light SVG + raster icon succeed
    const markdown = `
# Layered Editorial Press

## Colors
#DA282A
Brand Red
RGB: 218, 40, 42

## Logos
- ![Light Logo SVG](https://cdn.brandfetch.io/layered-press.example/theme/light/logo.svg)
- ![Dark Logo SVG](https://cdn.brandfetch.io/layered-press.example/theme/dark/logo.svg)
- ![Icon PNG](https://cdn.brandfetch.io/layered-press.example/w/128/h/128/icon.png)
`;

    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const url = typeof input === "string" ? input : input.url;
      if (url.includes("/custom-firecrawl/v2/scrape")) {
        return Response.json({ data: { markdown } });
      }
      if (url.includes("/theme/dark/logo.svg")) {
        return new Response(unstyledMultiClassSvg, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      if (url.includes("/theme/light/logo.svg")) {
        return new Response(validSingleLayerNoClassSvg, {
          status: 200,
          headers: { "Content-Type": "image/svg+xml" },
        });
      }
      if (url.includes("/icon.png")) {
        return new Response(VALID_PNG_BYTES, {
          status: 200,
          headers: { "Content-Type": "image/png" },
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    try {
      const rec = await enrichPublisherBrand(
        {
          CONTENT_BUCKET: bucket,
          CF_AIG_TOKEN: "aig-token",
          CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        },
        { domain: "layered-press.example" }
      );

      assert.equal(rec.logo_dark_svg_r2_key, null, "Unstyled multi-class SVG must never be archived");
      assert.equal(rec.logo_dark_r2_key, null, "Unstyled multi-class SVG must never be rasterized");
      assert.ok(
        rec.logo_light_svg_r2_key?.endsWith(".svg"),
        "Valid single-layer monochrome SVG must still be archived"
      );
      assert.ok(
        rec.logo_light_r2_key?.endsWith(".png"),
        "Valid single-layer monochrome SVG must still be rasterized to PNG"
      );
      assert.ok(rec.icon_r2_key?.endsWith(".png"), "Authentic raster icon must remain preserved");
      assert.equal(rec.svg_style_verified, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("self-heals stale cached R2 records pointing to CSS-dependent unstyled SVGs once and stays O(1) on subsequent reads", async () => {
    const unstyledMultiClassSvg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32">
      <path class="circle-bg" d="M2 2h28v28H2z"/>
      <path class="inner-glyph" d="M10 10h12v12H10z"/>
      <path class="title-mark" d="M40 8h64v16H40z"/>
    </svg>`;

    const bucket = createMemoryR2();
    const brokenSvgKey = `publishers/assets/${"a".repeat(64)}.svg`;
    const brokenPngKey = `publishers/assets/${"b".repeat(64)}.png`;
    const validSvgKey = `publishers/assets/${"c".repeat(64)}.svg`;
    const validPngKey = `publishers/assets/${"d".repeat(64)}.png`;
    const iconPngKey = `publishers/assets/${"e".repeat(64)}.png`;

    await bucket.put(brokenSvgKey, unstyledMultiClassSvg, {
      httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
    });
    await bucket.put(brokenPngKey, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });
    await bucket.put(validSvgKey, VALID_CHROMATIC_SVG, {
      httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
    });
    await bucket.put(validPngKey, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });
    await bucket.put(iconPngKey, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });

    // Seed stale unverified record with broken unstyled dark SVG + authentic icon
    await bucket.put(
      "publishers/by-domain/stale-broken.example.json",
      JSON.stringify({
        schema_version: 1,
        domain: "stale-broken.example",
        site_name: "Stale Broken Pub",
        brand_color_hex: "#da282a",
        brand_color_source: "firecrawl_brandfetch",
        brand_colors: [{ hex: "#da282a", name: "Red", rgb: [218, 40, 42], role: "accent", is_chromatic: true }],
        logo_light_r2_key: null,
        logo_dark_r2_key: brokenPngKey,
        logo_light_svg_r2_key: null,
        logo_dark_svg_r2_key: brokenSvgKey,
        symbol_svg_r2_key: null,
        icon_r2_key: iconPngKey,
        logo_source: "firecrawl_brandfetch",
        brand_description: null,
        brand_industry: null,
        social_links: [],
        status: "complete",
        firecrawl_used: true,
        firecrawl_attempted_at: "2026-12-01T00:00:00.000Z",
        updated_at: "2026-12-01T00:00:00.000Z",
      }),
      { httpMetadata: { contentType: "application/json" } }
    );

    // Seed stale unverified record with a valid styled SVG
    await bucket.put(
      "publishers/by-domain/stale-valid.example.json",
      JSON.stringify({
        schema_version: 1,
        domain: "stale-valid.example",
        site_name: "Stale Valid Pub",
        brand_color_hex: "#e21221",
        brand_color_source: "firecrawl_brandfetch",
        brand_colors: [],
        logo_light_r2_key: validPngKey,
        logo_dark_r2_key: null,
        logo_light_svg_r2_key: validSvgKey,
        logo_dark_svg_r2_key: null,
        symbol_svg_r2_key: null,
        icon_r2_key: iconPngKey,
        logo_source: "firecrawl_brandfetch",
        brand_description: null,
        brand_industry: null,
        social_links: [],
        status: "complete",
        firecrawl_used: true,
        firecrawl_attempted_at: "2026-12-01T00:00:00.000Z",
        updated_at: "2026-12-01T00:00:00.000Z",
      }),
      { httpMetadata: { contentType: "application/json" } }
    );

    // Track SVG R2 reads to prove O(1) after one-time verification
    let svgReads = 0;
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (key) => {
      if (key.endsWith(".svg")) svgReads += 1;
      return origGet(key);
    };

    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => {
      throw new Error("Self-healing cached R2 records must make zero outbound network calls");
    };

    try {
      const env = { CONTENT_BUCKET: bucket, PUBLIC_API_ORIGIN: "https://api.readerpod.app" };

      // 1. Stale broken record heals on first GET
      const ctx1 = createWaitUntilCtx();
      const brokenResp = await handlePublisherBrandGet(
        new Request("https://api.readerpod.app/v1/publishers/brand?domain=stale-broken.example"),
        env,
        ctx1
      );
      await ctx1.flush();
      assert.equal(brokenResp.status, 200);
      assert.equal(brokenResp.headers.get("X-ReaderPod-Cache"), "HIT");
      const brokenData = await brokenResp.json();
      assert.equal(brokenData.logo_dark_url, null, "Broken rasterized PNG URL must be stripped");
      assert.equal(brokenData.logo_dark_svg_url, null, "Broken unstyled SVG URL must be stripped");
      assert.ok(brokenData.icon_url?.endsWith(`${"e".repeat(64)}.png`), "Authentic icon must survive self-heal");
      assert.equal(brokenData.brand_color_hex, "#da282a");
      assert.equal(svgReads, 1, "First read inspects archived SVG exactly once");

      // Persisted record in R2 is now healed & marked svg_style_verified
      const healedInR2 = await (await origGet("publishers/by-domain/stale-broken.example.json")).json();
      assert.equal(healedInR2.logo_dark_r2_key, null);
      assert.equal(healedInR2.logo_dark_svg_r2_key, null);
      assert.equal(healedInR2.svg_style_verified, true);

      // 2nd read is O(1) with ZERO additional SVG reads
      const ctx2 = createWaitUntilCtx();
      const secondBroken = await lookupPublisherBrand(env, "stale-broken.example", ctx2);
      await ctx2.flush();
      assert.equal(secondBroken?.logo_dark_r2_key, null);
      assert.equal(secondBroken?.logo_dark_svg_r2_key, null);
      assert.equal(svgReads, 1, "Subsequent reads of healed record must stay O(1) with zero SVG reads");

      // 2. Stale valid record keeps its logos, sets svg_style_verified, and stays O(1) on 2nd read
      svgReads = 0;
      const ctx3 = createWaitUntilCtx();
      const validResp1 = await handlePublisherBrandGet(
        new Request("https://api.readerpod.app/v1/publishers/brand?domain=stale-valid.example"),
        env,
        ctx3
      );
      await ctx3.flush();
      assert.equal(validResp1.status, 200);
      const validData1 = await validResp1.json();
      assert.ok(validData1.logo_light_url?.endsWith(`${"d".repeat(64)}.png`));
      assert.ok(validData1.logo_light_svg_url?.endsWith(`${"c".repeat(64)}.svg`));
      assert.equal(svgReads, 1);

      const ctx4 = createWaitUntilCtx();
      const validResp2 = await handlePublisherBrandGet(
        new Request("https://api.readerpod.app/v1/publishers/brand?domain=stale-valid.example"),
        env,
        ctx4
      );
      await ctx4.flush();
      assert.equal(validResp2.status, 200);
      assert.equal(svgReads, 1, "Verified valid record must stay O(1) with zero SVG re-reads");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not stamp svg_style_verified on transient R2 SVG read errors and self-heals on subsequent healthy read", async () => {
    const unstyledMultiClassSvg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32">
      <path class="circle-bg" d="M2 2h28v28H2z"/>
      <path class="inner-glyph" d="M10 10h12v12H10z"/>
    </svg>`;

    const bucket = createMemoryR2();
    const brokenSvgKey = `publishers/assets/${"9".repeat(64)}.svg`;
    const brokenPngKey = `publishers/assets/${"8".repeat(64)}.png`;
    const iconPngKey = `publishers/assets/${"7".repeat(64)}.png`;

    await bucket.put(brokenSvgKey, unstyledMultiClassSvg, {
      httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
    });
    await bucket.put(brokenPngKey, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });
    await bucket.put(iconPngKey, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });
    await bucket.put(
      "publishers/by-domain/transient-err.example.json",
      JSON.stringify({
        schema_version: 1,
        domain: "transient-err.example",
        site_name: "Transient Error Pub",
        brand_color_hex: "#da282a",
        brand_color_source: "firecrawl_brandfetch",
        brand_colors: [],
        logo_light_r2_key: null,
        logo_dark_r2_key: brokenPngKey,
        logo_light_svg_r2_key: null,
        logo_dark_svg_r2_key: brokenSvgKey,
        symbol_svg_r2_key: null,
        icon_r2_key: iconPngKey,
        logo_source: "firecrawl_brandfetch",
        brand_description: null,
        brand_industry: null,
        social_links: [],
        status: "complete",
        firecrawl_used: true,
        firecrawl_attempted_at: "2026-12-01T00:00:00.000Z",
        updated_at: "2026-12-01T00:00:00.000Z",
      }),
      { httpMetadata: { contentType: "application/json" } }
    );

    let failSvgReads = true;
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (key) => {
      if (failSvgReads && key.endsWith(".svg")) {
        throw new Error("R2 transient timeout");
      }
      return origGet(key);
    };

    const env = { CONTENT_BUCKET: bucket, PUBLIC_API_ORIGIN: "https://api.readerpod.app" };

    // 1st read hits transient R2 error -> must NOT strip blindly and must NOT stamp svg_style_verified
    const ctx1 = createWaitUntilCtx();
    const first = await lookupPublisherBrand(env, "transient-err.example", ctx1);
    await ctx1.flush();
    assert.equal(first?.logo_dark_svg_r2_key, brokenSvgKey);
    assert.equal(first?.svg_style_verified, false);
    const persistedAfterErr = await (await origGet("publishers/by-domain/transient-err.example.json")).json();
    assert.equal(Boolean(persistedAfterErr.svg_style_verified), false);

    // enrichPublisherBrand must also NOT stamp svg_style_verified while unverified pre-existing SVG remains
    const enrichedDuringErr = await enrichPublisherBrand(
      { ...env, PUBLISHER_BRAND_FIRECRAWL_ENABLED: "false" },
      { domain: "transient-err.example" },
      ctx1
    );
    await ctx1.flush();
    assert.equal(enrichedDuringErr.svg_style_verified, false);

    // 2nd read succeeds after R2 recovers -> self-heals and stamps svg_style_verified = true
    failSvgReads = false;
    const ctx2 = createWaitUntilCtx();
    const second = await lookupPublisherBrand(env, "transient-err.example", ctx2);
    await ctx2.flush();
    assert.equal(second?.logo_dark_r2_key, null);
    assert.equal(second?.logo_dark_svg_r2_key, null);
    assert.equal(second?.svg_style_verified, true);
    const persistedAfterHeal = await (await origGet("publishers/by-domain/transient-err.example.json")).json();
    assert.equal(persistedAfterHeal.logo_dark_r2_key, null);
    assert.equal(persistedAfterHeal.logo_dark_svg_r2_key, null);
    assert.equal(persistedAfterHeal.svg_style_verified, true);
  });

  it("bounds per-batch SVG self-healing in lookupPublisherBrandBatch while serving all cached records cleanly", async () => {
    const unstyledMultiClassSvg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32">
      <path class="outer" d="M2 2h28v28H2z"/>
      <path class="inner" d="M10 10h12v12H10z"/>
    </svg>`;

    const bucket = createMemoryR2();
    const brokenSvgKey = `publishers/assets/${"5".repeat(64)}.svg`;
    const brokenPngKey = `publishers/assets/${"4".repeat(64)}.png`;
    await bucket.put(brokenSvgKey, unstyledMultiClassSvg, {
      httpMetadata: { contentType: "image/svg+xml; charset=utf-8" },
    });
    await bucket.put(brokenPngKey, VALID_PNG_BYTES, {
      httpMetadata: { contentType: "image/png" },
    });

    const domains = [];
    for (let i = 0; i < 6; i += 1) {
      const dom = `batch-heal-${i}.example`;
      domains.push(dom);
      await bucket.put(
        `publishers/by-domain/${dom}.json`,
        JSON.stringify({
          schema_version: 1,
          domain: dom,
          site_name: `Batch Pub ${i}`,
          brand_color_hex: "#da282a",
          brand_color_source: "firecrawl_brandfetch",
          brand_colors: [],
          logo_light_r2_key: null,
          logo_dark_r2_key: brokenPngKey,
          logo_light_svg_r2_key: null,
          logo_dark_svg_r2_key: brokenSvgKey,
          symbol_svg_r2_key: null,
          icon_r2_key: null,
          logo_source: "firecrawl_brandfetch",
          brand_description: null,
          brand_industry: null,
          social_links: [],
          status: "complete",
          firecrawl_used: true,
          firecrawl_attempted_at: "2026-12-01T00:00:00.000Z",
          updated_at: "2026-12-01T00:00:00.000Z",
        }),
        { httpMetadata: { contentType: "application/json" } }
      );
    }

    let svgReads = 0;
    const origGet = bucket.get.bind(bucket);
    bucket.get = async (key) => {
      if (key.endsWith(".svg")) svgReads += 1;
      return origGet(key);
    };

    const env = { CONTENT_BUCKET: bucket };
    const ctx1 = createWaitUntilCtx();
    const firstBatch = await lookupPublisherBrandBatch(env, domains, ctx1, { maxSvgHeals: 2 });
    await ctx1.flush();

    assert.equal(firstBatch.size, 6, "All 6 cached records must be returned even when heal budget caps SVG reads");
    assert.equal(svgReads, 2, "Per-batch SVG heal bound must cap SVG inspections to maxSvgHeals");
    assert.equal(firstBatch.get("batch-heal-0.example")?.logo_dark_r2_key, null);
    assert.equal(firstBatch.get("batch-heal-1.example")?.logo_dark_r2_key, null);
    assert.equal(firstBatch.get("batch-heal-2.example")?.logo_dark_r2_key, brokenPngKey);

    // Subsequent batch drains the next 2 without re-reading already-healed domains
    const ctx2 = createWaitUntilCtx();
    const secondBatch = await lookupPublisherBrandBatch(env, domains, ctx2, { maxSvgHeals: 2 });
    await ctx2.flush();
    assert.equal(svgReads, 4);
    assert.equal(secondBatch.get("batch-heal-2.example")?.logo_dark_r2_key, null);
    assert.equal(secondBatch.get("batch-heal-3.example")?.logo_dark_r2_key, null);
    assert.equal(secondBatch.get("batch-heal-4.example")?.logo_dark_r2_key, brokenPngKey);
  });
});

it("brand lookup attributes attempts to the publisher and makes no attempt when turned off", async t => {
  const metadata = [];
  let status;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    assert.match(String(url), /custom-firecrawl\/v2\/scrape/);
    metadata.push(JSON.parse(new Headers(init.headers).get("cf-aig-metadata")));
    return Response.json({ data: { markdown: "" } }, { status });
  });
  for (status of [200, 404, 429, 503]) {
    for (const enabled of [true, false]) {
      const before = metadata.length;
      const env = {
        CONTENT_BUCKET: createMemoryR2(), CF_AIG_TOKEN: "synthetic",
        CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl", PUBLISHER_BRAND_FIRECRAWL_ENABLED: String(enabled),
      };
      await enrichPublisherBrand(env, { domain: "press-" + status + ".example" });
      assert.equal(metadata.length - before, enabled ? 1 : 0);
      if (enabled) assert.deepEqual(metadata.at(-1), {
        action: "publishers:firecrawl_brandfetch_scrape", trigger: "system_publisher_brand_enrichment", surface: "edge_worker",
      });
    }
  }
});
