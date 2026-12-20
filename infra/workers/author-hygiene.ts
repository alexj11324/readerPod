/**
 * Signal-driven Author `display_name`, `source_name`, and `bio` hygiene helpers.
 *
 * Strictly zero hardcoded domains, publication names, or publisher whitelists
 * (AGENTS.md D9). All rules derive from structural CMS/title signals, normalized
 * domain stems, page/feed metadata hints, and article bibliography comparison.
 */

export interface AuthorBioArticleLike {
  title?: string | null;
  summary?: string | null;
}

export interface SanitizeAuthorBioOptions {
  authorName?: string | null;
  domain?: string | null;
  siteNameHint?: string | null;
}

/**
 * Spaced editorial title separators ONLY for dash/bullet tokens so hyphenated
 * personal names (`Anne-Marie Slaughter`, `Ta-Nehisi Coates`, `Ocasio-Cortez`)
 * are NEVER split. Pipe (`|`) and double-colon (`::`) never occur inside natural
 * person names and match with optional spacing.
 */
const EDITORIAL_SEPARATOR_SCAN_RE =
  /(\s+[\u2013\u2014\u2015\u2022\u00b7-]\s+|\s*(?:\||::)\s*)/g;

const TWO_PART_PUBLIC_SUFFIX_SLDS = new Set([
  "co",
  "com",
  "org",
  "net",
  "gov",
  "edu",
  "ac",
  "ne",
  "or",
  "go",
  "gr",
  "ed",
]);

const GENERIC_SUBDOMAIN_LABELS = new Set([
  "www",
  "m",
  "mobile",
  "amp",
  "cdn",
  "app",
  "api",
  "rss",
  "feed",
  "feeds",
  "blog",
  "news",
  "mail",
]);

const GENERIC_CMS_ARCHIVE_CORE_TOKENS = new Set([
  "archive",
  "archives",
  "author",
  "authors",
  "post",
  "posts",
  "article",
  "articles",
  "essay",
  "essays",
  "contributor",
  "contributors",
  "staff",
  "writer",
  "writers",
  "column",
  "columns",
  "columnist",
  "columnists",
  "story",
  "stories",
  "piece",
  "pieces",
  "work",
  "works",
  "writing",
  "writings",
  "blog",
  "blogs",
  "profile",
  "profiles",
  "bio",
  "biography",
  "feed",
  "rss",
  "journalist",
  "reporter",
  "correspondent",
]);

const GENERIC_CMS_ARCHIVE_MODIFIER_TOKENS = new Set([
  "all",
  "latest",
  "recent",
  "more",
  "from",
  "by",
  "for",
  "at",
  "of",
  "the",
  "and",
  "on",
  "in",
  "page",
  "p",
  "news",
  "opinion",
  "opinions",
  "editorial",
  "editorials",
  "featured",
  "index",
  "list",
  "full",
]);

const GENERIC_PUBLICATION_MODIFIER_TOKENS = new Set([
  "the",
  "a",
  "an",
  "of",
  "and",
  "for",
  "in",
  "on",
  "at",
  "by",
  "mag",
  "magazine",
  "journal",
  "review",
  "press",
  "media",
  "news",
  "online",
  "digital",
  "daily",
  "weekly",
  "monthly",
  "quarterly",
  "times",
  "post",
  "chronicle",
  "gazette",
  "herald",
  "tribune",
  "observer",
  "dispatch",
  "monitor",
  "digest",
  "report",
  "blog",
  "newsletter",
  "podcast",
  "radio",
  "tv",
  "books",
  "editorial",
  "com",
  "org",
  "net",
  "io",
  "co",
  "uk",
  "us",
  "app",
  "site",
]);

const DOMAIN_TRAILING_MEDIA_SUFFIXES = [
  "magazine",
  "journal",
  "review",
  "weekly",
  "monthly",
  "online",
  "digital",
  "media",
  "press",
  "daily",
  "times",
  "news",
  "post",
  "blog",
  "mag",
  "hq",
];

const OPENING_QUOTE_RE = /^["\u201c\u2018'\u00ab]/;
const CLOSING_QUOTE_OR_ELLIPSIS_RE =
  /(?:["\u201d\u2019'\u00bb]|\.{3}|\u2026|\[\s*(?:\.{3}|\u2026)\s*\])\s*$/;

const AUTHOR_AT_SUFFIX_RE = /^(.+?),\s*author\s+at\s+(.+)$/i;

const FEED_AUTHOR_PREFIX_RE =
  /^(?:author|posts\s+by|articles\s+by|stories\s+by|essays\s+by|archives?\s+(?:for|of)|written\s+by)\s*:?\s*/i;

const BIO_SUBSTRING_MIN_LEN = 36;
const BIO_JACCARD_THRESHOLD = 0.65;
const BIO_JACCARD_MIN_SHARED_TOKENS = 5;
const BIO_CONTENT_TOKEN_MIN_LEN = 3;

interface SplitSegment {
  text: string;
  sepBefore: string;
}

function splitPreservingSeparators(value: string): SplitSegment[] {
  const segments: SplitSegment[] = [];
  EDITORIAL_SEPARATOR_SCAN_RE.lastIndex = 0;
  let lastIndex = 0;
  let pendingSep = "";
  let match: RegExpExecArray | null;
  while ((match = EDITORIAL_SEPARATOR_SCAN_RE.exec(value)) !== null) {
    const part = value.slice(lastIndex, match.index).trim();
    segments.push({ text: part, sepBefore: pendingSep });
    pendingSep = match[0];
    lastIndex = match.index + match[0].length;
  }
  segments.push({ text: value.slice(lastIndex).trim(), sepBefore: pendingSep });
  return segments.filter((seg) => seg.text.length > 0);
}

function joinPreservingSeparators(segments: ReadonlyArray<SplitSegment>): string {
  if (segments.length === 0) return "";
  let out = segments[0].text;
  for (let i = 1; i < segments.length; i += 1) {
    out += `${segments[i].sepBefore}${segments[i].text}`;
  }
  return out.replace(/\s+/g, " ").trim();
}

function foldAsciiAlnumTokens(value: string): string[] {
  return value
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .split(/[^\p{L}\p{N}]+/u)
    .filter(Boolean);
}

function hasAtLeastTwoLetters(value: string): boolean {
  const letters = value.match(/\p{L}/gu);
  return Boolean(letters && letters.length >= 2);
}

function normalizeHostForStem(rawDomain: string | null | undefined): string {
  const trimmed = (rawDomain || "").trim().toLowerCase();
  if (!trimmed) return "";
  let host = trimmed;
  if (trimmed.includes("://") || trimmed.includes("/")) {
    try {
      const parsed = new URL(
        trimmed.startsWith("http://") || trimmed.startsWith("https://")
          ? trimmed
          : `https://${trimmed}`
      );
      host = parsed.hostname.toLowerCase();
    } catch {
      host = trimmed.split("/")[0] || "";
    }
  }
  return host
    .replace(/:\d+$/, "")
    .replace(/^(?:www|m|mobile)\./, "")
    .replace(/\.$/, "");
}

interface DomainStemInfo {
  host: string;
  stems: Array<{
    rawTokens: string[];
    compact: string;
    compactNoThe: string;
    strippedMediaCore: string | null;
  }>;
}

function extractDomainStemInfo(rawDomain: string | null | undefined): DomainStemInfo {
  const host = normalizeHostForStem(rawDomain);
  if (!host) return { host: "", stems: [] };

  const labels = host.split(".").filter(Boolean);
  if (labels.length === 0) return { host, stems: [] };

  let registrableLabel = labels[0];
  let subLabels: string[] = [];
  if (
    labels.length >= 3 &&
    labels[labels.length - 1].length === 2 &&
    TWO_PART_PUBLIC_SUFFIX_SLDS.has(labels[labels.length - 2])
  ) {
    registrableLabel = labels[labels.length - 3];
    subLabels = labels.slice(0, -3);
  } else if (labels.length >= 2) {
    registrableLabel = labels[labels.length - 2];
    subLabels = labels.slice(0, -2);
  }

  const candidateLabels = [
    registrableLabel,
    ...subLabels.filter((label) => label.length >= 3 && !GENERIC_SUBDOMAIN_LABELS.has(label)),
  ];

  const stems = candidateLabels
    .map((label) => {
      const rawTokens = foldAsciiAlnumTokens(label);
      const compact = rawTokens.join("");
      const compactNoThe =
        compact.startsWith("the") && compact.length >= 7 ? compact.slice(3) : compact;
      let strippedMediaCore: string | null = null;
      for (const suffix of DOMAIN_TRAILING_MEDIA_SUFFIXES) {
        if (compactNoThe.endsWith(suffix) && compactNoThe.length - suffix.length >= 4) {
          strippedMediaCore = compactNoThe.slice(0, -suffix.length);
          break;
        }
      }
      return { rawTokens, compact, compactNoThe, strippedMediaCore };
    })
    .filter((entry) => entry.compact.length >= 2);

  return { host, stems };
}

function segmentMatchesDomainStem(segment: string, stemInfo: DomainStemInfo): boolean {
  if (!stemInfo.host && stemInfo.stems.length === 0) return false;

  const hostCandidate = segment
    .trim()
    .toLowerCase()
    .replace(/^https?:\/\//, "")
    .replace(/^(?:www|m|mobile)\./, "")
    .replace(/\/+$/, "");
  if (stemInfo.host && hostCandidate === stemInfo.host) return true;

  const segTokens = foldAsciiAlnumTokens(segment);
  if (segTokens.length === 0) return false;
  const segCompact = segTokens.join("");
  const segTokensNoThe =
    segTokens[0] === "the" && segTokens.length > 1 ? segTokens.slice(1) : segTokens;
  const segCompactNoThe = segTokensNoThe.join("");

  // Also allow a trailing site segment that appends a generic archive suffix
  // (e.g. `Example Mag Archives`) by stripping trailing archive tokens first.
  const segCoreTokens = segTokensNoThe.filter(
    (token) =>
      !GENERIC_CMS_ARCHIVE_CORE_TOKENS.has(token) &&
      !GENERIC_CMS_ARCHIVE_MODIFIER_TOKENS.has(token)
  );
  const segCoreCompact = segCoreTokens.join("");

  const segCompacts = Array.from(
    new Set([segCompact, segCompactNoThe, segCoreCompact].filter((c) => c.length >= 2))
  );

  for (const stem of stemInfo.stems) {
    const stemTargets = Array.from(
      new Set(
        [stem.compact, stem.compactNoThe, stem.strippedMediaCore].filter(
          (t): t is string => Boolean(t && t.length >= 2)
        )
      )
    );

    // 1. Exact compact match (handles short 2-3 char stems like `vox.com`, `npr.org`, `ft.com`)
    for (const sc of segCompacts) {
      if (stemTargets.includes(sc)) return true;
    }

    // 2. Prefix/suffix containment on substantial stems (>= 4 chars)
    //    e.g., `example` prefix of `examplemag`, `daily` suffix of `thedaily`,
    //    `dailyexample` exact/suffix match.
    for (const sc of segCompacts) {
      for (const target of stemTargets) {
        const minLen = Math.min(sc.length, target.length);
        if (minLen < 4) continue;
        if (
          target.startsWith(sc) ||
          target.endsWith(sc) ||
          sc.startsWith(target) ||
          sc.endsWith(target)
        ) {
          return true;
        }
      }
    }

    // 3. Tokenized domain stem match:
    //    a) Multi-token hyphenated domain (e.g. `example-daily.org` vs `The Daily Example`)
    const nonStopDomainTokens = stem.rawTokens.filter(
      (tok) => tok.length >= 3 && tok !== "the"
    );
    if (
      nonStopDomainTokens.length >= 2 &&
      nonStopDomainTokens.every((tok) => segTokens.includes(tok))
    ) {
      return true;
    }

    //    b) Single core domain token paired only with generic publication/archive modifiers
    //       (e.g. `Example Mag` or `The Daily Example` on `example.com`, `Vox Media` on `vox.com`)
    for (const target of stemTargets) {
      if (target.length < 3) continue;
      if (segTokens.length <= 5 && segTokens.includes(target)) {
        const remaining = segTokens.filter((tok) => tok !== target);
        if (
          remaining.every(
            (tok) =>
              GENERIC_PUBLICATION_MODIFIER_TOKENS.has(tok) ||
              GENERIC_CMS_ARCHIVE_CORE_TOKENS.has(tok) ||
              GENERIC_CMS_ARCHIVE_MODIFIER_TOKENS.has(tok)
          )
        ) {
          return true;
        }
      }
    }
  }

  return false;
}

function segmentMatchesSiteNameHint(
  segment: string,
  siteNameHint: string | null | undefined
): boolean {
  if (!siteNameHint || !siteNameHint.trim()) return false;
  const segTokens = foldAsciiAlnumTokens(segment);
  const hintTokens = foldAsciiAlnumTokens(siteNameHint);
  if (segTokens.length === 0 || hintTokens.length === 0) return false;

  const segCompact = segTokens.join("");
  const hintCompact = hintTokens.join("");
  const segNoThe = (segTokens[0] === "the" && segTokens.length > 1 ? segTokens.slice(1) : segTokens).join("");
  const hintNoThe = (hintTokens[0] === "the" && hintTokens.length > 1 ? hintTokens.slice(1) : hintTokens).join("");

  if (segCompact === hintCompact || segNoThe === hintNoThe) return true;

  const minLen = Math.min(segNoThe.length, hintNoThe.length);
  if (
    minLen >= 4 &&
    (hintNoThe.startsWith(segNoThe) ||
      hintNoThe.endsWith(segNoThe) ||
      segNoThe.startsWith(hintNoThe) ||
      segNoThe.endsWith(hintNoThe))
  ) {
    return true;
  }

  const segCore = segTokens.filter((t) => !GENERIC_PUBLICATION_MODIFIER_TOKENS.has(t));
  const hintCore = hintTokens.filter((t) => !GENERIC_PUBLICATION_MODIFIER_TOKENS.has(t));
  if (
    segCore.length > 0 &&
    hintCore.length > 0 &&
    segCore.length === hintCore.length &&
    segCore.every((t, idx) => t === hintCore[idx]) &&
    segCore.some((t) => t.length >= 3)
  ) {
    return true;
  }

  return false;
}

function segmentIsGenericArchiveSuffix(
  segment: string,
  prefixTokens?: ReadonlySet<string>
): boolean {
  const tokens = foldAsciiAlnumTokens(segment);
  if (tokens.length === 0) return false;

  // Pagination suffix such as `Page 2` or `Page 2 of 5`
  if (
    tokens[0] === "page" &&
    tokens.some((tok) => /^\d+$/.test(tok)) &&
    tokens.every((tok) => tok === "page" || tok === "of" || /^\d+$/.test(tok))
  ) {
    return true;
  }

  let hasCoreArchiveToken = false;
  for (const tok of tokens) {
    if (GENERIC_CMS_ARCHIVE_CORE_TOKENS.has(tok)) {
      hasCoreArchiveToken = true;
      continue;
    }
    if (GENERIC_CMS_ARCHIVE_MODIFIER_TOKENS.has(tok) || /^\d+$/.test(tok)) {
      continue;
    }
    if (prefixTokens && prefixTokens.has(tok)) {
      continue;
    }
    return false;
  }
  return hasCoreArchiveToken;
}

/**
 * Signal-driven sanitization of an author's `display_name`.
 *
 * Strips trailing CMS/editorial site suffixes (`<Author> – <Site>`, `<Author> | <Site>`,
 * `<Author> — <Site>`, `<Author> - Archives`, `<Author>, Author at <Site>`) ONLY when
 * separated by spaced editorial separators (or `|`/`::` / `, Author at `) and corroborated
 * by the normalized domain stem, `siteNameHint`, or generic CMS archive suffix tokens.
 *
 * Preserves hyphenated personal names (`Anne-Marie Slaughter`, `Ta-Nehisi Coates`, etc.).
 */
export function sanitizeAuthorDisplayName(
  rawName: string | null | undefined,
  domain?: string | null,
  siteNameHint?: string | null
): string {
  if (typeof rawName !== "string") return "";
  let collapsed = rawName.replace(/\s+/g, " ").trim();
  if (!collapsed) return "";

  const stemInfo = extractDomainStemInfo(domain);

  // WordPress Yoast-style `<Name>, Author at <Publication>`
  const authorAtMatch = AUTHOR_AT_SUFFIX_RE.exec(collapsed);
  if (authorAtMatch) {
    const left = authorAtMatch[1].trim();
    const right = authorAtMatch[2].trim();
    if (hasAtLeastTwoLetters(left) && right.length >= 2) {
      collapsed = left;
    }
  }

  const segments = splitPreservingSeparators(collapsed);
  if (segments.length <= 1) return collapsed;

  while (segments.length > 1) {
    const trailing = segments[segments.length - 1].text;
    const prefixText = joinPreservingSeparators(segments.slice(0, -1));
    if (!hasAtLeastTwoLetters(prefixText)) break;
    const prefixTokens = new Set(foldAsciiAlnumTokens(prefixText));

    const isPollutedSuffix =
      segmentMatchesDomainStem(trailing, stemInfo) ||
      segmentMatchesSiteNameHint(trailing, siteNameHint) ||
      segmentIsGenericArchiveSuffix(trailing, prefixTokens);

    if (!isPollutedSuffix) break;
    segments.pop();
  }

  return joinPreservingSeparators(segments) || collapsed;
}

/**
 * Cleans an author-scoped feed's `source_name` when CMS/RSS `<channel><title>` produces
 * `<AuthorName> – <SiteName>` (or `<SiteName> – <AuthorName>` / `<AuthorName>, Author at <SiteName>`),
 * keeping the clean publication name (e.g. `Example Mag`) instead of repeating the author's name.
 *
 * Returns `null` if the input was empty or reduced to nothing after stripping the author &
 * generic archive tokens (allowing the caller to fall back to `source_domain`).
 */
export function sanitizeAuthorFeedSourceName(
  rawSourceName: string | null | undefined,
  authorName?: string | null,
  domain?: string | null
): string | null {
  if (typeof rawSourceName !== "string") return null;
  const collapsed = rawSourceName.replace(/\s+/g, " ").trim();
  if (!collapsed) return null;

  const cleanAuthor = sanitizeAuthorDisplayName(authorName, domain);
  const authorTokens = foldAsciiAlnumTokens(cleanAuthor);
  const authorKey = authorTokens.join(" ");
  if (!authorKey) return collapsed;

  // Handle `<AuthorName>, Author at <SiteName>`
  const authorAtMatch = AUTHOR_AT_SUFFIX_RE.exec(collapsed);
  if (authorAtMatch) {
    const leftKey = foldAsciiAlnumTokens(authorAtMatch[1]).join(" ");
    const right = authorAtMatch[2].trim();
    if (leftKey === authorKey && right.length >= 2) {
      return right;
    }
  }

  const segments = splitPreservingSeparators(collapsed);
  if (segments.length <= 1) return collapsed;

  const segmentMatchesAuthor = (segText: string): boolean => {
    const stripped = segText.replace(FEED_AUTHOR_PREFIX_RE, "").trim();
    const segKey = foldAsciiAlnumTokens(stripped).join(" ");
    return Boolean(segKey && segKey === authorKey);
  };

  let matchedAuthorSegment = false;
  let start = 0;
  let end = segments.length;

  if (segmentMatchesAuthor(segments[0].text)) {
    matchedAuthorSegment = true;
    start = 1;
  } else if (segmentMatchesAuthor(segments[segments.length - 1].text)) {
    matchedAuthorSegment = true;
    end = segments.length - 1;
  }

  if (!matchedAuthorSegment) return collapsed;

  const remaining = segments.slice(start, end);
  const authorTokenSet = new Set(authorTokens);
  // Strip any generic archive-only segments adjacent to the author segment
  while (
    remaining.length > 0 &&
    segmentIsGenericArchiveSuffix(remaining[0].text, authorTokenSet)
  ) {
    remaining.shift();
  }
  while (
    remaining.length > 0 &&
    segmentIsGenericArchiveSuffix(remaining[remaining.length - 1].text, authorTokenSet)
  ) {
    remaining.pop();
  }

  if (remaining.length === 0) return null;
  const cleaned = joinPreservingSeparators(remaining);
  return cleaned || null;
}

/**
 * Normalizes text for article/bio deduplication:
 * NFKC, curly-quote folding, whitespace collapse, and lowercase.
 */
export function normalizeTextForBioComparison(text: string): string {
  return text
    .normalize("NFKC")
    .replace(/[\u2018\u2019\u201a\u201b\u2032]/g, "'")
    .replace(/[\u201c\u201d\u201e\u201f\u2033\u00ab\u00bb]/g, '"')
    .replace(/\s+/g, " ")
    .trim()
    .toLowerCase();
}

function stripOuterQuotesAndEllipsis(normalized: string): string {
  return normalized
    .replace(/^["']+/, "")
    .replace(/(?:\[\s*\.{3}\s*\]|\.{3})+["']*$/g, "")
    .replace(/["']+$/, "")
    .trim();
}

function extractBioContentTokens(normalized: string): Set<string> {
  const tokens = normalized
    .replace(/['’]/g, "")
    .split(/[^\p{L}\p{N}]+/u)
    .filter((tok) => tok.length >= BIO_CONTENT_TOKEN_MIN_LEN);
  return new Set(tokens);
}

/**
 * Exact O(len(a)/block * occurrences) check for whether strings `a` and `b`
 * share ANY contiguous substring of length >= `minLen` (default 36).
 *
 * Pigeonhole proof: every interval of length >= 2*B in `a` contains at least one
 * complete aligned block `[k*B, (k+1)*B)`. Expanding left & right around every
 * occurrence of every aligned block in `b` is both sound and complete.
 */
function hasSharedSubstring(a: string, b: string, minLen = BIO_SUBSTRING_MIN_LEN): boolean {
  if (a.length < minLen || b.length < minLen) return false;
  const blockSize = Math.max(1, Math.floor(minLen / 2));
  for (let pos = 0; pos + blockSize <= a.length; pos += blockSize) {
    const block = a.slice(pos, pos + blockSize);
    let searchFrom = 0;
    while (searchFrom <= b.length - blockSize) {
      const idx = b.indexOf(block, searchFrom);
      if (idx === -1) break;

      let leftA = pos;
      let leftB = idx;
      while (leftA > 0 && leftB > 0 && a.charCodeAt(leftA - 1) === b.charCodeAt(leftB - 1)) {
        leftA -= 1;
        leftB -= 1;
      }

      let rightA = pos + blockSize;
      let rightB = idx + blockSize;
      while (
        rightA < a.length &&
        rightB < b.length &&
        a.charCodeAt(rightA) === b.charCodeAt(rightB)
      ) {
        rightA += 1;
        rightB += 1;
      }

      if (rightA - leftA >= minLen) return true;
      searchFrom = idx + 1;
    }
  }
  return false;
}

/**
 * Detects pulled story/dialogue quotes mistakenly scraped into author `bio`
 * (e.g. `"The irony of it was almost too much: ..."`). Real author bios never
 * start as quoted multi-word prose ending in a closing quote or ellipsis.
 */
export function isPulledQuoteBio(rawBio: string | null | undefined): boolean {
  if (typeof rawBio !== "string") return false;
  const trimmed = rawBio.replace(/\s+/g, " ").trim();
  if (!trimmed) return false;
  if (!OPENING_QUOTE_RE.test(trimmed)) return false;
  if (!CLOSING_QUOTE_OR_ELLIPSIS_RE.test(trimmed)) return false;

  const innerWords = trimmed
    .replace(/^["\u201c\u2018'\u00ab]+/, "")
    .replace(/(?:\[\s*(?:\.{3}|\u2026)\s*\]|\.{3}|\u2026|["\u201d\u2019'\u00bb])+$/g, "")
    .trim()
    .split(/\s+/)
    .filter((word) => /[\p{L}\p{N}]/u.test(word));

  return innerWords.length >= 3;
}

function tokenJaccardSimilarity(a: ReadonlySet<string>, b: ReadonlySet<string>): {
  shared: number;
  jaccard: number;
} {
  if (a.size === 0 || b.size === 0) return { shared: 0, jaccard: 0 };
  const [smaller, larger] = a.size <= b.size ? [a, b] : [b, a];
  let shared = 0;
  for (const tok of smaller) {
    if (larger.has(tok)) shared += 1;
  }
  const union = a.size + b.size - shared;
  return { shared, jaccard: union > 0 ? shared / union : 0 };
}

/**
 * Signal-driven validation of a candidate author `bio` against extracted/persisted articles.
 *
 * Rejects (returns `null`) when:
 * 1. `bio` equals, is a prefix/suffix of, or shares a >= 36-char normalized substring
 *    with ANY article's `summary` or `title`;
 * 2. `bio` has >= 0.65 token Jaccard similarity (on content tokens >= 3 chars, requiring
 *    >= 5 shared tokens) with ANY article's `summary`;
 * 3. `bio` is a pulled story/dialogue quote starting with a quote mark and ending with a
 *    closing quote or ellipsis;
 * 4. `bio` is obvious CMS archive boilerplate or just the author's bare name/title.
 */
export function sanitizeVerifiedAuthorBio(
  rawBio: string | null | undefined,
  articles: ReadonlyArray<AuthorBioArticleLike> | null | undefined,
  options?: SanitizeAuthorBioOptions
): string | null {
  if (typeof rawBio !== "string") return null;
  const trimmed = rawBio.replace(/\s+/g, " ").trim();
  if (!trimmed) return null;

  // Rule 3: pulled story/dialogue quote
  if (isPulledQuoteBio(trimmed)) return null;

  const bioNorm = normalizeTextForBioComparison(trimmed);
  if (!bioNorm) return null;

  // Reject bare author name or `<Author> – <Site>` title stuffed into bio
  if (options?.authorName) {
    const cleanAuthor = sanitizeAuthorDisplayName(
      options.authorName,
      options.domain,
      options.siteNameHint
    );
    const authorNorm = normalizeTextForBioComparison(cleanAuthor || options.authorName);
    if (authorNorm) {
      if (bioNorm === authorNorm) return null;
      const sanitizedAsTitle = sanitizeAuthorDisplayName(
        trimmed,
        options.domain,
        options.siteNameHint
      );
      if (
        sanitizedAsTitle !== trimmed &&
        normalizeTextForBioComparison(sanitizedAsTitle) === authorNorm
      ) {
        return null;
      }
    }
  }

  const bioStripped = stripOuterQuotesAndEllipsis(bioNorm);
  const bioTokens = extractBioContentTokens(bioNorm);

  if (Array.isArray(articles) && articles.length > 0) {
    for (const article of articles) {
      if (!article) continue;

      if (typeof article.summary === "string" && article.summary.trim()) {
        const sumNorm = normalizeTextForBioComparison(article.summary);
        if (sumNorm) {
          const sumStripped = stripOuterQuotesAndEllipsis(sumNorm);

          // Rule 1a: Exact match against article summary
          if (
            bioNorm === sumNorm ||
            (bioStripped.length >= 8 && bioStripped === sumStripped)
          ) {
            return null;
          }

          // Rule 1b: Prefix / suffix match against article summary
          if (
            bioStripped.length >= 16 &&
            (sumNorm.startsWith(bioStripped) ||
              sumNorm.endsWith(bioStripped) ||
              sumStripped.startsWith(bioStripped) ||
              sumStripped.endsWith(bioStripped))
          ) {
            return null;
          }
          if (
            sumStripped.length >= 16 &&
            (sumStripped.length >= 24 || sumStripped.length >= bioStripped.length * 0.6) &&
            (bioNorm.startsWith(sumStripped) ||
              bioNorm.endsWith(sumStripped) ||
              bioStripped.startsWith(sumStripped) ||
              bioStripped.endsWith(sumStripped))
          ) {
            return null;
          }

          // Rule 1c: Shared >= 36-char normalized substring
          if (
            hasSharedSubstring(bioNorm, sumNorm, BIO_SUBSTRING_MIN_LEN) ||
            hasSharedSubstring(bioStripped, sumStripped, BIO_SUBSTRING_MIN_LEN)
          ) {
            return null;
          }

          // Rule 2: Token Jaccard similarity >= 0.65 (tokens >= 3 chars, >= 5 shared)
          const sumTokens = extractBioContentTokens(sumNorm);
          const { shared, jaccard } = tokenJaccardSimilarity(bioTokens, sumTokens);
          if (
            shared >= BIO_JACCARD_MIN_SHARED_TOKENS &&
            jaccard >= BIO_JACCARD_THRESHOLD
          ) {
            return null;
          }
        }
      }

      if (typeof article.title === "string" && article.title.trim()) {
        const titleNorm = normalizeTextForBioComparison(article.title);
        if (titleNorm) {
          const titleStripped = stripOuterQuotesAndEllipsis(titleNorm);

          // Rule 1a: Exact match against article title
          if (
            bioNorm === titleNorm ||
            (bioStripped.length >= 8 && bioStripped === titleStripped)
          ) {
            return null;
          }

          // Rule 1b: Bio is prefix/suffix of article title
          if (
            bioStripped.length >= 16 &&
            (titleNorm.startsWith(bioStripped) ||
              titleNorm.endsWith(bioStripped) ||
              titleStripped.startsWith(bioStripped) ||
              titleStripped.endsWith(bioStripped))
          ) {
            return null;
          }

          // Rule 1b (reverse): Substantial article title is prefix/suffix of bio
          // Guarded so short topic titles (e.g. "History and Science") never trigger on real bios.
          if (
            (titleStripped.length >= BIO_SUBSTRING_MIN_LEN ||
              (titleStripped.length >= 16 && titleStripped.length >= bioStripped.length * 0.7)) &&
            (bioNorm.startsWith(titleStripped) ||
              bioNorm.endsWith(titleStripped) ||
              bioStripped.startsWith(titleStripped) ||
              bioStripped.endsWith(titleStripped))
          ) {
            return null;
          }

          // Rule 1c: Shared >= 36-char normalized substring with article title
          if (
            hasSharedSubstring(bioNorm, titleNorm, BIO_SUBSTRING_MIN_LEN) ||
            hasSharedSubstring(bioStripped, titleStripped, BIO_SUBSTRING_MIN_LEN)
          ) {
            return null;
          }
        }
      }
    }
  }

  return trimmed;
}
