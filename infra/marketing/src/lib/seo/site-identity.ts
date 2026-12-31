// Name and description the starter ships with. They describe the starter, not
// the client's brand, so the title suffix and meta description drop them.
const PLACEHOLDER_SITE_NAMES = new Set(["ploy astro starter", "starter"]);

const EDGE_SEPARATORS = /^[\s|·•:\-–—]+|[\s|·•:\-–—]+$/g;

function trimSeparators(value: string): string {
  return value.replace(EDGE_SEPARATORS, "");
}

const PLACEHOLDER_SITE_DESCRIPTIONS = new Set([
  "a production-ready astro starter for marketing sites, built to deploy on ploy.",
]);

/** The site's real name, or `undefined` when it is empty or a placeholder. */
export function resolveSiteName(siteName?: string): string | undefined {
  const name = trimSeparators(siteName ?? "");
  if (!name || PLACEHOLDER_SITE_NAMES.has(name.toLowerCase())) return undefined;
  return name;
}

/** The site's real description, or `undefined` when empty or a placeholder. */
export function resolveSiteDescription(
  description?: string,
): string | undefined {
  const text = (description ?? "").trim().replace(/\s+/g, " ");
  if (!text || PLACEHOLDER_SITE_DESCRIPTIONS.has(text.toLowerCase())) {
    return undefined;
  }
  return text;
}

function hasWord(text: string, word: string): boolean {
  const escaped = word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(
    `(^|[^\\p{L}\\p{N}])${escaped}($|[^\\p{L}\\p{N}])`,
    "iu",
  ).test(text);
}

/**
 * `<title>` text: "Page | Site". No suffix when the site has no real name or
 * the page title already names it; no stray separators at either end.
 */
export function formatPageTitle(title: string, siteName?: string): string {
  const page = trimSeparators(title);
  const site = resolveSiteName(siteName);
  if (!site) return page;
  if (!page) return site;
  if (hasWord(page, site)) return page;
  return `${page} | ${site}`;
}
