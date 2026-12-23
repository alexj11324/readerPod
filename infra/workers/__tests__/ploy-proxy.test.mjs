import test from "node:test";
import assert from "node:assert/strict";
import {
  handlePloySiteProxy,
  isBackendReservedPath,
  rewritePloyOriginText,
} from "../ploy-proxy.ts";

const FIXTURE_ORIGIN = "https://marketing.example.test";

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
  const html = `<link rel="canonical" href="${FIXTURE_ORIGIN}/privacy" /><meta property="og:url" content="${FIXTURE_ORIGIN}/" />`;
  const rewritten = rewritePloyOriginText(html, FIXTURE_ORIGIN, "https://getreaderpod.app");
  assert.equal(
    rewritten,
    `<link rel="canonical" href="https://getreaderpod.app/privacy" /><meta property="og:url" content="https://getreaderpod.app/" />`
  );
});

test("public HTTP reads redirect once to the same HTTPS URL before the origin is fetched", async () => {
  for (const method of ["GET", "HEAD"]) {
    for (const path of ["/", "/listen-to-articles?utm_source=guide", "/support"]) {
      const response = await handlePloySiteProxy(new Request("http://getreaderpod.app" + path, { method }), undefined, () => {
        throw new Error("a redirect should not fetch Ploy");
      });
      assert.equal(response.status, 308);
      assert.equal(response.headers.get("location"), "https://getreaderpod.app" + path);
    }
  }
});

test("legal slash aliases are one hop to the canonical HTTPS GET/HEAD, including tracking queries", async () => {
  for (const method of ["GET", "HEAD"]) {
    for (const protocol of ["http", "https"]) {
      for (const path of ["privacy", "terms", "support"]) {
        const res = await handlePloySiteProxy(new Request(protocol + "://getreaderpod.app/" + path + "/?source=help", { method }));
        assert.equal(res.status, 308);
        assert.equal(res.headers.get("location"), "https://getreaderpod.app/" + path + "?source=help");
        const canonical = await handlePloySiteProxy(new Request(res.headers.get("location"), { method }));
        assert.equal(canonical.status, 200);
        if (method === "HEAD") assert.equal(await canonical.text(), "");
      }
    }
  }
});

test("handlePloySiteProxy forwards Ploy analytics/forms paths, rewrites HTML & Location, and strips ploy.build cookies", async () => {
  let capturedUrl = "";
  let capturedInit = null;
  const mockFetch = async (url, init) => {
    capturedUrl = String(url);
    capturedInit = init;
    return new Response(
      `<html><head><link rel="canonical" href="${FIXTURE_ORIGIN}/" /></head><body>ReaderPod</body></html>`,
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
  const res = await handlePloySiteProxy(req, ` ${FIXTURE_ORIGIN}/ `, mockFetch);
  assert.equal(res.status, 200);
  assert.equal(capturedUrl, `${FIXTURE_ORIGIN}/?utm_source=x`);
  assert.equal(capturedInit.headers.get("X-Forwarded-For"), "203.0.113.10");
  assert.equal(capturedInit.headers.get("X-Forwarded-Host"), "getreaderpod.app");
  assert.equal(capturedInit.headers.get("origin"), null);
  assert.equal(res.headers.get("set-cookie"), null);
  assert.equal(res.headers.get("X-ReaderPod-Site-Origin"), "ploy");
  const body = await res.text();
  assert.match(body, /href="https:\/\/getreaderpod\.app\/"/);
});

test("handlePloySiteProxy falls back to built-in home page when Ploy upstream returns 502", async () => {
  const mockFetch = async () => new Response("Bad Gateway", { status: 502 });
  const req = new Request("https://getreaderpod.app/", { method: "GET" });
  const res = await handlePloySiteProxy(req, FIXTURE_ORIGIN, mockFetch);
  assert.equal(res.status, 200);
  const body = await res.text();
  assert.match(body, /ReaderPod/);
  assert.match(body, /<title>[^<]*reading library/i);
  assert.match(body, /\bDiscover\b.*\bFeeds\b.*\bQueue\b.*\bSearch\b/s);
});

test("no usable PLOY_SITE_ORIGIN never dials a project and preserves the built-in public pages", async () => {
  let originCalls = 0;
  const noFetch = async () => {
    originCalls += 1;
    return new Response("unexpected origin fetch", { status: 200 });
  };
  for (const configured of [undefined, "  ", "not a URL", "http://marketing.example.test", `${FIXTURE_ORIGIN}/nested`]) {
    for (const method of ["GET", "HEAD"]) {
      for (const path of ["/", "/privacy", "/terms", "/support"]) {
        const page = await handlePloySiteProxy(new Request(`https://getreaderpod.app${path}`, { method }), configured, noFetch);
        assert.equal(page.status, 200, path);
        if (method === "HEAD") assert.equal(await page.text(), "");
      }
    }
    const form = await handlePloySiteProxy(
      new Request("https://preview.example.test/_ploy/forms/submit", { method: "POST", body: "test=fixture" }), configured, noFetch
    );
    assert.equal(form.status, 503);
    assert.equal(form.headers.get("cache-control"), "no-store");
  }
  assert.equal(originCalls, 0);
});

test("handlePloySiteProxy serves versioned /privacy, /terms, and /support disclosures directly for GET and HEAD even when origin is healthy", async () => {
  let originCalls = 0;
  const healthyOrigin = async () => {
    originCalls += 1;
    return new Response("stale marketing Co-Reader copy", { status: 200 });
  };

  {
    const path = "/privacy";
    const res = await handlePloySiteProxy(
      new Request(`https://getreaderpod.app${path}`, { method: "GET" }),
      FIXTURE_ORIGIN,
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
    assert.match(body, /cannot confirm end-to-end account deletion/);
    assert.doesNotMatch(body, /stale marketing Co-Reader copy/);
  }

  {
    const path = "/terms";
    const res = await handlePloySiteProxy(
      new Request(`https://getreaderpod.app${path}`, { method: "GET" }),
      FIXTURE_ORIGIN,
      healthyOrigin
    );
    assert.equal(res.status, 200);
    const body = await res.text();
    assert.match(body, /Terms of Service/);
    assert.match(body, /ReaderPod Plus/);
    assert.match(body, /ReaderPod Pro/);
    assert.match(body, /Folio/);
    assert.doesNotMatch(body, /Co-Reader/i);
    assert.doesNotMatch(body, /stale marketing Co-Reader copy/);
  }

  {
    const path = "/support";
    const res = await handlePloySiteProxy(
      new Request(`https://getreaderpod.app${path}`, { method: "GET" }),
      FIXTURE_ORIGIN,
      healthyOrigin
    );
    assert.equal(res.status, 200);
    const body = await res.text();
    assert.match(body, /Support/);
    assert.match(body, /support@getreaderpod\.app/);
    assert.match(body, /ReaderPod Plus/);
    assert.doesNotMatch(body, /Co-Reader/i);
    assert.doesNotMatch(body, /stale marketing Co-Reader copy/);
  }

  for (const path of ["/privacy", "/terms", "/support"]) {
    const head = await handlePloySiteProxy(
      new Request(`https://getreaderpod.app${path}`, { method: "HEAD" }),
      FIXTURE_ORIGIN,
      healthyOrigin
    );
    assert.equal(head.status, 200);
    assert.match(head.headers.get("content-type") || "", /text\/html/);
    assert.equal(await head.text(), "");
  }
  assert.equal(originCalls, 0);
});

test("public page variants resolve in at most one hop with matching metadata even during origin failures", async () => {
  for (const route of ["/", "/privacy", "/terms", "/support"]) {
    let reference;
    for (const mask of Array.from({ length: 32 }, (_, i) => i)) {
      const method = mask & 1 ? "HEAD" : "GET";
      const protocol = mask & 2 ? "http" : "https";
      const suffix = route !== "/" && mask & 4 ? "/" : "";
      const query = mask & 8 ? "?utm_source=guide&lang=zh%2DHans" : "";
      const expected = "https://getreaderpod.app" + route;
      const request = new Request(protocol + "://getreaderpod.app" + route + suffix + query, { method });
      let calls = 0;
      const origin = async () => {
        calls++;
        if (mask & 16) throw new Error("offline");
        return new Response("temporarily unavailable", { status: 500 + mask % 5 });
      };
      let response = await handlePloySiteProxy(request, DEFAULT_PLOY_SITE_ORIGIN, origin);
      if (protocol === "http" || suffix) {
        assert.equal(response.status, 308);
        assert.equal(calls, 0);
        assert.equal(response.headers.get("location"), expected + query);
        response = await handlePloySiteProxy(new Request(expected + query, { method }), DEFAULT_PLOY_SITE_ORIGIN, origin);
      }
      assert.equal(response.status, 200);
      assert.equal(calls, route === "/" ? 1 : 0);
      const html = await response.text();
      if (method === "HEAD") {
        assert.equal(html, "");
        continue;
      }
      reference ??= html;
      assert.equal(html, reference);
      if (route === "/") {
        assert.match(html, /\bDiscover\b.*\bFeeds\b.*\bQueue\b.*\bSearch\b/s);
      } else {
        const schema = JSON.parse(html.match(/<script type="application\/ld\+json">(.+?)<\/script>/s)[1]);
        assert.equal(schema.url, expected);
        assert.ok(html.includes('<link rel="canonical" href="' + expected + '"'));
        assert.ok(schema.name && schema.description);
      }
    }
  }
});
