import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  FEED_PARSER_VERSION,
  MAX_FEED_INPUT_CHARS,
  parseCanonicalFeed,
  readFeedText,
  truncateXmlFeedAtCompleteEntry,
} from "../feed-parser.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

describe("Bounded scheduled feed reads", () => {
  const url = "https://example.com/feed";
  const head = '<rss version="2.0"><channel><title>更新</title>';
  const item = '<item><title>第一篇</title><link>https://example.com/1</link></item>';
  const tail = '</channel></rss>';
  const rss = head + item + tail;
  const bytes = (text) => new TextEncoder().encode(text);

  it("distinguishes the exact byte limit from an interrupted closing tag", async () => {
    const maxBytes = bytes(rss).length;
    assert.equal(await readFeedText(new Response(rss), { maxBytes }), rss);
    const broken = head + item;
    assert.equal(await readFeedText(new Response(broken), { maxBytes }), "");
    assert.equal(await readFeedText(new Response(rss), { maxBytes: bytes(broken).length - 1 }), "");
    const kept = await readFeedText(new Response(rss), { maxBytes: bytes(broken).length });
    assert.deepEqual(parseCanonicalFeed(kept, url).entries.map(i => i.title), ["第一篇"]);
    assert.equal(truncateXmlFeedAtCompleteEntry(rss, broken.length - 1), null);
  });

  it("byte cuts through multilingual RSS keep exactly the last fully closed prefix", async () => {
    const titles = ["第一篇", "Short essay", "Café 📚", "النشرة اليومية", "Änderungen"];
    const entries = titles.map((title, i) => "<item><title>" + title + "</title><link>" +
      "https://example.com/work/" + i + "</link></item>");
    const source = head + entries.join("") + tail;
    let prefix = bytes(head).length;
    for (const [index, entry] of entries.entries()) {
      const length = bytes(entry).length;
      for (const cut of [0, 1, 14, 15, 16, length - 1, length]) {
        const kept = await readFeedText(new Response(source), { maxBytes: prefix + cut });
        const published = kept ? parseCanonicalFeed(kept, url).entries.map(row => row.title) : [];
        assert.deepEqual(published, titles.slice(0, index + Number(cut === length)), "cut at " + (prefix + cut));
      }
      prefix += length;
    }
  });

  it("validates the same normalized XML as the canonical parser", async () => {
    const document = '<?xml version="1.0" encoding="UTF-8"?>\n' + rss;
    const prefixed = "\n\r\n  " + document;
    const normal = await readFeedText(new Response(prefixed));
    assert.equal(normal, document);
    assert.deepEqual(parseCanonicalFeed(normal, url), parseCanonicalFeed(document, url));
    const missingEnd = prefixed.slice(0, -tail.length);
    assert.equal(await readFeedText(new Response(missingEnd)), "");
    assert.equal(await readFeedText(new Response("  <!doctype html><html><body>Login</body></html>")), "");
  });

  it("preserves complete Atom entries across chunks and cancels the unused stream", async () => {
    const feed = '<feed xmlns="http://www.w3.org/2005/Atom"><title>Journal</title>';
    const first = '<entry><title>第一篇</title><link href="https://example.com/1"/></entry>';
    const start = feed + first + '<entry><title>';
    let cancelled = false;
    const data = bytes(start + "多字节文字</title></entry></feed>");
    const stream = new ReadableStream({
      start(q) {
        q.enqueue(data.slice(0, 12));
        q.enqueue(data.slice(12, bytes(feed + "<entry><title>").length + 1));
        q.enqueue(data.slice(bytes(feed + "<entry><title>").length + 1));
      },
      cancel() { cancelled = true; },
    });
    const text = await readFeedText(new Response(stream), { maxBytes: bytes(start).length + 1 });
    assert.ok(cancelled);
    assert.equal(text.includes("�"), false);
    assert.deepEqual(parseCanonicalFeed(text, url).entries.map(i => i.title), ["第一篇"]);
  });

  it("rejects clipped JSON or XML without a complete item and checks budgets before reads", async () => {
    const json = '{"version":"https://jsonfeed.org/version/1.1","title":"Feed","items":[]}';
    for (const data of [json, rss]) {
      assert.equal(await readFeedText(new Response(data), { maxBytes: 42 }), "");
    }
    for (const maxBytes of [0, -1, Infinity, NaN, 4 * 1024 * 1024 + 1]) {
      await assert.rejects(readFeedText(new Response(rss), { maxBytes }), /invalid_feed_budget/);
    }
  });

  it("cancels a stalled reader instead of treating a timeout as a complete prefix", async () => {
    let cancelled = false;
    const stream = new ReadableStream({
      start(q) { q.enqueue(bytes(head + item)); },
      cancel() { cancelled = true; },
    });
    await assert.rejects(readFeedText(new Response(stream), { timeoutMs: 15 }), /body_timeout/);
    assert.ok(cancelled);
  });
});

describe("Canonical Feed Parser (Content G — Issue #38, feedsmith)", () => {
  it("parses RSS 2.0 with content:encoded, dc:creator, media:thumbnail, podcast enclosures & transcripts with zero outbound fetch", () => {
    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    globalThis.fetch = async () => {
      fetchCalls += 1;
      throw new Error("Feed parsing MUST NOT make outbound network/Firecrawl/LLM calls");
    };

    try {
      const rssXml = `<?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"
          xmlns:content="http://purl.org/rss/1.0/modules/content/"
          xmlns:dc="http://purl.org/dc/elements/1.1/"
          xmlns:media="http://search.yahoo.com/mrss/"
          xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
          xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Deep Tech Dispatch</title>
            <link>https://dispatch.example.com</link>
            <description>Weekly systems &amp; AI essays</description>
            <itunes:image href="https://cdn.example.com/show-cover.jpg"/>
            <item>
              <title><![CDATA[Episode 42: Edge Isolates &amp; Storage]]></title>
              <link>https://dispatch.example.com/ep-42</link>
              <guid isPermaLink="false">ep-42-guid</guid>
              <dc:creator>Elena Vance</dc:creator>
              <pubDate>Tue, 08 Dec 2026 14:00:00 GMT</pubDate>
              <description>Short teaser.</description>
              <content:encoded><![CDATA[<p>In this deep dive we walk through V8 isolate cold starts, durable R2 object layout, streaming audio delivery, and deterministic content hashes that keep annotations anchored across client upgrades without duplicating authoritative storage.</p>]]></content:encoded>
              <media:thumbnail url="https://cdn.example.com/ep42-thumb.jpg"/>
              <enclosure url="https://cdn.example.com/ep42.mp3" type="audio/mpeg" length="48123456"/>
              <itunes:duration>42:15</itunes:duration>
              <podcast:transcript url="https://cdn.example.com/ep42.vtt" type="text/vtt"/>
              <source url="https://www.nytimes.com">The New York Times</source>
              <category>Systems</category>
            </item>
          </channel>
        </rss>`;

      const doc = parseCanonicalFeed(rssXml, "https://dispatch.example.com/rss.xml");
      assert.ok(doc);
      assert.equal(doc.parser_version, FEED_PARSER_VERSION);
      assert.equal(doc.format, "rss");
      assert.equal(doc.title, "Deep Tech Dispatch");
      assert.equal(doc.avatar_url, "https://cdn.example.com/show-cover.jpg");
      assert.equal(doc.entries.length, 1);

      const entry = doc.entries[0];
      assert.equal(entry.guid, "ep-42-guid");
      assert.equal(entry.title, "Episode 42: Edge Isolates & Storage");
      assert.equal(entry.url, "https://dispatch.example.com/ep-42");
      assert.equal(entry.primary_author, "Elena Vance");
      assert.equal(entry.has_full_content, true);
      assert.equal(entry.body_completeness, "full");
      assert.equal(entry.cover_image_url, "https://cdn.example.com/ep42-thumb.jpg");
      assert.equal(entry.source_name, "The New York Times");
      assert.equal(entry.source_url, "https://www.nytimes.com");
      assert.equal(entry.podcast?.audio_url, "https://cdn.example.com/ep42.mp3");
      assert.equal(entry.podcast?.duration, "2535");
      assert.equal(entry.podcast?.transcript_url, "https://cdn.example.com/ep42.vtt");
      assert.equal(entry.podcast?.transcript_type, "text/vtt");
      assert.deepEqual(entry.categories, ["Systems"]);
      assert.equal(fetchCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("parses RDF (RSS 1.0), Atom 1.0 (with xml:base + rel=next), and JSON Feed 1.1", () => {
    const rdfXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
               xmlns="http://purl.org/rss/1.0/"
               xmlns:dc="http://purl.org/dc/elements/1.1/">
        <channel rdf:about="https://rdf.example.org">
          <title>RDF Archive</title>
          <link>https://rdf.example.org</link>
          <description>Classic RDF 1.0 feed</description>
        </channel>
        <item rdf:about="https://rdf.example.org/item-1">
          <title>RDF Entry One</title>
          <link>https://rdf.example.org/item-1</link>
          <dc:creator>Tim B.</dc:creator>
          <dc:date>2026-12-07T08:00:00Z</dc:date>
          <description>RDF summary text.</description>
        </item>
      </rdf:RDF>`;

    const rdfDoc = parseCanonicalFeed(rdfXml, "https://rdf.example.org/index.rdf");
    assert.ok(rdfDoc);
    assert.equal(rdfDoc.format, "rdf");
    assert.equal(rdfDoc.entries.length, 1);
    assert.equal(rdfDoc.entries[0].url, "https://rdf.example.org/item-1");
    assert.equal(rdfDoc.entries[0].primary_author, "Tim B.");
    assert.equal(rdfDoc.entries[0].body_completeness, "summary_only");

    const atomXml = `<?xml version="1.0" encoding="UTF-8"?>
      <feed xmlns="http://www.w3.org/2005/Atom" xml:base="https://atom.example.org/journal/">
        <title>Atom Essays</title>
        <subtitle>Long-form notes</subtitle>
        <link rel="next" href="page-2.atom"/>
        <author><name>Linus T.</name></author>
        <entry>
          <id>urn:uuid:atom-1</id>
          <title>Relative Link Resolution</title>
          <link rel="alternate" href="relative-post"/>
          <published>2026-12-08T10:00:00Z</published>
          <summary></summary>
        </entry>
      </feed>`;

    const atomDoc = parseCanonicalFeed(atomXml, "https://atom.example.org/feed.atom");
    assert.ok(atomDoc);
    assert.equal(atomDoc.format, "atom");
    assert.equal(atomDoc.next_page_url, "https://atom.example.org/journal/page-2.atom");
    assert.equal(atomDoc.entries.length, 1);
    assert.equal(atomDoc.entries[0].url, "https://atom.example.org/journal/relative-post");
    assert.equal(atomDoc.entries[0].body_completeness, "empty");

    const jsonFeed = JSON.stringify({
      version: "https://jsonfeed.org/version/1.1",
      title: "JSON Feed Lab",
      description: "Structured JSON feed",
      home_page_url: "https://json.example.org/",
      next_url: "https://json.example.org/feed.json?page=2",
      icon: "https://json.example.org/icon.png",
      authors: [{ name: "Samira K.", avatar: "https://json.example.org/samira.jpg" }],
      items: [
        {
          id: "jf-1",
          url: "https://json.example.org/posts/one",
          title: "JSON Feed First Post",
          summary: "Summary",
          content_html: "<p>Full HTML content inside JSON Feed that is definitely long enough to be classified as full content by the canonical body completeness classifier without any ambiguity.</p>",
          image: "https://json.example.org/cover.jpg",
          date_published: "2026-12-08T12:00:00Z",
          tags: ["Engineering"],
        },
      ],
    });

    const jsonDoc = parseCanonicalFeed(jsonFeed, "https://json.example.org/feed.json", {
      contentType: "application/feed+json",
    });
    assert.ok(jsonDoc);
    assert.equal(jsonDoc.format, "json");
    assert.equal(jsonDoc.next_page_url, "https://json.example.org/feed.json?page=2");
    assert.equal(jsonDoc.avatar_url, "https://json.example.org/samira.jpg");
    assert.equal(jsonDoc.entries.length, 1);
    assert.equal(jsonDoc.entries[0].has_full_content, true);
    assert.equal(jsonDoc.entries[0].cover_image_url, "https://json.example.org/cover.jpg");
  });

  it("enforces security: strips XXE DOCTYPE/ENTITY, blocks javascript:/SSRF URLs, rejects HTML pages and oversized payloads", () => {
    const xxeAndSsrfRss = `<?xml version="1.0"?>
      <!DOCTYPE rss [<!ENTITY secret SYSTEM "file:///etc/passwd">]>
      <rss version="2.0"><channel><title>Security Test</title>
        <item><title>XSS Link</title><link>javascript:alert(1)</link><description>Bad</description></item>
        <item><title>SSRF Localhost</title><link>http://127.0.0.1:8080/admin</link><description>Bad</description></item>
        <item><title>SSRF Metadata</title><link>http://169.254.169.254/latest/meta-data/</link><description>Bad</description></item>
        <item><title>Safe Public Item</title><link>https://public.example.org/ok</link><description>Clean text.</description></item>
      </channel></rss>`;

    const doc = parseCanonicalFeed(xxeAndSsrfRss, "https://public.example.org/rss.xml");
    assert.ok(doc);
    assert.equal(doc.entries.length, 1);
    assert.equal(doc.entries[0].url, "https://public.example.org/ok");

    // Reject HTML documents
    assert.equal(parseCanonicalFeed("<!DOCTYPE html><html><body>Not a feed</body></html>", "https://ex.com/feed"), null);
    // Reject malformed XML
    assert.equal(parseCanonicalFeed("<<<not valid xml>>>", "https://ex.com/feed"), null);
    // Reject oversized payloads
    const oversized = "x".repeat(MAX_FEED_INPUT_CHARS + 10);
    assert.equal(parseCanonicalFeed(oversized, "https://ex.com/feed"), null);
  });

  it("parses a bounded complete prefix of oversized XML feeds instead of malformed truncation", () => {
    const smallRss = `<?xml version="1.0"?><rss version="2.0"><channel><title>Large feed</title><item><title>First</title><link>https://example.com/first</link></item><item><title>Second ${"x".repeat(1000)}</title><link>https://example.com/second</link></item></channel></rss>`;
    const bounded = truncateXmlFeedAtCompleteEntry(smallRss, smallRss.indexOf("<item><title>Second"));
    assert.ok(bounded?.endsWith("</rss>"));
    const boundedDoc = parseCanonicalFeed(bounded || "", "https://example.com/feed");
    assert.deepEqual(boundedDoc?.entries.map((entry) => entry.title), ["First"]);

    const padding = "x".repeat(MAX_FEED_INPUT_CHARS);
    const oversizedRss = `<?xml version="1.0"?><rss version="2.0"><channel><title>Large feed</title><item><title>First</title><link>https://example.com/first</link></item><item><title>Second</title><link>https://example.com/second</link><description>${padding}</description></item></channel></rss>`;
    const doc = parseCanonicalFeed(oversizedRss, "https://example.com/feed");
    assert.ok(doc);
    assert.deepEqual(doc.entries.map((entry) => entry.title), ["First"]);

    const styledRss = `<?xml version="1.0"?><?xml-stylesheet type="text/xsl" href="/feed.xsl"?><rss version="2.0"><channel><title>Styled feed</title><item><title>First</title><link>https://example.com/first</link></item><item><title>Second ${"x".repeat(1000)}</title><link>https://example.com/second</link></item></channel></rss>`;
    const styledBounded = truncateXmlFeedAtCompleteEntry(styledRss, styledRss.indexOf("<item><title>Second"));
    assert.ok(styledBounded?.endsWith("</rss>"));
    assert.deepEqual(parseCanonicalFeed(styledBounded || "", "https://example.com/feed")?.entries.map((entry) => entry.title), ["First"]);

    const rss10 = `<?xml version="1.0"?><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/"><channel rdf:about="https://example.com/feed"><title>RDF feed</title><link>https://example.com/</link><description>RDF</description><items><rdf:Seq><rdf:li rdf:resource="https://example.com/first"/></rdf:Seq></items></channel><item rdf:about="https://example.com/first"><title>First</title><link>https://example.com/first</link></item><item rdf:about="https://example.com/second"><title>Second ${"x".repeat(1000)}</title><link>https://example.com/second</link></item></rdf:RDF>`;
    const rdfBounded = truncateXmlFeedAtCompleteEntry(rss10, rss10.indexOf("<item rdf:about=\"https://example.com/second"));
    assert.ok(rdfBounded?.endsWith("</rdf:RDF>"));
    assert.equal((rdfBounded?.match(/<\/channel\s*>/g) || []).length, 1);
    assert.deepEqual(parseCanonicalFeed(rdfBounded || "", "https://example.com/feed")?.entries.map((entry) => entry.title), ["First"]);
  });

  it("passes all cross-language conformance fixtures in evals/feed-newsletter-conformance.json", () => {
    const fixturePath = path.join(REPO_ROOT, "evals/feed-newsletter-conformance.json");
    const fixture = JSON.parse(fs.readFileSync(fixturePath, "utf8"));
    for (const tc of fixture.feeds) {
      const doc = parseCanonicalFeed(tc.raw, tc.feed_url);
      assert.ok(doc, `Expected fixture ${tc.id} to parse`);
      assert.equal(doc.format, tc.format, `Format mismatch for ${tc.id}`);
      assert.equal(doc.title, tc.expected.title, `Title mismatch for ${tc.id}`);
      assert.equal(doc.entries.length, tc.expected.entry_count, `Entry count mismatch for ${tc.id}`);
      const first = doc.entries[0];
      assert.equal(first.title, tc.expected.first_entry.title);
      assert.equal(first.url, tc.expected.first_entry.url);
      if (tc.expected.first_entry.author) {
        assert.equal(first.primary_author, tc.expected.first_entry.author);
      }
      assert.equal(first.has_full_content, tc.expected.first_entry.has_full_content);
    }
  });

  it("promotes RSSHub sspai/index full-HTML <description> to content_html with inline images & cover while keeping truncated sspai.com/feed strictly summary_only", () => {
    const rsshubSspaiXml = `<?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>少数派 - 首页</title>
          <link>https://sspai.com</link>
          <description>少数派首页全文</description>
          <item>
            <title>在移动端搭建高效双语阅读工作流</title>
            <link>https://sspai.com/post/121048</link>
            <guid>https://sspai.com/post/121048</guid>
            <author>少数派作者</author>
            <pubDate>Sat, 19 Dec 2026 08:00:00 GMT</pubDate>
            <description><![CDATA[
              <p><img data-original="https://cdnfile.sspai.com/2026/12/19/hero.jpeg?imageView2/2/w/1120&amp;format=webp" src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" alt="封面" /></p>
              <p>相比只提供摘要的传统 RSS 订阅源，通过结构化接口输出完整正文与配图可以大幅减少阅读器打开时的等待时间，同时让离线缓存与双语对照在首屏立即可用。</p>
              <h2>保留完整配图与排版</h2>
              <p>这篇文章演示了如何在没有 content:encoded 字段的 RSS 2.0 源里，自动识别无截断信号的完整 HTML 正文并保留所有正文插图，同时避免误判带有查看全文标记的摘要源。</p>
              <p><img src="https://cdnfile.sspai.com/2026/12/19/detail-2.png?imageMogr2/quality/90&amp;format=webp" alt="插图" /></p>
            ]]></description>
          </item>
        </channel>
      </rss>`;

    const rsshubDoc = parseCanonicalFeed(rsshubSspaiXml, "https://sspai.com/");
    assert.ok(rsshubDoc);
    assert.equal(rsshubDoc.entries.length, 1);
    const fullEntry = rsshubDoc.entries[0];
    assert.equal(fullEntry.has_full_content, true);
    assert.equal(fullEntry.body_completeness, "full");
    assert.ok(fullEntry.content_html && fullEntry.content_html.includes("detail-2.png"));
    assert.equal(
      fullEntry.cover_image_url,
      "https://cdnfile.sspai.com/2026/12/19/hero.jpeg?imageView2/2/w/1120&format=webp"
    );

    // Real truncated sspai.com/feed fixture MUST remain strictly summary_only!
    const sspaiTruncXml = fs.readFileSync(
      path.join(__dirname, "fixtures/sspai-feed.xml"),
      "utf8"
    );
    const truncDoc = parseCanonicalFeed(sspaiTruncXml, "https://sspai.com/feed");
    assert.ok(truncDoc);
    assert.equal(truncDoc.entries.length, 10);
    for (const entry of truncDoc.entries) {
      assert.equal(entry.has_full_content, false);
      assert.equal(entry.body_completeness, "summary_only");
      assert.equal(entry.content_html, null);
    }
  });
});
