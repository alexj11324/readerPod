import { describe, expect, it } from 'vitest';
import { captureSanitizedDom, extractSpaMetadata } from '../../lib/dom-capture';

function createFixtureDocument(html: string, baseHref = 'https://journal.example.com/posts/deep-reading'): Document {
  const doc = document.implementation.createHTMLDocument('');
  doc.open();
  doc.write(html);
  doc.close();
  const base = doc.createElement('base');
  base.href = baseHref;
  doc.head.prepend(base);
  return doc;
}

describe('Authorized DOM capture & sanitization', () => {
  it('never mutates the live DOM, flattens open Shadow DOM, and strips hidden elements', () => {
    const doc = createFixtureDocument(`
      <!doctype html>
      <html>
        <head>
          <title>Live Article</title>
        </head>
        <body>
          <article id="main-article">
            <h1>Deep Reading</h1>
            <p class="visible">Visible paragraph.</p>
            <div class="secret-hidden" style="display: none;">Do not capture hidden text</div>
            <div aria-hidden="true">Screen-reader hidden chrome</div>
            <custom-callout><span slot="label">Key Takeaway</span></custom-callout>
          </article>
        </body>
      </html>
    `);

    const host = doc.querySelector('custom-callout')!;
    const shadow = host.attachShadow({ mode: 'open' });
    shadow.innerHTML = `<section class="callout"><strong><slot name="label"></slot></strong><p>Flattened shadow body.</p></section>`;

    const beforeLiveHtml = doc.body.innerHTML;
    const beforeShadowHtml = shadow.innerHTML;

    const result = captureSanitizedDom(doc);

    // Zero live DOM mutation
    expect(doc.body.innerHTML).toBe(beforeLiveHtml);
    expect(shadow.innerHTML).toBe(beforeShadowHtml);

    // Shadow DOM flattened + slotted content preserved
    expect(result.html).toContain('Flattened shadow body.');
    expect(result.html).toContain('Key Takeaway');

    // Hidden elements excluded
    expect(result.html).not.toContain('Do not capture hidden text');
    expect(result.html).not.toContain('Screen-reader hidden chrome');
  });

  it('promotes lazy images, picture sources, noscript fallbacks, removes blurred LQIP, and absolutizes URLs', () => {
    const doc = createFixtureDocument(
      `<!doctype html>
      <html>
        <head><title>Images Test</title></head>
        <body>
          <article>
            <a href="../about/author">Author Bio</a>
            <img id="lazy1" src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" data-src="/media/hero.jpg" loading="lazy" alt="Hero" />
            <img id="wechat" data-actualsrc="https://cdn.example.com/wx.png" alt="WX" />
            <img id="lqip-only" src="https://cdn.example.com/tiny.jpg" style="filter: blur(20px)" alt="Blur" />
            <picture>
              <source srcset="/media/pic-400.webp 400w, /media/pic-1200.webp 1200w" type="image/webp" />
              <img src="data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=" alt="Pic" />
            </picture>
            <picture>
              <source data-srcset="javascript:alert(1) 2000w, /media/safe-lazy.webp 800w" type="image/webp" />
              <img src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" alt="LazyPic" />
            </picture>
            <img src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" alt="Placeholder" />
            <noscript><img src="/media/noscript-real.png" alt="Real Noscript" /></noscript>
          </article>
        </body>
      </html>`,
      'https://journal.example.com/posts/deep-reading',
    );

    const { html } = captureSanitizedDom(doc);

    expect(html).toContain('href="https://journal.example.com/about/author"');
    expect(html).toContain('src="https://journal.example.com/media/hero.jpg"');
    expect(html).toContain('src="https://cdn.example.com/wx.png"');
    expect(html).toContain('src="https://journal.example.com/media/pic-1200.webp"');
    expect(html).toContain('src="https://journal.example.com/media/safe-lazy.webp"');
    expect(html).not.toContain('javascript:alert(1)');
    expect(html).toContain('src="https://journal.example.com/media/noscript-real.png"');
    // Blurred LQIP without a real lazy source must be removed
    expect(html).not.toContain('tiny.jpg');
    expect(html).not.toContain('loading="lazy"');
  });

  it('sanitizes XSS vectors via DOMPurify and strips dangerous tags, oversized SVGs, and huge data URIs', () => {
    const hugeSvgPath = 'M0 0 '.repeat(2000);
    const hugeDataUri = `data:image/png;base64,${'A'.repeat(20_000)}`;

    const doc = createFixtureDocument(`
      <!doctype html>
      <html>
        <head><title>Security Test</title></head>
        <body>
          <article>
            <p>Safe text</p>
            <script>window.__xss = true;</script>
            <style>body { background: red; }</style>
            <iframe></iframe>
            <form action="https://evil.example/steal"><input type="password" /></form>
            <object data="https://evil.example/obj"></object>
            <embed src="https://evil.example/emb" />
            <img src="https://journal.example.com/ok.png" onerror="alert(1)" />
            <a href="javascript:alert(2)" onclick="alert(3)">Bad link</a>
            <picture>
              <source srcset="javascript:alert(4)" type="image/webp" />
              <source srcset="data:text/html,<script>alert(5)</script>" />
              <source srcset="/media/desc-test.webp 800w injected-junk" />
              <img src="https://journal.example.com/ok-pic.png" alt="OkPic" />
            </picture>
            <source srcset="javascript:alert(6)" src="javascript:alert(7)" />
            <img src="https://journal.example.com/a'b.png" alt="SingleQuoteImg" />
            <a href="mailto:a'b@example.com">SingleQuoteMail</a>
            <svg id="giant-svg"><path d="${hugeSvgPath}" /></svg>
            <img id="giant-data" src="${hugeDataUri}" alt="Giant" />
          </article>
        </body>
      </html>
    `);

    const { html } = captureSanitizedDom(doc);

    expect(html).toContain('Safe text');
    expect(html).not.toContain('<script');
    expect(html).not.toContain('__xss');
    expect(html).not.toContain('<style');
    expect(html).not.toContain('<iframe');
    expect(html).not.toContain('<form');
    expect(html).not.toContain('<object');
    expect(html).not.toContain('<embed');
    expect(html).not.toContain('onerror');
    expect(html).not.toContain('onclick');
    expect(html).not.toContain('javascript:');
    expect(html).not.toContain('data:text/html');
    expect(html).not.toContain('injected-junk');
    expect(html).toContain('srcset="https://journal.example.com/media/desc-test.webp"');
    expect(html).toContain('src="https://journal.example.com/a%27b.png"');
    expect(html).toContain('href="mailto:a%27b@example.com"');
    expect(html).not.toContain('giant-svg');
    expect(html).not.toContain('giant-data');
  });

  it('extracts SPA metadata taking the latest duplicate meta tags and JSON-LD', () => {
    const doc = createFixtureDocument(`
      <!doctype html>
      <html>
        <head>
          <title>Updated SPA Essay</title>
          <meta property="og:title" content="Stale Initial Title" />
          <meta property="og:title" content="Fresh Second Title" />
          <meta property="og:description" content="First desc" />
          <meta property="og:description" content="Latest desc" />
          <link rel="canonical" href="/canonical/essay" />
          <script type="application/ld+json">
            {
              "@type": "Article",
              "author": { "name": "Ada Lovelace" },
              "datePublished": "2026-12-20T10:00:00Z"
            }
          </script>
        </head>
        <body><article><p>Body</p></article></body>
      </html>
    `);

    const meta = extractSpaMetadata(doc);
    expect(meta.title).toBe('Fresh Second Title');
    expect(meta.description).toBe('Latest desc');
    expect(meta.author).toBe('Ada Lovelace');
    expect(meta.publishedTime).toBe('2026-12-20T10:00:00Z');
    expect(meta.canonicalUrl).toBe('https://journal.example.com/canonical/essay');
  });

  it('enforces strict <= 2 MB UTF-8 budget cleanly even with multi-byte CJK text', () => {
    const chunk = '<p>深入阅读与思考是非常有价值的长期习惯，能够显著提升信息吸收质量。</p>';
    const repeated = chunk.repeat(400); // ~40 KB
    const doc = createFixtureDocument(`<!doctype html><html><head><title>Large</title></head><body><article>${repeated}</article></body></html>`);

    const budget = 12 * 1024; // 12 KB custom cap for fast test
    const result = captureSanitizedDom(doc, { maxBytes: budget });

    expect(result.truncated).toBe(true);
    expect(result.byteLength).toBeLessThanOrEqual(budget);
    expect(new TextEncoder().encode(result.html).byteLength).toBeLessThanOrEqual(budget);
    expect(result.html).not.toContain('\uFFFD');
  });
});
