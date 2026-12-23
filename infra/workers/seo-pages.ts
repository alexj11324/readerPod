// Registry and router for first-party SEO & AEO editorial pages served at https://getreaderpod.app.

import type { SeoPageEntry } from "./seo-types";
import { normalizeCanonicalPath, renderSeoPage } from "./seo-page-layout";

// Register EN_SEO_PAGES (from ./seo-pages-en) and ZH_SEO_PAGES (from ./seo-pages-zh)
// here when integrating the parallel content branches.
export const ALL_SEO_PAGES: readonly SeoPageEntry[] = [];

export function normalizeSeoPath(pathname: string): string {
  return normalizeCanonicalPath(pathname);
}

export function findSeoPage(
  pathname: string,
  pages: readonly SeoPageEntry[] = ALL_SEO_PAGES
): SeoPageEntry | undefined {
  const normalized = normalizeSeoPath(pathname);
  return pages.find((page) => normalizeSeoPath(page.path) === normalized);
}

export function handleSeoContentRoute(
  pathname: string,
  pages: readonly SeoPageEntry[] = ALL_SEO_PAGES
): Response | null {
  const entry = findSeoPage(pathname, pages);
  if (!entry) return null;
  return renderSeoPage(entry, pages);
}
