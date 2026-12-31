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
  assert.match(body, /<link rel="alternate" hreflang="zh-Hans" href="https:\/\/getreaderpod\.app\/zh" \/>/);
  assert.match(body, /id="readerpod-seo-jsonld"/);
});

test("handlePloySiteProxy falls back to built-in home page when Ploy upstream returns 502", async () => {
  const mockFetch = async () => new Response("Bad Gateway", { status: 502 });
  const req = new Request("https://getreaderpod.app/", { method: "GET" });
  const res = await handlePloySiteProxy(req, DEFAULT_PLOY_SITE_ORIGIN, mockFetch);
  assert.equal(res.status, 200);
  const body = await res.text();
  assert.match(body, /ReaderPod/);
  assert.match(body, /<title>[^<]*reading library/i);
  assert.match(body, /\bDiscover\b.*\bFeeds\b.*\bQueue\b.*\bSearch\b/s);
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
    assert.match(body, /cannot confirm end-to-end account deletion/);
    assert.doesNotMatch(body, /stale marketing Co-Reader copy/);
  }

  {
    const path = "/terms";
    const res = await handlePloySiteProxy(
      new Request(`https://getreaderpod.app${path}`, { method: "GET" }),
      DEFAULT_PLOY_SITE_ORIGIN,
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
      DEFAULT_PLOY_SITE_ORIGIN,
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
      DEFAULT_PLOY_SITE_ORIGIN,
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

test("www.getreaderpod.app redirects to https://getreaderpod.app with 301 preserving path and query", async () => {
  for (const method of ["GET", "HEAD"]) {
    for (const protocol of ["http", "https"]) {
      for (const pathAndQuery of ["/", "/guides?utm_source=search", "/zh/bilingual-reading?ref=nav"]) {
        const res = await handlePloySiteProxy(
          new Request(`${protocol}://www.getreaderpod.app${pathAndQuery}`, { method }),
          DEFAULT_PLOY_SITE_ORIGIN,
          () => {
            throw new Error("www redirect should not fetch Ploy");
          }
        );
        assert.equal(res.status, 301);
        assert.equal(res.headers.get("location"), `https://getreaderpod.app${pathAndQuery}`);
      }
    }
  }
});

test("handlePloySiteProxy serves first-party SEO meta routes directly for GET and HEAD without hitting Ploy", async () => {
  const noFetch = () => {
    throw new Error("SEO meta routes must not fetch Ploy");
  };

  for (const method of ["GET", "HEAD"]) {
    const robots = await handlePloySiteProxy(new Request("https://getreaderpod.app/robots.txt", { method }), undefined, noFetch);
    assert.equal(robots.status, 200);
    assert.match(robots.headers.get("content-type") || "", /text\/plain/);
    const robotsBody = await robots.text();
    if (method === "HEAD") assert.equal(robotsBody, "");
    else assert.match(robotsBody, /Sitemap: https:\/\/getreaderpod\.app\/sitemap-index\.xml/);

    const sitemapRedirect = await handlePloySiteProxy(new Request("https://getreaderpod.app/sitemap.xml", { method }), undefined, noFetch);
    assert.equal(sitemapRedirect.status, 301);
    assert.equal(sitemapRedirect.headers.get("location"), "https://getreaderpod.app/sitemap-index.xml");

    const sitemapIndex = await handlePloySiteProxy(new Request("https://getreaderpod.app/sitemap-index.xml", { method }), undefined, noFetch);
    assert.equal(sitemapIndex.status, 200);
    assert.match(sitemapIndex.headers.get("content-type") || "", /application\/xml/);
    if (method === "HEAD") assert.equal(await sitemapIndex.text(), "");
    else assert.match(await sitemapIndex.text(), /https:\/\/getreaderpod\.app\/sitemap-0\.xml/);

    const sitemapUrls = await handlePloySiteProxy(new Request("https://getreaderpod.app/sitemap-0.xml", { method }), undefined, noFetch);
    assert.equal(sitemapUrls.status, 200);
    assert.match(sitemapUrls.headers.get("content-type") || "", /application\/xml/);
    if (method === "HEAD") assert.equal(await sitemapUrls.text(), "");
    else assert.match(await sitemapUrls.text(), /<loc>https:\/\/getreaderpod\.app\/<\/loc>/);

    const llms = await handlePloySiteProxy(new Request("https://getreaderpod.app/llms.txt", { method }), undefined, noFetch);
    assert.equal(llms.status, 200);
    assert.match(llms.headers.get("content-type") || "", /text\/markdown/);
    if (method === "HEAD") assert.equal(await llms.text(), "");
    else assert.match(await llms.text(), /# ReaderPod/);

    const llmsFull = await handlePloySiteProxy(new Request("https://getreaderpod.app/llms-full.txt", { method }), undefined, noFetch);
    assert.equal(llmsFull.status, 200);
    assert.match(llmsFull.headers.get("content-type") || "", /text\/markdown/);
    if (method === "HEAD") assert.equal(await llmsFull.text(), "");
    else assert.match(await llmsFull.text(), /6844244508/);

    const slashAlias = await handlePloySiteProxy(new Request("https://getreaderpod.app/robots.txt/", { method }), undefined, noFetch);
    assert.equal(slashAlias.status, 308);
    assert.equal(slashAlias.headers.get("location"), "https://getreaderpod.app/robots.txt");
  }
});

test("handlePloySiteProxy serves registered first-party SEO content pages and normalizes trailing slashes", async () => {
  const samplePages = [
    {
      path: "/guides",
      lang: "en",
      title: "ReaderPod Reading Guides",
      metaDescription: "Practical reading guides for iPhone and iPad.",
      eyebrow: "Guides",
      h1: "ReaderPod Reading Guides",
      lead: "Explore guides for offline reading, bilingual translation, and AI audio.",
      lastModified: "2026-12-23",
      schemaType: "CollectionPage",
      breadcrumbs: [
        { name: "Home", path: "/" },
        { name: "Guides", path: "/guides" },
      ],
      alternates: [
        { hreflang: "en", href: "https://getreaderpod.app/guides" },
        { hreflang: "x-default", href: "https://getreaderpod.app/guides" },
      ],
      bodyHtml: "<h2>Featured Guides</h2><p>Start with bilingual reading or audio narration.</p>",
    },
  ];
  const noFetch = () => {
    throw new Error("SEO content pages must not fetch Ploy");
  };

  for (const method of ["GET", "HEAD"]) {
    const slashRes = await handlePloySiteProxy(
      new Request("https://getreaderpod.app/guides/?ref=nav", { method }),
      DEFAULT_PLOY_SITE_ORIGIN,
      noFetch,
      samplePages
    );
    assert.equal(slashRes.status, 308);
    assert.equal(slashRes.headers.get("location"), "https://getreaderpod.app/guides?ref=nav");

    const httpSlashRes = await handlePloySiteProxy(
      new Request("http://getreaderpod.app/guides/?ref=nav", { method }),
      DEFAULT_PLOY_SITE_ORIGIN,
      noFetch,
      samplePages
    );
    assert.equal(httpSlashRes.status, 308);
    assert.equal(httpSlashRes.headers.get("location"), "https://getreaderpod.app/guides?ref=nav");

    const pageRes = await handlePloySiteProxy(
      new Request("https://getreaderpod.app/guides", { method }),
      DEFAULT_PLOY_SITE_ORIGIN,
      noFetch,
      samplePages
    );
    assert.equal(pageRes.status, 200);
    assert.match(pageRes.headers.get("content-type") || "", /text\/html/);
    assert.equal(pageRes.headers.get("cache-control"), "public, max-age=300");
    const body = await pageRes.text();
    if (method === "HEAD") {
      assert.equal(body, "");
    } else {
      assert.match(body, /<h1>ReaderPod Reading Guides<\/h1>/);
      assert.match(body, /<link rel="canonical" href="https:\/\/getreaderpod\.app\/guides" \/>/);
    }
  }
});

test("handlePloySiteProxy only enriches 200 text/html homepage responses and leaves subpaths untouched", async () => {
  const mockFetch = async (url) => {
    const u = new URL(String(url));
    if (u.pathname === "/") {
      return new Response("<html><head><title>ReaderPod</title></head><body>Home</body></html>", {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8" },
      });
    }
    return new Response("<html><head><title>Other</title></head><body>Other</body></html>", {
      status: 200,
      headers: { "content-type": "text/html; charset=utf-8" },
    });
  };

  const homeRes = await handlePloySiteProxy(new Request("https://getreaderpod.app/"), DEFAULT_PLOY_SITE_ORIGIN, mockFetch);
  const homeHtml = await homeRes.text();
  assert.match(homeHtml, /id="readerpod-seo-jsonld"/);
  assert.match(homeHtml, /hreflang="zh-Hans" href="https:\/\/getreaderpod\.app\/zh"/);

  const otherRes = await handlePloySiteProxy(
    new Request("https://getreaderpod.app/blog/launch"),
    DEFAULT_PLOY_SITE_ORIGIN,
    mockFetch
  );
  const otherHtml = await otherRes.text();
  assert.doesNotMatch(otherHtml, /id="readerpod-seo-jsonld"/);
  assert.doesNotMatch(otherHtml, /hreflang="zh-Hans"/);
});

test("handlePloySiteProxy strips upstream X-Robots-Tag so Ploy origin noindex never leaks onto getreaderpod.app", async () => {
  const mockFetch = async () =>
    new Response("<html><head><title>ReaderPod</title></head><body><main>Home</main></body></html>", {
      status: 200,
      headers: {
        "content-type": "text/html; charset=utf-8",
        "x-robots-tag": "noindex, nofollow",
      },
    });

  const res = await handlePloySiteProxy(
    new Request("https://getreaderpod.app/"),
    DEFAULT_PLOY_SITE_ORIGIN,
    mockFetch
  );
  assert.equal(res.status, 200);
  assert.equal(res.headers.get("x-robots-tag"), null);
  const body = await res.text();
  assert.match(body, /id="readerpod-web-bar"/);
  assert.match(body, /href="https:\/\/app\.getreaderpod\.app"/);
  assert.match(body, /id="readerpod-seo-links"/);
});

test("save-articles guide routes are first-party in both languages without fetching Ploy", async () => {
  const noFetch = () => { throw new Error("Save guides must not fetch Ploy"); };
  for (const [route, lang, title] of [
    ["/guides/save-articles-iphone", "en", "How to Save Articles to Read Later on iPhone and iPad"],
    ["/zh/save-articles-iphone", "zh-Hans", "iPhone 与 iPad 怎么保存网页文章稍后阅读"],
  ]) {
    for (const method of ["GET", "HEAD"]) {
      const response = await handlePloySiteProxy(
        new Request(`https://getreaderpod.app${route}`, { method }),
        DEFAULT_PLOY_SITE_ORIGIN,
        noFetch
      );
      assert.equal(response.status, 200);
      assert.match(response.headers.get("content-type") || "", /text\/html/);
      const html = await response.text();
      if (method === "HEAD") {
        assert.equal(html, "");
      } else {
        assert.ok(html.includes(`<html lang="${lang}">`));
        assert.ok(html.includes(`<h1>${title}</h1>`));
        assert.ok(html.includes(`<link rel="canonical" href="https://getreaderpod.app${route}" />`));
        assert.match(html, /hreflang="en" href="https:\/\/getreaderpod\.app\/guides\/save-articles-iphone"/);
        assert.match(html, /hreflang="zh-Hans" href="https:\/\/getreaderpod\.app\/zh\/save-articles-iphone"/);
      }
    }
  }
});

test("RSS guide is first-party in English and Simplified Chinese without fetching Ploy", async () => {
  const noFetch = () => { throw new Error("RSS guides must not fetch Ploy"); };
  for (const [route, lang] of [
    ["/guides/rss-newsletter-reader-iphone", "en"],
    ["/zh/rss-newsletter-reader-iphone", "zh-Hans"],
  ]) {
    for (const method of ["GET", "HEAD"]) {
      const response = await handlePloySiteProxy(
        new Request(`https://getreaderpod.app${route}`, { method }),
        DEFAULT_PLOY_SITE_ORIGIN,
        noFetch
      );
      assert.equal(response.status, 200);
      assert.match(response.headers.get("content-type") || "", /text\/html/);
      const html = await response.text();
      if (method === "HEAD") {
        assert.equal(html, "");
      } else {
        assert.ok(html.includes(`<html lang="${lang}">`));
        assert.ok(html.includes(`<link rel="canonical" href="https://getreaderpod.app${route}" />`));
        assert.match(html, /hreflang="en" href="https:\/\/getreaderpod\.app\/guides\/rss-newsletter-reader-iphone"/);
        assert.match(html, /hreflang="zh-Hans" href="https:\/\/getreaderpod\.app\/zh\/rss-newsletter-reader-iphone"/);
        if (lang === "zh-Hans") {
          assert.match(html, /Gmail 同步暂不可用/);
          assert.ok(html.includes('<a href="https://netnewswire.blog/feed.xml">https://netnewswire.blog/feed.xml</a>'));
          assert.match(html, /复制这个公开的 RSS 订阅地址/);
          assert.match(html, /iPhone 与 iPad 如何订阅 RSS 和电子报/);
        }
      }
    }
  }
});
