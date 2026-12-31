// First-party Edge Technical SEO & AEO endpoints for https://getreaderpod.app:
// /robots.txt, /sitemap.xml, /sitemap-index.xml, /sitemap-0.xml, /llms.txt, /llms-full.txt,
// and idempotent homepage HTML structured-data + hreflang enrichment.

import type { SeoAlternateLink, SeoPageEntry } from "./seo-types";
import {
  APP_STORE_URL,
  SEO_SITE_ORIGIN,
  WEB_APP_URL,
  buildOrganizationSchema,
  buildSoftwareApplicationSchema,
  toCanonicalSeoUrl,
} from "./seo-page-layout";
import { ALL_SEO_PAGES, normalizeSeoPath } from "./seo-pages";

const DEFAULT_LASTMOD = "2026-12-23";
const HOMEPAGE_LASTMOD = "2026-12-31"; // Visible curated-directory links added.
const LEGAL_LASTMOD = "2026-12-22";

const ALLOWED_CRAWLERS = [
  "Googlebot",
  "Bingbot",
  "Applebot",
  "OAI-SearchBot",
  "GPTBot",
  "ChatGPT-User",
  "Claude-SearchBot",
  "ClaudeBot",
  "Claude-User",
  "PerplexityBot",
  "Twitterbot",
  "facebookexternalhit",
] as const;

const HOMEPAGE_ALTERNATES: readonly SeoAlternateLink[] = [
  { hreflang: "en", href: `${SEO_SITE_ORIGIN}/` },
  { hreflang: "zh-Hans", href: `${SEO_SITE_ORIGIN}/zh` },
  { hreflang: "x-default", href: `${SEO_SITE_ORIGIN}/` },
];

const CURATED_EN_LLMS_LINKS: ReadonlyArray<{ path: string; title: string; summary: string }> = [
  {
    path: "/guides",
    title: "ReaderPod Guides and Comparisons",
    summary: "Editorial hub covering reading workflows, comparisons, and product guides.",
  },
  {
    path: "/guides/save-articles-iphone",
    title: "How to Save Articles to Read Later on iPhone and iPad",
    summary: "Save a web link from Safari or desktop and prepare imported articles for offline reading.",
  },
  {
    path: "/bilingual-reading",
    title: "Bilingual Reading on iPhone and iPad",
    summary: "Paragraph-by-paragraph translation, supported locales, and offline bilingual reading.",
  },
  {
    path: "/listen-to-articles",
    title: "Listen to Web Articles on iPhone and iPad",
    summary: "Read-along AI narration with synced text, Standard voices, and Frontier voices.",
  },
  {
    path: "/alternatives/pocket",
    title: "Best Pocket Alternative for iPhone and iPad",
    summary: "Migration guide and feature comparison after Mozilla retired Pocket.",
  },
  {
    path: "/alternatives/omnivore",
    title: "Best Omnivore Alternative for iPhone and iPad",
    summary: "RSS, newsletters, highlights, Readwise sync, and MCP OAuth workflows.",
  },
  {
    path: "/compare/readwise-reader",
    title: "ReaderPod vs Readwise Reader",
    summary: "Honest comparison of iOS native reading, bilingual translation, audio voices, and pricing.",
  },
  {
    path: "/compare/matter",
    title: "ReaderPod vs Matter",
    summary: "Side-by-side comparison of reading experience, Feeds, bilingual translation, and Folio.",
  },
  {
    path: "/guides/rss-newsletter-reader-iphone",
    title: "RSS and Newsletter Reader for iPhone and iPad",
    summary: "Follow RSS feeds in Feeds, use a personal forwarding address, or opt into read-only Gmail sync where available.",
  },
  {
    path: "/guides/ai-reading-assistant-folio",
    title: "Folio AI Reading Assistant",
    summary: "Paragraph-grounded summaries, passage Q&A inside the reader, and OAuth MCP library access.",
  },
];

const CURATED_ZH_LLMS_LINKS: ReadonlyArray<{ path: string; title: string; summary: string }> = [
  {
    path: "/zh/rss-newsletter-reader-iphone",
    title: "iPhone 与 iPad RSS 和电子报订阅指南",
    summary: "添加 RSS 来源、通过个人地址接收电子报、区分 Feeds 与 Queue，并了解免费订阅上限。",
  },
  {
    path: "/zh",
    title: "ReaderPod 中文主页",
    summary: "iPhone 与 iPad 离线阅读、双语对照、AI 语音听文章与 Folio 伴读介绍及套餐说明。",
  },
  {
    path: "/zh/save-articles-iphone",
    title: "iPhone 与 iPad 网页文章稍后阅读指南",
    summary: "通过手机分享、电脑浏览器扩展或网页版保存链接，以及如何准备离线阅读。",
  },
  {
    path: "/zh/bilingual-reading",
    title: "英文文章双语对照阅读指南",
    summary: "外刊、技术博客与 Newsletter 的逐段双语翻译、离线保存与朗读方案。",
  },
  {
    path: "/zh/listen-to-articles",
    title: "iPhone/iPad AI 听文章指南",
    summary: "原文与译文 AI 朗读、同步字幕高亮、倍速播放及 Standard 与 Frontier 语音说明。",
  },
  {
    path: "/zh/pocket-alternative",
    title: "Pocket 停服后的 iOS 替代方案对比",
    summary: "ReaderPod、Readwise Reader、Matter 与 Instapaper 的客观功能与定价对比。",
  },
];

const SEO_META_ROUTES = new Set([
  "/robots.txt",
  "/sitemap.xml",
  "/sitemap-index.xml",
  "/sitemap-0.xml",
  "/llms.txt",
  "/llms-full.txt",
]);

function escapeXml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

function escapeJsonLd(value: unknown): string {
  return JSON.stringify(value).replaceAll("<", "\\u003c");
}

export function isSeoMetaRoute(pathname: string): boolean {
  return SEO_META_ROUTES.has(normalizeSeoPath(pathname));
}

export function handleRobotsTxt(): Response {
  const sections: string[] = [
    [
      "User-agent: *",
      "Allow: /",
      "Disallow: /v1/",
      "Disallow: /admin/",
    ].join("\n"),
    ...ALLOWED_CRAWLERS.map((agent) =>
      [
        `User-agent: ${agent}`,
        "Allow: /",
        "Disallow: /v1/",
        "Disallow: /admin/",
      ].join("\n")
    ),
    `Sitemap: ${SEO_SITE_ORIGIN}/sitemap-index.xml`,
  ];

  return new Response(`${sections.join("\n\n")}\n`, {
    status: 200,
    headers: {
      "Content-Type": "text/plain; charset=utf-8",
      "Cache-Control": "public, max-age=300",
    },
  });
}

export function handleSitemapRedirect(): Response {
  return new Response(null, {
    status: 301,
    headers: {
      Location: `${SEO_SITE_ORIGIN}/sitemap-index.xml`,
      "Cache-Control": "public, max-age=300",
    },
  });
}

function resolveLatestLastmod(pages: readonly SeoPageEntry[]): string {
  let latest = DEFAULT_LASTMOD;
  for (const page of pages) {
    if (page.lastModified && page.lastModified > latest) {
      latest = page.lastModified;
    }
  }
  return latest;
}

export function handleSitemapIndex(pages: readonly SeoPageEntry[] = ALL_SEO_PAGES): Response {
  const lastmod = resolveLatestLastmod(pages);
  const xml = `<?xml version="1.0" encoding="UTF-8"?>
<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
  <sitemap>
    <loc>${SEO_SITE_ORIGIN}/sitemap-0.xml</loc>
    <lastmod>${escapeXml(lastmod)}</lastmod>
  </sitemap>
</sitemapindex>
`;
  return new Response(xml, {
    status: 200,
    headers: {
      "Content-Type": "application/xml; charset=utf-8",
      "Cache-Control": "public, max-age=300",
    },
  });
}

interface SitemapUrlRecord {
  loc: string;
  lastmod?: string;
  alternates: readonly SeoAlternateLink[];
}

export function handleSitemapUrls(pages: readonly SeoPageEntry[] = ALL_SEO_PAGES): Response {
  const byLoc = new Map<string, SitemapUrlRecord>();

  // 1. Canonical homepage with en / zh-Hans / x-default alternates
  byLoc.set(`${SEO_SITE_ORIGIN}/`, {
    loc: `${SEO_SITE_ORIGIN}/`,
    // Only a material homepage change should update this date.
    lastmod: HOMEPAGE_LASTMOD,
    alternates: HOMEPAGE_ALTERNATES,
  });

  // 2. Legal and support disclosures
  for (const legalPath of ["/privacy", "/terms", "/support"] as const) {
    const loc = `${SEO_SITE_ORIGIN}${legalPath}`;
    byLoc.set(loc, {
      loc,
      lastmod: legalPath === "/privacy" ? LEGAL_LASTMOD : "2026-12-31",
      alternates: [],
    });
  }

  // 3. All registered SEO & AEO pages (deduplicated by canonical loc)
  for (const page of pages) {
    const loc = toCanonicalSeoUrl(page.path);
    byLoc.set(loc, {
      loc,
      lastmod: page.lastModified || DEFAULT_LASTMOD,
      alternates: page.alternates.map((alt) => ({
        hreflang: alt.hreflang,
        href: toCanonicalSeoUrl(alt.href),
      })),
    });
  }

  // Deterministic ordering: homepage first, then lexicographical by loc
  const sorted = [...byLoc.values()].sort((a, b) => {
    if (a.loc === `${SEO_SITE_ORIGIN}/`) return -1;
    if (b.loc === `${SEO_SITE_ORIGIN}/`) return 1;
    return a.loc.localeCompare(b.loc);
  });

  const urlNodes = sorted
    .map((entry) => {
      const lines = [`  <url>`, `    <loc>${escapeXml(entry.loc)}</loc>`];
      if (entry.lastmod) {
        lines.push(`    <lastmod>${escapeXml(entry.lastmod)}</lastmod>`);
      }
      const seenAlt = new Set<string>();
      for (const alt of entry.alternates) {
        const key = `${alt.hreflang}|${alt.href}`;
        if (seenAlt.has(key)) continue;
        seenAlt.add(key);
        lines.push(
          `    <xhtml:link rel="alternate" hreflang="${escapeXml(alt.hreflang)}" href="${escapeXml(alt.href)}" />`
        );
      }
      lines.push(`  </url>`);
      return lines.join("\n");
    })
    .join("\n");

  const xml = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
${urlNodes}
</urlset>
`;

  return new Response(xml, {
    status: 200,
    headers: {
      "Content-Type": "application/xml; charset=utf-8",
      "Cache-Control": "public, max-age=300",
    },
  });
}

export function handleLlmsTxt(pages: readonly SeoPageEntry[] = ALL_SEO_PAGES): Response {
  const registeredByPath = new Map<string, SeoPageEntry>();
  for (const page of pages) {
    registeredByPath.set(normalizeSeoPath(page.path), page);
  }

  const enLines: string[] = [];
  const seenEn = new Set<string>();
  for (const item of CURATED_EN_LLMS_LINKS) {
    const normalized = normalizeSeoPath(item.path);
    seenEn.add(normalized);
    const registered = registeredByPath.get(normalized);
    const title = registered ? registered.title : item.title;
    const summary = registered ? registered.metaDescription : item.summary;
    enLines.push(`- [${title}](${SEO_SITE_ORIGIN}${normalized}): ${summary}`);
  }
  for (const page of pages) {
    const normalized = normalizeSeoPath(page.path);
    if (page.lang === "en" && !seenEn.has(normalized)) {
      seenEn.add(normalized);
      enLines.push(`- [${page.title}](${SEO_SITE_ORIGIN}${normalized}): ${page.metaDescription}`);
    }
  }

  const zhLines: string[] = [];
  const seenZh = new Set<string>();
  for (const item of CURATED_ZH_LLMS_LINKS) {
    const normalized = normalizeSeoPath(item.path);
    seenZh.add(normalized);
    const registered = registeredByPath.get(normalized);
    const title = registered ? registered.title : item.title;
    const summary = registered ? registered.metaDescription : item.summary;
    zhLines.push(`- [${title}](${SEO_SITE_ORIGIN}${normalized}): ${summary}`);
  }
  for (const page of pages) {
    const normalized = normalizeSeoPath(page.path);
    if (page.lang === "zh-Hans" && !seenZh.has(normalized)) {
      seenZh.add(normalized);
      zhLines.push(`- [${page.title}](${SEO_SITE_ORIGIN}${normalized}): ${page.metaDescription}`);
    }
  }

  const md = `# ReaderPod

> ReaderPod is a personal reading and knowledge library for iPhone and iPad by Aspectly Labs. Collect articles, RSS feeds, newsletters, and DRM-free PDFs to read offline, translate side-by-side, listen with natural AI voices, and think alongside Folio.

## Core Pages

- [ReaderPod Home](${SEO_SITE_ORIGIN}/): Product overview, reading workflow, and App Store download.
- [ReaderPod on the App Store](${APP_STORE_URL}): Native iOS and iPadOS app (App Store ID 6844244508).
- [ReaderPod Web App](${WEB_APP_URL}): Companion web app for saving, reading, and highlighting.
- [Privacy Policy](${SEO_SITE_ORIGIN}/privacy): Data handling, private library isolation, export, and account deletion.
- [Terms of Service](${SEO_SITE_ORIGIN}/terms): Plans, quotas, complimentary 7-day trial, and App Store or available website billing terms.
- [Support](${SEO_SITE_ORIGIN}/support): Help with saving links, forwarding newsletters, subscriptions, and connections.

## English Guides and Comparisons

${enLines.join("\n")}

## Simplified Chinese Pages

${zhLines.join("\n")}

## Machine-Readable References

- [Complete Reference (llms-full.txt)](${SEO_SITE_ORIGIN}/llms-full.txt): Full factual product specification, pricing, quotas, privacy model, and contact details.
- [Sitemap Index](${SEO_SITE_ORIGIN}/sitemap-index.xml): Canonical XML sitemap index for getreaderpod.app.
- [Robots Policy](${SEO_SITE_ORIGIN}/robots.txt): Crawler access rules for search and AI bots.
`;

  return new Response(md, {
    status: 200,
    headers: {
      "Content-Type": "text/markdown; charset=utf-8",
      "Cache-Control": "public, max-age=300",
    },
  });
}

export function handleLlmsFullTxt(pages: readonly SeoPageEntry[] = ALL_SEO_PAGES): Response {
  const md = `# ReaderPod: Complete Product Reference

> Canonical factual reference for ReaderPod (published by Aspectly Labs). Website: ${SEO_SITE_ORIGIN}. App Store ID: 6844244508.

## 1. Product Overview

- **Product Name:** ReaderPod
- **Publisher:** Aspectly Labs
- **Category:** News / Reading & Knowledge Library
- **Website:** ${SEO_SITE_ORIGIN}
- **App Store:** ${APP_STORE_URL} (App Store ID: \`6844244508\`)
- **Companion Web App:** ${WEB_APP_URL}
- **Positioning:** A personal reading and knowledge library for iPhone and iPad where curious readers collect articles, RSS feeds, newsletters, and DRM-free PDFs to read downloaded content offline, request bilingual translations and Folio answers, and use AI voices on eligible plans or trial.
- **Core Promise:** Save eligible web links into Queue, read downloaded article text offline, request paragraph-by-paragraph bilingual translation and Folio answers subject to usage allowances, and listen to AI narration with eligible paid plans or trial. Saving a link does not guarantee a complete import or confer publisher access.

## 2. Platforms and Supported Locales

- **Native Apps:** iPhone and iPad (adaptive native layouts for both screen sizes), with iOS Share Sheet integration for one-tap saving from Safari and other apps.
- **Browser & Web Companion:** Chromium browser extension (Chrome, Brave, Edge, and Arc) signed in with OAuth 2.0 + PKCE, plus the companion web app at ${WEB_APP_URL}.
- **Supported App Locales (7):** \`en\` (English), \`zh-Hans\` (Simplified Chinese), \`zh-Hant\` (Traditional Chinese), \`fr\` (French), \`ja\` (Japanese), \`es\` (Spanish), \`ko\` (Korean).

## 3. Navigation and Reading Experience

ReaderPod organizes reading into four primary tabs in order, plus two secondary destinations:

1. **Discover:** Editorial carousels recommending long-form stories based on your interests and reading history.
2. **Feeds:** RSS subscriptions and newsletters (including your personal \`@mail.getreaderpod.app\` forwarding address on Plus and Pro, and optional read-only Gmail newsletter sync where available).
3. **Queue:** Saved articles, newsletters, DRM-free PDFs, and podcast or YouTube links, with offline reading where content is downloaded and optional listening where available.
4. **Search:** Full search across the public catalog and your personal library.

Secondary destinations:
- **Notebook:** Your saved highlights, notes, and annotations.
- **Archive:** Completed reading kept searchable without crowding Queue.

Inside the reader:
- **Offline Article-First Reader:** Clean, distraction-free offline reading with customizable typeface, spacing, and page color, plus native DRM-free PDF viewing.
- **Bilingual Translation:** Paragraph-by-paragraph side-by-side translation (including English to Simplified Chinese and other language pairs). Re-opening an already-translated article does not double-count against monthly translation allowances.
- **Read-Along AI Audio:** On eligible paid plans or during an eligible trial, listen to original or translated text with synchronized highlighted captions, playback speed controls, and sleep timer. Free does not include Standard or Frontier AI voices.
- **Folio (AI Reading Assistant):** In-reader assistant named \`Folio\` for article summaries and passage-grounded Q&A anchored to the specific paragraphs and highlights you are reading.
- **Connections & Export:** Readwise highlight sync, OAuth MCP connection so you can connect your library to external AI tools, and portable library-copy requests at privacy@getreaderpod.app. On-device Markdown or JSON export is only available when enabled.

## 4. Plans, Pricing, and Quotas

U.S. App Store base pricing; the actual storefront or available website checkout shows the price and final total. Eligible new accounts receive a silent **7-day complimentary trial** on sign-in: no payment card is required, and the trial stops automatically after 7 days with no automatic charge. Paid billing begins only if you explicitly subscribe through the App Store or website checkout where available. Translation, Folio and Frontier allowances below are upper limits, subject to separate daily and monthly shared AI usage limits; entitled Standard AI voices remain available.

| Feature | Free ($0) | ReaderPod Plus ($9.99/mo or $83.99/yr) | ReaderPod Pro ($19.99/mo or $143.99/yr) |
| --- | --- | --- | --- |
| Queue, offline reader, highlights & notes, native DRM-free PDFs | Included | Included | Included |
| One-tap saving (iOS Share Sheet & Chromium browser extension) | Included | Included | Included |
| RSS feeds & Following | Up to 50 | Up to 500 | Up to 2,000 |
| Bilingual translations (per unique article) | Up to 15/month | Up to 150/month | Up to 500/month |
| Folio AI assistant queries | Up to 30/month | Up to 200/month | Up to 600/month |
| MCP access (OAuth) | 5/day | Unlimited | Unlimited |
| Standard AI voices (read-along narration) | Not included | Unlimited | Unlimited |
| Frontier AI voices | Not included | Not included | Up to 5 hours/month, subject to shared AI usage limits (automatic fallback to unlimited Standard AI voices when the Frontier allowance is reached) |
| Newsletter forwarding & optional Gmail sync | Not included | Forwarding included; Gmail sync where available | Forwarding included; Gmail sync where available |
| Discover editorial picks | Not included | Included | Included |
| 7-day complimentary trial | Separate trial for eligible new accounts | Separate trial, not a paid plan | Separate trial, not a paid plan |

## 5. Privacy, Data Isolation, and Publisher Rights

- **Three-Zone Isolation:** Public discovery metadata (Zone A), private personal libraries (Zone B), and authorized content (Zone C) are strictly isolated per user across storage, caches, and APIs. Private library items, highlights, notes, forwarded newsletters, and authorized browser captures are never exposed in public discovery or shared with other users.
- **Publisher Rights:** ReaderPod respects publisher rights and never bypasses paywalls or shares credentials.
- **No Data Sale or Cross-App Tracking:** ReaderPod does not sell personal data and does not track users across third-party apps or websites. Product analytics can be turned off in-app via Settings -> Share Usage Analytics.
- **Browser Extension Privacy:** Least-privilege, user-initiated capture only. The Chromium extension does not monitor browsing history in the background and complies with Chrome Web Store Limited Use requirements.
- **Account Deletion & Data Portability:** Users can delete their account directly inside the app via Settings -> Account -> Delete Account (fail-closed deletion that reports honestly if end-to-end deletion cannot be confirmed) and request a portable library copy at privacy@getreaderpod.app. On-device Markdown or JSON export is only available when enabled.

## 6. Practical Reading Guides

- **Save and read offline:** ${SEO_SITE_ORIGIN}/guides/save-articles-iphone explains saving links, confirming article downloads and recovering unsuccessful saves. Saving a link and obtaining the full article body are separate steps.
- **Bilingual reading:** ${SEO_SITE_ORIGIN}/bilingual-reading explains original, bilingual and translated modes; ${SEO_SITE_ORIGIN}/zh/bilingual-reading covers the Chinese reading workflow. Generate translations while connected before reading the saved translations offline.

${pages.filter(page => page.path === "/reading-lists" || page.path.startsWith("/reading-lists/")).map(page => `- **${page.title}:** ${SEO_SITE_ORIGIN}${page.path}: ${page.metaDescription}`).join("\n")}

## 7. Official Links and Contacts

- **Website:** ${SEO_SITE_ORIGIN}
- **App Store:** ${APP_STORE_URL}
- **Web App:** ${WEB_APP_URL}
- **Privacy Policy:** ${SEO_SITE_ORIGIN}/privacy
- **Terms of Service:** ${SEO_SITE_ORIGIN}/terms
- **Support:** ${SEO_SITE_ORIGIN}/support
- **General & Founder:** founder@getreaderpod.app
- **Support Email:** support@getreaderpod.app
- **Privacy Requests:** privacy@getreaderpod.app
- **Legal Inquiries:** legal@getreaderpod.app
`;

  return new Response(md, {
    status: 200,
    headers: {
      "Content-Type": "text/markdown; charset=utf-8",
      "Cache-Control": "public, max-age=300",
    },
  });
}

const HOMEPAGE_CHROME_STYLE = `<style id="readerpod-seo-chrome-style">
#readerpod-web-bar{background:var(--ploy-background-secondary,#f6f6f7);border-bottom:1px solid var(--ploy-border-primary,#e5e5e8);color:var(--ploy-text-secondary,#64646c);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","Inter",system-ui,sans-serif;font-size:13px;line-height:1.4}
#readerpod-web-bar .rp-bar-inner{max-width:65rem;margin:0 auto;padding:8px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
#readerpod-web-bar .rp-bar-lead{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
#readerpod-web-bar .rp-bar-cta{display:inline-flex;align-items:center;gap:5px;padding:4px 11px;border-radius:9999px;background:var(--ploy-button-primary-background,#18181b);color:var(--ploy-button-primary-text,#ffffff);font-size:12.5px;font-weight:600;text-decoration:none;transition:opacity 160ms ease}
#readerpod-web-bar .rp-bar-cta:hover{opacity:.86}
#readerpod-web-bar .rp-bar-links{display:flex;align-items:center;gap:16px;flex-wrap:wrap}
#readerpod-web-bar .rp-bar-links a{color:var(--ploy-text-secondary,#64646c);text-decoration:none;font-weight:500;transition:color 160ms ease}
#readerpod-web-bar .rp-bar-links a:hover{color:var(--ploy-text-primary,#18181b);text-decoration:underline;text-underline-offset:4px}
#readerpod-seo-links{background:var(--ploy-background-secondary,#f6f6f7);color:var(--ploy-text-secondary,#64646c);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","Inter",system-ui,sans-serif;padding:0 0 40px}
#readerpod-seo-links .rp-seo-inner{max-width:65rem;margin:0 auto;padding:28px 20px 0;border-top:1px solid var(--ploy-border-primary,#e5e5e8);display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:28px}
#readerpod-seo-links h2{margin:0 0 10px;font-size:12px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:var(--ploy-text-primary,#18181b)}
#readerpod-seo-links ul{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:8px}
#readerpod-seo-links a{color:var(--ploy-text-secondary,#64646c);font-size:13.5px;line-height:1.45;text-decoration:none;transition:color 160ms ease}
#readerpod-seo-links a:hover{color:var(--ploy-text-primary,#18181b);text-decoration:underline;text-underline-offset:4px}
@media (min-width:640px){#readerpod-web-bar .rp-bar-inner,#readerpod-seo-links .rp-seo-inner{padding-left:32px;padding-right:32px}}
@media (max-width:639px){#readerpod-web-bar .rp-bar-prompt{display:none}}
@media (max-width:767px){#readerpod-seo-links .rp-seo-inner{grid-template-columns:1fr;gap:20px}}
</style>`;

const HOMEPAGE_WEB_BAR_HTML = `<div id="readerpod-web-bar" role="region" aria-label="ReaderPod Web App and Guides"><div class="rp-bar-inner"><div class="rp-bar-lead"><span class="rp-bar-prompt">Reading on desktop?</span><a class="rp-bar-cta" href="${WEB_APP_URL}?rp_entry=home">Open Web App &rarr;</a></div><nav class="rp-bar-links" aria-label="Quick links"><a href="/guides">Guides</a><a href="/alternatives/pocket">Compare</a><a href="/zh" lang="zh-Hans">中文</a></nav></div></div>`;

const HOMEPAGE_SEO_DIRECTORY_HTML = `<section id="readerpod-seo-links" aria-label="Guides, comparisons and web app"><div class="rp-seo-inner"><div><h2>Guides</h2><ul><li><a href="/guides">All Guides</a></li>${ALL_SEO_PAGES.filter(page => page.path === "/reading-lists" || page.path.startsWith("/reading-lists/")).map(page => `<li><a href="${escapeXml(page.path)}">${escapeXml(page.title)}</a></li>`).join("")}<li><a href="/guides/save-articles-iphone">Save Articles to Read Later</a></li><li><a href="/guides/free-read-it-later-app-iphone">Free Read-It-Later Apps</a></li><li><a href="/bilingual-reading">Bilingual Reading</a></li><li><a href="/listen-to-articles">Listen to Articles</a></li><li><a href="/guides/rss-newsletter-reader-iphone">RSS &amp; Newsletters</a></li><li><a href="/guides/ai-reading-assistant-folio">Folio AI Assistant</a></li></ul></div><div><h2>Comparisons</h2><ul><li><a href="/alternatives/pocket">Best Pocket Alternative</a></li><li><a href="/alternatives/omnivore">Best Omnivore Alternative</a></li><li><a href="/compare/readwise-reader">ReaderPod vs Readwise Reader</a></li><li><a href="/compare/matter">ReaderPod vs Matter</a></li></ul></div><div><h2>Apps &amp; 中文</h2><ul><li><a href="${WEB_APP_URL}">Open ReaderPod Web App</a></li><li><a href="${APP_STORE_URL}">Download for iPhone &amp; iPad</a></li><li><a href="/zh" lang="zh-Hans">ReaderPod 中文主页</a></li><li><a href="/zh/save-articles-iphone" lang="zh-Hans">网页文章稍后阅读指南</a></li><li><a href="/zh/rss-newsletter-reader-iphone" lang="zh-Hans">RSS 和电子报订阅指南</a></li><li><a href="/zh/bilingual-reading" lang="zh-Hans">双语对照阅读指南</a></li><li><a href="/zh/listen-to-articles" lang="zh-Hans">AI 听文章指南</a></li><li><a href="/zh/pocket-alternative" lang="zh-Hans">Pocket 替代方案对比</a></li></ul></div></div></section>`;

export function enrichHomepageHtml(html: string): string {
  const headCloseMatch = /<\/head>/i.exec(html);
  if (!headCloseMatch || headCloseMatch.index === undefined) {
    return html;
  }

  const headInjections: string[] = [];

  // Inject missing bidirectional hreflang links idempotently.
  for (const alt of HOMEPAGE_ALTERNATES) {
    const escapedLang = alt.hreflang.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const hasHreflang = new RegExp(
      `<link\\b[^>]*\\brel=["']alternate["'][^>]*\\bhreflang=["']${escapedLang}["']|<link\\b[^>]*\\bhreflang=["']${escapedLang}["'][^>]*\\brel=["']alternate["']`,
      "i"
    ).test(html);
    if (!hasHreflang) {
      headInjections.push(`<link rel="alternate" hreflang="${alt.hreflang}" href="${alt.href}" />`);
    }
  }

  // Inject authoritative SoftwareApplication + Organization JSON-LD idempotently.
  const hasEnrichedJsonLd =
    html.includes('id="readerpod-seo-jsonld"') ||
    (html.includes('"@type":"SoftwareApplication"') && html.includes(APP_STORE_URL));
  if (!hasEnrichedJsonLd) {
    const graph = {
      "@context": "https://schema.org",
      "@graph": [buildOrganizationSchema(), buildSoftwareApplicationSchema()],
    };
    headInjections.push(
      `<script id="readerpod-seo-jsonld" type="application/ld+json">${escapeJsonLd(graph)}</script>`
    );
  }

  const bodyOpenMatch = /<body\b[^>]*>/i.exec(html);
  const bodyCloseMatch = /<\/body>/i.exec(html);
  const needsWebBar = Boolean(bodyOpenMatch) && !html.includes('id="readerpod-web-bar"');
  const needsSeoDirectory = Boolean(bodyCloseMatch) && !html.includes('id="readerpod-seo-links"');

  if ((needsWebBar || needsSeoDirectory) && !html.includes('id="readerpod-seo-chrome-style"')) {
    headInjections.push(HOMEPAGE_CHROME_STYLE);
  }

  let result = html;
  if (headInjections.length > 0) {
    const insertAt = headCloseMatch.index;
    result = `${result.slice(0, insertAt)}${headInjections.join("\n")}\n${result.slice(insertAt)}`;
  }

  // Inject outside Astro/React <astro-island> boundaries (directly inside <body>)
  // so client hydration never encounters mismatched DOM nodes.
  if (needsWebBar) {
    const freshBodyOpen = /<body\b[^>]*>/i.exec(result);
    if (freshBodyOpen && freshBodyOpen.index !== undefined) {
      const insertAt = freshBodyOpen.index + freshBodyOpen[0].length;
      result = `${result.slice(0, insertAt)}\n${HOMEPAGE_WEB_BAR_HTML}\n${result.slice(insertAt)}`;
    }
  }

  if (needsSeoDirectory) {
    const freshBodyClose = /<\/body>/i.exec(result);
    if (freshBodyClose && freshBodyClose.index !== undefined) {
      const insertAt = freshBodyClose.index;
      result = `${result.slice(0, insertAt)}\n${HOMEPAGE_SEO_DIRECTORY_HTML}\n${result.slice(insertAt)}`;
    }
  }

  return result;
}

export function handleSeoMetaRoute(
  pathname: string,
  pages: readonly SeoPageEntry[] = ALL_SEO_PAGES
): Response | null {
  const normalized = normalizeSeoPath(pathname);
  switch (normalized) {
    case "/robots.txt":
      return handleRobotsTxt();
    case "/sitemap.xml":
      return handleSitemapRedirect();
    case "/sitemap-index.xml":
      return handleSitemapIndex(pages);
    case "/sitemap-0.xml":
      return handleSitemapUrls(pages);
    case "/llms.txt":
      return handleLlmsTxt(pages);
    case "/llms-full.txt":
      return handleLlmsFullTxt(pages);
    default:
      return null;
  }
}
