import { validateSafePublicHttpUrl } from "./url-resolver";

export const BROWSER_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

export function decodeHtmlEntities(input: string): string {
  if (!input) return "";
  return input
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&#x([0-9a-fA-F]+);/g, (_m, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&#(\d+);/g, (_m, dec: string) => {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&apos;|&#39;/gi, "'")
    .replace(/&mdash;/gi, "—")
    .replace(/&ndash;/gi, "–")
    .replace(/&hellip;/gi, "…")
    .replace(/&rsquo;|&lsquo;/gi, "'")
    .replace(/&rdquo;|&ldquo;/gi, '"');
}


const MIN_DISCOVER_COVER_WIDTH = 320;
const MIN_DISCOVER_COVER_HEIGHT = 180;
const TECHMEME_TINY_THUMB_RE = /^https?:\/\/(?:www\.)?techmeme\.com\/\d{6}\/i\d+\.(?:jpg|jpeg|png|gif)(?:[?#].*)?$/i;

export function parseUrlDimensionHints(urlStr: string): { width: number | null; height: number | null } {
  try {
    const parsed = new URL(urlStr);
    let width: number | null = null;
    let height: number | null = null;
    const wParam = parsed.searchParams.get("cropWidth") || parsed.searchParams.get("width") || parsed.searchParams.get("w");
    const hParam = parsed.searchParams.get("cropHeight") || parsed.searchParams.get("height") || parsed.searchParams.get("h");
    if (wParam && /^\d+$/.test(wParam)) width = Number.parseInt(wParam, 10);
    if (hParam && /^\d+$/.test(hParam)) height = Number.parseInt(hParam, 10);

    // Guardian crop path encodes exact natural aspect dimensions: `/94_0_4018_3214/master/4018.jpg`
    const guimCropMatch = /\/\d+_\d+_(\d{3,5})_(\d{3,5})\/master\//i.exec(parsed.pathname);
    if (guimCropMatch) {
      const cw = Number.parseInt(guimCropMatch[1], 10);
      const ch = Number.parseInt(guimCropMatch[2], 10);
      if (cw > 0 && ch > 0) {
        if (width && !height) {
          height = Math.round((width * ch) / cw);
        } else {
          width = width ?? cw;
          height = height ?? ch;
        }
      }
    }

    const resizeOrFit = parsed.searchParams.get("resize") || parsed.searchParams.get("fit");
    if (resizeOrFit) {
      const m = /^(\d+)[,x](\d+)$/i.exec(resizeOrFit.trim());
      if (m) {
        width = width ?? Number.parseInt(m[1], 10);
        height = height ?? Number.parseInt(m[2], 10);
      }
    }

    // Match filename hints such as `_2000x1260.jpeg`, `-1024x632.png`, `/600x600bb.png`
    const pathMatch = /(?:[_/-])(\d{2,4})x(\d{2,4})(?:[a-z]*)\.(?:jpe?g|png|webp|gif)$/i.exec(parsed.pathname);
    if (pathMatch) {
      width = width ?? Number.parseInt(pathMatch[1], 10);
      height = height ?? Number.parseInt(pathMatch[2], 10);
    }

    return { width, height };
  } catch {
    return { width: null, height: null };
  }
}

export function normalizeCoverImageUrl(rawUrl: string | null | undefined): string | null {
  if (!rawUrl) return null;
  let candidate = decodeHtmlEntities(rawUrl).trim();
  if (!candidate) return null;
  if (candidate.startsWith("//")) {
    candidate = `https:${candidate}`;
  }
  if (candidate.startsWith("http://")) {
    candidate = `https://${candidate.slice("http://".length)}`;
  }
  if (!candidate.startsWith("https://")) return null;

  try {
    const parsed = new URL(candidate);
    const host = parsed.hostname.toLowerCase();

    // The Guardian RSS serves signed 140px thumbnails first (`?width=140...&s=...`).
    // Guardian's i.guim.co.uk master image CDN serves crisp 1200px clean artwork with `width=1200&dpr=1&s=none&crop=none`.
    if (host === "i.guim.co.uk" && parsed.pathname.includes("/img/media/")) {
      const clean = new URL(`${parsed.origin}${parsed.pathname}`);
      clean.searchParams.set("width", "1200");
      clean.searchParams.set("dpr", "1");
      clean.searchParams.set("s", "none");
      clean.searchParams.set("crop", "none");
      return clean.toString();
    }

    // Generic WordPress Jetpack Photon CDN proxy (`i[0-2].wp.com/<origin-domain>/<path>`) — unwrap to
    // the canonical origin asset for ANY publisher (zero single-site hardcoding) unless query params
    // already indicate a tiny low-res badge/logo that should remain rejectable.
    if (/^i[0-2]\.wp\.com$/i.test(host)) {
      const hints = parseUrlDimensionHints(parsed.toString());
      const isTinyHint =
        (hints.width !== null && hints.width < MIN_DISCOVER_COVER_WIDTH) ||
        (hints.height !== null && hints.height < MIN_DISCOVER_COVER_HEIGHT);
      const segments = parsed.pathname.split("/").filter(Boolean);
      const originHost = segments[0] || "";
      if (!isTinyHint && segments.length >= 2 && /^[a-z0-9.-]+\.[a-z]{2,}$/i.test(originHost)) {
        return `https://${segments.join("/")}`;
      }
    }

    // X / Twitter media: ensure crisp large format rather than `:thumb` or `name=small`
    if (host === "pbs.twimg.com" && parsed.pathname.startsWith("/media/")) {
      parsed.pathname = parsed.pathname.replace(/:(thumb|small|medium)$/i, "");
      if (!parsed.searchParams.get("name") || /^(thumb|small)$/i.test(parsed.searchParams.get("name") || "")) {
        parsed.searchParams.set("name", "large");
      }
      return parsed.toString();
    }

    return parsed.toString();
  } catch {
    return null;
  }
}

export function isLowResOrRejectedCoverUrl(
  rawUrl: string | null | undefined,
  declaredWidth?: number | null,
  declaredHeight?: number | null
): boolean {
  if (!rawUrl) return true;
  const candidate = rawUrl.trim();
  if (!candidate.startsWith("http://") && !candidate.startsWith("https://")) return true;
  const lower = candidate.toLowerCase();
  if (
    lower.includes("pixel") ||
    lower.includes("tracker") ||
    lower.includes("1x1") ||
    lower.includes("favicon") ||
    lower.includes("doubleclick") ||
    lower.includes("/img/pml") ||
    lower.endsWith("pml.png") ||
    lower.endsWith(".ico") ||
    lower.endsWith(".svg") ||
    lower.includes("gravatar.com/avatar") ||
    TECHMEME_TINY_THUMB_RE.test(candidate)
  ) {
    return true;
  }

  const hinted = parseUrlDimensionHints(candidate);
  const effectiveW = declaredWidth ?? hinted.width;
  const effectiveH = declaredHeight ?? hinted.height;
  if (effectiveW !== null && effectiveW > 0 && effectiveW < MIN_DISCOVER_COVER_WIDTH) {
    return true;
  }
  if (effectiveH !== null && effectiveH > 0 && effectiveH < MIN_DISCOVER_COVER_HEIGHT) {
    return true;
  }
  return false;
}

export function parseImageDimensionsFromBytes(bytes: Uint8Array): { width: number; height: number } | null {
  if (!bytes || bytes.length < 24) return null;

  // PNG: 89 50 4E 47 0D 0A 1A 0A, IHDR width/height at bytes 16..24
  if (
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    const width = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
    const height = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
    if (width > 0 && height > 0 && width < 20000 && height < 20000) {
      return { width, height };
    }
    return null;
  }

  // GIF: GIF87a / GIF89a
  if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x38) {
    const width = bytes[6] | (bytes[7] << 8);
    const height = bytes[8] | (bytes[9] << 8);
    if (width > 0 && height > 0) return { width, height };
    return null;
  }

  // WEBP: RIFF....WEBP
  if (
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    const chunk = String.fromCharCode(bytes[12], bytes[13], bytes[14], bytes[15]);
    if (chunk === "VP8X" && bytes.length >= 30) {
      const width = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
      const height = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
      if (width > 0 && height > 0) return { width, height };
    } else if (chunk === "VP8 " && bytes.length >= 30) {
      const width = (bytes[26] | (bytes[27] << 8)) & 0x3fff;
      const height = (bytes[28] | (bytes[29] << 8)) & 0x3fff;
      if (width > 0 && height > 0) return { width, height };
    } else if (chunk === "VP8L" && bytes.length >= 25) {
      const b0 = bytes[21];
      const b1 = bytes[22];
      const b2 = bytes[23];
      const b3 = bytes[24];
      const width = 1 + (((b1 & 0x3f) << 8) | b0);
      const height = 1 + (((b3 & 0x0f) << 10) | (b2 << 2) | ((b1 & 0xc0) >> 6));
      if (width > 0 && height > 0) return { width, height };
    }
    return null;
  }

  // JPEG: FF D8 ... SOF0/SOF1/SOF2
  if (bytes[0] === 0xff && bytes[1] === 0xd8) {
    let i = 2;
    while (i + 9 < bytes.length) {
      if (bytes[i] !== 0xff) break;
      while (i < bytes.length && bytes[i] === 0xff) i += 1;
      if (i >= bytes.length) break;
      const marker = bytes[i];
      i += 1;
      if (marker === 0xd9 || marker === 0xda) break;
      if (i + 1 >= bytes.length) break;
      const segLen = (bytes[i] << 8) | bytes[i + 1];
      if (segLen < 2 || i + segLen > bytes.length) break;
      if (
        (marker >= 0xc0 && marker <= 0xc3) ||
        (marker >= 0xc5 && marker <= 0xc7) ||
        (marker >= 0xc9 && marker <= 0xcb) ||
        (marker >= 0xcd && marker <= 0xcf)
      ) {
        if (i + 7 < bytes.length) {
          const height = (bytes[i + 3] << 8) | bytes[i + 4];
          const width = (bytes[i + 5] << 8) | bytes[i + 6];
          if (width > 0 && height > 0) return { width, height };
        }
        break;
      }
      i += segLen;
    }
  }

  return null;
}


export async function probeCoverImageDimensions(
  imageUrl: string,
  options?: { strict?: boolean }
): Promise<{
  ok: boolean;
  width: number | null;
  height: number | null;
  reason?: string;
  status?: number;
}> {
  const safeImageUrl = validateSafePublicHttpUrl(imageUrl);
  if (!safeImageUrl.ok) {
    return { ok: false, width: null, height: null, reason: "unsafe_image_url" };
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 2_500);
  try {
    const resp = await fetch(safeImageUrl.url.toString(), {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": BROWSER_USER_AGENT,
        Accept: "image/*,*/*;q=0.8",
        Range: "bytes=0-65535",
      },
    });
    if (!resp.ok && resp.status !== 206) {
      await resp.body?.cancel().catch(() => {});
      return { ok: false, width: null, height: null, reason: `http_${resp.status}`, status: resp.status };
    }
    const ct = (resp.headers.get("content-type") || "").toLowerCase();
    if (ct && !ct.startsWith("image/")) {
      await resp.body?.cancel().catch(() => {});
      return { ok: false, width: null, height: null, reason: "not_an_image" };
    }
    const reader = resp.body?.getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    if (reader) {
      while (total < 65_536) {
        const { done, value } = await reader.read();
        if (done || !value) break;
        chunks.push(value);
        total += value.byteLength;
      }
      await reader.cancel().catch(() => {});
    } else {
      const buf = new Uint8Array(await resp.arrayBuffer());
      chunks.push(buf.slice(0, 65_536));
      total = chunks[0].byteLength;
    }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) {
      merged.set(c, offset);
      offset += c.byteLength;
    }
    const dims = parseImageDimensionsFromBytes(merged);
    if (dims && (dims.width < MIN_DISCOVER_COVER_WIDTH || dims.height < MIN_DISCOVER_COVER_HEIGHT)) {
      return { ok: false, width: dims.width, height: dims.height, reason: "low_resolution" };
    }
    return { ok: true, width: dims?.width ?? null, height: dims?.height ?? null };
  } catch (error) {
    if (options?.strict) {
      const reason = error instanceof Error && error.name === "AbortError" ? "probe_timeout" : "probe_failed";
      return { ok: false, width: null, height: null, reason };
    }
    return { ok: true, width: null, height: null };
  } finally {
    clearTimeout(timer);
  }
}

