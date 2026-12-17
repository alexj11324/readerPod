import test from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_PLOY_SITE_ORIGIN,
  handlePloySiteProxy,
  isBackendReservedPath,
  rewritePloyOriginText,
} from "../ploy-proxy.ts";

test("isBackendReservedPath isolates API/admin/health/well-known from Ploy site routes", () => {
  assert.equal(isBackendReservedPath("/health"), true);
  assert.equal(isBackendReservedPath("/v1"), true);
  assert.equal(isBackendReservedPath("/v1/integrations/gmail/callback"), true);
  assert.equal(isBackendReservedPath("/v1/translations/blocks"), true);
  assert.equal(isBackendReservedPath("/admin/login/"), true);
  assert.equal(isBackendReservedPath("/.well-known/apple-app-site-association"), true);

  assert.equal(isBackendReservedPath("/"), false);
  assert.equal(isBackendReservedPath("/privacy"), false);
  assert.equal(isBackendReservedPath("/terms"), false);
  assert.equal(isBackendReservedPath("/support"), false);
  assert.equal(isBackendReservedPath("/_ploy_static/_astro/app.css"), false);
  assert.equal(isBackendReservedPath("/_ploy/forms/submit"), false);
  assert.equal(isBackendReservedPath("/_p/script.js"), false);
  assert.equal(isBackendReservedPath("/sitemap-index.xml"), false);
  assert.equal(isBackendReservedPath("/robots.txt"), false);
  assert.equal(isBackendReservedPath("/blog/launch"), false);
});

test("rewritePloyOriginText rewrites canonical, og:url, and sitemap hosts to getreaderpod.app", () => {
  const html = `<link rel="canonical" href="https://my-site-267c9698.ploy.build/privacy" /><meta property="og:url" content="https://my-site-267c9698.ploy.build/" />`;
  const rewritten = rewritePloyOriginText(html, DEFAULT_PLOY_SITE_ORIGIN, "https://getreaderpod.app");
  assert.equal(
    rewritten,
    `<link rel="canonical" href="https://getreaderpod.app/privacy" /><meta property="og:url" content="https://getreaderpod.app/" />`
  );
});

test("handlePloySiteProxy forwards Ploy analytics/forms paths, rewrites HTML & Location, and strips ploy.build cookies", async () => {
  let capturedUrl = "";
  let capturedInit = null;
  const mockFetch = async (url, init) => {
    capturedUrl = String(url);
    capturedInit = init;
    return new Response(
      `<html><head><link rel="canonical" href="https://my-site-267c9698.ploy.build/" /></head><body>ReaderPod</body></html>`,
      {
        status: 200,
        headers: {
          "content-type": "text/html; charset=utf-8",
          "set-cookie": "__cf_bm=abc; Path=/; Domain=ploy.build",
        },
      }
    );
  };

  const req = new Request("https://getreaderpod.app/?utm_source=x", {
    method: "GET",
    headers: {
      "CF-Connecting-IP": "203.0.113.10",
      "User-Agent": "Mozilla/5.0",
      Origin: "https://getreaderpod.app",
    },
  });
  const res = await handlePloySiteProxy(req, DEFAULT_PLOY_SITE_ORIGIN, mockFetch);
  assert.equal(res.status, 200);
  assert.equal(capturedUrl, "https://my-site-267c9698.ploy.build/?utm_source=x");
  assert.equal(capturedInit.headers.get("X-Forwarded-For"), "203.0.113.10");
  assert.equal(capturedInit.headers.get("X-Forwarded-Host"), "getreaderpod.app");
  assert.equal(capturedInit.headers.get("origin"), null);
  assert.equal(res.headers.get("set-cookie"), null);
  assert.equal(res.headers.get("X-ReaderPod-Site-Origin"), "ploy");
  const body = await res.text();
  assert.match(body, /href="https:\/\/getreaderpod\.app\/"/);
});

test("handlePloySiteProxy falls back to built-in legal page when Ploy upstream returns 502", async () => {
  const mockFetch = async () => new Response("Bad Gateway", { status: 502 });
  const req = new Request("https://getreaderpod.app/terms", { method: "GET" });
  const res = await handlePloySiteProxy(req, DEFAULT_PLOY_SITE_ORIGIN, mockFetch);
  assert.equal(res.status, 200);
  const body = await res.text();
  assert.match(body, /Terms of Service/);
});

test("handlePloySiteProxy serves versioned /privacy disclosure directly for GET and HEAD even when origin is healthy", async () => {
  let originCalls = 0;
  const healthyOrigin = async () => {
    originCalls += 1;
    return new Response("stale marketing privacy copy", { status: 200 });
  };

  for (const path of ["/privacy", "/privacy/"]) {
    const res = await handlePloySiteProxy(
      new Request(`https://getreaderpod.app${path}`, { method: "GET" }),
      DEFAULT_PLOY_SITE_ORIGIN,
      healthyOrigin
    );
    assert.equal(res.status, 200);
    const body = await res.text();
    assert.match(body, /Privacy Policy/);
    assert.match(body, /Clerk.*authenticate your account/);
    assert.match(body, /Google account identifier, email address, and any basic profile information Google provides/);
    assert.match(body, /Signing in with Google does not grant ReaderPod access to your Gmail messages/);
    assert.match(body, /Cloudflare AI Gateway/);
    assert.match(body, /Google Vertex AI/);
    assert.match(body, /Saved private translations can remain/);
    assert.match(body, /permanently delete your ReaderPod account directly in the app/);
    assert.match(body, /Sign in with Apple/);
    assert.doesNotMatch(body, /stale marketing privacy copy/);
  }

  const head = await handlePloySiteProxy(
    new Request("https://getreaderpod.app/privacy", { method: "HEAD" }),
    DEFAULT_PLOY_SITE_ORIGIN,
    healthyOrigin
  );
  assert.equal(head.status, 200);
  assert.match(head.headers.get("content-type") || "", /text\/html/);
  assert.equal(await head.text(), "");
  assert.equal(originCalls, 0);
});
