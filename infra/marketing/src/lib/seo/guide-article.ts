import type { Article, WithContext } from "schema-dts";
import { SITE_CONFIG } from "@/site-config";

export function guideArticle(headline: string, path: string): WithContext<Article> {
  const url = new URL(path, SITE_CONFIG.publicSiteUrl).href;
  const publisher = { "@type": "Organization" as const, name: SITE_CONFIG.name, url: SITE_CONFIG.publicSiteUrl };
  return {
    "@context": "https://schema.org",
    "@type": "Article",
    headline,
    url,
    mainEntityOfPage: url,
    inLanguage: "en",
    image: new URL("/readerpod-share.jpg", SITE_CONFIG.publicSiteUrl).href,
    author: publisher,
    publisher,
  };
}
