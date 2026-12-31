import assert from "node:assert/strict";
import test from "node:test";
import { handlePublicSiteRoute } from "../legal-pages.ts";

const LEGAL_ROUTES = ["/", "/privacy", "/terms", "/support"];
const VOID_HTML_TAGS = new Set(["meta", "br", "hr", "img", "link", "input"]);

function assertBalancedHtmlTags(route, html) {
  const withoutStyle = html.replace(/<style>[\s\S]*?<\/style>/g, "");
  const stack = [];
  for (const match of withoutStyle.matchAll(/<\/?([a-zA-Z0-9]+)\b[^>]*>/g)) {
    const token = match[0];
    const tag = match[1].toLowerCase();
    if (VOID_HTML_TAGS.has(tag) || token.endsWith("/>")) continue;
    if (token.startsWith("</")) {
      const opened = stack.pop();
      assert.equal(opened, tag, `${route}: mismatched closing tag </${tag}> (expected </${opened}>)`);
    } else {
      stack.push(tag);
    }
  }
  assert.deepEqual(stack, [], `${route}: unclosed HTML tags: ${stack.join(", ")}`);
}

async function fetchRouteHtml(pathname) {
  const response = handlePublicSiteRoute(pathname);
  assert.ok(response instanceof Response, `Expected Response for ${pathname}`);
  assert.equal(response.status, 200, `Expected HTTP 200 for ${pathname}`);
  assert.match(
    response.headers.get("content-type") || "",
    /^text\/html;\s*charset=utf-8$/i,
    `Expected UTF-8 HTML Content-Type for ${pathname}`
  );
  const html = await response.text();
  return { response, html };
}

test("legal & support routes return HTTP 200 valid HTML documents (including trailing slashes)", async () => {
  for (const route of ["/", "", "/privacy", "/privacy/", "/terms", "/terms/", "/support", "/support/"]) {
    const { html } = await fetchRouteHtml(route);
    assert.ok(html.startsWith("<!doctype html>"), `${route} must start with <!doctype html>`);
    assert.match(html, /<html lang="en">/, `${route} must declare lang="en"`);
    assert.match(html, /<meta charset="utf-8" \/>/, `${route} must declare utf-8 charset`);
    assert.match(html, /<meta name="viewport" content="width=device-width,initial-scale=1" \/>/);
    assert.match(html, /<title>.+ — ReaderPod<\/title>/);
    assert.match(html, /<h1>.+<\/h1>/);
    assert.match(html, /<main>[\s\S]+<\/main>/);
    assert.match(html, /<nav>[\s\S]+<\/nav>/);
    assert.ok(html.trimEnd().endsWith("</html>"), `${route} must end with </html>`);
    assertBalancedHtmlTags(route, html);
  }

  for (const unknown of ["/unknown", "/save", "/extension", "/v1/health"]) {
    assert.equal(handlePublicSiteRoute(unknown), null, `Expected null for non-legal path ${unknown}`);
  }
});

test("public legal and support pages have distinct search descriptions in the HTML head", async () => {
  const descriptions = [];
  for (const route of ["/privacy", "/terms", "/support"]) {
    const { html } = await fetchRouteHtml(route);
    const head = html.match(/<head>[\s\S]*?<\/head>/)?.[0] ?? "";
    const descriptionsInHead = [...head.matchAll(/<meta name="description" content="([^"]+)" \/>/g)];
    assert.equal(descriptionsInHead.length, 1, `${route} must have one nonempty meta description in its HTML head`);
    descriptions.push(descriptionsInHead[0][1].trim());
  }
  assert.ok(descriptions.every(Boolean));
  assert.equal(new Set(descriptions).size, descriptions.length);
});

test("public helper pages and their slash aliases identify the same canonical document", async () => {
  for (const route of ["/terms", "/privacy", "/support"]) {
    const canonical = "https://getreaderpod.app" + route;
    for (const path of [route, route + "/"]) {
      const { html } = await fetchRouteHtml(path);
      assert.deepEqual([...html.matchAll(/<link rel="canonical" href="([^"]+)"/g)].map(m => m[1]), [canonical]);
      assert.ok(html.includes(`<meta property="og:url" content="${canonical}"`));
      const schema = JSON.parse(html.match(/<script type="application\/ld\+json">(.+?)<\/script>/s)[1]);
      assert.equal(schema.url, canonical);
      assert.equal(schema["@type"], route === "/support" ? "ContactPage" : "WebPage");
      assert.ok(schema.description && schema.name);
    }
  }
});

test("all public legal & support routes contain zero legacy Co-Reader, REST API, or fake-unlimited promises", async () => {
  for (const route of LEGAL_ROUTES) {
    const { html } = await fetchRouteHtml(route);
    assert.doesNotMatch(html, /co[-\s]?reader/i, `${route} must not contain legacy Co-Reader naming`);
    assert.match(html, /\bFolio\b/, `${route} must use canonical Folio naming`);
    assert.doesNotMatch(html, /\bInbox\b/, `${route} must use the public Feeds label`);
    assert.doesNotMatch(html, /\bNotion\b/i, `${route} must not promise retired Notion integration`);
    assert.doesNotMatch(html, /\bKindle\b/i, `${route} must not promise retired Send to Kindle integration`);
    assert.doesNotMatch(
      html,
      /\b(safari|firefox)\s+extension\b/i,
      `${route} must not promise deferred Safari or Firefox browser extensions`
    );
    assert.doesNotMatch(html, /\bOPML\b/i, `${route} must not promise unshipped OPML ZIP export`);
    assert.doesNotMatch(html, /\bREST\s+API\b/i, `${route} must not mention retired REST API`);
    assert.doesNotMatch(html, /\bAPI\s+Access\b/i, `${route} must not mention retired API Access`);
    assert.doesNotMatch(html, /unlimited\s+(?:bilingual\s+)?translation/i, `${route} must not claim unlimited translation`);
    assert.doesNotMatch(html, /unlimited\s+Folio/i, `${route} must not claim unlimited Folio AI`);
    assert.doesNotMatch(
      html,
      /standard\s+(?:AI\s+)?voices\s+(?:for|on)\s+free/i,
      `${route} must not promise Standard AI voices for Free`
    );
  }
});

test("support questions are visible headings and the three documents identify their real publisher", async () => {
  for (const path of ["/support", "/terms", "/privacy"]) {
    const { html } = await fetchRouteHtml(path);
    const schema = JSON.parse(html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)[1]);
    assert.equal(schema.publisher.name, "ReaderPod");
    assert.equal(new URL(schema.publisher.url).host, "getreaderpod.app");
    if (path === "/support") {
      assert.match(html, /<h2>How do I save articles and forward newsletters\?<\/h2>/);
    } else {
      assert.match(html, /Last updated: <time datetime="\d{4}-\d{2}-\d{2}">[^<]+<\/time>/);
    }
  }
});

test("/ and /terms disclose exact owner-approved Free, Plus & Pro plan matrix, 7-day silent trial, and Apple App Store / Offer Code terms", async () => {
  const { html: homeHtml } = await fetchRouteHtml("/");
  assert.match(homeHtml, /Free \(\$0\)/);
  assert.match(homeHtml, /50 RSS feeds/);
  assert.match(homeHtml, /15 translated articles\/month/);
  assert.match(homeHtml, /30 <strong>Folio<\/strong> AI queries\/month/);
  assert.match(homeHtml, /MCP \(OAuth\) access \(5 requests\/day\)/);
  assert.match(homeHtml, /Unlimited Standard AI voices/);
  assert.match(homeHtml, /500 RSS feeds/);
  assert.match(homeHtml, /150 translated articles\/month/);
  assert.match(homeHtml, /200 <strong>Folio<\/strong> AI queries\/month/);
  assert.match(homeHtml, /2,000 RSS feeds/);
  assert.match(homeHtml, /500 translated articles\/month/);
  assert.match(homeHtml, /600 <strong>Folio<\/strong> AI queries\/month/);
  assert.match(homeHtml, /5 hours\/month of <strong>Frontier AI voices<\/strong>/);

  const { html } = await fetchRouteHtml("/terms");

  assert.match(html, /Terms of Service/);
  assert.doesNotMatch(html, /co[-\s]?reader/i);
  assert.match(html, /\bFolio\b/);

  // Free tier ($0)
  assert.match(html, /Free \(\$0\)/);
  assert.match(html, /50 RSS feeds/);
  assert.match(html, /15 unique articles\/month/);
  assert.match(html, /30 <strong>Folio<\/strong> AI queries\/month/);
  assert.match(html, /MCP \(OAuth\) access up to 5 requests\/day/);
  assert.match(html, /Standard and Frontier AI voices, newsletter forwarding, Gmail sync, and Discover editorial picks are not included on Free/);

  // ReaderPod Plus tier
  assert.match(html, /ReaderPod Plus/);
  assert.match(html, /\$9\.99\/month/);
  assert.match(html, /\$83\.99\/year/);
  assert.match(html, /Unlimited Standard AI voices/i);
  assert.match(html, /\bDiscover\b/);
  assert.match(html, /\bFeeds\b/);
  assert.match(html, /\bFollowing\b/);
  assert.match(html, /500 RSS feeds/);
  assert.match(html, /150 unique articles\/month/);
  assert.match(html, /200 <strong>Folio<\/strong> AI queries\/month/);
  assert.match(html, /unlimited MCP \(OAuth\) access/i);
  assert.match(html, /bilingual/i);

  // ReaderPod Pro tier
  assert.match(html, /ReaderPod Pro/);
  assert.match(html, /\$19\.99\/month/);
  assert.match(html, /\$143\.99\/year/);
  assert.match(html, /2,000 RSS feeds/);
  assert.match(html, /500 unique articles\/month/);
  assert.match(html, /600 <strong>Folio<\/strong> AI queries\/month/);
  assert.match(html, /5 hours\/month \(300 minutes\) of <strong>Frontier AI voices<\/strong>/i);
  assert.match(html, /falling back to unlimited Standard AI voices when the Frontier allowance is reached/i);

  // Silent 7-day complimentary trial
  assert.match(html, /7-day complimentary trial/i);
  assert.match(html, /no payment card is required/i);
  assert.match(html, /automatically stops/i);
  assert.match(html, /no automatic charge/i);

  // Apple App Store auto-renewal & Offer Code terms
  assert.match(html, /Apple App Store/);
  assert.match(html, /24 hours before the end of the current billing period/i);
  assert.match(html, /Offer Code/i);
  assert.match(html, /Redeem Offer Code/i);
});

test("/privacy discloses Clerk, RevenueCat, Folio/Vertex Gemini via Cloudflare AI Gateway, Gmail opt-in, PostHog opt-out, MetricKit, and in-app deletion", async () => {
  const { html } = await fetchRouteHtml("/privacy");

  assert.match(html, /Privacy Policy/);
  assert.doesNotMatch(html, /co[-\s]?reader/i);
  assert.match(html, /\bFolio\b/);
  assert.match(html, /ReaderPod Plus/);
  assert.match(html, /ReaderPod Pro/);

  // Clerk auth methods
  assert.match(html, /Clerk.*authenticate your account/);
  assert.match(html, /Sign in with Apple/);
  assert.match(html, /Sign in with Google/);
  assert.match(html, /Email one-time passcode \(OTP\)/);
  assert.match(html, /Signing in with Google does not grant ReaderPod access to your Gmail messages/);

  // Subscriptions
  assert.match(html, /Apple StoreKit/);
  assert.match(html, /RevenueCat/);

  // Folio AI & translation via Cloudflare AI Gateway + Google Vertex Gemini
  assert.match(html, /Cloudflare AI Gateway/);
  assert.match(html, /Google Vertex AI/);
  assert.match(html, /Google Vertex Gemini/);
  assert.match(html, /Saved private translations can remain/);

  // Optional Gmail read-only sync
  assert.match(html, /gmail\.readonly/);
  assert.match(html, /strictly optional/i);

  // PostHog with in-app opt-out & Apple MetricKit
  assert.match(html, /PostHog/);
  assert.match(html, /opt out/i);
  assert.match(html, /Share Usage Analytics/);
  assert.match(html, /Apple MetricKit/);
  assert.match(html, /crash reports/i);
  assert.match(html, /performance diagnostics/i);

  // In-app account deletion
  assert.match(html, /Settings → Account → Delete Account/);
  assert.match(html, /cannot confirm end-to-end account deletion/);

  // Web App & Chromium Browser Extension Limited Use disclosures (Spec 010 / ADR-0966)
  assert.match(html, /app\.getreaderpod\.app/);
  assert.match(html, /ReaderPod Browser Extension/);
  assert.match(html, /OAuth 2\.0 \+ PKCE|OAuth 2\.0 with PKCE/);
  assert.match(html, /Chrome Web Store User Data Policy/);
  assert.match(html, /Limited Use/);
  assert.match(html, /never monitors your browsing history/i);
});

test("/support aligns forwarding, Offer Codes, data export, analytics opt-out, and account deletion with shipped app", async () => {
  const { html } = await fetchRouteHtml("/support");

  assert.match(html, /ReaderPod Support/);
  assert.doesNotMatch(html, /co[-\s]?reader/i);
  assert.match(html, /\bFolio\b/);
  assert.match(html, /ReaderPod Plus/);
  assert.match(html, /ReaderPod Pro/);

  // Newsletter forwarding
  assert.match(html, /@mail\.getreaderpod\.app/);

  // Offer Code redemption
  assert.match(html, /Redeem Offer Code/);
  assert.match(html, /Redeem Code/);

  // Honest data export & active connections (MCP OAuth only — zero REST API / API Access)
  assert.match(html, /Readwise/);
  assert.match(html, /MCP \(OAuth\)/);
  assert.match(html, /5 requests\/day on Free; unlimited on Plus and Pro/);
  assert.match(html, /5 hours\/month of Frontier AI voices/);
  assert.doesNotMatch(html, /REST API/i);
  assert.doesNotMatch(html, /API Access/i);
  assert.match(html, /Markdown or JSON/);
  assert.match(html, /iOS Share Sheet/);

  // Analytics opt-out & in-app account deletion
  assert.match(html, /PostHog/);
  assert.match(html, /Share Usage Analytics/);
  assert.match(html, /Settings → Account → Delete Account/);
  assert.match(html, /privacy@getreaderpod\.app/);
  assert.match(html, /support@getreaderpod\.app/);
});

test("website billing disclosure is conditional on availability, distinct from Apple, and points to provider receipts and cancellation", async () => {
  const { html: terms } = await fetchRouteHtml("/terms");
  const { html: privacy } = await fetchRouteHtml("/privacy");
  const { html: support } = await fetchRouteHtml("/support");
  assert.match(terms, /Where website checkout is available/);
  assert.match(terms, /Stripe sells website subscriptions through Link as merchant of record/);
  assert.match(terms, /applicable sales tax, VAT and GST in supported jurisdictions/);
  assert.match(terms, /Website subscriptions renew automatically .*unless canceled before renewal/);
  assert.match(terms, /Link emails receipts and invoices/);
  assert.match(terms, /refund requests are handled directly by Apple/);
  assert.match(privacy, /We send the account identifier to Stripe to link the purchase/);
  assert.match(privacy, /ReaderPod never receives payment card details/);
  assert.doesNotMatch(privacy, /exclusively by Apple/);
  assert.match(support, /Restore or Manage an App Store Subscription/);
  assert.match(support, /Manage a Website Subscription/);
  for (const path of ["/terms", "/support"]) {
    const { html } = await fetchRouteHtml(path);
    assert.doesNotMatch(html, /href="\/membership"/);
    assert.match(await handlePublicSiteRoute(path, true).text(), /href="\/membership"/);
  }
});

test("apex membership route stays unpublished by default, redirects only to its fixed first-party page", async () => {
  const { handlePloySiteProxy } = await import("../ploy-proxy.ts");
  const noUpstream = () => { assert.fail("membership must not contact Ploy"); };
  const req = (method) => new Request("https://getreaderpod.app/membership?next=https%3A%2F%2Fexample.com", { method });
  const off = await handlePloySiteProxy(req("GET"), undefined, noUpstream);
  assert.equal(off.status, 404);
  assert.equal(off.headers.get("Cache-Control"), "no-store");
  for (const method of ["GET", "HEAD"]) {
    const on = await handlePloySiteProxy(req(method), undefined, noUpstream, undefined, true);
    assert.equal(on.status, 302);
    assert.equal(on.headers.get("Location"), "https://app.getreaderpod.app/membership");
    assert.equal(on.headers.get("Cache-Control"), "no-store");
  }
  assert.equal((await handlePloySiteProxy(req("POST"), undefined, noUpstream, undefined, true)).status, 404);
});
