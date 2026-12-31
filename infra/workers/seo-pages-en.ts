// High-intent English SEO and AEO editorial pages for https://getreaderpod.app.
// Copy is grounded in .agents/product-marketing.md with zero engineering jargon and zero AI slop.

import type { SeoAlternateLink, SeoPageEntry } from "./seo-types";
export type {
  SeoAlternateLink,
  SeoBreadcrumb,
  SeoFaqItem,
  SeoPageEntry,
} from "./seo-types";

const SITE_ORIGIN = "https://getreaderpod.app";
const PLAN_LIMITS_NOTE = `<p>Plan prices shown are U.S. App Store base prices. Actual checkout prices and website checkout availability may vary. Translation, Folio and Frontier voice amounts are upper limits, subject to separate daily and monthly AI usage allowances; entitled Standard AI voices remain available.</p>`;

function bilingualAlternates(enPath: string, zhPath: string): readonly SeoAlternateLink[] {
  return [
    { hreflang: "en", href: `${SITE_ORIGIN}${enPath}` },
    { hreflang: "zh-Hans", href: `${SITE_ORIGIN}${zhPath}` },
    { hreflang: "x-default", href: `${SITE_ORIGIN}${enPath}` },
  ];
}

export const EN_SEO_PAGES: readonly SeoPageEntry[] = [
  // 1. /guides (CollectionPage)
  {
    path: "/guides",
    lang: "en",
    title: "ReaderPod Guides: Reading, Bilingual Translation & Audio",
    metaDescription:
      "Practical guides on switching from Pocket or Omnivore, bilingual reading, AI article narration, RSS and newsletters, and Folio on iPhone and iPad.",
    eyebrow: "Editorial Hub",
    h1: "ReaderPod Guides and Comparisons",
    lead:
      "Honest comparisons, migration guides, and feature walkthroughs for readers building a calm reading and knowledge library on iPhone and iPad.",
    lastModified: "2026-12-31",
    ogType: "website",
    schemaType: "CollectionPage",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
    ],
    alternates: [],
    bodyHtml: `<p>ReaderPod is a native reading and knowledge library for iPhone and iPad, paired with a companion web app at <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>, the iOS Share Sheet, and a Chromium browser extension. These guides explain how ReaderPod compares with other read-it-later apps and how to get the most out of offline reading, paragraph-by-paragraph bilingual translation, AI article narration, RSS feeds, newsletters, and <strong>Folio</strong>.</p>

<h2>Curated Reading Lists</h2>
<p><a href="/reading-lists">Explore public reading lists</a> with original publisher links and practical saving guidance.</p>

<h2>Migration Guides</h2>
<p>Switching away from a retired reading app works best when you understand what transfers, what resets, and which daily habits belong in each tab.</p>
<ul>
  <li><a href="/alternatives/pocket"><strong>Best Pocket Alternative for iPhone and iPad (2026)</strong></a>: A practical replacement guide after Mozilla retired Pocket in 2025, comparing offline reading, audio, bilingual translation, and honest tradeoffs across iOS apps.</li>
  <li><a href="/alternatives/omnivore"><strong>Best Omnivore Alternative for iPhone and iPad</strong></a>: How to move RSS feeds, newsletters, highlights, Readwise sync, and MCP OAuth workflows after Omnivore shut down in late 2024.</li>
</ul>

<h2>Side-by-Side App Comparisons</h2>
<p>No single reading app fits every workflow. These comparisons lay out where ReaderPod excels on iPhone and iPad and where another tool makes more sense.</p>
<ul>
  <li><a href="/compare/readwise-reader"><strong>ReaderPod vs Readwise Reader</strong></a>: Native iOS reading ergonomics, built-in bilingual translation, AI audio voices, Folio vs Ghostreader, and plan structures.</li>
  <li><a href="/compare/matter"><strong>ReaderPod vs Matter</strong></a>: Comparing ReaderPod's private library, Discover carousels, RSS and newsletter limits, bilingual reading, and Folio against Matter's Co-Reader, curated discovery and library integrations.</li>
</ul>

<h2>Feature Guides</h2>
<p>Each walkthrough covers real workflows inside ReaderPod's four primary tabs (<strong>Discover</strong>, <strong>Feeds</strong>, <strong>Queue</strong>, and <strong>Search</strong>) plus <strong>Notebook</strong> and <strong>Archive</strong>.</p>
<ul>
  <li><a href="/guides/free-read-it-later-app-iphone"><strong>Free Read-It-Later Apps for iPhone and iPad</strong></a>: Compare free saving, offline reading, notes, feeds, and the points where paid plans matter.</li>
  <li><a href="/guides/save-articles-iphone"><strong>How to Save Articles to Read Later on iPhone and iPad</strong></a>: Save from the iOS Share Sheet or a desktop browser, prepare articles for offline reading, and find them again.</li>
  <li><a href="/bilingual-reading"><strong>Bilingual Reading on iPhone and iPad</strong></a>: Read foreign-language essays paragraph by paragraph with offline persistence, translated audio, and Folio explanations.</li>
  <li><a href="/listen-to-articles"><strong>How to Listen to Web Articles on iPhone and iPad</strong></a>: Turn saved articles and newsletters into read-along AI audio with synced captions, Standard and Frontier voices, and Queue playback.</li>
  <li><a href="/guides/rss-newsletter-reader-iphone"><strong>RSS and Newsletter Reader for iPhone and iPad</strong></a>: Follow writers in Feeds, collect newsletters through your personal <code>@mail.getreaderpod.app</code> address or optional Gmail sync if available, and keep Queue focused.</li>
  <li><a href="/guides/ai-reading-assistant-folio"><strong>Folio: Paragraph-Grounded AI Reading Assistant</strong></a>: Summarize long articles, ask passage-grounded questions, review highlights, and connect your library to external AI tools via OAuth MCP.</li>
</ul>

<h2>Plans at a Glance</h2>
<p>Every eligible new account starts with a complimentary 7-day free trial with no payment card required, followed by the Free tier or optional upgrades to Plus or Pro.</p>
<table>
  <thead>
    <tr>
      <th>Feature</th>
      <th>Free ($0)</th>
      <th>Plus ($9.99/mo or $83.99/yr)</th>
      <th>Pro ($19.99/mo or $143.99/yr)</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Queue, offline reader, highlights &amp; DRM-free PDFs</td>
      <td>Included</td>
      <td>Included</td>
      <td>Included</td>
    </tr>
    <tr>
      <td>RSS feeds &amp; Following</td>
      <td>Up to 50</td>
      <td>Up to 500</td>
      <td>Up to 2,000</td>
    </tr>
    <tr>
      <td>Newsletter forwarding &amp; Gmail sync</td>
      <td>Not included</td>
      <td>Forwarding included; Gmail only where available</td>
      <td>Forwarding included; Gmail only where available</td>
    </tr>
    <tr>
      <td>Discover editorial picks</td>
      <td>Not included</td>
      <td>Included</td>
      <td>Included</td>
    </tr>
    <tr>
      <td>Bilingual translations (per unique article)</td>
      <td>Up to 15/month</td>
      <td>Up to 150/month</td>
      <td>Up to 500/month</td>
    </tr>
    <tr>
      <td>Folio AI reading assistant queries</td>
      <td>Up to 30/month</td>
      <td>Up to 200/month</td>
      <td>Up to 600/month</td>
    </tr>
    <tr>
      <td>AI voice narration</td>
      <td>Not included</td>
      <td>Unlimited Standard AI voices</td>
      <td>Up to 5h/month Frontier AI voices, then unlimited Standard</td>
    </tr>
    <tr>
      <td>MCP (OAuth) library access</td>
      <td>5 requests/day</td>
      <td>Unlimited</td>
      <td>Unlimited</td>
    </tr>
  </tbody>
</table>

<h2>Reading in Simplified Chinese</h2>
<p>ReaderPod supports seven interface languages: English, Simplified Chinese, Traditional Chinese, French, Japanese, Spanish, and Korean. Visit our <a href="/zh">Simplified Chinese hub</a> for Chinese guides on bilingual reading, listening to articles, and replacing Pocket.</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "Which platforms does ReaderPod support?",
        answer:
          "ReaderPod is a native app for iPhone and iPad, supported by the iOS Share Sheet, a Chromium browser extension for Chrome, Brave, Edge, and Arc, and a companion web app at app.getreaderpod.app.",
      },
      {
        question: "Does ReaderPod require a credit card to try Plus or Pro features?",
        answer:
          "No. Eligible new accounts receive a 7-day free trial on sign-in with no payment card required. The trial ends automatically without a charge. Billing starts only if you explicitly subscribe through the App Store or website checkout where available.",
      },
      {
        question: "Can I read saved articles offline on the Free plan?",
        answer:
          "Yes. The Free ($0) plan includes Queue, the offline reader, highlights and notes, native DRM-free PDFs, up to 50 RSS feeds, up to 15 bilingual translations per month, up to 30 Folio queries per month, and 5 MCP OAuth requests per day. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
    ],
    ctaHeading: "Build a calmer reading library on iPhone and iPad",
    ctaBody:
      "Download ReaderPod on the App Store to try offline reading, bilingual translation, AI narration, and Folio during the 7-day free trial for eligible new accounts.",
    relatedPaths: [
      "/alternatives/pocket",
      "/compare/readwise-reader",
      "/bilingual-reading",
      "/listen-to-articles",
    ],
  },

  // 2. /alternatives/pocket (Article)
  {
    path: "/alternatives/pocket",
    lang: "en",
    title: "Best Pocket Alternative for iPhone and iPad (2026)",
    metaDescription:
      "Mozilla retired Pocket in 2025. Compare ReaderPod, Readwise Reader, Matter, and Instapaper for offline iOS reading, bilingual translation, and AI audio.",
    eyebrow: "Pocket Migration Guide",
    h1: "Best Pocket Alternative for iPhone and iPad (2026)",
    lead:
      "Mozilla retired Pocket in 2025, leaving iOS readers searching for a reliable home for saved articles, offline reading, and spoken audio.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Pocket Alternative", path: "/alternatives/pocket" },
    ],
    alternates: bilingualAlternates("/alternatives/pocket", "/zh/pocket-alternative"),
    bodyHtml: `<p>After Mozilla retired Pocket in 2025, the strongest Pocket alternative for iPhone and iPad depends on how you read. <strong>ReaderPod</strong> fits iOS readers who want offline article reading, RSS and newsletters, paragraph-by-paragraph bilingual translation, natural AI narration, and the <strong>Folio</strong> reading assistant in one native app, starting on a usable Free ($0) plan.</p>

<h2>What Former Pocket Users Need Most</h2>
<p>Pocket earned loyalty for three habits: one-tap saving from Safari, a clean offline copy for flights and subways, and an audio button when your eyes tired out. Any replacement that drops one of those habits pushes you back to twenty open browser tabs.</p>
<p>Modern reading habits also outgrew Pocket's older design. Many long-form writers now publish through RSS feeds and email newsletters rather than standalone magazine pages. Readers who follow international journalism or technical writing also want inline translation and grounded summaries without bouncing between three separate apps.</p>

<h2>Comparing Pocket Alternatives on iPhone and iPad</h2>
<p>Each leading Pocket replacement emphasizes a different reading workflow. This comparison focuses on verifiable capabilities rather than marketing slogans.</p>
<table>
  <thead>
    <tr>
      <th>Capability</th>
      <th>ReaderPod</th>
      <th>Readwise Reader</th>
      <th>Matter</th>
      <th>Instapaper</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Primary platform focus</td>
      <td>Native iPhone &amp; iPad + companion web &amp; Chromium extension</td>
      <td>Cross-platform web, desktop, iOS, and Android</td>
      <td>iOS, web and <a href="https://github.com/getmatterapp/matter-mac">Mac beta</a></td>
      <td>iOS, Android, and web</td>
    </tr>
    <tr>
      <td>Offline article &amp; DRM-free PDF reading</td>
      <td>Included on Free ($0)</td>
      <td>Included on paid plan</td>
      <td>Articles offline; expanded tools on paid tier</td>
      <td>Core feature on free and paid tiers</td>
    </tr>
    <tr>
      <td>RSS feeds &amp; newsletters</td>
      <td>Up to 50 RSS on Free; 500 on Plus + forwarding; 2,000 on Pro; Gmail sync where available</td>
      <td>Built-in RSS and email newsletters</td>
      <td>Built-in newsletters and RSS support</td>
      <td>Limited; focused on saved links</td>
    </tr>
    <tr>
      <td>Side-by-side bilingual translation</td>
      <td>Native paragraph-by-paragraph + translated audio</td>
      <td><a href="https://docs.readwise.io/reader/guides/ghostreader/quick-lookup">Quick Lookup</a> translates selections of 1–3 words on mobile; Ghostreader also supports translation prompts</td>
      <td>Co-Reader and narration; this comparison does not establish an equivalent full-article bilingual layout</td>
      <td>Not built in</td>
    </tr>
    <tr>
      <td>AI voice narration</td>
      <td>Unlimited Standard AI voices on Plus; up to 5h/mo Frontier AI voices on Pro</td>
      <td>Built-in text-to-speech narration</td>
      <td>Built-in audio narration</td>
      <td>Basic voice playback</td>
    </tr>
    <tr>
      <td>In-reader AI assistant</td>
      <td>Folio (passage-grounded summaries &amp; Q&amp;A) + MCP OAuth</td>
      <td>Ghostreader document chat and <a href="https://docs.readwise.io/tools/mcp">Readwise MCP</a></td>
      <td><a href="https://www.getmatter.com/">Co-Reader</a> for in-reader questions and answers, powered by Perplexity</td>
      <td>None</td>
    </tr>
    <tr>
      <td>Pricing model</td>
      <td>Free ($0), Plus ($9.99/mo or $83.99/yr), Pro ($19.99/mo or $143.99/yr)</td>
      <td>Paid subscription after trial</td>
      <td>Freemium with paid subscription</td>
      <td>Freemium with paid subscription</td>
    </tr>
  </tbody>
</table>

<h2>How ReaderPod Replaces Daily Pocket Habits</h2>
<p>ReaderPod organizes your reading into four tabs in order: <strong>Discover</strong>, <strong>Feeds</strong>, <strong>Queue</strong>, and <strong>Search</strong>, with <strong>Notebook</strong> and <strong>Archive</strong> kept secondary so your main screen stays focused.</p>
<ul>
  <li><strong>One-tap saving everywhere you browse:</strong> Save any web page from Safari or another iOS app through the native iOS Share Sheet, save from Chrome, Brave, Edge, or Arc with the Chromium browser extension, or paste links into the companion web app at <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>.</li>
  <li><strong>Offline-first reading in Queue:</strong> Saved articles and native DRM-free PDFs sit in <strong>Queue</strong> ready for airplane mode, with custom typefaces, spacing, and page colors. ReaderPod respects publisher rights and never bypasses paywalls.</li>
  <li><strong>Natural read-along audio:</strong> Pocket's voice playback helped commuters finish essays hands-free. On ReaderPod Plus ($9.99/month or $83.99/year), you get unlimited Standard AI voices with synchronized captions; on Pro ($19.99/month or $143.99/year), you also receive up to 5 hours per month of Frontier AI voices that fall back to unlimited Standard voices when that allowance is reached.</li>
  <li><strong>Bilingual reading and Folio:</strong> Switch on <a href="/bilingual-reading">paragraph-by-paragraph bilingual translation</a> for foreign-language pieces, or open <a href="/guides/ai-reading-assistant-folio">Folio</a> to ask a question grounded in a specific paragraph without leaving the page.</li>
</ul>

<h2>A Practical Workflow for Migrating From Pocket</h2>
<p><a href="https://support.mozilla.org/en-US/kb/future-of-pocket">Mozilla shut Pocket down on July 8, 2025 and closed data export on November 12, 2025.</a> Readers who kept an archive can use their saved CSV or HTML file; readers who did not can no longer download one from Pocket. An archive is useful for choosing the links you still want, not a promise of bulk import.</p>
<ol>
  <li><strong>If you kept a Pocket export:</strong> Keep the exported CSV or HTML file in iCloud Drive or a local folder as a reference; individual saved links may no longer work.</li>
  <li><strong>Curate your active reading list:</strong> From an existing archive or new discoveries, pick the twenty to fifty essays you want to read this month and save them into ReaderPod's <strong>Queue</strong> via <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>, the Chromium browser extension, or the iOS Share Sheet.</li>
  <li><strong>Subscribe to writers you saved often:</strong> If you have an archive, check which domains appeared most often; otherwise start with writers you follow today and add their RSS feeds in <strong>Feeds</strong> (up to 50 on Free, 500 on Plus, or 2,000 on Pro).</li>
  <li><strong>Route newsletters out of your inbox:</strong> On Plus or Pro, use your personal <code>@mail.getreaderpod.app</code> forwarding address or, where available, opt-in read-only Gmail sync so weekly newsletters land in <strong>Feeds</strong> alongside your RSS subscriptions.</li>
</ol>

<h2>When Another Pocket Alternative Fits Better</h2>
<p>Honest tool selection saves you a second migration later. ReaderPod is built for iPhone and iPad first, so another app may serve you better in specific situations:</p>
<ul>
  <li><strong>Choose Readwise Reader</strong> if you read on Android, live inside a keyboard-heavy desktop workflow all day, or already pay for Readwise's spaced-repetition highlight review and want one combined subscription.</li>
  <li><strong>Choose Matter</strong> if you prefer curated reading recommendations, Co-Reader and Matter's established audio workflow.</li>
  <li><strong>Choose Instapaper</strong> if you want a minimal, text-only bookmark queue without RSS feeds, bilingual translation, or an AI reading assistant.</li>
</ul>

<h2>ReaderPod Plans and 7-Day Free Trial</h2>
<p>Every eligible new ReaderPod account receives a 7-day free trial on sign-in with no payment card required, ending with no automatic charge. The <strong>Free ($0)</strong> tier covers Queue, the offline reader, highlights and notes, native DRM-free PDFs, up to 50 RSS feeds, up to 15 bilingual translations per month, up to 30 Folio queries per month, and 5 MCP OAuth requests per day. <strong>Plus ($9.99/month or $83.99/year)</strong> adds unlimited Standard AI voices, Discover editorial picks, newsletter forwarding and Gmail sync where available, 500 RSS feeds, up to 150 monthly translations, up to 200 Folio queries, and unlimited MCP access. <strong>Pro ($19.99/month or $143.99/year)</strong> expands limits to 2,000 RSS feeds, up to 500 monthly translations, up to 600 Folio queries, and up to 5 hours per month of Frontier AI voices.</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "What is the best Pocket alternative for iPhone and iPad in 2026?",
        answer:
          "For iPhone and iPad readers who want offline reading, RSS and newsletters, bilingual translation, AI audio narration, and a built-in reading assistant, ReaderPod is a strong native choice. Readwise Reader fits cross-platform desktop and Android users, while Instapaper fits minimalists.",
      },
      {
        question: "Can I use ReaderPod as a free Pocket replacement?",
        answer:
          "Yes. ReaderPod's Free ($0) tier includes Queue, offline article reading, highlights and notes, native DRM-free PDFs, the iOS Share Sheet and Chromium extension, up to 50 RSS feeds, up to 15 bilingual translations per month, and up to 30 Folio queries per month. AI voice narration, newsletter forwarding, Gmail sync, and Discover require Plus or Pro. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "Does ReaderPod let me export my saved articles and highlights later?",
        answer:
          "Yes. You can sync highlights with Readwise, connect external AI tools via OAuth MCP, and request a portable copy of your library, highlights, and notes at privacy@getreaderpod.app. On-device export is only available when enabled.",
      },
      {
        question: "Does ReaderPod bypass paywalls on saved articles?",
        answer:
          "No. ReaderPod respects publisher rights and never bypasses paywalls. Your saved articles, highlights, and authorized captures remain isolated in your private library.",
      },
    ],
    ctaHeading: "Start fresh after Pocket on iPhone and iPad",
    ctaBody:
      "Install ReaderPod from the App Store and save your first articles on Free; eligible new accounts receive a 7-day free trial, no card required.",
    relatedPaths: [
      "/alternatives/omnivore",
      "/compare/readwise-reader",
      "/compare/matter",
      "/listen-to-articles",
    ],
  },

  // 3. /alternatives/omnivore (Article)
  {
    path: "/alternatives/omnivore",
    lang: "en",
    title: "Best Omnivore Alternative for iPhone and iPad",
    metaDescription:
      "Omnivore shut down in late 2024. See how ReaderPod replaces its RSS feeds, newsletter inbox, highlights, Readwise sync, and MCP workflows on iPhone and iPad.",
    eyebrow: "Omnivore Migration Guide",
    h1: "Best Omnivore Alternative for iPhone and iPad",
    lead:
      "Omnivore shut down in late 2024, leaving RSS, newsletter, and highlight-focused readers looking for a dependable replacement on iPhone and iPad.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Omnivore Alternative", path: "/alternatives/omnivore" },
    ],
    alternates: [],
    bodyHtml: `<p>When Omnivore shut down its hosted service in late 2024, iPhone and iPad readers lost a rare combination of RSS feeds, newsletter forwarding, offline PDFs, and portable highlights. <strong>ReaderPod</strong> replaces that workflow with a native iOS library built around <strong>Feeds</strong>, <strong>Queue</strong>, <strong>Notebook</strong>, Readwise highlight sync, library-copy requests, and OAuth MCP access for AI tools.</p>

<h2>Why Omnivore Left a Specific Gap</h2>
<p>Omnivore attracted serious readers because it bridged two worlds. On one side, it collected web articles, RSS feeds, email newsletters, and PDFs in a single inbox. On the other side, it treated highlights and notes as portable data rather than locking them inside a closed silo.</p>
<p>Replacing Omnivore on iPhone and iPad requires both halves of that equation: a comfortable mobile reading surface you open every morning and clean export or integration paths for the notes you capture.</p>

<h2>Comparing Omnivore Alternatives for iOS Readers</h2>
<p>Most former Omnivore users consider four paths: ReaderPod, Readwise Reader, Matter, or self-hosted open-source readers.</p>
<table>
  <thead>
    <tr>
      <th>Feature</th>
      <th>ReaderPod</th>
      <th>Readwise Reader</th>
      <th>Matter</th>
      <th>Self-Hosted Readers</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Native iPhone &amp; iPad reader</td>
      <td>Yes, with companion web app &amp; Chromium extension</td>
      <td>Yes, plus desktop and Android</td>
      <td>Yes, with web app and <a href="https://github.com/getmatterapp/matter-mac">Mac beta</a></td>
      <td>Varies by client</td>
    </tr>
    <tr>
      <td>RSS feeds</td>
      <td>50 Free / 500 Plus / 2,000 Pro</td>
      <td>Included on paid subscription</td>
      <td>Included</td>
      <td>Depends on server setup</td>
    </tr>
    <tr>
      <td>Newsletter forwarding &amp; Gmail sync</td>
      <td>Personal <code>@mail.getreaderpod.app</code> forwarding (Plus/Pro); opt-in Gmail sync only where available</td>
      <td>Custom forwarding address</td>
      <td>Newsletter address &amp; Gmail sync</td>
      <td>Requires manual mail setup</td>
    </tr>
    <tr>
      <td>DRM-free PDFs &amp; offline mode</td>
      <td>Included on Free ($0)</td>
      <td>Included on paid plan</td>
      <td>Supported</td>
      <td>Depends on server</td>
    </tr>
    <tr>
      <td>Highlights &amp; portable exports</td>
      <td>Notebook, Readwise sync, library-copy request</td>
      <td>Native Readwise &amp; Obsidian/Notion plugins</td>
      <td>Readwise and note exports</td>
      <td>Full database ownership</td>
    </tr>
    <tr>
      <td>AI tool integration</td>
      <td>Built-in Folio + OAuth MCP (5/day Free, unlimited Plus/Pro)</td>
      <td>Ghostreader document chat and <a href="https://docs.readwise.io/tools/mcp">Readwise MCP</a></td>
      <td><a href="https://www.getmatter.com/">Co-Reader</a> in-reader Q&amp;A; <a href="https://docs.getmatter.com/api/authentication">Pro library API</a> and <a href="https://github.com/getmatterapp/matter-cli">official command-line client</a></td>
      <td>Manual scripting</td>
    </tr>
    <tr>
      <td>Bilingual translation &amp; AI audio</td>
      <td>Side-by-side translation + Standard &amp; Frontier AI voices</td>
      <td>Text-to-speech; <a href="https://docs.readwise.io/reader/guides/ghostreader/quick-lookup">Quick Lookup</a> translates selections of 1–3 words on mobile; Ghostreader translation prompts</td>
      <td>Audio narration and Co-Reader; equivalent full-article bilingual layout not established in these sources</td>
      <td>Seldom built in</td>
    </tr>
  </tbody>
</table>

<h2>Replacing Your Omnivore Workflow in ReaderPod</h2>
<p>ReaderPod splits discovery, subscriptions, and committed reading so incoming newsletters and RSS posts never drown out the long articles you saved on purpose.</p>
<h3>1. RSS Feeds and Newsletters in Feeds</h3>
<p>Add your RSS subscriptions and followed writers inside the <strong>Feeds</strong> tab. The Free ($0) plan supports up to 50 RSS feeds and Following sources. ReaderPod Plus ($9.99/month or $83.99/year) raises that limit to 500 feeds and unlocks your personal <code>@mail.getreaderpod.app</code> forwarding address. Opt-in read-only Gmail newsletter sync is optional where available. ReaderPod Pro ($19.99/month or $143.99/year) expands the feed ceiling to 2,000 sources.</p>
<p>Where available, connecting Gmail is optional and read-only: ReaderPod scans only for newsletters you choose to bring into Feeds and never sends, modifies, or deletes email. You can skip Gmail and subscribe with your <code>@mail.getreaderpod.app</code> address instead.</p>

<h3>2. Offline Articles and Native DRM-Free PDFs in Queue</h3>
<p>When a post in <strong>Feeds</strong> deserves focused time, send it to <strong>Queue</strong>. Save web pages from Safari via the iOS Share Sheet, from Chrome, Brave, Edge, or Arc via the Chromium browser extension, or from <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>. Native DRM-free PDFs live alongside your web articles in Queue so research papers and long essays stay readable offline.</p>

<h3>3. Highlights, Readwise Sync, and OAuth MCP</h3>
<p>Every passage you highlight and annotate gathers in <strong>Notebook</strong>, searchable from the <strong>Search</strong> tab. Under <strong>Settings &rarr; Connections</strong>, you can sync highlights with Readwise or connect external AI tools to your library using OAuth MCP (5 requests per day on Free, unlimited on Plus and Pro). You can request a portable copy of your library, highlights, and notes at <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a>. On-device Markdown or JSON export is only available when enabled.</p>

<h3>4. Bilingual Reading, AI Narration, and Folio</h3>
<p>ReaderPod adds three reading tools Omnivore never shipped together: <a href="/bilingual-reading">paragraph-by-paragraph bilingual translation</a> (up to 15 articles/month on Free, 150 on Plus, 500 on Pro), <a href="/listen-to-articles">read-along AI voice narration</a> (unlimited Standard voices on Plus; up to 5 hours/month of Frontier voices on Pro), and <a href="/guides/ai-reading-assistant-folio">Folio</a>, an in-reader AI assistant grounded in your current article and highlights (up to 30 queries/month on Free, 200 on Plus, 600 on Pro).</p>

<h2>Honest Tradeoffs to Weigh Before Switching</h2>
<p>Omnivore appealed to open-source enthusiasts and multi-platform power users, so check these boundaries before moving your library:</p>
<ul>
  <li><strong>No Android app or self-hosting:</strong> ReaderPod is a hosted service built for iPhone and iPad, with a companion web app and Chromium extension. If you require Android or want to run your own server, look at Readwise Reader or a self-hosted option.</li>
  <li><strong>Newsletter forwarding requires Plus or Pro:</strong> Free ($0) covers Queue, offline reading, DRM-free PDFs, highlights, 50 RSS feeds, up to 15 monthly translations, up to 30 Folio queries, and 5 daily MCP requests. Newsletter forwarding, Discover editorial picks, and Standard AI voices sit on Plus and Pro; Gmail sync is conditional on availability.</li>
  <li><strong>Private library isolation:</strong> Your saved articles, newsletters, highlights, and notes stay private to your account and never appear in public discovery feeds.</li>
</ul>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "Does ReaderPod replace Omnivore's newsletter inbox and RSS reader?",
        answer:
          "Yes. ReaderPod's Feeds tab combines RSS subscriptions (up to 50 on Free, 500 on Plus, and 2,000 on Pro) with newsletter forwarding via a personal @mail.getreaderpod.app address on Plus and Pro, with optional read-only Gmail sync only where available.",
      },
      {
        question: "Can I connect ReaderPod highlights to my note-taking or AI workflow?",
        answer:
          "Yes. ReaderPod supports Readwise highlight sync, portable library-copy requests via privacy@getreaderpod.app, and OAuth MCP connections (5 requests/day on Free, unlimited on Plus and Pro) so your AI tools can reference your personal library with your permission.",
      },
      {
        question: "How does ReaderPod's free plan compare to paid tiers?",
        answer:
          "Free ($0) gives you Queue, offline reading, highlights and notes, native DRM-free PDFs, 50 RSS feeds, up to 15 bilingual translations per month, up to 30 Folio queries per month, and 5 daily MCP requests. Plus ($9.99/mo or $83.99/yr) and Pro ($19.99/mo or $143.99/yr) expand quotas and add AI voices, newsletters, and Discover. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "Is there a trial before paying for Plus or Pro?",
        answer:
          "Eligible new accounts receive a complimentary 7-day free trial on sign-in with no payment card required. The trial ends with no automatic charge.",
      },
    ],
    ctaHeading: "Give your RSS feeds and highlights a calm iOS home",
    ctaBody:
      "Try ReaderPod on iPhone and iPad on Free with up to 50 RSS feeds and offline reading; eligible new accounts receive a 7-day free trial.",
    relatedPaths: [
      "/alternatives/pocket",
      "/guides/rss-newsletter-reader-iphone",
      "/guides/ai-reading-assistant-folio",
      "/compare/readwise-reader",
    ],
  },

  // 4. /compare/readwise-reader (Article)
  {
    path: "/compare/readwise-reader",
    lang: "en",
    title: "ReaderPod vs Readwise Reader: Honest iOS Comparison",
    metaDescription:
      "Compare ReaderPod bilingual reading and translated audio with Readwise Reader Ghostreader chat, Quick Lookup, MCP and cross-platform reading.",
    eyebrow: "App Comparison",
    h1: "ReaderPod vs Readwise Reader: Honest Comparison for iOS Readers",
    lead:
      "Readwise Reader is a powerhouse cross-platform inbox. ReaderPod is a calmer, native iPhone and iPad reading library with built-in bilingual translation and read-along AI voices.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "ReaderPod vs Readwise Reader", path: "/compare/readwise-reader" },
    ],
    alternates: [],
    bodyHtml: `<p><strong>ReaderPod</strong> and <strong>Readwise Reader</strong> both handle saved web articles, RSS feeds, newsletters, and PDFs, yet they optimize for different readers. Choose Readwise Reader for heavy desktop keyboard triage, Android support, and tight Readwise spaced-repetition bundles. Choose ReaderPod for a native iPhone and iPad reading experience, built-in paragraph-by-paragraph bilingual translation, natural AI narration, <strong>Folio</strong>, and a usable Free ($0) plan.</p>

<h2>Side-by-Side Feature Comparison</h2>
<p>Both products serve serious readers. The table below compares architecture, reading workflows, AI tools, and pricing models side by side.</p>
<table>
  <thead>
    <tr>
      <th>Category</th>
      <th>ReaderPod</th>
      <th>Readwise Reader</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Platforms</td>
      <td>Native iPhone &amp; iPad, iOS Share Sheet, Chromium extension, companion web app (<code>app.getreaderpod.app</code>)</td>
      <td>Web, macOS/Windows desktop, iOS, and Android</td>
    </tr>
    <tr>
      <td>Navigation structure</td>
      <td>Four primary tabs: Discover, Feeds, Queue, Search (plus Notebook &amp; Archive)</td>
      <td>Library, Feed, Shortlist, Later, Archive, and custom filtered views</td>
    </tr>
    <tr>
      <td>Bilingual side-by-side reading</td>
      <td>Native paragraph-by-paragraph translation with offline caching and translated audio</td>
      <td><a href="https://docs.readwise.io/reader/guides/ghostreader/quick-lookup">Quick Lookup</a> translates selections of 1–3 words on mobile; Ghostreader also supports translation prompts</td>
    </tr>
    <tr>
      <td>AI voice narration</td>
      <td>Unlimited Standard AI voices on Plus; up to 5h/mo Frontier AI voices on Pro, with synced captions</td>
      <td>Built-in text-to-speech playback</td>
    </tr>
    <tr>
      <td>In-reader AI assistant</td>
      <td>Folio (summaries, passage-grounded Q&amp;A, highlight context) + OAuth MCP</td>
      <td><a href="https://docs.readwise.io/reader/guides/ghostreader/chat">Ghostreader document chat</a>, custom prompts, summaries and definitions; <a href="https://docs.readwise.io/reader/guides/ghostreader/global">Global Ghostreader</a> searches your library on web and desktop</td>
    </tr>
    <tr>
      <td>RSS &amp; newsletters</td>
      <td>50 Free / 500 Plus / 2,000 Pro RSS; personal <code>@mail.getreaderpod.app</code> forwarding on Plus/Pro; Gmail sync where available</td>
      <td>RSS feeds and custom newsletter forwarding address</td>
    </tr>
    <tr>
      <td>Discovery</td>
      <td>Discover editorial carousels (Plus &amp; Pro)</td>
      <td>Focuses on your own saved sources and subscriptions</td>
    </tr>
    <tr>
      <td>Highlight ecosystem</td>
      <td>Notebook + Readwise sync + library-copy request + OAuth MCP</td>
      <td>Native Readwise sync, spaced repetition, note-app exports and <a href="https://docs.readwise.io/tools/mcp">Readwise MCP</a> for highlights and Reader documents</td>
    </tr>
    <tr>
      <td>Pricing &amp; free tier</td>
      <td>Free ($0), Plus ($9.99/mo or $83.99/yr), Pro ($19.99/mo or $143.99/yr); 7-day free trial for eligible new accounts</td>
      <td>Paid subscription required after free trial</td>
    </tr>
  </tbody>
</table>

<h2>Reading Feel on iPhone and iPad</h2>
<p>Readwise Reader feels like a high-velocity command center designed around desktop keyboard shortcuts, custom query views, and rapid inbox triage. That power pays off when you spend hours at a laptop clearing hundreds of documents a week.</p>
<p>ReaderPod takes the opposite approach on iPhone and iPad. Four clear tabs keep browsing (<strong>Discover</strong>), subscriptions (<strong>Feeds</strong>), committed reads (<strong>Queue</strong>), and retrieval (<strong>Search</strong>) separate. Inside an article, typography, margins, and page colors stay front and center so long essays feel like a quiet magazine rather than an email client.</p>

<h2>Bilingual Reading and Translated Audio</h2>
<p>Bilingual reading is one of the sharpest differences between the two apps. If you read English essays, technical blogs, or newsletters as a second-language reader, ReaderPod lets you toggle <a href="/bilingual-reading">paragraph-by-paragraph bilingual translation</a> inside the reader and keep that translation cached offline. Reopening an already-translated article never counts twice against your monthly allowance (15/month on Free, 150/month on Plus, 500/month on Pro).</p>
<p>You can also listen to the translated audio track with synced highlighted captions on Plus and Pro. Readwise Reader offers Quick Lookup for selections of 1–3 words on mobile and Ghostreader translation prompts. ReaderPod emphasizes reading a complete article alongside its translation, including translated narration.</p>

<h2>Folio vs Ghostreader</h2>
<p>Ghostreader offers <a href="https://docs.readwise.io/reader/guides/ghostreader/chat">document chat</a> about the text and reading position, along with custom prompts. <a href="https://docs.readwise.io/reader/guides/ghostreader/global">Global Ghostreader</a> can answer library-wide questions with source citations on web and desktop. <strong>Folio</strong> focuses on calm, in-the-moment comprehension inside the article you are reading: summarizing long pieces before you dive in, answering questions grounded in specific paragraphs and highlights, and explaining unfamiliar references without pulling you out of the text.</p>
<p>Both apps support external AI workflows. The <a href="https://docs.readwise.io/tools/mcp">Readwise MCP server</a> connects compatible assistants to highlights and Reader documents. ReaderPod supports <strong>OAuth MCP</strong> (5 requests/day on Free, unlimited on Plus and Pro), allowing you to connect external AI assistants to your reading library under your own authorization.</p>

<h2>Native PDFs, Browser Capture, and Plan Structure</h2>
<p>Both apps handle long-form PDFs and browser saving, yet their entry points differ. Readwise Reader requires a paid subscription once its trial ends. ReaderPod gives you a <strong>Free ($0)</strong> tier covering Queue, offline reading, native DRM-free PDFs, highlights and notes, the iOS Share Sheet, the Chromium browser extension (Chrome, Brave, Edge, and Arc), the companion web app at <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>, up to 50 RSS feeds, up to 15 bilingual translations per month, up to 30 Folio queries per month, and 5 MCP OAuth requests per day.</p>
<p>Upgrading to <strong>ReaderPod Plus ($9.99/month or $83.99/year)</strong> unlocks unlimited Standard AI voices, Discover editorial picks, newsletter forwarding (<code>@mail.getreaderpod.app</code>) and opt-in read-only Gmail sync where available, 500 RSS feeds, up to 150 monthly translations, up to 200 Folio queries, and unlimited MCP access. <strong>ReaderPod Pro ($19.99/month or $143.99/year)</strong> raises limits to 2,000 RSS feeds, up to 500 monthly translations, up to 600 Folio queries, and up to 5 hours per month of Frontier AI voices with fallback to unlimited Standard voices.</p>

<h2>You Do Not Have to Abandon Readwise Highlights</h2>
<p>Many readers already keep years of Kindle and web highlights inside Readwise. ReaderPod includes Readwise highlight sync under <strong>Settings &rarr; Connections</strong>, so you can read, translate, and listen in ReaderPod on iPhone and iPad while sending your highlights back to Readwise.</p>

<h2>Who Should Choose Readwise Reader vs ReaderPod</h2>
<ul>
  <li><strong>Pick Readwise Reader if</strong> you need an Android app, rely on desktop keyboard shortcuts and custom filtered views, want EPUB reading today, or prefer Readwise's all-in-one spaced-repetition review suite.</li>
  <li><strong>Pick ReaderPod if</strong> your serious reading happens on iPhone and iPad, you read across languages and want native side-by-side bilingual translation, you listen to articles with Standard or Frontier AI voices, you want a Free ($0) tier, or you prefer a quieter editorial layout with Folio.</li>
</ul>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "What is the main difference between ReaderPod and Readwise Reader?",
        answer:
          "Readwise Reader is a cross-platform triage and research workspace with deep desktop shortcuts and Android support. ReaderPod is a native iPhone and iPad reading library focused on calm editorial reading, built-in side-by-side bilingual translation, natural AI narration, Folio, and a usable Free ($0) tier.",
      },
      {
        question: "Can I sync my ReaderPod highlights to Readwise?",
        answer:
          "Yes. ReaderPod supports Readwise highlight sync in Settings -> Connections, so you can read and annotate in ReaderPod while keeping your existing Readwise highlight archive updated.",
      },
      {
        question: "Does ReaderPod offer a free tier unlike Readwise Reader?",
        answer:
          "Yes. ReaderPod offers a Free ($0) tier covering Queue, offline reading, highlights and notes, native DRM-free PDFs, 50 RSS feeds, up to 15 bilingual translations per month, up to 30 Folio queries per month, and 5 MCP OAuth requests per day, plus a 7-day free trial for eligible new accounts. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "Which app is better for bilingual reading?",
        answer:
          "ReaderPod is built for bilingual reading, offering native paragraph-by-paragraph side-by-side translation, offline persistence for translated articles, translated AI audio narration, and seven app interface languages.",
      },
    ],
    ctaHeading: "Experience a calmer iOS reader with bilingual tools",
    ctaBody:
      "Download ReaderPod for iPhone and iPad and explore offline reading, bilingual translation, AI voices, and Folio during the 7-day free trial for eligible new accounts.",
    relatedPaths: [
      "/compare/matter",
      "/bilingual-reading",
      "/guides/ai-reading-assistant-folio",
      "/alternatives/pocket",
    ],
  },

  // 5. /compare/matter (Article)
  {
    path: "/compare/matter",
    lang: "en",
    title: "ReaderPod vs Matter: Comparing iOS Read-It-Later Apps",
    metaDescription:
      "Compare ReaderPod bilingual reading and translated audio with Matter Co-Reader, Mac beta, RSS, narration and Pro library integrations for iPhone and iPad.",
    eyebrow: "App Comparison",
    h1: "ReaderPod vs Matter: Comparing iOS Read-It-Later Apps",
    lead:
      "Both ReaderPod and Matter care about clean reading on iPhone and iPad. Here is how they differ across privacy, Discover, bilingual translation, Folio, audio, and RSS scale.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "ReaderPod vs Matter", path: "/compare/matter" },
    ],
    alternates: [],
    bodyHtml: `<p><strong>ReaderPod</strong> and <strong>Matter</strong> both target iPhone and iPad readers who value clean typography and audio listening, yet their designs diverge fast. Matter offers curated discovery, article narration and in-reader questions via Co-Reader. ReaderPod combines a private-by-default library, offline reading, paragraph-by-paragraph bilingual translation, <strong>Folio</strong>, up to 2,000 RSS feeds, and OAuth MCP connections.</p>

<h2>Side-by-Side Comparison: ReaderPod vs Matter</h2>
<p>This table compares core daily workflows across both iOS reading apps.</p>
<table>
  <thead>
    <tr>
      <th>Feature</th>
      <th>ReaderPod</th>
      <th>Matter</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Platforms</td>
      <td>Native iPhone &amp; iPad, iOS Share Sheet, Chromium extension, web app (<code>app.getreaderpod.app</code>)</td>
      <td>iOS app, web reader, browser extensions and <a href="https://github.com/getmatterapp/matter-mac">Mac beta</a></td>
    </tr>
    <tr>
      <td>Discovery model</td>
      <td><strong>Discover</strong> editorial carousels (Plus &amp; Pro); private library stays isolated</td>
      <td>Curated reading recommendations and writer discovery</td>
    </tr>
    <tr>
      <td>RSS feeds &amp; Following</td>
      <td>Up to 50 Free, 500 Plus, 2,000 Pro in <strong>Feeds</strong></td>
      <td>Supports RSS and newsletter subscriptions</td>
    </tr>
    <tr>
      <td>Newsletter capture</td>
      <td>Personal <code>@mail.getreaderpod.app</code> forwarding address (Plus &amp; Pro); opt-in read-only Gmail sync where available</td>
      <td>Newsletter forwarding address and Gmail integration</td>
    </tr>
    <tr>
      <td>Bilingual side-by-side translation</td>
      <td>Built-in paragraph-by-paragraph translation + translated audio + offline caching</td>
      <td>Co-Reader and narration; equivalent full-article bilingual layout not established in these sources</td>
    </tr>
    <tr>
      <td>AI reading assistant</td>
      <td><strong>Folio</strong> grounded in paragraphs and highlights (30 Free / 200 Plus / 600 Pro monthly queries)</td>
      <td><a href="https://www.getmatter.com/">Co-Reader</a> answers questions as you read, powered by Perplexity</td>
    </tr>
    <tr>
      <td>AI voice narration</td>
      <td>Unlimited Standard AI voices on Plus; up to 5h/mo Frontier AI voices on Pro, with synced captions</td>
      <td>Built-in audio narration and queue</td>
    </tr>
    <tr>
      <td>External AI &amp; highlight workflows</td>
      <td>Readwise sync, library-copy request, OAuth MCP (5/day Free, unlimited Plus/Pro)</td>
      <td>Readwise, Obsidian and note integrations; <a href="https://docs.getmatter.com/api/authentication">Pro library API</a> and <a href="https://github.com/getmatterapp/matter-cli">official command-line client</a> for external tools</td>
    </tr>
    <tr>
      <td>Pricing</td>
      <td>Free ($0), Plus ($9.99/mo or $83.99/yr), Pro ($19.99/mo or $143.99/yr); 7-day trial for eligible new accounts</td>
      <td>Freemium with paid subscription tier</td>
    </tr>
  </tbody>
</table>

<h2>Discovery and Personal Reading Libraries</h2>
<p>Matter offers curated recommendations and ways to discover writers. Discovery features do not tell us whether another app shares a reader’s private library. Choose based on the reading experience and the documented privacy policy.</p>
<p>ReaderPod separates discovery from your private reading room. On Plus and Pro, the <strong>Discover</strong> tab presents editorial carousels tailored to your topics without turning your personal reading into a social profile. Your saved articles, highlights, notes, forwarded newsletters, and DRM-free PDFs stay isolated to your account and never leak into public feeds.</p>

<h2>Bilingual Reading and Multilingual Support</h2>
<p>Readers who read across English, Chinese, Japanese, French, Spanish, or Korean often hit a wall in monolingual read-it-later apps. ReaderPod includes seven app locales and native <a href="/bilingual-reading">side-by-side bilingual translation</a> inside the reader. You can inspect original wording alongside the translation, save the translated copy offline, and even listen to the translated text read aloud with synced captions.</p>

<h2>Audio Listening and Folio Comprehension</h2>
<p>Both apps let you turn saved essays into spoken audio during commutes or walks. ReaderPod Plus ($9.99/month or $83.99/year) includes unlimited Standard AI voices with highlighted read-along captions, while Pro ($19.99/month or $143.99/year) adds up to 5 hours per month of Frontier AI voices with fallback to unlimited Standard voices.</p>
<p>Both apps offer in-reader Q&amp;A: Matter provides Co-Reader and ReaderPod offers <strong>Folio</strong>, which answers questions anchored to the passage in front of you. When an essay cites an unfamiliar economic concept or historical reference, you ask Folio without copying text into a separate chat app. You can also connect external AI tools to your personal library through OAuth MCP. Matter documents a Pro library API with an account-scoped personal token for reading and writing library data, as well as its official command-line client.</p>

<h2>RSS Scale, Native PDFs, and Transparent Tiers</h2>
<p>ReaderPod gives subscriptions their own dedicated <strong>Feeds</strong> tab so daily posts never clutter the articles you placed in <strong>Queue</strong>. Free ($0) accounts follow up to 50 RSS sources and include Queue, offline reading, native DRM-free PDFs, highlights and notes in <strong>Notebook</strong>, the iOS Share Sheet, the Chromium extension, <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>, up to 15 monthly bilingual translations, up to 30 Folio queries, and 5 daily MCP OAuth requests. Note that AI voices, newsletter forwarding, Gmail sync, and Discover editorial picks are not included on Free.</p>
<p>ReaderPod Plus ($9.99/month or $83.99/year) raises the ceiling to 500 RSS sources and adds unlimited Standard AI voices, Discover editorial picks, newsletter forwarding (<code>@mail.getreaderpod.app</code>), opt-in read-only Gmail sync where available, up to 150 monthly translations, up to 200 Folio queries, and unlimited MCP access. Pro ($19.99/month or $143.99/year) expands limits to 2,000 feeds, up to 500 monthly translations, up to 600 Folio queries, and up to 5 hours per month of Frontier AI voices.</p>

<h2>Who Should Choose Matter vs ReaderPod</h2>
<ul>
  <li><strong>Choose Matter</strong> if you prefer Matter's curated recommendations, Co-Reader, audio and highlighting, or want to try its Mac beta.</li>
  <li><strong>Choose ReaderPod</strong> if you prefer a personal reading library, need native side-by-side bilingual translation and translated audio, want Folio passage-grounded Q&amp;A and OAuth MCP access, or maintain a large RSS and newsletter list up to 2,000 sources.</li>
</ul>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "How is ReaderPod different from Matter?",
        answer:
          "Both apps offer AI reading assistance and external library connections. Matter has Co-Reader and a Pro library API with an official command-line client. ReaderPod focuses on native side-by-side bilingual translation, translated AI audio, Folio passage-grounded Q&A, and OAuth MCP access.",
      },
      {
        question: "Does ReaderPod support Gmail newsletter sync like Matter?",
        answer:
          "ReaderPod Plus ($9.99/mo or $83.99/yr) and Pro ($19.99/mo or $143.99/yr) include a personal @mail.getreaderpod.app forwarding address. Direct Gmail sync is optional and read-only where available; it requires separate consent.",
      },
      {
        question: "Which app has better tools for reading foreign-language articles?",
        answer:
          "ReaderPod includes built-in paragraph-by-paragraph bilingual translation (up to 15 articles/mo on Free, 150 on Plus, 500 on Pro), offline translation persistence, translated AI audio narration, and seven interface languages. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "Can I try ReaderPod without entering payment details?",
        answer:
          "Yes. Eligible new accounts receive a 7-day free trial on sign-in with no payment card required, plus a Free ($0) tier.",
      },
    ],
    ctaHeading: "Try a private, bilingual-ready iOS reading library",
    ctaBody:
      "Install ReaderPod on iPhone and iPad for offline reading, Feeds, AI narration, and Folio during the complimentary 7-day trial for eligible new accounts.",
    relatedPaths: [
      "/compare/readwise-reader",
      "/alternatives/pocket",
      "/guides/rss-newsletter-reader-iphone",
      "/bilingual-reading",
    ],
  },

  // 6. /bilingual-reading (Article)
  {
    path: "/bilingual-reading",
    lang: "en",
    title: "Bilingual Reading on iPhone and iPad: Side-by-Side Guide",
    metaDescription:
      "Read long-form articles side by side in two languages on iPhone and iPad. Learn how paragraph translation, translated audio, offline caching, and Folio work.",
    eyebrow: "Bilingual Reading Guide",
    h1: "Bilingual Reading on iPhone and iPad: Read Articles Side by Side",
    lead:
      "Paragraph-by-paragraph bilingual reading lets you follow foreign-language essays, research, and newsletters without losing the author's original phrasing.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Bilingual Reading", path: "/bilingual-reading" },
    ],
    alternates: bilingualAlternates("/bilingual-reading", "/zh/bilingual-reading"),
    bodyHtml: `<p><strong>Paragraph-by-paragraph bilingual reading</strong> pairs each original paragraph with its translation on the same screen so you read foreign-language articles at full speed while keeping the source wording in view. On iPhone and iPad, <strong>ReaderPod</strong> builds this mode into an offline article reader alongside translated AI audio and <strong>Folio</strong> context explanations, starting with 15 translated articles per month on Free ($0).</p>

<h2>Why Side-by-Side Paragraphs Beat Full-Page Browser Translation</h2>
<p>Browser translation replaces every word on a page at once. That works for restaurant menus and shipping forms, yet it breaks down on thoughtful journalism, technical essays, and newsletters. Technical terms get flattened into awkward phrasing, cultural idioms lose their tone, and you have no way to verify what the writer said without toggling the entire page back and forth.</p>
<p>Copying single paragraphs into a separate translator app creates a different problem: constant app switching kills reading rhythm. Placing the translated paragraph beneath or beside the original lets your eyes stay on the source text when it is clear and glance at the translation when a dense sentence slows you down.</p>

<h2>Bilingual Reading Modes Inside ReaderPod</h2>
<p>ReaderPod keeps original text, translated text, and audio playback connected to the same paragraph structure so switching modes never loses your place.</p>
<table>
  <thead>
    <tr>
      <th>Reading Mode</th>
      <th>What You See or Hear</th>
      <th>Best Use Case</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Original text only</td>
      <td>Clean article-first typography in the source language</td>
      <td>Comfortable reading when you want zero visual translation hints</td>
    </tr>
    <tr>
      <td>Side-by-side bilingual paragraphs</td>
      <td>Each original paragraph paired with its translated paragraph</td>
      <td>Deep reading of English essays, technical blogs, and foreign press</td>
    </tr>
    <tr>
      <td>Translated reading view</td>
      <td>Focused reading in your target language with quick return to original</td>
      <td>Fast scanning of long reports when speed matters most</td>
    </tr>
    <tr>
      <td>Original AI audio</td>
      <td>Natural narration in the source language with synced captions</td>
      <td>Listening practice and shadowing native phrasing</td>
    </tr>
    <tr>
      <td>Translated AI audio</td>
      <td>Natural narration of the translated article with synced captions</td>
      <td>Finishing foreign-language newsletters during a walk or commute</td>
    </tr>
  </tbody>
</table>

<h2>How Bilingual Reading Works Step by Step</h2>
<p>If the piece is still in your browser, follow our <a href="/guides/save-articles-iphone">guide to saving an article in Queue</a> before turning on translation.</p>
<ol>
  <li><strong>Save any web article, newsletter, or feed post:</strong> Send a link from Safari using the iOS Share Sheet, save from Chrome, Brave, Edge, or Arc with the Chromium browser extension, paste a URL into <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>, or open a story from <strong>Feeds</strong> or <strong>Discover</strong>.</li>
  <li><strong>Toggle bilingual translation inside the reader:</strong> Tap the translation control to generate paragraph-by-paragraph translation (supporting English to Simplified Chinese and language-independent reading workflows across ReaderPod's seven app locales: English, Simplified Chinese, Traditional Chinese, French, Japanese, Spanish, and Korean).</li>
  <li><strong>Keep translations saved offline:</strong> Once translated, your private translation remains saved with that article in your library so you can reopen it on a flight or subway without an internet connection. Reopening an already-translated article never double-counts against your monthly allowance.</li>
  <li><strong>Ask Folio about nuance, idioms, or background:</strong> Highlight a dense passage and ask <strong>Folio</strong> why the author chose a specific metaphor, what an industry acronym means, or how an argument connects to an earlier paragraph.</li>
  <li><strong>Switch to translated audio anytime:</strong> On Plus and Pro, tap play to listen to either the original article or the translated version with synchronized highlighted text, then switch back to reading at the exact paragraph.</li>
</ol>

<h2>Bilingual Translation Allowances by Plan</h2>
<p>ReaderPod counts bilingual translations per unique article each month rather than per tap or per paragraph. Reopening a translated article in Queue or Archive uses zero additional quota.</p>
<table>
  <thead>
    <tr>
      <th>Plan</th>
      <th>Price</th>
      <th>Bilingual Translations</th>
      <th>Translated AI Audio</th>
      <th>Folio Queries</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Free</td>
      <td>$0</td>
      <td>Up to 15 unique articles/month</td>
      <td>Not included</td>
      <td>Up to 30/month</td>
    </tr>
    <tr>
      <td>ReaderPod Plus</td>
      <td>$9.99/mo or $83.99/yr</td>
      <td>Up to 150 unique articles/month</td>
      <td>Unlimited Standard AI voices</td>
      <td>Up to 200/month</td>
    </tr>
    <tr>
      <td>ReaderPod Pro</td>
      <td>$19.99/mo or $143.99/yr</td>
      <td>Up to 500 unique articles/month</td>
      <td>Up to 5h/mo Frontier AI voices, then unlimited Standard</td>
      <td>Up to 600/month</td>
    </tr>
  </tbody>
</table>

<h2>Building a Sustainable Cross-Language Reading Habit</h2>
<p>Readers who try to translate every single word burn out within a week. A steadier approach uses ReaderPod's tabs together: follow international writers and engineering blogs in <strong>Feeds</strong>, send one long essay a day to <strong>Queue</strong>, read with bilingual paragraphs enabled while highlighting useful expressions in <strong>Notebook</strong>, and listen to the original or translated audio later to reinforce comprehension.</p>
<p>Because ReaderPod preserves headings, code blocks, pull quotes, and article images alongside the bilingual text, technical essays and Substack newsletters stay readable rather than collapsing into plain unformatted walls of text. Highlights you mark while reading in bilingual mode stay attached to the article in <strong>Notebook</strong> and can sync with Readwise when you want to review vocabulary or research notes later. You can request a portable library copy at <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a>.</p>
<p>Eligible new accounts start with a 7-day free trial (no payment card required), giving you room to test bilingual reading, translated narration, and Folio on your real reading list before choosing Free, Plus, or Pro.</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "How does ReaderPod count monthly bilingual translations?",
        answer:
          "ReaderPod counts bilingual translations per unique article each month (15 on Free, 150 on Plus, and 500 on Pro). Reopening an already-translated article in your library never counts a second time. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "Do bilingual translations work offline on iPhone and iPad?",
        answer:
          "Yes. After you translate an article, the saved private translation stays with that article in your ReaderPod library so you can read it offline on flights or commutes until you delete it.",
      },
      {
        question: "Can I listen to the translated version of an article?",
        answer:
          "Yes. On ReaderPod Plus and Pro, you can play either the original language audio or the translated audio with read-along highlighted captions.",
      },
      {
        question: "Which interface languages does ReaderPod support?",
        answer:
          "ReaderPod supports seven app locales: English, Simplified Chinese, Traditional Chinese, French, Japanese, Spanish, and Korean.",
      },
    ],
    ctaHeading: "Read across languages without leaving the page",
    ctaBody:
      "Download ReaderPod for iPhone and iPad and start with up to 15 free bilingual article translations a month, subject to separate daily and monthly AI usage allowances. Eligible new accounts receive a complimentary 7-day trial.",
    relatedPaths: [
      "/listen-to-articles",
      "/guides/ai-reading-assistant-folio",
      "/compare/readwise-reader",
      "/alternatives/pocket",
    ],
  },

  // 7. /listen-to-articles (Article)
  {
    path: "/listen-to-articles",
    lang: "en",
    title: "How to Listen to Web Articles on iPhone and iPad",
    metaDescription:
      "Turn saved web articles, newsletters, and PDFs into natural AI audio on iPhone and iPad with synced captions, speed controls, translated voices, and Queue.",
    eyebrow: "Audio Reading Guide",
    h1: "How to Listen to Web Articles on iPhone and iPad",
    lead:
      "Turn saved essays, newsletters, and RSS posts into natural AI narration with synced highlighted captions, playback speed controls, and Queue continuity.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Listen to Articles", path: "/listen-to-articles" },
    ],
    alternates: bilingualAlternates("/listen-to-articles", "/zh/listen-to-articles"),
    bodyHtml: `<p>To listen to web articles on iPhone and iPad without robotic voices reading navigation menus aloud, save them into an article-first audio reader. <strong>ReaderPod</strong> converts articles, newsletters, and RSS posts in your <strong>Queue</strong> into natural AI narration with synced read-along captions, variable speed, sleep timers, and support for both original and translated audio on Plus and Pro.</p>

<h2>Safari Listening and Dedicated Article Audio</h2>
<p>For a supported webpage, Safari offers <a href="https://support.apple.com/guide/iphone/listen-to-a-webpage-iph449fc616c/ios">Listen to Page</a> without a ReaderPod subscription. Safari Reader can also simplify supported pages for reading. ReaderPod is useful if you want a personal saved-article queue, synced captions, or original and translated AI narration on an eligible plan.</p>
<p>An article-first reading app extracts the clean story first and pairs audio playback with the exact paragraph on screen. You hear the essay itself, jump back thirty seconds when a sentence catches your attention, highlight a quote with one tap, and resume silent reading at the exact line when you sit down.</p>

<h2>How to Turn Saved Articles Into Spoken Audio in ReaderPod</h2>
<p>Start with the <a href="/guides/save-articles-iphone">guide to collecting web articles in Queue</a> if you have not yet saved the pieces you want to hear.</p>
<ol>
  <li><strong>Collect articles into Queue:</strong> Save essays from Safari via the iOS Share Sheet, save from Chrome, Brave, Edge, or Arc using the Chromium browser extension, paste URLs into <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>, or move favorite issues from <strong>Feeds</strong> into <strong>Queue</strong>.</li>
  <li><strong>Start read-along AI playback:</strong> Open any saved article and tap the audio control to begin narration. As the voice speaks, ReaderPod highlights the active text in sync so you can follow along on screen or lock your iPhone and listen through headphones.</li>
  <li><strong>Tune speed and sleep timer:</strong> Adjust playback speed for brisk news digests or slower technical essays, and set a sleep timer when listening at night.</li>
  <li><strong>Switch between original and translated audio:</strong> For foreign-language pieces you translated with <a href="/bilingual-reading">bilingual reading</a>, choose whether to hear the original language or the translated narration.</li>
  <li><strong>Capture quotes and ask Folio:</strong> Pause playback to highlight a passage into <strong>Notebook</strong> or ask <a href="/guides/ai-reading-assistant-folio">Folio</a> to explain an unfamiliar term before pressing play again.</li>
</ol>

<h2>Standard AI Voices vs Frontier AI Voices</h2>
<p>ReaderPod offers two AI voice tiers on paid plans with unlimited entitled Standard voices and bounded Frontier narration.</p>
<table>
  <thead>
    <tr>
      <th>Plan</th>
      <th>Price</th>
      <th>AI Voice Narration</th>
      <th>What Happens After Monthly Limit</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Free</td>
      <td>$0</td>
      <td>Not included (visual reading, offline Queue, PDFs, up to 15 translations/mo, up to 30 Folio queries/mo)</td>
      <td>Upgrade to Plus or Pro for AI narration</td>
    </tr>
    <tr>
      <td>ReaderPod Plus</td>
      <td>$9.99/mo or $83.99/yr</td>
      <td>Unlimited Standard AI voices with synced captions</td>
      <td>No monthly hour cap on Standard AI voices</td>
    </tr>
    <tr>
      <td>ReaderPod Pro</td>
      <td>$19.99/mo or $143.99/yr</td>
      <td>Up to 5 hours/month of Frontier AI voices + unlimited Standard AI voices</td>
      <td>Falls back to unlimited Standard AI voices when the Frontier allowance is reached</td>
    </tr>
  </tbody>
</table>

<h3>When Standard AI Voices Are Enough</h3>
<p>Standard AI voices on ReaderPod Plus handle everyday commutes, morning newsletter catch-up, industry news, and fast 1.5x listening without worrying about remaining minutes. Because Standard voices are unlimited on Plus and Pro, you can play through your entire Queue all week.</p>

<h3>When Frontier AI Voices Shine</h3>
<p>Frontier AI voices on ReaderPod Pro deliver warmer pacing, nuanced inflection, and natural pauses on 4,000-word essays, investigative profiles, and narrative journalism. Pro offers up to 5 hours (300 minutes) each month, subject to shared AI usage limits which can restrict Frontier narration earlier; when the Frontier allowance is reached, Standard voices remain available.</p>

<h2>Building a Commute-Ready Reading Queue</h2>
<p>Listening works best when you separate discovery from playback. Skim new issues in <strong>Feeds</strong> or editorial picks in <strong>Discover</strong> (Plus and Pro) over morning coffee, send three or four pieces into <strong>Queue</strong>, and press play when you walk out the door. Lock your iPhone to control playback from the Lock Screen or headphones, then pick up the same essay on your iPad at home with your reading position and highlights intact.</p>
<p>This workflow also turns long email newsletters and multi-part RSS essays into an on-demand audio stream without filling up your podcast app. Articles you finish move into <strong>Archive</strong>, while passages you highlight stay searchable inside <strong>Notebook</strong> and <strong>Search</strong>. Every eligible new account receives a 7-day free trial on sign-in with no payment card required, so you can test synced captions, Standard voices, and Queue listening on your own commute before subscribing.</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "Can I listen to web articles with AI voices on ReaderPod's Free plan?",
        answer:
          "No. AI voice narration is not included on the Free ($0) plan. Unlimited Standard AI voices are included on ReaderPod Plus ($9.99/mo or $83.99/yr), and up to 5 hours/month of Frontier AI voices, subject to shared AI usage limits, plus unlimited Standard voices are included on ReaderPod Pro ($19.99/mo or $143.99/yr).",
      },
      {
        question: "What happens if I use all 5 hours of Frontier AI voices on ReaderPod Pro?",
        answer:
          "When your Frontier voice allowance or shared AI usage limit is reached, ReaderPod falls back to unlimited Standard AI voices. This may happen before five hours of Frontier narration.",
      },
      {
        question: "Does ReaderPod highlight text as it reads aloud?",
        answer:
          "Yes. ReaderPod provides read-along AI narration with synchronized highlighted text, allowing you to follow along on screen, tap any paragraph to jump there, or switch back to silent reading at the exact spot.",
      },
      {
        question: "Can I listen to translated articles on iPhone and iPad?",
        answer:
          "Yes. On Plus and Pro, you can listen to either the original article or its translated version with synced captions.",
      },
    ],
    ctaHeading: "Turn your saved Queue into a calm audio stream",
    ctaBody:
      "Try ReaderPod on iPhone and iPad to hear saved articles and newsletters with synced read-along captions on eligible paid plans or during the 7-day free trial for eligible new accounts.",
    relatedPaths: [
      "/bilingual-reading",
      "/guides/rss-newsletter-reader-iphone",
      "/alternatives/pocket",
      "/compare/matter",
    ],
  },

  // 8. /guides/rss-newsletter-reader-iphone (Article)
  {
    path: "/guides/rss-newsletter-reader-iphone",
    lang: "en",
    title: "RSS and Newsletter Reader for iPhone and iPad",
    metaDescription:
      "Read RSS and newsletters on iPhone and iPad. Compare forwarding addresses, optional Gmail sync where available, feed limits, and Feeds vs Queue triage.",
    eyebrow: "Feeds & Newsletters",
    h1: "RSS and Newsletter Reader for iPhone and iPad Without Inbox Clutter",
    lead:
      "Keep newsletters out of your work inbox, follow independent writers via RSS, and separate daily browsing from the essays you plan to finish.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "RSS & Newsletter Reader", path: "/guides/rss-newsletter-reader-iphone" },
    ],
    alternates: bilingualAlternates("/guides/rss-newsletter-reader-iphone", "/zh/rss-newsletter-reader-iphone"),
    bodyHtml: `<p>Combining RSS feeds and email newsletters inside a dedicated iOS reading app keeps thoughtful writing out of your work inbox. <strong>ReaderPod</strong> gathers your RSS subscriptions, followed writers, personal <code>@mail.getreaderpod.app</code> newsletter forwards, and optional read-only Gmail newsletter sync where available inside the <strong>Feeds</strong> tab, separate from your saved reading <strong>Queue</strong> and <strong>Discover</strong> editorial picks.</p>

<h2>Why Email Inboxes Break Long-Form Reading</h2>
<p>Email mixes urgent tasks with leisure reading. A 3,000-word weekly essay arrives sandwiched between a calendar change, a bank receipt, and a Slack digest. You either archive the essay unread to reach inbox zero or leave it flagged until fifty unread newsletters turn email into a source of stress.</p>
<p>Moving newsletters and RSS feeds into one reading library solves that friction. Every publication appears in the same clean typography, supports offline reading, and shares your highlights, bilingual translation, audio narration, and <strong>Folio</strong> assistant.</p>

<h2>Separating Discover, Feeds, and Queue</h2>
<p>Many feed readers fail because they dump every incoming post into the same list as articles you saved on purpose. ReaderPod uses four distinct primary tabs so every screen has one clear job:</p>
<ul>
  <li><strong>Discover:</strong> Editorial carousels on Plus and Pro for finding new stories outside your existing subscriptions.</li>
  <li><strong>Feeds:</strong> Incoming posts from RSS feeds, followed writers, and newsletters. Skim at your own pace without guilt over unread counts.</li>
  <li><strong>Queue:</strong> Your personal reading and listening commitment list, including articles promoted from Feeds, web links saved via the iOS Share Sheet or Chromium browser extension, and native DRM-free PDFs.</li>
  <li><strong>Search:</strong> Fast search across the catalog and your private library, backed by <strong>Notebook</strong> (highlights and notes) and <strong>Archive</strong>.</li>
</ul>

<h2>Two Ways to Bring Newsletters Into Feeds</h2>
<p>On ReaderPod Plus ($9.99/month or $83.99/year) and Pro ($19.99/month or $143.99/year), use forwarding or, where available, Gmail sync to bring newsletters in <strong>Feeds</strong>:</p>
<h3>1. Personal <code>@mail.getreaderpod.app</code> Forwarding Address</h3>
<p>Open <strong>Settings &rarr; Connections</strong> (or <strong>Add Sources</strong>) to copy your personal <code>@mail.getreaderpod.app</code> address. Use it when subscribing to new Substack, Beehiiv, Ghost, or independent newsletters, or set up a simple forwarding rule from your existing email provider. Every new issue lands in <strong>Feeds</strong> as a clean article, isolated to your private account.</p>

<h3>2. Optional Read-Only Gmail Sync Where Available</h3>
<p>If you already subscribe to dozens of newsletters in Gmail and do not want to update every subscription by hand, ReaderPod offers optional read-only Gmail newsletter sync where the feature is available. Otherwise use your personal forwarding address. Signing in with Google never grants Gmail access on its own; connecting Gmail is a separate opt-in that reads only newsletter messages you choose to sync and never sends, modifies, or deletes email. You can disconnect Gmail anytime in app settings or your Google Account security settings.</p>

<h2>RSS, OPML Subscriptions, and Tier Limits</h2>
<p>Whether you follow ten independent engineering blogs or maintain a curated OPML subscription list of hundreds of publications, ReaderPod scales across three transparent tiers.</p>
<table>
  <thead>
    <tr>
      <th>Plan</th>
      <th>Price</th>
      <th>RSS Feeds &amp; Following</th>
      <th>Newsletter Forwarding &amp; Gmail Sync</th>
      <th>Discover Editorial Picks</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Free</td>
      <td>$0</td>
      <td>Up to 50 feeds</td>
      <td>Not included</td>
      <td>Not included</td>
    </tr>
    <tr>
      <td>ReaderPod Plus</td>
      <td>$9.99/mo or $83.99/yr</td>
      <td>Up to 500 feeds</td>
      <td>Included (<code>@mail.getreaderpod.app</code>; opt-in Gmail sync where available)</td>
      <td>Included</td>
    </tr>
    <tr>
      <td>ReaderPod Pro</td>
      <td>$19.99/mo or $143.99/yr</td>
      <td>Up to 2,000 feeds</td>
      <td>Included (<code>@mail.getreaderpod.app</code>; opt-in Gmail sync where available)</td>
      <td>Included</td>
    </tr>
  </tbody>
</table>

<h2>A Calm Five-Minute Morning Triage Routine</h2>
<p>Feeds handles incoming subscriptions; if you discover a single story outside those subscriptions, <a href="/guides/save-articles-iphone">save its web link directly for later</a>.</p>
<p>Treating <strong>Feeds</strong> like a river and <strong>Queue</strong> like a bookshelf keeps reading sustainable even with hundreds of subscriptions:</p>
<ol>
  <li><strong>Skim Feeds once or twice a day:</strong> Open <strong>Feeds</strong> on iPhone or iPad, read short updates in place, and skip headlines that do not earn your time today.</li>
  <li><strong>Promote keepers to Queue:</strong> Send long essays, research posts, and deep newsletters to <strong>Queue</strong> so they wait for quiet evening reading or <a href="/listen-to-articles">commute AI audio</a>.</li>
  <li><strong>Translate or query without switching apps:</strong> Turn on <a href="/bilingual-reading">bilingual reading</a> for foreign-language newsletters or ask <a href="/guides/ai-reading-assistant-folio">Folio</a> to summarize a dense industry brief before committing twenty minutes.</li>
</ol>
<p>Your forwarded newsletters and private subscriptions remain isolated to your ReaderPod account and never appear in public <strong>Discover</strong> carousels. You can also save standalone essays from Safari via the iOS Share Sheet, from Chrome, Brave, Edge, or Arc using the Chromium browser extension, or from <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>. Eligible new accounts receive a 7-day free trial with no payment card required, letting you test newsletter forwarding and higher RSS limits alongside your Free tier options.</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "How many RSS feeds can I follow in ReaderPod?",
        answer:
          "ReaderPod supports up to 50 RSS feeds and Following sources on Free ($0), up to 500 on Plus ($9.99/mo or $83.99/yr), and up to 2,000 on Pro ($19.99/mo or $143.99/yr).",
      },
      {
        question: "Do I have to connect Gmail to read newsletters in ReaderPod?",
        answer:
          "No. On Plus and Pro, you can use your personal @mail.getreaderpod.app forwarding address without ever connecting Gmail. Gmail sync is an optional read-only connection where available; if shown, it requires separate consent and can be revoked. Google sign-in alone does not connect Gmail.",
      },
      {
        question: "Are newsletter forwarding and Gmail sync available on the Free plan?",
        answer:
          "No. The Free ($0) plan includes up to 50 RSS feeds, Queue, offline reading, highlights, native DRM-free PDFs, up to 15 monthly bilingual translations, and up to 30 monthly Folio queries. Newsletter forwarding and Discover editorial picks are included on Plus and Pro. Gmail sync is optional where available. Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "What is the difference between Feeds and Queue in ReaderPod?",
        answer:
          "Feeds holds incoming posts from your RSS subscriptions, followed writers, and newsletters so you can skim at your own pace. Queue holds the specific articles, PDFs, and promoted feed items you chose to read or listen to offline.",
      },
    ],
    ctaHeading: "Move newsletters out of your inbox and into Feeds",
    ctaBody:
      "Download ReaderPod on iPhone and iPad to start with up to 50 free RSS feeds; eligible new accounts can try newsletter forwarding during a 7-day free trial.",
    relatedPaths: [
      "/alternatives/omnivore",
      "/listen-to-articles",
      "/guides/ai-reading-assistant-folio",
      "/compare/matter",
    ],
  },

  // 9. /guides/ai-reading-assistant-folio (Article)
  {
    path: "/guides/ai-reading-assistant-folio",
    lang: "en",
    title: "Folio: Paragraph-Grounded AI Reading Assistant",
    metaDescription:
      "Meet Folio, ReaderPod's in-reader AI assistant for iPhone and iPad. Summarize articles, ask questions grounded in paragraphs and highlights, and connect MCP.",
    eyebrow: "Folio Reading Assistant",
    h1: "Folio: A Paragraph-Grounded AI Reading Assistant Inside Your Reader",
    lead:
      "Ask questions anchored to specific paragraphs and highlights inside the article you are reading, then connect your private library to external AI tools via OAuth MCP.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Folio AI Assistant", path: "/guides/ai-reading-assistant-folio" },
    ],
    alternates: [],
    bodyHtml: `<p><strong>Folio</strong> is ReaderPod's built-in AI reading assistant on iPhone and iPad. Unlike standalone chat apps that force you to copy and paste text out of your browser, Folio lives inside the reader so you can summarize long articles, ask questions grounded in exact paragraphs and highlights, explain unfamiliar concepts in context, and connect your library to external AI tools with OAuth MCP.</p>

<h2>Why Separate AI Chat Windows Interrupt Real Reading</h2>
<p>When you hit an unfamiliar policy acronym, mathematical term, or historical reference halfway through a long essay, leaving the reader to paste a snippet into a general chat window breaks concentration. Worse, a general chat model lacks the rest of the article and your earlier highlights, so its reply drifts toward generic encyclopedia summaries rather than addressing the author's specific argument.</p>
<p>Folio keeps thinking attached to the page in front of you. You open Folio, get a focused answer tied to the text, and return to the next paragraph in seconds.</p>

<h2>What You Can Do With Folio Inside ReaderPod</h2>
<ul>
  <li><strong>Preview long articles before committing:</strong> Ask Folio for a concise summary and key takeaways on a 6,000-word report sitting in <strong>Queue</strong> so you know whether to read it in full now or archive it.</li>
  <li><strong>Ask paragraph-grounded questions:</strong> Select a dense passage and ask Folio to clarify the claim, check how it relates to the thesis earlier in the piece, or walk through a technical mechanism step by step.</li>
  <li><strong>Explain jargon and cultural context:</strong> Pair Folio with <a href="/bilingual-reading">bilingual reading</a> when reading foreign-language journalism or domain-specific papers so idioms, acronyms, and background events make sense on the spot.</li>
  <li><strong>Work across your highlights and notes:</strong> Keep meaningful passages in <strong>Notebook</strong> and use Folio to synthesize themes or review key arguments from what you marked.</li>
</ul>

<h2>Privacy, Grounding, and Publisher Rights</h2>
<p>ReaderPod keeps your private library isolated to your account. Articles you save, newsletters you forward, highlights you mark, and notes you write never feed public <strong>Discover</strong> carousels and are never shared with other users. ReaderPod also respects publisher rights and never bypasses paywalls.</p>
<p>Folio answers are generated for personal reading comprehension and can contain mistakes. Because Folio stays right beside the source paragraphs, you can check any claim against the author's exact words in one glance.</p>

<h2>Using Folio Across Long Articles, Newsletters, and PDFs</h2>
<p>Folio works across the material already inside your ReaderPod library: long web essays saved from Safari or the Chromium browser extension, dense industry newsletters arriving in <strong>Feeds</strong>, and native DRM-free PDFs saved to <strong>Queue</strong>. When you finish reading a paper or multi-part essay, your highlights and notes remain in <strong>Notebook</strong> and stay searchable in <strong>Search</strong>, turning one-off reading sessions into a reusable reference archive.</p>

<h2>Connect Your Reading Library to External AI Tools With OAuth MCP</h2>
<p>Many readers also work with external AI tools on their laptop or desktop when writing memos, coding, or researching. Under <strong>Settings &rarr; Connections</strong>, ReaderPod supports <strong>MCP (OAuth)</strong> so compatible AI clients can query your saved articles, highlights, and notes with scoped, revocable OAuth authorization rather than copying raw credentials or juggling brittle exports.</p>
<p>You stay in control of which external tools connect to your account and can revoke access anytime. Pair MCP with Readwise highlight sync. For a portable copy of your library, highlights, and notes, email <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a>.</p>

<h2>Folio and MCP Allowances Across Plans</h2>
<p>Every ReaderPod tier includes both Folio inside the app and OAuth MCP access, scaled to your monthly reading volume.</p>
<table>
  <thead>
    <tr>
      <th>Plan</th>
      <th>Price</th>
      <th>Folio AI Queries</th>
      <th>MCP (OAuth) Access</th>
      <th>Bilingual Translations</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Free</td>
      <td>$0</td>
      <td>Up to 30 queries/month</td>
      <td>5 requests/day</td>
      <td>Up to 15 unique articles/month</td>
    </tr>
    <tr>
      <td>ReaderPod Plus</td>
      <td>$9.99/mo or $83.99/yr</td>
      <td>Up to 200 queries/month</td>
      <td>Unlimited</td>
      <td>Up to 150 unique articles/month</td>
    </tr>
    <tr>
      <td>ReaderPod Pro</td>
      <td>$19.99/mo or $143.99/yr</td>
      <td>Up to 600 queries/month</td>
      <td>Unlimited</td>
      <td>Up to 500 unique articles/month</td>
    </tr>
  </tbody>
</table>

<h2>Getting Better Answers From Folio</h2>
<p>Specific questions yield sharper answers than broad prompts. Try asking Folio three concrete patterns as you read:</p>
<ol>
  <li><strong>Evidence check:</strong> "What data or examples does the author cite in this section to back up their main claim?"</li>
  <li><strong>Plain-language bridge:</strong> "Explain this paragraph for a software engineer who does not have a finance background."</li>
  <li><strong>Counterargument test:</strong> "What assumptions does this essay leave unstated based on the paragraphs above?"</li>
</ol>
<p>Eligible new accounts receive a 7-day free trial with no payment card required, giving you immediate access to test Folio, bilingual translation, audio narration, and MCP on your real articles.</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "What is Folio in ReaderPod?",
        answer:
          "Folio is ReaderPod's built-in AI reading assistant on iPhone and iPad. It summarizes long articles, explains unfamiliar concepts, and answers questions grounded in the specific paragraphs and highlights of what you are reading.",
      },
      {
        question: "How many Folio queries are included on Free, Plus, and Pro?",
        answer:
          "ReaderPod includes 30 Folio AI queries per month on Free ($0), 200 queries per month on Plus ($9.99/mo or $83.99/yr), and 600 queries per month on Pro ($19.99/mo or $143.99/yr). Translation, Folio and Frontier amounts are upper limits and subject to separate daily and monthly AI usage allowances.",
      },
      {
        question: "How does ReaderPod connect to external AI tools?",
        answer:
          "ReaderPod connects your personal reading library to MCP-compatible AI tools using OAuth under Settings -> Connections. Free accounts include 5 MCP requests per day, and Plus and Pro accounts include unlimited MCP access.",
      },
      {
        question: "Are my private highlights or saved articles shared with other users?",
        answer:
          "No. Your saved articles, forwarded newsletters, highlights, notes, and private translations stay isolated to your ReaderPod account and never appear in public Discover feeds.",
      },
    ],
    ctaHeading: "Read alongside Folio on iPhone and iPad",
    ctaBody:
      "Install ReaderPod on the App Store and start with up to 30 free Folio queries a month, subject to separate daily and monthly AI usage allowances. Eligible new accounts receive a complimentary 7-day trial.",
    relatedPaths: [
      "/bilingual-reading",
      "/compare/readwise-reader",
      "/guides/rss-newsletter-reader-iphone",
      "/alternatives/omnivore",
    ],
  },
  {
    path: "/guides/save-articles-iphone",
    lang: "en",
    title: "How to Save Articles to Read Later on iPhone and iPad",
    metaDescription: "Save web articles from Safari or your desktop browser into ReaderPod. Learn how to prepare offline reading, find saved links, and resume reading later.",
    eyebrow: "ReaderPod · Save and Read Later",
    h1: "How to Save Articles to Read Later on iPhone and iPad",
    lead: "Save a web article when you find it, then open it in Queue when you have time. Learn how to save from the iOS Share Sheet, move a desktop link to your phone, and prepare articles for offline reading.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-31",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Save Articles", path: "/guides/save-articles-iphone" },
    ],
    alternates: bilingualAlternates("/guides/save-articles-iphone", "/zh/save-articles-iphone"),
    bodyHtml: `<p>To save a webpage for later on iPhone, open it in Safari, tap Share, and choose Add to Reading List. Apple’s free <a href="https://support.apple.com/guide/iphone/save-pages-to-a-reading-list-iph1a4721132/27/ios/27">Safari Reading List</a> works for saving individual web pages and can be set to save them for offline reading. Choose ReaderPod if you want a shared reading Queue across different browsers, alongside highlights, bilingual reading, and optional paid AI narration.</p>
<p>On iPhone and iPad, open an article in Safari, tap Share, and select <strong>Save to ReaderPod</strong>. When the share panel confirms the save, you can close it and carry on browsing. Open ReaderPod and look in <strong>Queue</strong> for the saved item. ReaderPod's Free plan includes saving, offline reading, highlights, and notes. You need an account, but you do not need a paid subscription to start a reading list.</p>

<p>Not sure which app to use? Compare <a href="/guides/free-read-it-later-app-iphone">free read-it-later apps for saving and highlighting</a> before setting up a separate library.</p>

<h2>1. Save an Article from Safari</h2>
<ol>
  <li>Download ReaderPod on your iPhone or iPad and sign in. Open Safari and go to the article itself rather than the publication's homepage.</li>
  <li>Tap the Share button in Safari. Find <strong>Save to ReaderPod</strong> in the iOS Share Sheet. If it is not visible, look in the additional sharing actions.</li>
  <li>Choose that action. ReaderPod starts saving the web link when the share panel opens. Wait until the panel says <strong>Saved to ReaderPod</strong> or <strong>Already in ReaderPod</strong>.</li>
  <li>Optionally add a tag or a note before dismissing the panel. Leave Archive unselected if you want the article in your active Queue.</li>
  <li>Open ReaderPod and select Queue when you are ready to read. If the save has not finished importing, allow it time to complete while connected to the internet.</li>
</ol>
<p>You can use the same sharing action from another app that shares a valid web link, such as a social post that links to an essay. If the sharing app sends only an image or text without a web link, ReaderPod cannot save it as an article through this action. Open the original article or copy its link instead.</p>

<h2>2. Save a Link from Your Desktop Browser</h2>
<p>When you find a long article on your computer, you can put it in the same reading library that you use on your iPhone or iPad. Choose one of these two routes.</p>
<ul>
  <li><strong>Desktop browser extension:</strong> In a supported Chromium browser such as Chrome, install the ReaderPod extension and sign in with your ReaderPod account. Open an article and click the extension. It saves the eligible current web page and shows Saved to Queue or Already in Queue.</li>
  <li><strong>Paste a link:</strong> Sign in at <a href="https://app.getreaderpod.app">app.getreaderpod.app</a>. Open the save-link dialog, paste the article URL, add tags or a note if useful, and select Save to Queue. Use the same account on your iPhone or iPad to find the item in your library once it has synced.</li>
</ul>
<table>
  <thead><tr><th>Where you find the article</th><th>How to save it</th></tr></thead>
  <tbody>
    <tr><td>Safari on iPhone or iPad</td><td>Share, then Save to ReaderPod</td></tr>
    <tr><td>Supported desktop Chromium browser</td><td>Click the signed-in ReaderPod extension</td></tr>
    <tr><td>A copied web link</td><td>Paste it into the signed-in companion web app</td></tr>
  </tbody>
</table>
<p>The browser extension saves while you browse on your computer. The iOS Share Sheet is the route for sending a web article from Safari on your phone or tablet. ReaderPod also has a companion web app for desktop reading.</p>

<h2>3. Prepare an Article for Offline Reading</h2>
<p>Saving a link and having the entire article available offline are separate steps. The Share Sheet can queue a link even when you have no connection, but ReaderPod still needs to retrieve the article body if it has not been imported. Before a flight or a trip with poor reception, open the app while online, let the saved articles finish loading, and check that the ones you plan to read are available offline.</p>
<p>Start with a publicly accessible web article to learn the workflow. For example, Apple's <a href="https://support.apple.com/guide/iphone/listen-to-a-webpage-iph449fc616c/ios">guide to listening to a webpage in Safari</a> is a public link you can try saving. If a publisher requires a subscription, saving its URL does not grant you access to its articles. Some pages may not provide a complete article body; use the original website when necessary.</p>

<h2>4. Keep Your Reading List Useful</h2>
<p>Queue is for the things you intend to read or listen to, rather than every link you happen to encounter. Add a tag when it will help you find a story again, or leave a short note about why you saved it. For incoming newsletters or RSS updates, use Feeds and move the pieces you intend to finish into Queue. See our <a href="/guides/rss-newsletter-reader-iphone">RSS and newsletter guide</a> for that workflow.</p>
<p>When you open an article, you can highlight a passage, leave the reader and return to saved reading progress later. Search helps you find something you cannot recall by title. Finished articles can move into Archive; highlights and notes remain useful in Notebook.</p>
<p>You can also <a href="/bilingual-reading">read the original and translation together</a> or <a href="/listen-to-articles">listen to an article</a>. These are optional reading modes, not requirements for saving a link. Translation is subject to plan limits and separate daily and monthly AI usage allowances. AI narration is available with an eligible paid plan or trial.</p>

<h2>What to Do if an Article Does Not Appear</h2>
<ul>
  <li>Check that you are signed in to the same ReaderPod account on both devices.</li>
  <li>If the Share Sheet says Not Saved Yet, choose Read Now &amp; Save to open ReaderPod and save the link.</li>
  <li>If the Share Sheet says Couldn't Save Offline, select Retry Offline Save to try again, or choose Read Now &amp; Save.</li>
  <li>If a link is already saved, look in your library or Archive before saving it again. If a newly saved article has incomplete content, reconnect and give it time to load.</li>
</ul>`,
    quickAnswers: [
      { question: "Can I save articles for free on iPhone?", answer: "Yes. ReaderPod Free includes Queue, offline reading, highlights and notes, saving through the iOS Share Sheet and the Chromium browser extension. Sign in to use your library." },
      { question: "Can I save an article without an internet connection?", answer: "The iOS Share Sheet can queue a web link locally. It needs a connection to retrieve any missing article body. Check that the content has downloaded before relying on it offline." },
      { question: "Where do my saved articles go?", answer: "Open Queue in ReaderPod. If you selected Archive while saving, look there instead. Use Search when you cannot remember the title." },
      { question: "Can I save from Chrome on my computer and read on my iPhone?", answer: "Yes. Use the ReaderPod extension in a supported Chromium browser or paste the article link into the signed-in companion web app. Use the same ReaderPod account and allow the library to sync." },
      { question: "Does saving a link remove a publisher’s paywall?", answer: "No. ReaderPod respects publisher access requirements. A saved link does not grant a subscription or guarantee that a full article can be imported." },
    ],
    ctaHeading: "Save your first article",
    ctaBody: "Download ReaderPod for iPhone and iPad, sign in, and start a reading Queue with the Free plan.",
    relatedPaths: [
      "/bilingual-reading",
      "/listen-to-articles",
      "/guides/rss-newsletter-reader-iphone",
      "/alternatives/pocket",
    ],
  },

  {
    path: "/guides/free-read-it-later-app-iphone",
    lang: "en",
    title: "Free Read-It-Later Apps for iPhone and iPad",
    metaDescription: "Compare free read-it-later apps for iPhone and iPad for saving articles, highlighting, offline reading and RSS. See when free plans meet your needs.",
    eyebrow: "ReaderPod · Choosing a Reading App",
    h1: "Free Read-It-Later Apps for iPhone and iPad",
    lead: "You do not necessarily need a subscription to collect articles, read offline, or save notes. Compare the built-in Safari Reading List and dedicated reading apps by the tasks you need to complete before deciding whether to pay.",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-31",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Free Read-It-Later Apps", path: "/guides/free-read-it-later-app-iphone" },
    ],
    alternates: [],
    bodyHtml: `<p>If you mainly want to save a few articles from Safari and revisit them later, start with Apple's free Reading List. If you also need a reading library that collects articles from multiple browsers, supports highlighting and notes, or gathers RSS updates, compare dedicated read-it-later apps. The important distinction is not whether an app is free to download, but which parts of your everyday reading routine are available without a paid subscription.</p>

<h2>Free reading apps compared by task</h2>
<p>These are published plan descriptions, checked on December 31, 2026, not a hands-on benchmark or a claim that unlisted features are unavailable. Check each provider's current terms before choosing.</p>
<table>
  <thead><tr><th>App</th><th>What you can start with</th><th>When to consider paying or switching</th></tr></thead>
  <tbody>
    <tr><td><a href="https://support.apple.com/guide/iphone/save-pages-to-a-reading-list-iph1a4721132/27/ios/27">Safari Reading List</a></td><td>Built into Safari. Apple Support explains how to download pages for offline reading.</td><td>Consider a dedicated app if you want an article library with inline notes or organized reading across multiple browsers.</td></tr>
    <tr><td><a href="https://www.instapaper.com/premium">Instapaper</a></td><td>Free saving and synchronization of articles.</td><td>Its Premium comparison describes a limit of 5 notes per month on Free. Premium removes that notes limit and adds features including full-text search and permanent article archives.</td></tr>
    <tr><td><a href="https://apps.apple.com/us/app/matter-reading-app/id1501592184">Matter</a></td><td>The developer's US App Store listing describes a free reading library without a saving cap, along with tags and full-text search.</td><td>It lists unlimited highlighting and note-taking, RSS, newsletter syncing, and higher-end narration among the Premium benefits.</td></tr>
    <tr><td><a href="https://readwise.io/read">Readwise Reader</a></td><td>The provider offers a 30-day trial for its reading and highlighting workflow, followed by a paid subscription.</td><td>Consider the subscription if you need its cross-platform reading and highlight-review tools, rather than expecting a permanent free reading plan.</td></tr>
    <tr><td>ReaderPod</td><td>With a free account, save articles, read downloaded content offline, and keep highlights and notes in your reading library.</td><td>Paid plans add Standard AI narration, newsletter forwarding and higher usage limits; see the plan details below.</td></tr>
  </tbody>
</table>

<h2>Decide what you want to keep</h2>
<p>A saved link is not the same as a personal copy of everything on a website. If the source changes, disappears, or requires a subscription, the amount of text a reading app can retrieve may vary. Saving a public URL does not remove a publisher's access restrictions. When offline access matters, open the saved article while connected and confirm that you have the content you need rather than trusting the existence of a bookmark.</p>
<p>Annotations deserve a separate check from article saving. Consider a short research task: collect three articles about the same question, highlight one useful passage in each, add a note explaining why you kept it, and find those notes the next day. A bookmark list can be enough when the article is the only thing you need to remember. When you want a record of your reasoning, a note linked to a passage may be more useful. Check how many notes you can create without upgrading and whether you can find your annotations again.</p>
<p>If your library comes from subscriptions rather than occasional links, examine that workflow separately. RSS follows the updates from a feed. A newsletter usually arrives through email. Some reading apps bring those sources into the same library on a paid tier, while a feed-only workflow may already meet your needs. A large saving allowance does not necessarily mean an app includes RSS, AI narration or every kind of import.</p>

<h2>What ReaderPod Free includes</h2>
<p>ReaderPod Free ($0) is available without a paid subscription, but you do need to sign in. Queue, the offline reader for downloaded content, highlights and notes, native DRM-free PDF reading, saving from the iOS Share Sheet and supported Chromium browsers, and up to 50 RSS feeds are included. You can request up to 15 distinct translated articles and 30 Folio queries per month, subject to separate daily and monthly AI usage allowances. AI narration and newsletter forwarding are paid features. An eligible new account can try the separate complimentary 7-day trial without a payment card; it ends without an automatic charge.</p>
<p>Try the free reading workflow using content that you have permission to read. Select a real article rather than the publication's homepage, save it into Queue and wait for the body to load. Open the saved article, select a passage, make a highlight or add a note, then return to Notebook to find the saved annotation. Use the same account on iPhone and iPad so your library can sync. If you plan to read away from a connection, check that the article text has downloaded. See the <a href="/guides/save-articles-iphone">saving guide</a> for the actual Share Sheet steps and for what to do if a save does not finish.</p>
<p>You can also start with a few RSS feeds from writers you follow. Learn how Feeds works in the <a href="/guides/rss-newsletter-reader-iphone">RSS and newsletter guide</a>. If you read in different languages, test a saved article using <a href="/bilingual-reading">paragraph-by-paragraph translation</a> while connected, then revisit the generated translation. For audio, compare the <a href="/listen-to-articles">listening guide</a> with Safari's native listening feature before choosing a paid voice plan. A free plan can be sufficient for occasional reading even if another tool is better for a particular advanced workflow.</p>

<h2>When to upgrade, or keep using a free option</h2>
<p>A longer feature list is not a reason to pay on its own. If saving a few English-language articles for the train is all you need, Safari Reading List is an appropriate starting point. If highlights and organized notes matter, try the actual annotation workflow in a dedicated reader before subscribing. If your repeated needs include receiving newsletters, asking many questions about articles, or using AI voices, compare paid plans based on those specific tasks rather than assuming any trial is the same as a free plan.</p>
<p>ReaderPod's U.S. App Store base prices and the conditions on its optional subscriptions are described in the <a href="/terms">subscription terms</a>; the actual checkout displays your local price. A subscription to a reading app does not automatically include a separate newspaper or magazine subscription. Keep the free option if it already does the job; compare the upgrade only when you know which limit or missing feature you need to change.</p>`,
    quickAnswers: [
      {
        question: "Can I save and highlight articles in ReaderPod without paying?",
        answer: "Yes. The Free plan includes saving articles, highlights and notes, and offline reading of downloaded article text; sign in to use your library. AI usage has separate limits, and AI narration and newsletter forwarding require an eligible paid plan or trial.",
      },
      {
        question: "Is a free download the same thing as a free read-it-later plan?",
        answer: "No. Some free downloads offer a continuing free plan, while others let you try a paid service for a limited time. Check which saving, annotation and offline features you can use before paying.",
      },
      {
        question: "Can I read any saved webpage offline?",
        answer: "Only if the app has successfully downloaded the article body. A saved link is not a guarantee of complete content or publisher access. Check the downloaded article before leaving your connection.",
      },
      {
        question: "Which app should I try first if I only save links from Safari?",
        answer: "Apple's built-in Safari Reading List is a reasonable first choice. If you want to organize a reading Queue, keep highlights and notes, or collect articles from other supported browsers, compare dedicated reading apps.",
      },
    ],
    ctaHeading: "Try saving and highlighting your first article",
    ctaBody: "Download ReaderPod for iPhone or iPad, sign in, and try saving, offline reading and highlights with the Free plan.",
    relatedPaths: ["/guides/save-articles-iphone", "/guides/rss-newsletter-reader-iphone", "/bilingual-reading", "/compare/matter"],
  },
];
