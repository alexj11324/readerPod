// Static editorial HTML pages served directly at https://getreaderpod.app
// (Landing, Privacy Policy, Terms of Service, Support) so App Store Review & Paywall links always load cleanly.

function renderPage(
  path: "/" | "/privacy" | "/terms" | "/support",
  title: string,
  eyebrow: string,
  heading: string,
  bodyHtml: string,
  description?: string
): Response {
  const origin = "https://getreaderpod.app";
  const canonical = origin + path;
  const label = title + " — ReaderPod";
  const escapeAttr = (value: string) => value.replaceAll("&", "&amp;").replaceAll('"', "&quot;").replaceAll("<", "&lt;");
  const descriptionMeta = description
    ? `
  <meta name="description" content="${escapeAttr(description)}" />
  <meta property="og:description" content="${escapeAttr(description)}" />`
    : "";
  // Keep canonical and shared-link identity stable across tracking queries and trailing slashes.
  const pageSchema = JSON.stringify({
    "@context": "https://schema.org",
    "@type": path === "/support" ? "ContactPage" : "WebPage",
    url: canonical, name: label, description, inLanguage: "en",
    publisher: {
      "@type": "Organization",
      name: "ReaderPod",
      url: origin + "/",
      sameAs: [
        "https://apps.apple.com/us/app/readerpod/id6844244508",
        "https://www.producthunt.com/products/readerpod",
      ],
    },
    isPartOf: { "@type": "WebSite", name: "ReaderPod", url: origin + "/" },
  }).replaceAll("<", "\\u003c");
  const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>${escapeAttr(label)}</title>${descriptionMeta}
  <link rel="canonical" href="${canonical}" />
  <meta property="og:type" content="website" />
  <meta property="og:title" content="${escapeAttr(label)}" />
  <meta property="og:url" content="${canonical}" />
  <meta property="og:site_name" content="ReaderPod" />
  <meta property="og:image" content="${origin}/readerpod-share.jpg" />
  <meta name="twitter:card" content="summary_large_image" />
  <script type="application/ld+json">${pageSchema}</script>
  <style>
    :root { color-scheme: light dark; }
    body {
      margin: 0; padding: 48px 20px 80px;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
      background: #f5f5f7; color: #111113; line-height: 1.65;
    }
    @media (prefers-color-scheme: dark) {
      body { background: #0b0b0d; color: #f5f5f7; }
      main { background: #161619 !important; border-color: #2c2c30 !important; }
      .muted { color: #98989f !important; }
      a { color: #f5f5f7 !important; }
    }
    main {
      max-width: 680px; margin: 0 auto; background: #ffffff;
      border: 1px solid #e5e5ea; border-radius: 24px; padding: 40px 36px;
    }
    .eyebrow { font-size: 12px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; color: #6e6e73; }
    h1 { font-size: 30px; line-height: 1.2; margin: 8px 0 20px; }
    h2 { font-size: 18px; margin: 26px 0 8px; }
    p, li { font-size: 15px; }
    ul { padding-left: 20px; }
    li { margin-bottom: 6px; }
    code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 0.92em; }
    .muted { color: #6e6e73; font-size: 13px; }
    nav { margin-top: 32px; padding-top: 20px; border-top: 1px solid rgba(128,128,128,0.2); font-size: 13px; display: flex; gap: 18px; flex-wrap: wrap; }
    a { color: #111113; }
  </style>
</head>
<body>
  <main>
    <div class="eyebrow">ReaderPod · ${eyebrow}</div>
    <h1>${heading}</h1>
    ${bodyHtml}
    <nav>
      <a href="/">Home</a>
      <a href="https://app.getreaderpod.app">Web App</a>
      <a href="/guides">Guides</a>
      <a href="/zh">中文</a>
      <a href="/privacy">Privacy Policy</a>
      <a href="/terms">Terms of Service</a>
      <a href="/support">Support</a>
      <a href="mailto:founder@getreaderpod.app">founder@getreaderpod.app</a>
    </nav>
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

export function handlePublicSiteRoute(pathname: string, webCheckoutListed = false): Response | null {
  const webMembershipLink = webCheckoutListed
    ? '<p><a href="/membership">See website plans in your ReaderPod account</a></p>'
    : '';
  const normalizedPath = pathname.length > 1 ? pathname.replace(/\/+$/, "") : pathname;

  if (normalizedPath === "/" || normalizedPath === "") {
    return renderPage(
      "/",
      "Read-it-later app and reading library for iPhone and iPad",
      "iOS & iPadOS",
      "Read later on iPhone and iPad",
      `<p>ReaderPod is a personal reading library for iPhone and iPad. Discover recommends stories based on your interests and what you read and save. Follow writers and newsletters in Feeds. Keep articles, PDFs and podcasts in Queue. Use Search to find a passage you remember.</p>
       <p>Choose your typeface, spacing and page color. Highlight a passage, ask <strong>Folio</strong> a question, listen or read in another language.</p>
       <h2>Plans</h2>
       <ul>
         <li><strong>Free ($0):</strong> Queue, offline reader, highlights &amp; tags, up to 50 RSS feeds &amp; Following (6h/12h cloud sync), up to 15 translated articles/month, up to 30 <strong>Folio</strong> AI queries/month, and MCP (OAuth) access (5 requests/day).</li>
         <li><strong>ReaderPod Plus ($9.99/month or $83.99/year):</strong> Unlimited Standard AI voices, Discover editorial picks, up to 500 RSS feeds &amp; Following (1h/2h cloud sync), newsletter forwarding (Gmail sync where available and separately authorized), up to 150 translated articles/month, up to 200 <strong>Folio</strong> AI queries/month, unlimited MCP (OAuth) access, and podcast &amp; YouTube transcripts.</li>
         <li><strong>ReaderPod Pro ($19.99/month or $143.99/year):</strong> Everything in Plus, plus up to 2,000 RSS feeds &amp; Following (1h/2h cloud sync), up to 500 translated articles/month, up to 600 <strong>Folio</strong> AI queries/month, and up to 5 hours/month of <strong>Frontier AI voices</strong> (falling back to unlimited Standard AI voices when the Frontier allowance is reached).</li>
       </ul>
       <p class="muted">Eligible new accounts receive a silent 7-day complimentary trial on sign-in — no payment card required, and it stops automatically with no charge.</p>
       <p>Translation, Folio and Frontier AI voice amounts are upper limits, subject to separate daily and monthly AI usage allowances. Free does not include Standard or Frontier AI voices. Prices are U.S. App Store base prices; actual checkout prices and website checkout availability may vary.</p>
       <h2>Contact</h2>
       <ul>
         <li>General &amp; Founder: <a href="mailto:founder@getreaderpod.app">founder@getreaderpod.app</a></li>
         <li>Support: <a href="mailto:support@getreaderpod.app">support@getreaderpod.app</a></li>
         <li>Legal &amp; Privacy: <a href="mailto:legal@getreaderpod.app">legal@getreaderpod.app</a> · <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a></li>
       </ul>`,
      "A read-it-later app for iPhone and iPad. Save articles, read downloaded content offline, use bilingual translation and Folio, and explore eligible AI narration."
    );
  }

  if (normalizedPath === "/privacy") {
    return renderPage(
      "/privacy",
      "Privacy Policy",
      "Legal",
      "Privacy Policy",
      `<p class="muted">Last updated: <time datetime="2026-12-23">December 23, 2026</time></p>
       <p>ReaderPod respects your privacy. We do not sell your personal data, and we do not track you across third-party apps or websites.</p>
       <h2>1. Account &amp; Authentication (Clerk)</h2>
       <ul>
         <li><strong>Sign-In Methods:</strong> We use Clerk to authenticate your account across Sign in with Apple, Sign in with Google, and Email one-time passcode (OTP) on iPhone, iPad, and the ReaderPod Web App (<code>app.getreaderpod.app</code>).</li>
         <li><strong>Identity Data:</strong> Depending on your sign-in method, Clerk processes your email address or Sign in with Apple identifier. If you choose Sign in with Google, Clerk receives your Google account identifier, email address, and any basic profile information Google provides, such as your name or profile picture. We use this information to sign you in, identify your ReaderPod account, and manage your session. Signing in with Google does not grant ReaderPod access to your Gmail messages; connecting Gmail is a separate opt-in.</li>
       </ul>
       <h2>2. Library, Subscriptions &amp; Private Content Isolation</h2>
       <ul>
         <li><strong>Library &amp; Reading State:</strong> Articles, forwarded newsletters, highlights, notes, annotations, followed feeds, and reading preferences you explicitly save to your private library.</li>
         <li><strong>Private Content Isolation:</strong> Your private library items, authorized page captures, forwarded newsletters, highlights, notes, and uploaded files are isolated to your account and are never published to public discovery feeds or shared with other users.</li>
         <li><strong>Subscriptions &amp; Entitlements (Apple StoreKit &amp; RevenueCat):</strong> Purchase history and subscription status for ReaderPod Plus and ReaderPod Pro are used to verify access. Apple App Store purchases and Offer Codes are processed by Apple and verified via Apple StoreKit and RevenueCat. Where website checkout is available, Stripe processes billing through Link and RevenueCat checks the purchase status to make membership available on the correct ReaderPod account. We send the account identifier to Stripe to link the purchase; Stripe collects checkout, contact and billing details directly. ReaderPod never receives payment card details.</li>
       </ul>
       <h2>3. ReaderPod Web App &amp; Browser Extension (Limited Use Disclosure)</h2>
       <ul>
         <li><strong>Pure OAuth 2.0 + PKCE Sign-In:</strong> The ReaderPod Browser Extension (supported on Chromium browsers including Chrome, Brave, Edge, and Arc) connects exclusively via OAuth 2.0 with PKCE through <code>app.getreaderpod.app</code> and stores only a scoped, revocable extension token inside trusted browser extension storage. You can sign out and revoke extension access at any time.</li>
         <li><strong>Least-Privilege &amp; User-Initiated Capture Only:</strong> The extension never monitors your browsing history in the background. It reads the active tab only when you explicitly save a page, capture authorized page content privately to your library, or highlight a passage. Optional site permissions are requested only if you explicitly enable automatic highlight restoration when revisiting saved pages.</li>
         <li><strong>Chrome Web Store Limited Use Compliance:</strong> The use of information received by the ReaderPod Browser Extension strictly adheres to the Chrome Web Store User Data Policy, including the Limited Use requirements. Page URLs, user-selected highlights, notes, and user-initiated private page snapshots are used solely to provide and sync your personal ReaderPod reading library — never sold, never used for advertising, and never transferred to third parties except essential infrastructure required to operate the service.</li>
       </ul>
       <h2>4. Folio AI, Translation &amp; Audio Processing</h2>
       <ul>
         <li><strong>Folio AI &amp; Bilingual Translation:</strong> When you ask Folio AI questions, generate article summaries, or request cloud bilingual translation, the article text needed for your request is sent through Cloudflare AI Gateway to Google Vertex AI (Google Vertex Gemini models). Permission to translate or analyze an article is not permission to publish the article or a promise that third-party providers retain nothing. Saved private translations can remain with your private library so you can reopen them until deleted.</li>
         <li><strong>Text-to-Speech &amp; Transcription:</strong> When you listen with AI narration or transcribe podcasts, only the article text or audio needed to produce narration or transcripts is processed by our configured speech providers.</li>
       </ul>
       <h2>5. Optional Gmail Read-Only Newsletter Sync</h2>
       <p>Connecting Gmail is strictly optional and only available when Gmail newsletter sync is enabled. If you explicitly opt in and authorize read-only access (<code>gmail.readonly</code>), ReaderPod scans only for newsletter messages you choose to sync to Feeds in your private library and never sends, modifies, or deletes email. You can disconnect Gmail anytime in app settings or revoke access in your Google Account security settings. You can also receive newsletters without connecting Gmail by using your personal <code>@mail.getreaderpod.app</code> forwarding address.</p>
       <h2>6. Product Analytics &amp; Crash Diagnostics</h2>
       <ul>
         <li><strong>PostHog Product Analytics (In-App Opt-Out):</strong> We use PostHog to understand feature usage and service reliability, linked to your ReaderPod user ID when signed in (never for third-party advertising or cross-app tracking). You can opt out of usage analytics at any time directly inside the app in <strong>Settings</strong> via the <strong>Share Usage Analytics</strong> toggle.</li>
         <li><strong>Optional Web Analytics:</strong> If you turn on <strong>Share web analytics</strong> on the Web App, we send PostHog the Web App arrival source (homepage or other) and first ReaderPod account activation, linked only by a temporary visit ID. Your browser stores this choice. Turn it off at any time in the Web App. We do not send your account ID, email, page URLs, or library content in these events.</li>
         <li><strong>Apple MetricKit Diagnostics:</strong> We use Apple MetricKit to receive aggregated crash reports, hang metrics, memory usage, and performance diagnostics so we can fix stability issues without collecting your private reading content.</li>
       </ul>
       <h2>7. In-App Account Deletion &amp; Data Export</h2>
       <ul>
         <li><strong>In-App Account Deletion:</strong> You can delete your ReaderPod account directly inside the app via <strong>Settings → Account → Delete Account</strong>. Account deletion removes your Clerk authentication identity, revokes connected browser extension sessions, and purges your private library data, highlights, notes, and saved private translations from ReaderPod servers and your device. Deletion is fail-closed: the app reports honestly when it cannot confirm end-to-end account deletion rather than claiming completion, so you can retry or contact us for help. Deleting your ReaderPod account does not cancel subscriptions. Cancel an App Store subscription in iOS Settings → Apple Account → Subscriptions, or a website subscription in <a href="https://app.link.com/">Link order management</a>.</li>
         <li><strong>Data Export &amp; Privacy Requests:</strong> You can request a portable copy of your library, highlights, notes, and followed feeds (or use on-device Markdown/JSON export when enabled in <strong>Settings → Account</strong>). For any privacy, export, or deletion request, email <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a>.</li>
       </ul>`,
      "Learn what data ReaderPod collects, how it uses your information, and how to export your data or delete your account."
    );
  }

  if (normalizedPath === "/terms") {
    return renderPage(
      "/terms",
      "Terms of Service",
      "Legal",
      "Terms of Service",
      `<p class="muted">Last updated: <time datetime="2026-12-31">December 31, 2026</time></p>
       <h2>1. Use of ReaderPod</h2>
       <p>ReaderPod is a native iOS &amp; iPadOS personal reading, bilingual translation, <strong>Folio</strong> AI reading assistant, and AI narration library complemented by the first-party ReaderPod Web App (<code>app.getreaderpod.app</code>) and the ReaderPod Browser Extension for Chromium browsers (Chrome, Brave, Edge, and Arc). You are responsible for ensuring you have the right to save, import, highlight, translate, and process any content you bring into ReaderPod, and you agree not to use ReaderPod or its browser extension to bypass publisher paywalls or unlawfully redistribute copyrighted material. Authorized page snapshots captured from your signed-in browser session are strictly private to your personal library.</p>
       <h2>2. Folio AI &amp; Bilingual Translation</h2>
       <p><strong>Folio</strong> is ReaderPod&rsquo;s built-in AI reading assistant for article summaries and passage-grounded Q&amp;A. Outputs from Folio and bilingual translation are provided for personal reading comprehension and may occasionally contain inaccuracies; always refer to the original source for authoritative information.</p>
       <h2>3. Subscription Plans &amp; Pricing</h2>
       <p>ReaderPod offers a Free plan and two optional auto-renewing plans. The USD prices below are App Store base prices; the App Store shows your actual price. Where website checkout is available, the website shows current Stripe prices and the final checkout total is displayed by Link.</p>
       <ul>
         <li><strong>Free ($0):</strong> Queue, offline reader mode, highlights &amp; tags, up to 50 RSS feeds &amp; Following in Feeds (6h/12h cloud sync), bilingual translation for up to 15 unique articles/month (re-opening an already-translated article never double-counts), up to 30 <strong>Folio</strong> AI queries/month, and MCP (OAuth) access up to 5 requests/day. Standard and Frontier AI voices, newsletter forwarding, Gmail sync, and Discover editorial picks are not included on Free.</li>
         <li><strong>ReaderPod Plus ($9.99/month or $83.99/year):</strong> Unlimited Standard AI voices (Edge Neural), Discover editorial picks, up to 500 RSS feeds &amp; Following in Feeds (1h/2h cloud sync), newsletter forwarding (Gmail sync where available and separately authorized), bilingual translation for up to 150 unique articles/month, up to 200 <strong>Folio</strong> AI queries/month, unlimited MCP (OAuth) access, highlights &amp; annotations, and podcast &amp; YouTube transcripts.</li>
         <li><strong>ReaderPod Pro ($19.99/month or $143.99/year):</strong> Everything in <strong>ReaderPod Plus</strong>, plus up to 2,000 RSS feeds &amp; Following in Feeds (1h/2h cloud sync), bilingual translation for up to 500 unique articles/month, up to 600 <strong>Folio</strong> AI queries/month, and up to 5 hours/month (300 minutes) of <strong>Frontier AI voices</strong> for lifelike narration (falling back to unlimited Standard AI voices when the Frontier allowance is reached).</li>
       </ul>
       <p>Translation, Folio and Frontier AI voice amounts above are upper limits, subject to separate daily and monthly AI usage allowances. Frontier allowance can be reached earlier; entitled Standard AI voices remain available.</p>
       <h2>4. Complimentary 7-Day Trial</h2>
       <p>Eligible new accounts receive a silent <strong>7-day complimentary trial</strong> automatically activated on sign-in. No payment card is required, and the trial automatically stops after 7 days with <strong>no automatic charge</strong>. Paid billing starts only if you explicitly subscribe to ReaderPod Plus or ReaderPod Pro, through the Apple App Store or website checkout where available.</p>
       <h2>5. Apple App Store Auto-Renewal, Cancellation &amp; Offer Codes</h2>
       <ul>
         <li><strong>Auto-Renewal:</strong> ReaderPod Plus and ReaderPod Pro subscriptions purchased in the iOS app are billed through your Apple Account via the App Store and automatically renew unless canceled at least 24 hours before the end of the current billing period. Your Apple Account is charged for renewal within 24 hours prior to the end of the current period.</li>
         <li><strong>Manage or Cancel:</strong> Manage, switch between Plus and Pro, or cancel anytime in iOS <strong>Settings → Apple Account → Subscriptions</strong> (or in-app via <strong>Settings → Subscription → Manage Subscription</strong>). Deleting your ReaderPod account does not cancel an active Apple App Store subscription.</li>
         <li><strong>Offer Codes:</strong> Eligible Apple App Store Offer Codes may be redeemed in-app via <strong>Settings → Subscription → Redeem Offer Code</strong> (or <strong>Redeem Code</strong> on the upgrade screen) or in the App Store. Promotional discounts or free periods follow the offer terms shown by Apple at redemption and renew at the standard subscription rate unless canceled at least 24 hours before the promotional period ends.</li>
         <li><strong>Refunds:</strong> App Store billing and refund requests are handled directly by Apple at <a href="https://reportaproblem.apple.com">reportaproblem.apple.com</a>.</li>
       </ul>
       <h2>6. Website Subscriptions</h2>
       <p>Where website checkout is available, Stripe sells website subscriptions through Link as merchant of record. The checkout shows the chosen billing interval, currency, price and any applicable tax. Stripe collects and remits applicable sales tax, VAT and GST in supported jurisdictions.</p>
       <p>Website subscriptions renew automatically for the selected interval unless canceled before renewal in <a href="https://app.link.com/">Link order management</a>. Link emails receipts and invoices. For payment issues or to request a refund, use <a href="https://support.link.com/topics/sold-through-link">Link support</a>. For ReaderPod access and other product help, contact <a href="mailto:support@getreaderpod.app">support@getreaderpod.app</a>. Deleting a ReaderPod account does not cancel a website subscription.</p>
       ${webMembershipLink}
       <h2>7. Account Deletion &amp; Contact</h2>
       <p>You may delete your account anytime in the app via <strong>Settings → Account → Delete Account</strong>. Legal inquiries: <a href="mailto:legal@getreaderpod.app">legal@getreaderpod.app</a>.</p>`,
      "Read the ReaderPod terms for saving content, using AI features, and managing App Store or website subscriptions."
    );
  }

  if (normalizedPath === "/support") {
    return renderPage(
      "/support",
      "Support",
      "Help Center",
      "ReaderPod Support",
      `<p>Need help with saving articles, newsletter forwarding, bilingual translation, <strong>Folio</strong> AI, audio narration, or your <strong>ReaderPod Plus</strong> or <strong>ReaderPod Pro</strong> subscription?</p>
       <h2>How do I contact ReaderPod support?</h2>
       <ul>
         <li>Email Support: <a href="mailto:support@getreaderpod.app">support@getreaderpod.app</a> (or open <strong>Settings → Help &amp; Feedback</strong> in the app)</li>
         <li>Founder Direct: <a href="mailto:founder@getreaderpod.app">founder@getreaderpod.app</a></li>
         <li>Privacy &amp; Legal Requests: <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a> · <a href="mailto:legal@getreaderpod.app">legal@getreaderpod.app</a></li>
       </ul>
       <h2>How do I save articles and forward newsletters?</h2>
       <ul>
         <li><strong>iOS &amp; iPadOS Saving:</strong> Save articles, newsletters, RSS feeds, and podcast or YouTube links directly inside ReaderPod or from Safari and other apps using the native <strong>iOS Share Sheet</strong>.</li>
         <li><strong>Web App &amp; Browser Extension:</strong> Save links, read, and highlight passages in the ReaderPod Web App (<code>app.getreaderpod.app</code>) or save and highlight directly from Chromium browsers (Chrome, Brave, Edge, and Arc) using the ReaderPod Browser Extension via OAuth 2.0 + PKCE sign-in.</li>
         <li><strong>Personal Forwarding Address (Plus &amp; Pro):</strong> On ReaderPod Plus or Pro, sign in and open <strong>Settings → Connections</strong> (or <strong>Add Sources</strong>) to view and copy your personal <code>@mail.getreaderpod.app</code> forwarding address, or, where available, opt in to read-only Gmail newsletter sync. Subscribe with that address or forward newsletters to receive issues privately in the <strong>Feeds</strong> tab.</li>
       </ul>
       <h2>How do subscriptions, the trial and offer codes work?</h2>
       <ul>
         <li><strong>Plans &amp; 7-Day Trial:</strong> Eligible new accounts receive a silent 7-day complimentary trial on sign-in that automatically stops with no charge. Free ($0) includes Queue, offline reader, highlights, up to 50 RSS feeds &amp; Following (6h/12h cloud sync), up to 15 translated articles/month, up to 30 <strong>Folio</strong> AI queries/month, and MCP (OAuth) access (5/day). Subscribe anytime to <strong>ReaderPod Plus</strong> ($9.99/month or $83.99/year — adding unlimited Standard AI voices, Discover editorial picks, newsletter forwarding (Gmail sync where available and separately authorized), up to 500 RSS feeds, up to 150 translated articles/month, up to 200 Folio queries/month, and unlimited MCP) or <strong>ReaderPod Pro</strong> ($19.99/month or $143.99/year — adding up to 2,000 RSS feeds, up to 500 translated articles/month, up to 600 Folio queries/month, and up to 5 hours/month of Frontier AI voices with fallback to unlimited Standard AI voices when the Frontier allowance is reached).</li>
         <li><strong>Redeem an Offer Code:</strong> Open <strong>Settings → Subscription → Redeem Offer Code</strong> (or tap <strong>Redeem Code</strong> on the upgrade screen) to redeem an Apple App Store Offer Code and immediately activate your Plus or Pro tier.</li>
         <li><strong>Restore or Manage an App Store Subscription:</strong> Tap <strong>Settings → Subscription → Restore Purchases</strong> to re-sync entitlements, or manage and cancel anytime in iOS <strong>Settings → Apple Account → Subscriptions</strong>.</li>
         <li><strong>Manage a Website Subscription:</strong> Sign in to <a href="https://app.link.com/">Link</a> with the email used at checkout to manage a website purchase, cancel renewal or update the payment method. Link emails invoices and receipts. <a href="https://support.link.com/topics/sold-through-link">Link support</a> handles payment and refund requests; ReaderPod can help with account access.</li>
       </ul>
       ${webMembershipLink}
       <p>Translation, Folio and Frontier AI voice amounts are upper limits, subject to separate daily and monthly AI usage allowances. Prices shown are U.S. App Store base prices; actual checkout prices and website checkout availability may vary.</p>
       <h2>How do I export my data or manage connections?</h2>
       <p>You can sync highlights with <strong>Readwise</strong> or connect AI assistants to your library via <strong>MCP (OAuth)</strong> (5 requests/day on Free; unlimited on Plus and Pro) under <strong>Settings → Connections</strong>. To request a portable copy of your saved library, highlights, notes, and followed feeds, email <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a>. When on-device <strong>Export Data</strong> is enabled in <strong>Settings → Account</strong>, exports are generated directly on your device in Markdown or JSON via the iOS Share Sheet.</p>
       <h2>How do I turn off usage analytics or delete my account?</h2>
       <ul>
         <li><strong>Usage Analytics Opt-Out:</strong> Turn off PostHog product analytics anytime in the app&rsquo;s <strong>Settings</strong> via the <strong>Share Usage Analytics</strong> toggle.</li>
         <li><strong>Delete Account:</strong> Open <strong>Settings → Account → Delete Account</strong> to permanently delete your ReaderPod account and private library data. Cancel subscriptions separately through <strong>Settings → Apple Account → Subscriptions</strong> for Apple, or through <a href="https://app.link.com/">Link</a> for website subscriptions. If you cannot access the app or deletion cannot be confirmed in-app, email <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a> from your account email for assistance.</li>
       </ul>`,
      "Get help saving articles, forwarding newsletters, using ReaderPod on iPhone and iPad, or managing your subscription."
    );
  }

  return null;
}
