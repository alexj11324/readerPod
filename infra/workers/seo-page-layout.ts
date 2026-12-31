// Canonical SEO metadata and JSON-LD only; production layout lives in infra/marketing for getreaderpod.app SEO & AEO pages.

import type { SeoPageEntry } from "./seo-types";

export const SEO_SITE_ORIGIN = "https://getreaderpod.app";
export const APP_STORE_URL = "https://apps.apple.com/us/app/readerpod/id6844244508";
export const PRODUCT_HUNT_URL = "https://www.producthunt.com/products/readerpod";
export const ORGANIZATION_SAME_AS: readonly string[] = [APP_STORE_URL, PRODUCT_HUNT_URL];
export const WEB_APP_URL = "https://app.getreaderpod.app";
export const SHARE_IMAGE_URL = `${SEO_SITE_ORIGIN}/readerpod-share.jpg`;
export const LOGO_IMAGE_URL = `${SEO_SITE_ORIGIN}/readerpod-icon.png`;

const ORGANIZATION_ID = `${SEO_SITE_ORIGIN}/#organization`;
const WEBSITE_ID = `${SEO_SITE_ORIGIN}/#website`;
const APP_ID = `${SEO_SITE_ORIGIN}/#app`;

export function normalizeCanonicalPath(pathname: string): string {
  const collapsed = pathname.replace(/\/{2,}/g, "/");
  if (!collapsed || collapsed === "/") return "/";
  const trimmed = collapsed.replace(/\/+$/, "");
  return trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
}

export function toCanonicalSeoUrl(pathOrUrl: string): string {
  if (/^https?:\/\//i.test(pathOrUrl)) {
    const parsed = new URL(pathOrUrl);
    if (parsed.origin === SEO_SITE_ORIGIN) {
      return `${SEO_SITE_ORIGIN}${normalizeCanonicalPath(parsed.pathname)}`;
    }
    return parsed.href;
  }
  return `${SEO_SITE_ORIGIN}${normalizeCanonicalPath(pathOrUrl)}`;
}

export function buildOrganizationSchema(): Record<string, unknown> {
  return {
    "@type": "Organization",
    "@id": ORGANIZATION_ID,
    name: "ReaderPod",
    legalName: "Aspectly Labs",
    url: SEO_SITE_ORIGIN,
    logo: LOGO_IMAGE_URL,
    sameAs: [...ORGANIZATION_SAME_AS],
  };
}

export function buildWebSiteSchema(): Record<string, unknown> {
  return {
    "@type": "WebSite",
    "@id": WEBSITE_ID,
    name: "ReaderPod",
    url: SEO_SITE_ORIGIN,
    publisher: { "@id": ORGANIZATION_ID },
    inLanguage: ["en", "zh-Hans"],
  };
}

export function buildSoftwareApplicationSchema(): Record<string, unknown> {
  return {
    "@type": "SoftwareApplication",
    "@id": APP_ID,
    name: "ReaderPod",
    applicationCategory: "NewsApplication",
    operatingSystem: "iOS, iPadOS",
    url: SEO_SITE_ORIGIN,
    downloadUrl: APP_STORE_URL,
    installUrl: APP_STORE_URL,
    image: SHARE_IMAGE_URL,
    publisher: { "@id": ORGANIZATION_ID },
    offers: [
      {
        "@type": "Offer",
        name: "ReaderPod free download",
        price: "0",
        priceCurrency: "USD",
        availability: "https://schema.org/InStock",
        url: APP_STORE_URL,
      },
    ],
  };
}

export function formatDocumentTitle(title: string): string {
  if (/readerpod/i.test(title) || title.length > 56) {
    return title;
  }
  return `${title} | ReaderPod`;
}

export function buildSeoPageJsonLd(entry: SeoPageEntry): Record<string, unknown> {
  const canonicalUrl = toCanonicalSeoUrl(entry.path);
  const fullTitle = formatDocumentTitle(entry.title);
  const breadcrumbId = `${canonicalUrl}#breadcrumb`;

  const breadcrumbNode: Record<string, unknown> = {
    "@type": "BreadcrumbList",
    "@id": breadcrumbId,
    itemListElement: entry.breadcrumbs.map((crumb, index) => ({
      "@type": "ListItem",
      position: index + 1,
      name: crumb.name,
      item: toCanonicalSeoUrl(crumb.path),
    })),
  };

  const pageNode: Record<string, unknown> =
    entry.schemaType === "Article"
      ? {
          "@type": "Article",
          "@id": `${canonicalUrl}#article`,
          headline: entry.h1,
          name: fullTitle,
          description: entry.metaDescription,
          url: canonicalUrl,
          datePublished: entry.firstPublished,
          dateModified: entry.lastModified,
          inLanguage: entry.lang,
          author: { "@id": ORGANIZATION_ID },
          publisher: { "@id": ORGANIZATION_ID },
          image: SHARE_IMAGE_URL,
          isPartOf: { "@id": WEBSITE_ID },
          mainEntityOfPage: {
            "@type": "WebPage",
            "@id": canonicalUrl,
          },
          breadcrumb: { "@id": breadcrumbId },
        }
      : {
          "@type": entry.schemaType,
          "@id": `${canonicalUrl}#webpage`,
          name: fullTitle,
          description: entry.metaDescription,
          url: canonicalUrl,
          dateModified: entry.lastModified,
          inLanguage: entry.lang,
          publisher: { "@id": ORGANIZATION_ID },
          isPartOf: { "@id": WEBSITE_ID },
          breadcrumb: { "@id": breadcrumbId },
        };

  return {
    "@context": "https://schema.org",
    "@graph": [
      buildOrganizationSchema(),
      buildWebSiteSchema(),
      breadcrumbNode,
      pageNode,
      buildSoftwareApplicationSchema(),
    ],
  };
}
