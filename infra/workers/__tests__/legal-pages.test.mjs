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

test("all public legal & support routes contain zero legacy Co-Reader or retired integration promises", async () => {
  for (const route of LEGAL_ROUTES) {
    const { html } = await fetchRouteHtml(route);
    assert.doesNotMatch(html, /co[-\s]?reader/i, `${route} must not contain legacy Co-Reader naming`);
    assert.match(html, /\bFolio\b/, `${route} must use canonical Folio naming`);
    assert.doesNotMatch(html, /\bInbox\b/, `${route} must use the public Feeds label`);
    assert.doesNotMatch(html, /\bNotion\b/i, `${route} must not promise retired Notion integration`);
    assert.doesNotMatch(html, /\bKindle\b/i, `${route} must not promise retired Send to Kindle integration`);
    assert.doesNotMatch(
      html,
      /\b(browser|chrome|safari)\s+extension\b/i,
      `${route} must not promise unlaunched browser extensions`
    );
    assert.doesNotMatch(html, /\bOPML\b/i, `${route} must not promise unshipped OPML ZIP export`);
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

test("public subscription descriptions do not quote a fixed storefront price", async () => {
  for (const path of ["/", "/terms", "/support"]) {
    const { html } = await fetchRouteHtml(path);
    assert.doesNotMatch(html, /(?:[$€£¥]|USD\s+)[0-9]+(?:[.,][0-9]+)?/);
    assert.match(html, /prices? for your App Store region/i);
  }
});

test("/terms discloses Folio, ReaderPod Plus & Pro, 7-day silent trial, and Apple App Store / Offer Code terms", async () => {
  const { html } = await fetchRouteHtml("/terms");

  assert.match(html, /Terms of Service/);
  assert.doesNotMatch(html, /co[-\s]?reader/i);
  assert.match(html, /\bFolio\b/);

  // ReaderPod Plus tier
  assert.match(html, /ReaderPod Plus/);
  assert.match(html, /Unlimited standard text-to-speech/i);
  assert.match(html, /\bDiscover\b/);
  assert.match(html, /\bFeeds\b/);
  assert.match(html, /\bFollowing\b/);
  assert.match(html, /bilingual/i);

  // ReaderPod Pro tier
  assert.match(html, /ReaderPod Pro/);
  assert.match(html, /Frontier AI voices/i);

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

  // Honest data export & active connections
  assert.match(html, /Readwise/);
  assert.match(html, /API Access/);
  assert.match(html, /Markdown or JSON/);
  assert.match(html, /iOS Share Sheet/);

  // Analytics opt-out & in-app account deletion
  assert.match(html, /PostHog/);
  assert.match(html, /Share Usage Analytics/);
  assert.match(html, /Settings → Account → Delete Account/);
  assert.match(html, /privacy@getreaderpod\.app/);
  assert.match(html, /support@getreaderpod\.app/);
});
