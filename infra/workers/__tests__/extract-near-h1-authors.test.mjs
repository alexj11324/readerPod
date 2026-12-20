import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import { parseHTML } from "linkedom/worker";

import { fetchLongreadsCandidates } from "../author-cold-start.ts";
import {
  extractArticleFromHtml,
  extractNearH1AuthorLinks,
  extractOriginMetadataFromHtml,
  handleWebExtract,
} from "../extract.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

const LONG_PROSE =
  "European public debate depends on durable essays that connect constitutional history with contemporary civic institutions and shared intellectual life across borders. " +
  "When journals publish speeches and responses from diverse regions, readers benefit from clear attribution that identifies the individual writer behind each piece rather than collapsing every article to a bare domain name.";

describe("Signal-Driven Near-<h1> Author Profile Link Extraction", () => {
  it("extracts Simon Garnett and de-prioritizes Eurozine Editorial in Eurozine-style <h1> + <ul> metadata across full & origin extraction", async () => {
    const url = "https://www.eurozine.com/omri-boehms-speech-to-europe/";
    const html = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Omri Boehm's speech to Europe</title>
      </head>
      <body>
        <header role="banner">
          <nav><a href="https://www.eurozine.com/authors/nav-editor/">Nav Editor</a></nav>
        </header>
        <main>
          <article>
            <h1>Omri Boehm's speech to Europe</h1>
            <ul>
              <li><a href="https://www.eurozine.com/authors/eurozine-editorial/">Eurozine Editorial</a></li>
              <li><a href="https://www.eurozine.com/authors/simon-garnett/">Simon Garnett</a></li>
              <time itemprop="datePublished" datetime="2024-06-21">21 June 2024</time>
            </ul>
            <p>${LONG_PROSE}</p>
            <p>${LONG_PROSE}</p>
            <section class="related-articles">
              <h2>Related Articles</h2>
              <ul>
                <li><a href="https://www.eurozine.com/authors/related-author/">Related Author</a></li>
              </ul>
            </section>
          </article>
        </main>
        <footer>
          <a href="https://www.eurozine.com/authors/footer-editor/">Footer Editor</a>
        </footer>
      </body>
      </html>`;

    const extracted = await extractArticleFromHtml(html, url);
    assert.deepEqual(extracted.authors, ["Simon Garnett"]);
    assert.equal(extracted.author_profile_url, "https://www.eurozine.com/authors/simon-garnett/");

    const originMeta = extractOriginMetadataFromHtml(html, url);
    assert.deepEqual(originMeta.authors, ["Simon Garnett"]);
    assert.ok(originMeta.evidence.includes("dom:near_h1_author"));

    const resp = await handleWebExtract(
      new Request("https://api.readerpod.app/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url, html }),
      }),
      {}
    );
    assert.equal(resp.status, 200);
    const payload = await resp.json();
    assert.deepEqual(payload.authors, ["Simon Garnett"]);
    assert.equal(payload.author_profile_url, "https://www.eurozine.com/authors/simon-garnett/");
  });

  it("extracts single near-<h1> author link across common header layouts and profile path segments", async () => {
    const url = "https://journal.example.org/essays/quiet-cities";
    const layouts = [
      {
        label: "direct following div with /writers/ path",
        body: `<article><h1>Quiet Cities</h1><div class="meta"><a href="/writers/jane-doe">Jane Doe</a></div><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></article>`,
        expectedProfile: "https://journal.example.org/writers/jane-doe",
      },
      {
        label: "article <header> immediate container with /contributors/ path",
        body: `<article><header class="article-header"><h1>Quiet Cities</h1><span><a href="/contributors/jane-doe/">Jane Doe</a></span></header><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></article>`,
        expectedProfile: "https://journal.example.org/contributors/jane-doe/",
      },
      {
        label: "wrapped <h1> headline slot followed by sibling metadata bar",
        body: `<article><div class="headline-slot"><h1>Quiet Cities</h1></div><div class="meta-bar"><a href="/columnist/jane-doe">Jane Doe</a><time datetime="2026-01-10">10 January 2026</time></div><div class="body"><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></div></article>`,
        expectedProfile: "https://journal.example.org/columnist/jane-doe",
      },
      {
        label: "compact byline paragraph directly below <h1>",
        body: `<article><h1>Quiet Cities</h1><p>Words by <a href="/people/jane-doe">Jane Doe</a> · 10 Jan 2026</p><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></article>`,
        expectedProfile: "https://journal.example.org/people/jane-doe",
      },
      {
        label: "subtitle <p class='standfirst'> between <h1> and metadata list",
        body: `<article><h1>Quiet Cities</h1><p class="standfirst">How urban acoustics shape public life across Europe.</p><ul><li><a href="/profile/jane-doe">Jane Doe</a></li></ul><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></article>`,
        expectedProfile: "https://journal.example.org/profile/jane-doe",
      },
      {
        label: "metadata bar immediately preceding <h1> inside <article>",
        body: `<article><div class="kicker-meta"><a href="/journalist/jane-doe">Jane Doe</a></div><h1>Quiet Cities</h1><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></article>`,
        expectedProfile: "https://journal.example.org/journalist/jane-doe",
      },
      {
        label: "WordPress taxonomy classes and newsletter-header wrapper do not block extraction",
        body: `<article class="post tag-comments category-social"><div class="newsletter-header"><h1>Quiet Cities</h1><div><a href="/staff/jane-doe"><svg><title>Icon</title></svg><span>Jane Doe</span></a></div></div><p>${LONG_PROSE}</p><p>${LONG_PROSE}</p></article>`,
        expectedProfile: "https://journal.example.org/staff/jane-doe",
      },
    ];

    for (const layout of layouts) {
      const html = `<!doctype html><html><head><title>Quiet Cities</title></head><body><main>${layout.body}</main></body></html>`;
      const extracted = await extractArticleFromHtml(html, url);
      assert.deepEqual(extracted.authors, ["Jane Doe"], `extractArticleFromHtml failed for: ${layout.label}`);
      assert.equal(extracted.author_profile_url, layout.expectedProfile, `profile URL failed for: ${layout.label}`);

      const origin = extractOriginMetadataFromHtml(html, url);
      assert.deepEqual(origin.authors, ["Jane Doe"], `extractOriginMetadataFromHtml failed for: ${layout.label}`);
    }
  });

  it("handles publication-desk filtering, solo editorial groups, bare site/domain rejection, and multi-author preservation", async () => {
    // 1. Multiple candidates with publication desk in reversed order -> promotes individual
    {
      const url = "https://review.example.org/story-1";
      const html = `<!doctype html><html><head><title>Story</title><meta property="og:site_name" content="The Example Review"></head><body><article>
        <h1>Story One</h1>
        <ul>
          <li><a href="/authors/clara-mayer">Clara Mayer</a></li>
          <li><a href="/authors/example-review-staff">Example Review Staff</a></li>
          <li><a href="/authors/editorial-desk">Editorial Desk</a></li>
        </ul>
        <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
      </article></body></html>`;
      const extracted = await extractArticleFromHtml(html, url);
      assert.deepEqual(extracted.authors, ["Clara Mayer"]);
    }

    // 2. Only a single editorial group link exists -> kept cleanly
    {
      const url = "https://www.eurozine.com/editorial-note/";
      const html = `<!doctype html><html><head><title>Editorial Note</title></head><body><article>
        <h1>Editorial Note</h1>
        <ul><li><a href="/authors/eurozine-editorial/">Eurozine Editorial</a></li></ul>
        <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
      </article></body></html>`;
      const extracted = await extractArticleFromHtml(html, url);
      assert.deepEqual(extracted.authors, ["Eurozine Editorial"]);
      const origin = extractOriginMetadataFromHtml(html, url);
      assert.deepEqual(origin.authors, ["Eurozine Editorial"]);
    }

    // 3. Only a single bare site/domain name link exists -> rejected by near-<h1> helper
    {
      const url = "https://www.eurozine.com/bare-site-link/";
      const html = `<!doctype html><html><head><title>Bare Site Link</title><meta property="og:site_name" content="Eurozine"></head><body><article>
        <h1>Bare Site Link</h1>
        <ul>
          <li><a href="/authors/eurozine/">Eurozine</a></li>
          <li><a href="/authors/domain/">eurozine.com</a></li>
        </ul>
        <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
      </article></body></html>`;
      const { document } = parseHTML(html);
      assert.deepEqual(extractNearH1AuthorLinks(document, url, { siteName: "Eurozine" }), []);
      const origin = extractOriginMetadataFromHtml(html, url);
      assert.deepEqual(origin.authors, []);
    }

    // 4. Personal blog where multi-word human name matches domain stem -> preserved
    {
      const url = "https://simonwillison.net/2026/apr/01/notes/";
      const html = `<!doctype html><html><head><title>Notes - Simon Willison's Weblog</title><meta property="og:site_name" content="Simon Willison's Weblog"></head><body><article>
        <h1>Notes on SQLite</h1>
        <div><a href="/authors/simon-willison">Simon Willison</a></div>
        <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
      </article></body></html>`;
      const origin = extractOriginMetadataFromHtml(html, url);
      assert.deepEqual(origin.authors, ["Simon Willison"]);
    }

    // 5. Multiple real co-authors (with accents & CJK) -> preserves all individuals
    {
      const url = "https://letters.example.org/dialogue";
      const html = `<!doctype html><html><head><title>Dialogue</title></head><body><article>
        <h1>A Cross-Cultural Dialogue</h1>
        <ul>
          <li><a href="/authors/jurgen-habermas">Jürgen Habermas</a></li>
          <li><a href="/authors/yu-hua">余华</a></li>
        </ul>
        <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
      </article></body></html>`;
      const extracted = await extractArticleFromHtml(html, url);
      assert.deepEqual(extracted.authors, ["Jürgen Habermas", "余华"]);
    }
  });

  it("enforces strict precedence for explicit JSON-LD and <meta name='author'>, while upgrading publication-only boilerplate", async () => {
    const url = "https://journal.example.org/precedence-test";

    // Explicit JSON-LD author strictly wins over near-<h1> link
    const jsonLdHtml = `<!doctype html><html><head>
      <title>Precedence Story</title>
      <script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@type": "Article",
        headline: "Precedence Story",
        author: { "@type": "Person", name: "Structured JSON Author" },
      })}</script>
    </head><body><article>
      <h1>Precedence Story</h1>
      <ul><li><a href="/authors/near-h1-author">Near H1 Author</a></li></ul>
      <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
    </article></body></html>`;
    assert.deepEqual((await extractArticleFromHtml(jsonLdHtml, url)).authors, ["Structured JSON Author"]);
    assert.deepEqual(extractOriginMetadataFromHtml(jsonLdHtml, url).authors, ["Structured JSON Author"]);

    // Explicit <meta name="author"> strictly wins over near-<h1> link
    const metaHtml = `<!doctype html><html><head>
      <title>Meta Precedence Story</title>
      <meta name="author" content="Meta Tag Author">
    </head><body><article>
      <h1>Meta Precedence Story</h1>
      <ul><li><a href="/authors/near-h1-author">Near H1 Author</a></li></ul>
      <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
    </article></body></html>`;
    assert.deepEqual((await extractArticleFromHtml(metaHtml, url)).authors, ["Meta Tag Author"]);
    assert.deepEqual(extractOriginMetadataFromHtml(metaHtml, url).authors, ["Meta Tag Author"]);

    // Publication-matching boilerplate in <meta name="author"> upgrades to distinct near-<h1> individual
    const boilerplateMetaHtml = `<!doctype html><html><head>
      <title>Boilerplate Upgrade Story</title>
      <meta property="og:site_name" content="Journal Example">
      <meta name="author" content="Journal Example Editorial">
    </head><body><article>
      <h1>Boilerplate Upgrade Story</h1>
      <ul>
        <li><a href="/authors/journal-example-editorial">Journal Example Editorial</a></li>
        <li><a href="/authors/elena-vance">Elena Vance</a></li>
      </ul>
      <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
    </article></body></html>`;
    assert.deepEqual((await extractArticleFromHtml(boilerplateMetaHtml, url)).authors, ["Elena Vance"]);
    assert.deepEqual(extractOriginMetadataFromHtml(boilerplateMetaHtml, url).authors, ["Elena Vance"]);

    // URL-valued article:author social profile URL must not block near-<h1> fallback
    const socialUrlMetaHtml = `<!doctype html><html><head>
      <title>Social Meta Story</title>
      <meta property="article:author" content="https://www.facebook.com/journalexample">
    </head><body><article>
      <h1>Social Meta Story</h1>
      <div><a href="/authors/elena-vance">Elena Vance</a></div>
      <p>${LONG_PROSE}</p><p>${LONG_PROSE}</p>
    </article></body></html>`;
    assert.deepEqual((await extractArticleFromHtml(socialUrlMetaHtml, url)).authors, ["Elena Vance"]);
    assert.deepEqual(extractOriginMetadataFromHtml(socialUrlMetaHtml, url).authors, ["Elena Vance"]);
  });

  it("never leaks authors from <nav>, site banner <header>, <footer>, <aside>, comments, related articles, inline prose, pagination, cross-site links, or CTA/URL/date text", async () => {
    const url = "https://magazine.example.org/unsigned-report";
    const html = `<!doctype html>
      <html>
      <head><title>Unsigned Report</title></head>
      <body>
        <header class="site-header" role="banner">
          <h1><a href="/">Magazine Example</a></h1>
          <a href="/authors/masthead-editor">Masthead Editor</a>
          <nav><a href="/authors/nav-writer">Nav Writer</a></nav>
        </header>
        <aside>
          <a href="/authors/sidebar-writer">Sidebar Writer</a>
        </aside>
        <main>
          <article>
            <h1>Unsigned Report on Infrastructure</h1>
            <nav aria-label="Breadcrumb"><a href="/authors/breadcrumb-writer">Breadcrumb Writer</a></nav>
            <div class="meta-noise">
              <a href="/authors/">All Authors</a>
              <a href="/authors/all/">All Authors</a>
              <a href="/authors/page/2/">Jane Pagination</a>
              <a href="/authors/jane-doe/page/2/">Jane Page Two</a>
              <a href="/authors/jane-doe?page=2">Jane Query Page</a>
              <a href="https://twitter.com/authors/social-person">Social Person</a>
              <a href="https://external.example.net/authors/external-person">External Person</a>
              <a rel="tag" href="/people/topic-subject">Topic Subject</a>
              <a href="/authors/valid-slug">Read more</a>
              <a href="/authors/valid-slug-2">More from Editorial</a>
              <a href="/authors/valid-slug-3">Follow</a>
              <a href="/authors/valid-slug-4">Subscribe</a>
              <a href="/authors/valid-slug-5">Support</a>
              <a href="/authors/valid-slug-6">Comments</a>
              <a href="/authors/valid-slug-7">View all</a>
              <a href="/authors/valid-slug-8">21 June 2024</a>
              <a href="/authors/valid-slug-9">2024-06-21</a>
              <a href="/authors/valid-slug-10">12345</a>
              <a href="/authors/valid-slug-11">https://magazine.example.org/authors/foo</a>
              <a href="/authors/valid-slug-12">X</a>
              <a href="/authors/valid-slug-13">${"Long ".repeat(20)}Name</a>
            </div>
            <p>In a widely cited paper, <a href="/authors/inline-cited-scholar">Inline Cited Scholar</a> and <a href="/author/inline-singular-scholar">Inline Singular Scholar</a> examine how public bridges age under heavier freight loads. ${LONG_PROSE}</p>
            <p>${LONG_PROSE}</p>
            <div class="post-footer-unclassed">
              <a href="/authors/after-prose-author">After Prose Author</a>
              <a href="/author/after-prose-singular">After Prose Singular</a>
            </div>
            <section>
              <h2>Related Articles</h2>
              <ul>
                <li><h3><a href="/other-story">Another Story</a></h3><a href="/authors/related-card-author">Related Card Author</a></li>
                <li><a href="/author/related-singular-author">Related Singular Author</a></li>
              </ul>
            </section>
            <div id="comments">
              <a href="/authors/commenter-name">Commenter Name</a>
              <a href="/author/commenter-singular">Commenter Singular</a>
            </div>
          </article>
        </main>
        <footer>
          <a href="/authors/footer-writer">Footer Writer</a>
        </footer>
      </body>
      </html>`;

    const { document } = parseHTML(html);
    assert.deepEqual(extractNearH1AuthorLinks(document, url), []);

    const origin = extractOriginMetadataFromHtml(html, url);
    assert.deepEqual(origin.authors, []);

    const extracted = await extractArticleFromHtml(html, url);
    assert.deepEqual(extracted.authors, ["magazine.example.org"]);
  });

  it("shares near-<h1> author fallback with author-cold-start curated article verification", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel>
      <item><title>Europe Essay</title><link>https://longreads.com/2026/12/10/europe-essay/</link><content:encoded><![CDATA[<p>Pick</p><a class="wp-block-button__link" href="https://journal.example.eu/speech-to-europe/">Read the story</a>]]></content:encoded></item>
    </channel></rss>`;
    const articleHtml = `<!doctype html><html><head><title>Speech to Europe</title></head><body><main><article>
      <h1>Speech to Europe</h1>
      <ul>
        <li><a href="https://journal.example.eu/authors/journal-editorial/">Journal Editorial</a></li>
        <li><a href="https://journal.example.eu/authors/simon-garnett/">Simon Garnett</a></li>
      </ul>
      <p>${LONG_PROSE}</p>
    </article></main></body></html>`;

    const result = await fetchLongreadsCandidates({
      maxArticles: 1,
      nowIso: "2026-12-20T00:00:00.000Z",
      fetchImpl: async (input) => {
        const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (target.includes("longreads.com")) {
          return new Response(rss, { status: 200, headers: { "Content-Type": "application/rss+xml" } });
        }
        return new Response(articleHtml, { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } });
      },
    });
    assert.equal(result.errors.length, 0);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Simon Garnett");
  });

  it("D9 anti-hardcoding guard: extract.ts contains zero Eurozine or publisher-specific hardcoding for near-<h1> author extraction", () => {
    const src = fs.readFileSync(path.join(REPO_ROOT, "infra/workers/extract.ts"), "utf8");
    assert.equal(/eurozine/i.test(src), false, "extract.ts must remain 100% signal-driven with zero Eurozine hardcoding");
  });
});
