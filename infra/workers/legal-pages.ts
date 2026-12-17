// Static editorial HTML pages served directly at https://getreaderpod.app
// (Landing, Privacy Policy, Terms of Service, Support) so App Store Review & Paywall links always load cleanly.

function renderPage(title: string, eyebrow: string, heading: string, bodyHtml: string): Response {
  const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>${title} — ReaderPod</title>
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

export function handlePublicSiteRoute(pathname: string): Response | null {
  if (pathname === "/" || pathname === "") {
    return renderPage(
      "Calm Global Reading & AI Narration",
      "iOS & iPadOS",
      "Read across languages, listen anywhere.",
      `<p>ReaderPod is a native iOS &amp; iPadOS reading companion for articles, newsletters, and podcasts — with faithful paragraph-by-paragraph bilingual translation, grounded AI Co-Reader Q&amp;A, and natural AI narration.</p>
       <h2>Contact</h2>
       <ul>
         <li>General &amp; Founder: <a href="mailto:founder@getreaderpod.app">founder@getreaderpod.app</a></li>
         <li>Support: <a href="mailto:support@getreaderpod.app">support@getreaderpod.app</a></li>
         <li>Legal &amp; Privacy: <a href="mailto:legal@getreaderpod.app">legal@getreaderpod.app</a></li>
       </ul>`
    );
  }

  if (pathname === "/privacy") {
    return renderPage(
      "Privacy Policy",
      "Legal",
      "Privacy Policy",
      `<p class="muted">Last updated: December 16, 2026</p>
       <p>ReaderPod respects your privacy. We do not sell your personal data, and we do not track you across third-party apps or websites.</p>
       <h2>1. Data We Collect</h2>
       <ul>
         <li><strong>Account Information:</strong> We use Clerk to authenticate your account. Depending on your sign-in method, Clerk processes your email address or Sign in with Apple identifier. If you choose Sign in with Google, Clerk receives your Google account identifier, email address, and any basic profile information Google provides, such as your name or profile picture. We use this information to sign you in, identify your ReaderPod account, and manage your session. Signing in with Google does not grant ReaderPod access to your Gmail messages; connecting Gmail is a separate opt-in.</li>
         <li><strong>Library &amp; Reading State:</strong> Articles, highlights, notes, and reading preferences you explicitly save to your private library.</li>
         <li><strong>Subscriptions:</strong> Purchase and entitlement status verified via Apple StoreKit and RevenueCat.</li>
       </ul>
       <h2>2. Private Content Isolation</h2>
       <p>Your private library items, highlights, and uploaded files are never published to public discovery feeds or shared with other users.</p>
       <h2>3. Translation &amp; Data Retention</h2>
       <p>When you request cloud translation, the article text needed for translation is sent through Cloudflare AI Gateway to the configured translation provider, such as Google Vertex AI. Permission to translate is not permission to publish the article or a promise that third-party providers retain nothing. Saved private translations can remain with your private library so you can reopen them until deleted.</p>
       <h2>4. Account Deletion &amp; Data Export</h2>
       <p>You can export your highlights and library or permanently delete your ReaderPod account directly in the app (Settings &rarr; Account &rarr; Delete Account). Confirming permanent deletion removes your ReaderPod authentication account in Clerk, deletes your private library, saved private translations, highlights, notes, and uploaded files from our servers and device caches, and reports honestly if deletion could not be completed. If you signed in with Apple, you can also disconnect ReaderPod in iOS Settings &rarr; Apple Account &rarr; Sign in with Apple &rarr; ReaderPod &rarr; Stop Using Apple ID. Deleting your account does not cancel an active App Store subscription. For privacy inquiries, email <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a>.</p>`
    );
  }

  if (pathname === "/terms") {
    return renderPage(
      "Terms of Service",
      "Legal",
      "Terms of Service",
      `<p class="muted">Last updated: December 7, 2026</p>
       <h2>1. Use of ReaderPod</h2>
       <p>ReaderPod is a personal reading, translation, and audio narration tool. You are responsible for ensuring you have the right to save and process any content you import.</p>
       <h2>2. ReaderPod Pro Subscriptions</h2>
       <p>Subscriptions are billed through your Apple ID account via the App Store and automatically renew unless canceled at least 24 hours before the end of the current billing period. Manage or cancel anytime in iOS Settings → Apple Account → Subscriptions.</p>
       <h2>3. Contact</h2>
       <p>Legal inquiries: <a href="mailto:legal@getreaderpod.app">legal@getreaderpod.app</a>.</p>`
    );
  }

  if (pathname === "/support") {
    return renderPage(
      "Support",
      "Help Center",
      "ReaderPod Support",
      `<p>Need help with article imports, bilingual translation, audio narration, or your ReaderPod Pro subscription?</p>
       <ul>
         <li>Email Support: <a href="mailto:support@getreaderpod.app">support@getreaderpod.app</a></li>
         <li>Founder Direct: <a href="mailto:founder@getreaderpod.app">founder@getreaderpod.app</a></li>
         <li>Legal / Privacy Requests: <a href="mailto:legal@getreaderpod.app">legal@getreaderpod.app</a></li>
       </ul>`
    );
  }

  return null;
}
