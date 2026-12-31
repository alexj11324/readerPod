interface SiteConfig {
  name: string;
  appStoreUrl: string;
  description: string;
  // URL(s) of an existing sitemap to mirror at /sitemap.xml with hosts
  // rewritten to this site's domain. Empty to disable.
  sourceSitemapUrl: string | string[];
  /**
   * The public address visitors and search engines see. getreaderpod.app stays
   * on the owner's own Cloudflare Worker (it also serves the app's /v1 API),
   * and the Worker serves the versioned marketing assets from its exact manifest.
   * Canonical, Open Graph, sitemap and robots URLs use this public value.
   */
  publicSiteUrl: string;
  /** Contact addresses from the original getreaderpod.app site. */
  emails: {
    founder: string;
    support: string;
    legal: string;
  };
}

export const SITE_CONFIG: SiteConfig = {
  name: "ReaderPod",
  appStoreUrl: "https://apps.apple.com/us/app/readerpod/id6844244508",
  description:
    "ReaderPod brings personalized article recommendations, your favorite writers and saved stories together in a beautifully designed reading app for iPhone and iPad.",
  sourceSitemapUrl: "",
  publicSiteUrl: "https://getreaderpod.app",
  emails: {
    founder: "founder@getreaderpod.app",
    support: "support@getreaderpod.app",
    legal: "legal@getreaderpod.app",
  },
};
