// Apple-editorial static HTML5 layout and JSON-LD @graph renderer for getreaderpod.app SEO & AEO pages.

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

function escapeHtml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function escapeJsonLd(value: unknown): string {
  return JSON.stringify(value).replaceAll("<", "\\u003c");
}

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
        name: "ReaderPod Free",
        price: "0",
        priceCurrency: "USD",
        availability: "https://schema.org/InStock",
        url: APP_STORE_URL,
      },
      {
        "@type": "Offer",
        name: "ReaderPod Plus",
        price: "9.99",
        priceCurrency: "USD",
        availability: "https://schema.org/InStock",
        url: APP_STORE_URL,
      },
      {
        "@type": "Offer",
        name: "ReaderPod Pro",
        price: "19.99",
        priceCurrency: "USD",
        availability: "https://schema.org/InStock",
        url: APP_STORE_URL,
      },
    ],
  };
}

function formatDocumentTitle(title: string): string {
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

function renderBreadcrumbsHtml(entry: SeoPageEntry): string {
  if (entry.breadcrumbs.length === 0) return "";
  const isZh = entry.lang === "zh-Hans";
  const ariaLabel = isZh ? "面包屑导航" : "Breadcrumb";
  const items = entry.breadcrumbs
    .map((crumb, index) => {
      const isLast = index === entry.breadcrumbs.length - 1;
      const href = normalizeCanonicalPath(crumb.path);
      if (isLast) {
        return `<li aria-current="page">${escapeHtml(crumb.name)}</li>`;
      }
      return `<li><a href="${escapeHtml(href)}">${escapeHtml(crumb.name)}</a></li>`;
    })
    .join("");
  return `<nav class="breadcrumbs" aria-label="${escapeHtml(ariaLabel)}"><ol>${items}</ol></nav>`;
}

function renderLanguageSwitchHtml(entry: SeoPageEntry): string {
  const isZh = entry.lang === "zh-Hans";
  const targetLang = isZh ? "en" : "zh-Hans";
  const alternate = entry.alternates.find((alt) => alt.hreflang.toLowerCase() === targetLang.toLowerCase());
  const href = alternate
    ? toCanonicalSeoUrl(alternate.href).replace(SEO_SITE_ORIGIN, "") || "/"
    : isZh
      ? "/"
      : "/zh";
  const label = isZh ? "English" : "中文";
  return `<a class="lang-switch" href="${escapeHtml(href)}" hreflang="${escapeHtml(targetLang)}">${escapeHtml(label)}</a>`;
}

function renderQuickAnswersHtml(entry: SeoPageEntry): string {
  if (!entry.quickAnswers || entry.quickAnswers.length === 0) return "";
  const isZh = entry.lang === "zh-Hans";
  const heading = isZh ? "常见问答" : "Quick Answers";
  const items = entry.quickAnswers
    .map(
      (item) => `<div class="qa-item">
          <h3>${escapeHtml(item.question)}</h3>
          <p>${escapeHtml(item.answer)}</p>
        </div>`
    )
    .join("\n        ");

  return `<section class="quick-answers" aria-labelledby="quick-answers-heading">
      <h2 id="quick-answers-heading">${escapeHtml(heading)}</h2>
      <div class="qa-list">
        ${items}
      </div>
    </section>`;
}

function renderRelatedHtml(entry: SeoPageEntry, allPages: readonly SeoPageEntry[]): string {
  if (!entry.relatedPaths || entry.relatedPaths.length === 0) return "";
  const pageByPath = new Map<string, SeoPageEntry>();
  for (const candidate of allPages) {
    pageByPath.set(normalizeCanonicalPath(candidate.path), candidate);
  }
  const resolved: SeoPageEntry[] = [];
  const seen = new Set<string>([normalizeCanonicalPath(entry.path)]);
  for (const rawPath of entry.relatedPaths) {
    const normalized = normalizeCanonicalPath(rawPath);
    if (seen.has(normalized)) continue;
    const match = pageByPath.get(normalized);
    if (match) {
      seen.add(normalized);
      resolved.push(match);
    }
  }
  if (resolved.length === 0) return "";

  const isZh = entry.lang === "zh-Hans";
  const heading = isZh ? "延伸阅读" : "Related Guides";
  const cards = resolved
    .map(
      (item) => `<a class="related-card" href="${escapeHtml(normalizeCanonicalPath(item.path))}">
          <span class="related-title">${escapeHtml(item.h1)}</span>
          <span class="related-desc">${escapeHtml(item.metaDescription)}</span>
        </a>`
    )
    .join("\n        ");

  return `<section class="related" aria-labelledby="related-heading">
      <h2 id="related-heading">${escapeHtml(heading)}</h2>
      <div class="related-grid">
        ${cards}
      </div>
    </section>`;
}

function renderCtaHtml(entry: SeoPageEntry): string {
  const isZh = entry.lang === "zh-Hans";
  const heading =
    entry.ctaHeading ||
    (isZh ? "在 iPhone 和 iPad 上开始使用 ReaderPod" : "Start reading with ReaderPod on iPhone and iPad");
  const body =
    entry.ctaBody ||
    (isZh
      ? "收集长文、RSS 订阅、Newsletter 与无 DRM PDF，离线阅读、双语对照、AI 语音听文章，并与 Folio 一起精读。免费起步，符合条件的新账号可享 7 天无扣费试用。"
      : "Collect articles, RSS feeds, newsletters, and DRM-free PDFs to read offline, translate side-by-side, listen with AI voices, and ask Folio questions. Start free; eligible new accounts receive a complimentary 7-day trial.");
  const appStoreLabel = isZh ? "在 App Store 下载" : "Download on the App Store";
  const webAppLabel = isZh ? "打开网页版" : "Open Web App";

  return `<section class="cta-box" aria-labelledby="cta-heading">
      <h2 id="cta-heading">${escapeHtml(heading)}</h2>
      <p>${escapeHtml(body)}</p>
      <div class="cta-actions">
        <a class="btn-primary" href="${APP_STORE_URL}" rel="noopener noreferrer">${escapeHtml(appStoreLabel)}</a>
        <a class="btn-secondary" href="${WEB_APP_URL}" rel="noopener noreferrer">${escapeHtml(webAppLabel)}</a>
      </div>
    </section>`;
}

function renderFooterNavHtml(lang: SeoPageEntry["lang"]): string {
  const isZh = lang === "zh-Hans";
  const ariaLabel = isZh ? "站点导航" : "Site navigation";
  const links: ReadonlyArray<readonly [string, string]> = isZh
    ? [
        ["/", "English Home"],
        ["/guides", "英文指南"],
        ["/zh", "中文首页"],
        ["/zh/save-articles-iphone", "网页文章稍后阅读"],
        ["/zh/bilingual-reading", "双语对照阅读"],
        ["/zh/listen-to-articles", "AI 听文章"],
        ["/zh/pocket-alternative", "Pocket 替代方案"],
        ["/privacy", "隐私政策"],
        ["/terms", "服务条款"],
        ["/support", "支持中心"],
      ]
    : [
        ["/", "Home"],
        ["/guides", "Guides"],
        ["/guides/save-articles-iphone", "Save Articles"],
        ["/guides/rss-newsletter-reader-iphone", "RSS & Newsletters"],
        ["/bilingual-reading", "Bilingual Reading"],
        ["/listen-to-articles", "Listen to Articles"],
        ["/alternatives/pocket", "Pocket Alternative"],
        ["/zh", "中文"],
        ["/privacy", "Privacy Policy"],
        ["/terms", "Terms of Service"],
        ["/support", "Support"],
      ];

  const anchors = links
    .map(([href, label]) => `<a href="${href}">${escapeHtml(label)}</a>`)
    .join("\n        ");

  return `<footer class="site-footer">
      <nav aria-label="${escapeHtml(ariaLabel)}">
        ${anchors}
      </nav>
      <p class="footer-note">ReaderPod by Aspectly Labs</p>
    </footer>`;
}

export function renderSeoPage(entry: SeoPageEntry, allPages: readonly SeoPageEntry[]): Response {
  const canonicalUrl = toCanonicalSeoUrl(entry.path);
  const fullTitle = formatDocumentTitle(entry.title);
  const ogType = entry.ogType ?? (entry.schemaType === "Article" ? "article" : "website");
  const ogLocale = entry.lang === "zh-Hans" ? "zh_CN" : "en_US";
  const isZh = entry.lang === "zh-Hans";
  const updatedLabel = isZh ? "更新于" : "Updated";

  const alternateLinksHtml = entry.alternates
    .map(
      (alt) =>
        `  <link rel="alternate" hreflang="${escapeHtml(alt.hreflang)}" href="${escapeHtml(toCanonicalSeoUrl(alt.href))}" />`
    )
    .join("\n");

  const articleTimeMeta =
    ogType === "article"
      ? `\n  <meta property="article:modified_time" content="${escapeHtml(entry.lastModified)}" />`
      : "";

  const jsonLd = escapeJsonLd(buildSeoPageJsonLd(entry));

  const html = `<!doctype html>
<html lang="${escapeHtml(entry.lang)}">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>${escapeHtml(fullTitle)}</title>
  <meta name="description" content="${escapeHtml(entry.metaDescription)}" />
  <meta name="robots" content="index, follow" />
  <link rel="canonical" href="${escapeHtml(canonicalUrl)}" />
${alternateLinksHtml ? alternateLinksHtml + "\n" : ""}  <meta property="og:type" content="${escapeHtml(ogType)}" />
  <meta property="og:title" content="${escapeHtml(fullTitle)}" />
  <meta property="og:description" content="${escapeHtml(entry.metaDescription)}" />
  <meta property="og:url" content="${escapeHtml(canonicalUrl)}" />
  <meta property="og:site_name" content="ReaderPod" />
  <meta property="og:locale" content="${ogLocale}" />
  <meta property="og:image" content="${SHARE_IMAGE_URL}" />${articleTimeMeta}
  <meta name="twitter:card" content="summary_large_image" />
  <meta name="twitter:title" content="${escapeHtml(fullTitle)}" />
  <meta name="twitter:description" content="${escapeHtml(entry.metaDescription)}" />
  <meta name="twitter:image" content="${SHARE_IMAGE_URL}" />
  <script type="application/ld+json">${jsonLd}</script>
  <style>
    :root {
      color-scheme: light dark;
      --bg: #f5f5f7;
      --surface: #ffffff;
      --surface-subtle: #f5f5f7;
      --text: #111113;
      --muted: #6e6e73;
      --border: #e5e5ea;
      --accent: #111113;
      --accent-text: #ffffff;
      --table-stripe: #fafafa;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #0b0b0d;
        --surface: #161619;
        --surface-subtle: #1f1f24;
        --text: #f5f5f7;
        --muted: #98989f;
        --border: #2c2c30;
        --accent: #f5f5f7;
        --accent-text: #111113;
        --table-stripe: #1c1c20;
      }
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 40px 18px 72px;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Segoe UI", Roboto, sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.7;
      -webkit-font-smoothing: antialiased;
    }
    main {
      max-width: 760px;
      margin: 0 auto;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 24px;
      padding: 36px 36px 40px;
    }
    .topbar {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 16px;
      flex-wrap: wrap;
      margin-bottom: 20px;
    }
    .breadcrumbs ol {
      list-style: none;
      margin: 0;
      padding: 0;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 6px;
      font-size: 13px;
      color: var(--muted);
    }
    .breadcrumbs li + li::before {
      content: "/";
      margin-right: 6px;
      opacity: 0.6;
    }
    .breadcrumbs a {
      color: var(--muted);
      text-decoration: none;
    }
    .breadcrumbs a:hover {
      color: var(--text);
      text-decoration: underline;
    }
    .lang-switch {
      font-size: 13px;
      font-weight: 500;
      color: var(--muted);
      text-decoration: none;
      border: 1px solid var(--border);
      border-radius: 999px;
      padding: 4px 12px;
    }
    .lang-switch:hover {
      color: var(--text);
      border-color: var(--muted);
    }
    .eyebrow {
      font-size: 12px;
      font-weight: 700;
      letter-spacing: 0.08em;
      text-transform: uppercase;
      color: var(--muted);
    }
    h1 {
      font-size: clamp(26px, 4vw, 34px);
      line-height: 1.2;
      letter-spacing: -0.02em;
      margin: 10px 0 14px;
    }
    .lead {
      font-size: 17px;
      line-height: 1.65;
      color: var(--text);
      margin: 0 0 12px;
    }
    .meta {
      font-size: 13px;
      color: var(--muted);
      margin: 0 0 28px;
    }
    .prose h2 {
      font-size: 21px;
      line-height: 1.3;
      letter-spacing: -0.01em;
      margin: 32px 0 12px;
    }
    .prose h3 {
      font-size: 17px;
      line-height: 1.35;
      margin: 22px 0 8px;
    }
    .prose p, .prose li {
      font-size: 15.5px;
    }
    .prose ul, .prose ol {
      padding-left: 22px;
      margin: 12px 0 18px;
    }
    .prose li {
      margin-bottom: 8px;
    }
    .prose a {
      color: var(--text);
      text-underline-offset: 3px;
    }
    .prose code {
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 0.9em;
      background: var(--surface-subtle);
      border: 1px solid var(--border);
      border-radius: 6px;
      padding: 1px 6px;
    }
    .prose blockquote, .callout {
      margin: 22px 0;
      padding: 16px 20px;
      background: var(--surface-subtle);
      border-left: 3px solid var(--text);
      border-radius: 12px;
    }
    .prose blockquote p:last-child, .callout p:last-child {
      margin-bottom: 0;
    }
    .prose table {
      width: 100%;
      border-collapse: collapse;
      margin: 22px 0;
      font-size: 14.5px;
      display: block;
      overflow-x: auto;
      -webkit-overflow-scrolling: touch;
      border: 1px solid var(--border);
      border-radius: 14px;
    }
    .prose thead {
      background: var(--surface-subtle);
    }
    .prose th, .prose td {
      text-align: left;
      padding: 11px 14px;
      border-bottom: 1px solid var(--border);
      vertical-align: top;
      min-width: 120px;
    }
    .prose tbody tr:nth-child(even) {
      background: var(--table-stripe);
    }
    .prose tbody tr:last-child td {
      border-bottom: 0;
    }
    .quick-answers {
      margin-top: 36px;
      padding-top: 28px;
      border-top: 1px solid var(--border);
    }
    .quick-answers h2 {
      font-size: 21px;
      margin: 0 0 16px;
    }
    .qa-list {
      display: grid;
      gap: 14px;
    }
    .qa-item {
      padding: 16px 18px;
      background: var(--surface-subtle);
      border: 1px solid var(--border);
      border-radius: 16px;
    }
    .qa-item h3 {
      font-size: 16px;
      margin: 0 0 6px;
    }
    .qa-item p {
      font-size: 15px;
      margin: 0;
      color: var(--text);
    }
    .related {
      margin-top: 32px;
      padding-top: 24px;
      border-top: 1px solid var(--border);
    }
    .related h2 {
      font-size: 19px;
      margin: 0 0 14px;
    }
    .related-grid {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
      gap: 12px;
    }
    .related-card {
      display: flex;
      flex-direction: column;
      gap: 6px;
      padding: 16px;
      border: 1px solid var(--border);
      border-radius: 16px;
      text-decoration: none;
      color: var(--text);
      background: var(--surface-subtle);
    }
    .related-card:hover {
      border-color: var(--muted);
    }
    .related-title {
      font-size: 15px;
      font-weight: 600;
      line-height: 1.35;
    }
    .related-desc {
      font-size: 13.5px;
      color: var(--muted);
      line-height: 1.5;
    }
    .cta-box {
      margin-top: 36px;
      padding: 24px;
      border-radius: 20px;
      background: var(--surface-subtle);
      border: 1px solid var(--border);
    }
    .cta-box h2 {
      font-size: 20px;
      margin: 0 0 8px;
    }
    .cta-box p {
      font-size: 15px;
      color: var(--muted);
      margin: 0 0 18px;
    }
    .cta-actions {
      display: flex;
      flex-wrap: wrap;
      gap: 12px;
    }
    .btn-primary, .btn-secondary {
      display: inline-block;
      padding: 10px 18px;
      border-radius: 999px;
      font-size: 14px;
      font-weight: 600;
      text-decoration: none;
    }
    .btn-primary {
      background: var(--accent);
      color: var(--accent-text);
    }
    .btn-secondary {
      border: 1px solid var(--border);
      color: var(--text);
      background: var(--surface);
    }
    .site-footer {
      margin-top: 36px;
      padding-top: 22px;
      border-top: 1px solid var(--border);
    }
    .site-footer nav {
      display: flex;
      flex-wrap: wrap;
      gap: 12px 18px;
      font-size: 13px;
    }
    .site-footer a {
      color: var(--text);
      text-decoration: none;
    }
    .site-footer a:hover {
      text-decoration: underline;
    }
    .footer-note {
      margin: 14px 0 0;
      font-size: 12.5px;
      color: var(--muted);
    }
    @media (max-width: 600px) {
      body { padding: 20px 12px 56px; }
      main { padding: 24px 20px 28px; border-radius: 18px; }
    }
  </style>
</head>
<body>
  <main>
    <div class="topbar">
      ${renderBreadcrumbsHtml(entry)}
      ${renderLanguageSwitchHtml(entry)}
    </div>
    <header class="article-header">
      <div class="eyebrow">ReaderPod · ${escapeHtml(entry.eyebrow)}</div>
      <h1>${escapeHtml(entry.h1)}</h1>
      <p class="lead">${escapeHtml(entry.lead)}</p>
      <p class="meta">${escapeHtml(updatedLabel)} <time datetime="${escapeHtml(entry.lastModified)}">${escapeHtml(entry.lastModified)}</time></p>
    </header>
    <article class="prose">
      ${entry.bodyHtml}
    </article>
    ${renderQuickAnswersHtml(entry)}
    ${renderRelatedHtml(entry, allPages)}
    ${renderCtaHtml(entry)}
    ${renderFooterNavHtml(entry.lang)}
  </main>
</body>
</html>`;

  return new Response(html, {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "public, max-age=300",
    },
  });
}
