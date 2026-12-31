// Canonical structural types for first-party SEO & AEO pages served at https://getreaderpod.app.

export interface SeoAlternateLink {
  hreflang: string;
  href: string;
}

export interface SeoBreadcrumb {
  name: string;
  path: string;
}

export interface SeoFaqItem {
  question: string;
  answer: string;
}

interface SeoPageEntryBase {
  path: string;
  lang: "en" | "zh-Hans";
  title: string;
  metaDescription: string;
  eyebrow: string;
  h1: string;
  lead: string;
  lastModified: string;
  ogType?: "website" | "article";
  breadcrumbs: readonly SeoBreadcrumb[];
  alternates: readonly SeoAlternateLink[];
  bodyHtml: string;
  quickAnswers?: readonly SeoFaqItem[];
  ctaHeading?: string;
  ctaBody?: string;
  relatedPaths?: readonly string[];
}


// Article publication is independent of subsequent substantive editorial updates.
export type SeoPageEntry = SeoPageEntryBase & (
  | { schemaType: "Article"; firstPublished: string }
  | { schemaType: "WebPage" | "CollectionPage"; firstPublished?: never }
);
