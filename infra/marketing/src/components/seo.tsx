import {
  SeoJson,
  type SeoJsonGraph,
  type SeoJsonNode,
  type SeoJsonSchema,
} from "@/components/seo-json";
import {
  formatPageTitle,
  resolveSiteDescription,
  resolveSiteName,
} from "@/lib/seo/site-identity";

const SCHEMA_CONTEXT = "https://schema.org" as const;

interface SEOProps {
  title: string;
  description?: string;
  canonicalUrl?: string;
  imageUrl?: string;
  imageAlt?: string;
  type?: "website" | "article";
  noindex?: boolean;
  siteName?: string;
  jsonLd?: SeoJsonSchema | SeoJsonSchema[];
  exactGraph?: Record<string, unknown>;
  absoluteTitle?: string;
  alternates?: readonly { hreflang:string; href:string }[];
  locale?: string;
  modified?: string;
}

export function SEO({
  title,
  description: rawDescription,
  canonicalUrl,
  imageUrl,
  imageAlt,
  type = "website",
  noindex = false,
  siteName,
  jsonLd, exactGraph, absoluteTitle, alternates = [], locale, modified,
}: SEOProps) {
  const fullTitle = absoluteTitle ?? formatPageTitle(title, siteName);
  const description = resolveSiteDescription(rawDescription);
  const resolvedSiteName = resolveSiteName(siteName);
  const robots = noindex ? "noindex, nofollow" : "index, follow";
  const twitterCard = imageUrl ? "summary_large_image" : "summary";

  const graph = noindex
    ? []
    : buildJsonLdGraph({
        fullTitle,
        description,
        canonicalUrl,
        imageUrl,
        type,
        siteName: resolvedSiteName,
        extras: jsonLd,
      });

  return (
    <>
      <title>{fullTitle}</title>
      {description && <meta name="description" content={description} />}
      <meta name="robots" content={robots} />
      {canonicalUrl && <link rel="canonical" href={canonicalUrl} />}
      {alternates.map(a => <link key={a.hreflang} rel="alternate" hrefLang={a.hreflang} href={a.href} />)}
      {locale && <meta property="og:locale" content={locale} />}
      {type === "article" && modified && <meta property="article:modified_time" content={modified} />}

      <meta property="og:type" content={type} />
      <meta property="og:title" content={fullTitle} />
      {resolvedSiteName && (
        <meta property="og:site_name" content={resolvedSiteName} />
      )}
      {description && <meta property="og:description" content={description} />}
      {canonicalUrl && <meta property="og:url" content={canonicalUrl} />}
      {imageUrl && <meta property="og:image" content={imageUrl} />}
      {imageAlt && <meta property="og:image:alt" content={imageAlt} />}

      <meta name="twitter:card" content={twitterCard} />
      <meta name="twitter:title" content={fullTitle} />
      {description && <meta name="twitter:description" content={description} />}
      {imageUrl && <meta name="twitter:image" content={imageUrl} />}

      {exactGraph ? <script type="application/ld+json" dangerouslySetInnerHTML={{__html:JSON.stringify(exactGraph).replaceAll("<","\\u003c")}} /> : <SeoJson schemas={graph} />}
    </>
  );
}

interface BuildGraphArgs {
  fullTitle: string;
  description?: string;
  canonicalUrl?: string;
  imageUrl?: string;
  type: "website" | "article";
  siteName?: string;
  extras?: SeoJsonSchema | SeoJsonSchema[];
}

function buildJsonLdGraph({
  fullTitle,
  description,
  canonicalUrl,
  imageUrl,
  type,
  siteName,
  extras,
}: BuildGraphArgs): SeoJsonSchema[] {
  const siteUrl = canonicalUrl ? new URL(canonicalUrl).origin : undefined;

  // Organization and WebSite only when the site has a real name: a page
  // title is not the organization's name.
  const siteNodes = siteName
    ? [
        {
          "@context": SCHEMA_CONTEXT,
          "@type": "Organization",
          name: siteName,
          ...(siteUrl && { url: siteUrl }),
        },
        {
          "@context": SCHEMA_CONTEXT,
          "@type": "WebSite",
          name: siteName,
          ...(siteUrl && { url: siteUrl }),
        },
      ]
    : [];

  const defaults = [
    ...siteNodes,
    {
      "@context": SCHEMA_CONTEXT,
      "@type": type === "article" ? "Article" : "WebPage",
      name: fullTitle,
      ...(description && { description }),
      ...(canonicalUrl && { url: canonicalUrl }),
      ...(imageUrl && { image: imageUrl }),
    },
  ];

  const extraNodes = extras ? (Array.isArray(extras) ? extras : [extras]) : [];
  const overridden = new Set(
    extraNodes.flatMap((node) =>
      isGraph(node) ? node["@graph"].map(getType) : [getType(node)],
    ),
  );

  return [
    ...defaults.filter((n) => !overridden.has(getType(n))),
    ...extraNodes,
  ];
}

function isGraph(node: SeoJsonSchema): node is SeoJsonGraph {
  return "@graph" in node;
}

function getType(node: SeoJsonNode): string | undefined {
  const type = node["@type"];
  return typeof type === "string" ? type : type?.[0];
}
