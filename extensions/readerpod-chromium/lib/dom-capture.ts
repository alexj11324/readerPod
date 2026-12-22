import createDOMPurify from 'dompurify';
import {
  DOM_MAX_UTF8_BYTES,
  MAX_DATA_URI_BYTES,
  MAX_INLINE_SVG_BYTES,
} from './config';
import type { DomCaptureMetadata, DomCaptureResult } from './types';

const STRIP_TAGS = new Set([
  'script',
  'style',
  'iframe',
  'form',
  'object',
  'embed',
  'applet',
  'template',
  'canvas',
  'audio',
  'video',
]);

const SKIP_VISIBILITY_CHECK_TAGS = new Set([
  'html',
  'head',
  'body',
  'title',
  'meta',
  'link',
  'base',
  'noscript',
  'picture',
  'source',
  'br',
  'wbr',
  'hr',
]);

const LAZY_SRC_ATTRS = [
  'data-src',
  'data-actualsrc',
  'data-original',
  'data-lazy-src',
  'data-url',
  'data-image',
];

const LAZY_SRCSET_ATTRS = ['data-srcset', 'data-lazy-srcset', 'data-original-srcset'];

const EXTENSION_UI_HOST_ID = 'readerpod-ext-ui-root';

function utf8ByteLength(input: string): number {
  return new TextEncoder().encode(input).byteLength;
}

function escapeHtmlText(val: string): string {
  return val
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

function escapeHtmlAttr(val: string): string {
  return escapeHtmlText(val).replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function isPlaceholderImageSrc(src: string | null): boolean {
  if (!src) return true;
  const trimmed = src.trim();
  if (!trimmed) return true;
  if (trimmed.startsWith('data:image/svg+xml')) return true;
  if (trimmed.startsWith('data:image/gif;base64,R0lGOD')) return true;
  if (/^data:image\/(png|jpeg|webp);base64,/i.test(trimmed) && trimmed.length < 1500) {
    return true;
  }
  return /(?:spacer|blank|pixel|placeholder|transparent|1x1)\.(?:gif|png|svg|webp)$/i.test(
    trimmed,
  );
}

function isBlurredLqip(el: Element): boolean {
  const style = (el.getAttribute('style') ?? '').toLowerCase();
  if (/filter\s*:\s*[^;]*blur\s*\(/i.test(style)) return true;
  const cls = (el.getAttribute('class') ?? '').toLowerCase();
  if (/\b(?:lqip|blur-up|lazyload-blur)\b/.test(cls)) return true;
  return false;
}

const URL_HTML_META_ENCODE: Record<string, string> = {
  '<': '%3C',
  '>': '%3E',
  '"': '%22',
  "'": '%27',
};

const SRCSET_DESCRIPTOR_RE = /^\d+(?:\.\d+)?[wx]$/;

function encodeUrlHtmlMeta(input: string): string {
  return input.replace(/[<>"']/g, (ch) => URL_HTML_META_ENCODE[ch] ?? ch);
}

function resolveSafeHttpUrl(raw: string, baseUri: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed || /[<>]/.test(trimmed)) return null;
  try {
    const parsed = new URL(trimmed, baseUri);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return null;
    }
    return encodeUrlHtmlMeta(parsed.href);
  } catch {
    return null;
  }
}

function resolveAbsoluteUrl(raw: string, baseUri: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (/^data:image\/(?:png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=]+$/i.test(trimmed)) {
    return utf8ByteLength(trimmed) <= MAX_DATA_URI_BYTES ? trimmed : null;
  }
  if (trimmed.startsWith('mailto:') || trimmed.startsWith('tel:') || trimmed.startsWith('#')) {
    return encodeUrlHtmlMeta(trimmed);
  }
  return resolveSafeHttpUrl(trimmed, baseUri);
}

function absolutizeSrcset(srcset: string, baseUri: string): string {
  const trimmedSrcset = srcset.trim();
  if (!trimmedSrcset || /^data:/i.test(trimmedSrcset)) return '';

  const candidates = trimmedSrcset
    .split(',')
    .map((part) => part.trim())
    .filter(Boolean);

  const resolved: string[] = [];
  for (const candidate of candidates) {
    const tokens = candidate.split(/\s+/);
    const rawUrl = tokens[0];
    if (!rawUrl || /^data:/i.test(rawUrl)) continue;
    const abs = resolveSafeHttpUrl(rawUrl, baseUri);
    if (!abs) continue;
    const rawDesc = tokens.length === 2 ? tokens[1] : undefined;
    const descriptor = rawDesc && SRCSET_DESCRIPTOR_RE.test(rawDesc) ? rawDesc : '';
    resolved.push(descriptor ? `${abs} ${descriptor}` : abs);
  }
  return resolved.join(', ');
}

function pickBestSrcFromSrcset(srcset: string, baseUri: string): string | null {
  const candidates = srcset
    .split(',')
    .map((part) => part.trim())
    .filter(Boolean);

  let bestUrl: string | null = null;
  let bestScore = -1;

  for (const candidate of candidates) {
    const tokens = candidate.split(/\s+/);
    const rawUrl = tokens[0];
    if (!rawUrl) continue;
    const abs = resolveSafeHttpUrl(rawUrl, baseUri);
    if (!abs) continue;
    const desc = tokens[1] ?? '';
    let score = 1;
    if (desc.endsWith('w')) {
      score = Number.parseFloat(desc.slice(0, -1)) || 1;
    } else if (desc.endsWith('x')) {
      score = (Number.parseFloat(desc.slice(0, -1)) || 1) * 1000;
    }
    if (score >= bestScore) {
      bestScore = score;
      bestUrl = abs;
    }
  }
  return bestUrl;
}

/**
 * Extract SPA-safe metadata (adapted from MIT raindropio/app getMeta/parse.js):
 * - Compares navigation entry URL against current location to detect SPA soft navigations
 * - Takes `.at(-1)` duplicate <meta> tags (React/Next.js append latest meta at end of <head>)
 * - Reads JSON-LD Article/NewsArticle/BlogPosting metadata as fallback
 */
export function extractSpaMetadata(doc: Document): DomCaptureMetadata {
  const win = doc.defaultView;
  const baseUri = doc.baseURI || win?.location?.href || 'https://example.com/';

  let isSpaNavigation = false;
  try {
    const navEntries = win?.performance?.getEntriesByType?.('navigation');
    const firstNav = navEntries?.[0] as { name?: string } | undefined;
    if (firstNav?.name && win?.location?.href) {
      const navUrl = new URL(firstNav.name);
      const currUrl = new URL(win.location.href);
      isSpaNavigation =
        navUrl.origin === currUrl.origin &&
        (navUrl.pathname !== currUrl.pathname || navUrl.search !== currUrl.search);
    }
  } catch {
    isSpaNavigation = false;
  }

  const lastMeta = (selector: string): string | null => {
    const matches = Array.from(doc.querySelectorAll(selector));
    const el = matches.at(-1);
    const val = el?.getAttribute('content')?.trim();
    return val ? val : null;
  };

  let jsonLdTitle: string | null = null;
  let jsonLdAuthor: string | null = null;
  let jsonLdPublished: string | null = null;
  let jsonLdImage: string | null = null;
  let jsonLdDescription: string | null = null;

  const jsonLdNodes = Array.from(doc.querySelectorAll('script[type="application/ld+json"]'));
  for (const scriptEl of jsonLdNodes) {
    const raw = scriptEl.textContent?.trim();
    if (!raw) continue;
    try {
      const parsed = JSON.parse(raw);
      const items = Array.isArray(parsed)
        ? parsed
        : Array.isArray(parsed?.['@graph'])
          ? parsed['@graph']
          : [parsed];
      for (const item of items) {
        if (!item || typeof item !== 'object') continue;
        const typeVal = String(item['@type'] ?? '').toLowerCase();
        if (
          typeVal.includes('article') ||
          typeVal.includes('posting') ||
          typeVal.includes('webpage')
        ) {
          if (typeof item.headline === 'string' && item.headline.trim()) {
            jsonLdTitle = item.headline.trim();
          } else if (typeof item.name === 'string' && item.name.trim()) {
            jsonLdTitle = item.name.trim();
          }
          if (typeof item.description === 'string' && item.description.trim()) {
            jsonLdDescription = item.description.trim();
          }
          if (typeof item.datePublished === 'string' && item.datePublished.trim()) {
            jsonLdPublished = item.datePublished.trim();
          }
          if (typeof item.author === 'string') {
            jsonLdAuthor = item.author.trim();
          } else if (Array.isArray(item.author) && item.author[0]?.name) {
            jsonLdAuthor = String(item.author[0].name).trim();
          } else if (item.author && typeof item.author === 'object' && item.author.name) {
            jsonLdAuthor = String(item.author.name).trim();
          }
          if (typeof item.image === 'string') {
            jsonLdImage = item.image.trim();
          } else if (Array.isArray(item.image) && typeof item.image[0] === 'string') {
            jsonLdImage = item.image[0].trim();
          } else if (item.image && typeof item.image === 'object' && typeof item.image.url === 'string') {
            jsonLdImage = item.image.url.trim();
          }
        }
      }
    } catch {
      // Ignore invalid JSON-LD
    }
  }

  const ogTitle = lastMeta('meta[property="og:title"], meta[name="twitter:title"]');
  const h1Text = doc.querySelector('article h1, main h1, h1')?.textContent?.trim() || null;
  const docTitle = doc.title?.trim() || null;

  // On SPA soft navigation, document.title or active <h1> is often fresher than stale initial og:title
  const title = isSpaNavigation
    ? docTitle || h1Text || ogTitle || jsonLdTitle || ''
    : ogTitle || docTitle || h1Text || jsonLdTitle || '';

  const canonicalEl = Array.from(doc.querySelectorAll('link[rel="canonical"]')).at(-1);
  const rawCanonical = canonicalEl?.getAttribute('href')?.trim() ?? null;
  const canonicalUrl = rawCanonical ? resolveAbsoluteUrl(rawCanonical, baseUri) : null;

  const description =
    lastMeta('meta[property="og:description"]') ??
    lastMeta('meta[name="description"]') ??
    jsonLdDescription;

  const author =
    lastMeta('meta[name="author"]') ??
    lastMeta('meta[property="article:author"]') ??
    jsonLdAuthor;

  const publishedTime =
    lastMeta('meta[property="article:published_time"]') ??
    lastMeta('meta[name="publish-date"]') ??
    jsonLdPublished;

  const rawImage =
    lastMeta('meta[property="og:image"]') ??
    lastMeta('meta[name="twitter:image"]') ??
    jsonLdImage;
  const imageUrl = rawImage ? resolveAbsoluteUrl(rawImage, baseUri) : null;

  return {
    title,
    canonicalUrl,
    description,
    author,
    publishedTime,
    imageUrl,
    baseUri,
    isSpaNavigation,
  };
}

function isHiddenLiveElement(el: Element, win: Window | null): boolean {
  const tag = el.tagName.toLowerCase();
  if (SKIP_VISIBILITY_CHECK_TAGS.has(tag)) return false;
  if (el.id === EXTENSION_UI_HOST_ID) return true;
  if (el.hasAttribute('hidden')) return true;
  if (el.getAttribute('aria-hidden') === 'true') return true;

  const inlineStyle = (el.getAttribute('style') ?? '').toLowerCase();
  if (/display\s*:\s*none\b/.test(inlineStyle) || /visibility\s*:\s*hidden\b/.test(inlineStyle)) {
    return true;
  }

  if (win && typeof win.getComputedStyle === 'function') {
    try {
      const cs = win.getComputedStyle(el);
      if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') {
        return true;
      }
    } catch {
      // Ignore detached / non-styled elements
    }
  }
  return false;
}

/**
 * Non-mutating clone + open Shadow DOM flattening (adapted from MIT obsidianmd/obsidian-clipper).
 * Never touches or mutates any node on the live document.
 */
function cloneNodeTree(
  liveNode: Node,
  targetDoc: Document,
  win: Window | null,
  depth = 0,
): Node | null {
  if (depth > 80) return null;

  if (liveNode.nodeType === 8 /* COMMENT_NODE */) {
    return null;
  }

  if (liveNode.nodeType === 3 /* TEXT_NODE */) {
    return targetDoc.createTextNode(liveNode.nodeValue ?? '');
  }

  if (liveNode.nodeType !== 1 /* ELEMENT_NODE */) {
    return null;
  }

  const liveEl = liveNode as Element;
  const tag = liveEl.tagName.toLowerCase();

  if (STRIP_TAGS.has(tag)) {
    return null;
  }

  if (tag === 'link') {
    const rel = (liveEl.getAttribute('rel') ?? '').toLowerCase();
    if (rel !== 'canonical') return null;
  }

  if (isHiddenLiveElement(liveEl, win)) {
    return null;
  }

  const clonedEl = targetDoc.createElement(tag);
  for (const attr of Array.from(liveEl.attributes)) {
    // Strip inline event handlers early
    if (attr.name.toLowerCase().startsWith('on')) continue;
    try {
      clonedEl.setAttribute(attr.name, attr.value);
    } catch {
      // Skip invalid attribute names
    }
  }

  // Flatten open Shadow DOM if present on live element
  if (liveEl.shadowRoot) {
    const slotMap = new Map<string, Node[]>();
    for (const lightChild of Array.from(liveEl.childNodes)) {
      const slotName =
        lightChild.nodeType === 1
          ? (lightChild as Element).getAttribute('slot') ?? ''
          : '';
      const bucket = slotMap.get(slotName) ?? [];
      bucket.push(lightChild);
      slotMap.set(slotName, bucket);
    }

    appendShadowChildren(liveEl.shadowRoot, clonedEl, slotMap, targetDoc, win, depth + 1);
    return clonedEl;
  }

  for (const child of Array.from(liveEl.childNodes)) {
    const clonedChild = cloneNodeTree(child, targetDoc, win, depth + 1);
    if (clonedChild) {
      clonedEl.appendChild(clonedChild);
    }
  }

  return clonedEl;
}

function appendShadowChildren(
  shadowParent: Node,
  targetParent: Element,
  slotMap: Map<string, Node[]>,
  targetDoc: Document,
  win: Window | null,
  depth: number,
): void {
  if (depth > 80) return;

  for (const child of Array.from(shadowParent.childNodes)) {
    if (child.nodeType === 1 && (child as Element).tagName.toLowerCase() === 'slot') {
      const slotEl = child as HTMLSlotElement;
      const slotName = slotEl.getAttribute('name') ?? '';
      let assigned: Node[] = [];
      if (typeof slotEl.assignedNodes === 'function') {
        assigned = slotEl.assignedNodes({ flatten: true });
      }
      if (assigned.length === 0) {
        assigned = slotMap.get(slotName) ?? [];
      }
      const sourceNodes = assigned.length > 0 ? assigned : Array.from(slotEl.childNodes);
      for (const slottedNode of sourceNodes) {
        const cloned = cloneNodeTree(slottedNode, targetDoc, win, depth + 1);
        if (cloned) targetParent.appendChild(cloned);
      }
      continue;
    }

    if (child.nodeType === 1) {
      const shadowEl = child as Element;
      const tag = shadowEl.tagName.toLowerCase();
      if (STRIP_TAGS.has(tag) || isHiddenLiveElement(shadowEl, win)) {
        continue;
      }

      if (shadowEl.shadowRoot) {
        const clonedNested = cloneNodeTree(shadowEl, targetDoc, win, depth + 1);
        if (clonedNested) targetParent.appendChild(clonedNested);
        continue;
      }

      const clonedEl = targetDoc.createElement(tag);
      for (const attr of Array.from(shadowEl.attributes)) {
        if (attr.name.toLowerCase().startsWith('on')) continue;
        try {
          clonedEl.setAttribute(attr.name, attr.value);
        } catch {
          // Skip invalid attr
        }
      }
      appendShadowChildren(shadowEl, clonedEl, slotMap, targetDoc, win, depth + 1);
      targetParent.appendChild(clonedEl);
      continue;
    }

    if (child.nodeType === 3) {
      targetParent.appendChild(targetDoc.createTextNode(child.nodeValue ?? ''));
    }
  }
}

function promoteNoscriptImages(root: Element, targetDoc: Document, win: Window | null): void {
  const noscripts = Array.from(root.querySelectorAll('noscript'));
  for (const ns of noscripts) {
    let sourceImg: Element | null = ns.querySelector('img');

    if (!sourceImg) {
      const raw = ns.textContent?.trim() ?? '';
      if (raw.includes('<img')) {
        try {
          const winParser = (win as (Window & { DOMParser?: typeof DOMParser }) | null)?.DOMParser;
          const Parser = winParser ?? globalThis.DOMParser;
          if (Parser) {
            const parsed = new Parser().parseFromString(raw, 'text/html');
            sourceImg = parsed.querySelector('img');
          }
        } catch {
          // Ignore unparseable noscript
        }
      }
    }

    if (sourceImg) {
      const promoted = targetDoc.createElement('img');
      for (const attr of Array.from(sourceImg.attributes) as Attr[]) {
        if (!attr.name.toLowerCase().startsWith('on')) {
          promoted.setAttribute(attr.name, attr.value);
        }
      }
      // If immediately preceded by a placeholder/blurred <img>, replace that placeholder
      const prev = ns.previousElementSibling;
      if (
        prev &&
        prev.tagName.toLowerCase() === 'img' &&
        (isPlaceholderImageSrc(prev.getAttribute('src')) || isBlurredLqip(prev))
      ) {
        prev.replaceWith(promoted);
      } else {
        ns.before(promoted);
      }
    }
    ns.remove();
  }
}

function processImagesAndMedia(root: Element, baseUri: string): void {
  // 1. Handle <picture><source srcset> -> promote best src onto fallback <img>
  const pictures = Array.from(root.querySelectorAll('picture'));
  for (const picture of pictures) {
    const img = picture.querySelector('img');
    const sources = Array.from(picture.querySelectorAll('source'));
    let bestSourceUrl: string | null = null;

    for (const source of sources) {
      const rawSrcset =
        source.getAttribute('srcset') ||
        source.getAttribute('data-srcset') ||
        source.getAttribute('data-lazy-srcset') ||
        '';
      if (rawSrcset) {
        const absSrcset = absolutizeSrcset(rawSrcset, baseUri);
        if (absSrcset) {
          source.setAttribute('srcset', absSrcset);
          if (!bestSourceUrl) {
            bestSourceUrl = pickBestSrcFromSrcset(absSrcset, baseUri);
          }
        } else {
          source.removeAttribute('srcset');
        }
      } else {
        source.removeAttribute('srcset');
      }
      for (const attr of [...LAZY_SRC_ATTRS, ...LAZY_SRCSET_ATTRS]) {
        source.removeAttribute(attr);
      }
    }

    if (img && bestSourceUrl && isPlaceholderImageSrc(img.getAttribute('src'))) {
      const safeUrl = resolveSafeHttpUrl(bestSourceUrl, baseUri);
      if (safeUrl && (safeUrl.startsWith('https://') || safeUrl.startsWith('http://'))) {
        img.setAttribute('src', safeUrl);
      }
    }
  }

  // 1b. Sanitize every <source> element (including standalone <source> outside <picture>)
  const allSources = Array.from(root.querySelectorAll('source'));
  for (const source of allSources) {
    const rawSrcset = source.getAttribute('srcset');
    if (rawSrcset !== null) {
      const absSrcset = absolutizeSrcset(rawSrcset, baseUri);
      if (absSrcset) {
        source.setAttribute('srcset', absSrcset);
      } else {
        source.removeAttribute('srcset');
      }
    }
    const rawSrc = source.getAttribute('src');
    if (rawSrc !== null) {
      const safeSrc = resolveSafeHttpUrl(rawSrc, baseUri);
      if (safeSrc) {
        source.setAttribute('src', safeSrc);
      } else {
        source.removeAttribute('src');
      }
    }
    for (const attr of [...LAZY_SRC_ATTRS, ...LAZY_SRCSET_ATTRS]) {
      source.removeAttribute(attr);
    }
  }

  // 2. Promote lazy-loaded <img> attributes, remove blurred LQIP placeholders, absolutize URLs
  const imgs = Array.from(root.querySelectorAll('img'));
  for (const img of imgs) {
    let promoted = false;
    const currentSrc = img.getAttribute('src');

    if (isPlaceholderImageSrc(currentSrc) || isBlurredLqip(img)) {
      for (const attr of LAZY_SRC_ATTRS) {
        const candidate = img.getAttribute(attr)?.trim();
        const safeCandidate = candidate ? resolveSafeHttpUrl(candidate, baseUri) : null;
        if (safeCandidate && !isPlaceholderImageSrc(safeCandidate)) {
          img.setAttribute('src', safeCandidate);
          promoted = true;
          break;
        }
      }
    }

    for (const attr of LAZY_SRCSET_ATTRS) {
      const candidateSrcset = img.getAttribute(attr)?.trim();
      if (candidateSrcset && !img.getAttribute('srcset')) {
        const safeSrcset = absolutizeSrcset(candidateSrcset, baseUri);
        if (safeSrcset) {
          img.setAttribute('srcset', safeSrcset);
          if (isPlaceholderImageSrc(img.getAttribute('src'))) {
            const picked = pickBestSrcFromSrcset(safeSrcset, baseUri);
            if (picked && (picked.startsWith('https://') || picked.startsWith('http://'))) {
              img.setAttribute('src', picked);
              promoted = true;
            }
          }
        }
      }
    }

    // If still a blurred LQIP with no promoted real image, remove it
    if (isBlurredLqip(img) && !promoted) {
      img.remove();
      continue;
    }

    if (promoted && isBlurredLqip(img)) {
      img.removeAttribute('style');
    }

    const finalSrc = img.getAttribute('src');
    if (finalSrc) {
      const abs = resolveAbsoluteUrl(finalSrc, baseUri);
      if (abs) {
        img.setAttribute('src', abs);
      } else {
        img.remove();
        continue;
      }
    } else if (!img.getAttribute('srcset')) {
      img.remove();
      continue;
    }

    const srcset = img.getAttribute('srcset');
    if (srcset) {
      const absSrcset = absolutizeSrcset(srcset, baseUri);
      if (absSrcset) {
        img.setAttribute('srcset', absSrcset);
      } else {
        img.removeAttribute('srcset');
      }
    }

    img.removeAttribute('loading');
    for (const attr of [...LAZY_SRC_ATTRS, ...LAZY_SRCSET_ATTRS]) {
      img.removeAttribute(attr);
    }
  }
}

function absolutizeLinksAndStripBloat(root: Element, baseUri: string): void {
  const anchors = Array.from(root.querySelectorAll('a[href], area[href]'));
  for (const el of anchors) {
    const href = el.getAttribute('href');
    if (!href) continue;
    const abs = resolveAbsoluteUrl(href, baseUri);
    if (abs) {
      el.setAttribute('href', abs);
    } else {
      el.removeAttribute('href');
    }
  }

  // Strip oversized inline <svg> (> 8 KB)
  const svgs = Array.from(root.querySelectorAll('svg'));
  for (const svg of svgs) {
    if (utf8ByteLength(svg.outerHTML) > MAX_INLINE_SVG_BYTES) {
      svg.remove();
    }
  }

  // Strip huge data: URIs anywhere in src/href/poster attributes
  const mediaWithData = Array.from(root.querySelectorAll('[src^="data:"], [href^="data:"], [poster^="data:"]'));
  for (const el of mediaWithData) {
    for (const attr of ['src', 'href', 'poster']) {
      const val = el.getAttribute(attr);
      if (val && val.startsWith('data:') && utf8ByteLength(val) > MAX_DATA_URI_BYTES) {
        el.removeAttribute(attr);
      }
    }
  }
}

function getPurifier(doc: Document): { sanitize: (dirty: string, cfg?: Record<string, unknown>) => string } {
  const maybeSingleton = createDOMPurify as unknown as {
    sanitize?: (dirty: string, cfg?: Record<string, unknown>) => string;
  };
  if (typeof maybeSingleton.sanitize === 'function') {
    return maybeSingleton as { sanitize: (dirty: string, cfg?: Record<string, unknown>) => string };
  }
  const win = doc.defaultView ?? globalThis.window;
  return (createDOMPurify as unknown as (w: Window) => { sanitize: (dirty: string, cfg?: Record<string, unknown>) => string })(
    win,
  );
}

function buildDocumentHtml(metadata: DomCaptureMetadata, sanitizedBodyHtml: string): string {
  const headParts: string[] = ['<meta charset="utf-8">'];
  if (metadata.title) {
    headParts.push(`<title>${escapeHtmlText(metadata.title)}</title>`);
  }
  if (metadata.canonicalUrl) {
    headParts.push(`<link rel="canonical" href="${escapeHtmlAttr(metadata.canonicalUrl)}">`);
  }
  if (metadata.description) {
    headParts.push(`<meta name="description" content="${escapeHtmlAttr(metadata.description)}">`);
  }
  if (metadata.author) {
    headParts.push(`<meta name="author" content="${escapeHtmlAttr(metadata.author)}">`);
  }
  if (metadata.publishedTime) {
    headParts.push(
      `<meta property="article:published_time" content="${escapeHtmlAttr(metadata.publishedTime)}">`,
    );
  }
  if (metadata.imageUrl) {
    headParts.push(`<meta property="og:image" content="${escapeHtmlAttr(metadata.imageUrl)}">`);
  }
  return `<!DOCTYPE html><html><head>${headParts.join('')}</head><body>${sanitizedBodyHtml}</body></html>`;
}

function truncateUtf8Safely(str: string, maxBytes: number): string {
  const encoder = new TextEncoder();
  const bytes = encoder.encode(str);
  if (bytes.byteLength <= maxBytes) return str;
  const decoder = new TextDecoder('utf-8', { fatal: false });
  // Slice byte array cleanly; decoder drops trailing incomplete multi-byte sequence
  const sliced = decoder.decode(bytes.subarray(0, maxBytes)).replace(/\uFFFD+$/, '');
  // Avoid cutting right inside an open HTML tag
  const lastOpen = sliced.lastIndexOf('<');
  const lastClose = sliced.lastIndexOf('>');
  if (lastOpen > lastClose) {
    return sliced.slice(0, lastOpen);
  }
  return sliced;
}

/**
 * Capture and sanitize an authorized DOM snapshot without mutating the live page.
 * Guarantees DOMPurify sanitization and strict <= 2 MB UTF-8 budget.
 */
export function captureSanitizedDom(
  doc: Document,
  options?: { maxBytes?: number },
): DomCaptureResult {
  const maxBytes = options?.maxBytes ?? DOM_MAX_UTF8_BYTES;
  const win = doc.defaultView;
  const metadata = extractSpaMetadata(doc);
  const targetDoc = doc.implementation.createHTMLDocument('');

  const sourceBody = doc.body ?? doc.documentElement;
  const clonedBody = sourceBody
    ? (cloneNodeTree(sourceBody, targetDoc, win, 0) as Element | null)
    : targetDoc.createElement('body');

  const workContainer = targetDoc.createElement('div');
  if (clonedBody) {
    while (clonedBody.firstChild) {
      workContainer.appendChild(clonedBody.firstChild);
    }
  }

  promoteNoscriptImages(workContainer, targetDoc, win);
  processImagesAndMedia(workContainer, metadata.baseUri);
  absolutizeLinksAndStripBloat(workContainer, metadata.baseUri);

  const purifier = getPurifier(doc);
  const sanitizeConfig = {
    FORBID_TAGS: ['script', 'style', 'iframe', 'form', 'object', 'embed', 'applet', 'base', 'meta', 'link', 'noscript'],
    FORBID_ATTR: ['onerror', 'onload', 'onclick', 'onmouseover', 'onfocus', 'onblur', 'style'],
    ALLOW_DATA_ATTR: false,
  };

  let sanitizedBody = purifier.sanitize(workContainer.innerHTML, sanitizeConfig);
  let html = buildDocumentHtml(metadata, sanitizedBody);
  let truncated = false;

  // Stage 1 budget trim: drop outer chrome (<nav>, <footer>, <aside>) if over budget
  if (utf8ByteLength(html) > maxBytes) {
    for (const sel of ['nav', 'footer', 'aside']) {
      for (const node of Array.from(workContainer.querySelectorAll(sel))) {
        if (!node.closest('article')) {
          node.remove();
        }
      }
    }
    sanitizedBody = purifier.sanitize(workContainer.innerHTML, sanitizeConfig);
    html = buildDocumentHtml(metadata, sanitizedBody);
  }

  // Stage 2 budget trim: remove all remaining inline SVGs and data URIs
  if (utf8ByteLength(html) > maxBytes) {
    for (const svg of Array.from(workContainer.querySelectorAll('svg'))) {
      svg.remove();
    }
    for (const img of Array.from(workContainer.querySelectorAll('img[src^="data:"]'))) {
      img.remove();
    }
    sanitizedBody = purifier.sanitize(workContainer.innerHTML, sanitizeConfig);
    html = buildDocumentHtml(metadata, sanitizedBody);
  }

  // Stage 3 hard UTF-8 cap: guarantee strict <= maxBytes
  if (utf8ByteLength(html) > maxBytes) {
    truncated = true;
    const overhead = utf8ByteLength(buildDocumentHtml(metadata, ''));
    const bodyBudget = Math.max(0, maxBytes - overhead - 32);
    const trimmedBody = truncateUtf8Safely(sanitizedBody, bodyBudget);
    sanitizedBody = purifier.sanitize(trimmedBody, sanitizeConfig);
    html = buildDocumentHtml(metadata, sanitizedBody);
    if (utf8ByteLength(html) > maxBytes) {
      html = truncateUtf8Safely(html, maxBytes);
    }
  }

  return {
    html,
    byteLength: utf8ByteLength(html),
    truncated,
    metadata,
  };
}
