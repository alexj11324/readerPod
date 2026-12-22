export type RestrictedUrlReason =
  | 'empty'
  | 'invalid'
  | 'browser_internal'
  | 'webstore'
  | 'local_file'
  | 'pdf_viewer'
  | 'unsupported_scheme';

export type UrlCheckResult =
  | {
      allowed: true;
      normalizedUrl: string;
      hostname: string;
    }
  | {
      allowed: false;
      reason: RestrictedUrlReason;
      message: string;
    };

const CHROME_PDF_VIEWER_EXT_ID = 'mhjfbmdgcfjbbpaeojofohoefgiehjai';

const TRACKING_EXACT_PARAMS = new Set([
  'fbclid',
  'gclid',
  'dclid',
  'gbraid',
  'wbraid',
  'msclkid',
  'mc_cid',
  'mc_eid',
  'ref',
  'ref_src',
  'ref_url',
  'igshid',
  'yclid',
  'twclid',
  'mkt_tok',
  'vero_id',
  '_hsenc',
  '_hsmi',
  'oly_enc_id',
  'oly_anon_id',
  'rb_clickid',
  's_cid',
  'spm',
]);

const YOUTUBE_STRIP_PARAMS = new Set(['si', 'pp', 'feature', 'ab_channel']);

const BROWSER_INTERNAL_SCHEMES = new Set([
  'chrome:',
  'chrome-extension:',
  'chrome-search:',
  'chrome-untrusted:',
  'edge:',
  'brave:',
  'arc:',
  'about:',
  'view-source:',
  'devtools:',
]);

function isYouTubeHost(hostname: string): boolean {
  const h = hostname.toLowerCase();
  return (
    h === 'youtube.com' ||
    h === 'www.youtube.com' ||
    h === 'm.youtube.com' ||
    h === 'music.youtube.com' ||
    h === 'youtu.be'
  );
}

function isWebStoreUrl(parsed: URL): boolean {
  const host = parsed.hostname.toLowerCase();
  const path = parsed.pathname.toLowerCase();
  if (host === 'chromewebstore.google.com') return true;
  if (host === 'chrome.google.com' && path.startsWith('/webstore')) return true;
  if (host === 'microsoftedge.microsoft.com' && path.startsWith('/addons')) return true;
  return false;
}

function isPdfPath(parsed: URL): boolean {
  const path = parsed.pathname.toLowerCase();
  return path.endsWith('.pdf');
}

function isMeaningfulSpaHash(hash: string): boolean {
  if (!hash || hash === '#') return false;
  return hash.startsWith('#!/') || hash.startsWith('#/');
}

/**
 * Normalize an http(s) URL (adapted from MIT raindropio/app links.js):
 * - Lowercase protocol/hostname, strip default ports
 * - Strip utm_*, fbclid, gclid, mc_cid, mc_eid, ref, ref_src & common trackers
 * - Preserve YouTube `v=` and meaningful SPA hashes (`#!/...`, `#/...`)
 */
export function normalizeUrl(rawUrl: string): string {
  const parsed = new URL(rawUrl.trim());
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new Error(`Unsupported protocol: ${parsed.protocol}`);
  }

  parsed.hostname = parsed.hostname.toLowerCase();
  if (
    (parsed.protocol === 'http:' && parsed.port === '80') ||
    (parsed.protocol === 'https:' && parsed.port === '443')
  ) {
    parsed.port = '';
  }

  const youtube = isYouTubeHost(parsed.hostname);
  const keptParams: [string, string][] = [];

  for (const [key, value] of parsed.searchParams.entries()) {
    const lowerKey = key.toLowerCase();
    if (lowerKey.startsWith('utm_')) continue;
    if (TRACKING_EXACT_PARAMS.has(lowerKey)) continue;
    if (youtube && YOUTUBE_STRIP_PARAMS.has(lowerKey)) continue;
    keptParams.push([key, value]);
  }

  parsed.search = '';
  for (const [key, value] of keptParams) {
    parsed.searchParams.append(key, value);
  }

  if (!isMeaningfulSpaHash(parsed.hash)) {
    parsed.hash = '';
  } else {
    const qIdx = parsed.hash.indexOf('?');
    if (qIdx !== -1) {
      const hashPath = parsed.hash.slice(0, qIdx);
      const hashQuery = new URLSearchParams(parsed.hash.slice(qIdx + 1));
      const keptHashParams = new URLSearchParams();
      for (const [key, value] of hashQuery.entries()) {
        const lowerKey = key.toLowerCase();
        if (lowerKey.startsWith('utm_')) continue;
        if (TRACKING_EXACT_PARAMS.has(lowerKey)) continue;
        keptHashParams.append(key, value);
      }
      const nextQs = keptHashParams.toString();
      parsed.hash = nextQs ? `${hashPath}?${nextQs}` : hashPath;
    }
  }

  return parsed.toString();
}

/**
 * Pre-flight URL guard preventing crashes on restricted Chromium URLs.
 */
export function checkUrlRestrictions(rawUrl: string | undefined | null): UrlCheckResult {
  if (!rawUrl || !rawUrl.trim()) {
    return {
      allowed: false,
      reason: 'empty',
      message: 'No active webpage URL was detected for this tab.',
    };
  }

  const trimmed = rawUrl.trim();
  if (trimmed.toLowerCase().startsWith('view-source:')) {
    return {
      allowed: false,
      reason: 'browser_internal',
      message: 'Source view pages cannot be saved. Open the live webpage to save or highlight it.',
    };
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return {
      allowed: false,
      reason: 'invalid',
      message: 'This tab does not have a valid web address.',
    };
  }

  const protocol = parsed.protocol.toLowerCase();

  if (
    protocol === 'chrome-extension:' &&
    parsed.hostname.toLowerCase() === CHROME_PDF_VIEWER_EXT_ID
  ) {
    return {
      allowed: false,
      reason: 'pdf_viewer',
      message:
        'Browser PDF viewer tabs cannot be clipped directly. Upload DRM-free PDFs in ReaderPod.',
    };
  }

  if (protocol === 'file:') {
    return {
      allowed: false,
      reason: 'local_file',
      message: 'Local file:// pages cannot be saved directly from the browser extension.',
    };
  }

  if (BROWSER_INTERNAL_SCHEMES.has(protocol)) {
    return {
      allowed: false,
      reason: 'browser_internal',
      message: 'Browser internal pages cannot be saved or highlighted.',
    };
  }

  if (protocol !== 'http:' && protocol !== 'https:') {
    return {
      allowed: false,
      reason: 'unsupported_scheme',
      message: `Unsupported page scheme (${protocol}). Only http:// and https:// pages can be saved.`,
    };
  }

  if (isWebStoreUrl(parsed)) {
    return {
      allowed: false,
      reason: 'webstore',
      message: 'Browser extension store pages are restricted by the browser and cannot be clipped.',
    };
  }

  if (isPdfPath(parsed)) {
    return {
      allowed: false,
      reason: 'pdf_viewer',
      message:
        'Direct PDF viewer tabs cannot be clipped or highlighted in-page. Upload DRM-free PDFs in ReaderPod.',
    };
  }

  return {
    allowed: true,
    normalizedUrl: normalizeUrl(trimmed),
    hostname: parsed.hostname.toLowerCase(),
  };
}
