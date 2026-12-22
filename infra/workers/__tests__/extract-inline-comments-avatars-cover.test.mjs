import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import { extractArticleFromHtml } from "../extract.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

describe("Generic Inline Comment/Avatar Stripping & Sibling-CDN Cover Preservation", () => {
  it("strips inline BEM comment widgets, reaction bars, and tiny avatars while preserving prose, code comments, and editorial figures", async () => {
    const longReplyText =
      "Reader discussion reply repeating opinions about industry news and benchmark methodology that should never pollute extracted article prose. ".repeat(
        12
      );

    const html = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Daily Tech Briefing: Model Safety and Hardware Supply</title>
        <meta property="og:title" content="Daily Tech Briefing: Model Safety and Hardware Supply">
        <meta property="og:image" content="https://rssfile.example-digest.org/12/21/2026/article/506d4bf8-bf2c-b139-4e11-11318d326981.png?imageMogr2/auto-orient/ignore-error/1">
      </head>
      <body>
        <main>
          <article class="briefing-article">
            <div class="article-header-wrapper">
              <div class="header-banner-slot">
                <img src="https://cdnfile.example-digest.org/12/21/2026/article/506d4bf8-bf2c-b139-4e11-11318d326981.png?imageMogr2/auto-orient/thumbnail/!1536x660r/gravity/center/crop/1536x660/ignore-error/1" alt="">
              </div>
              <h1>Daily Tech Briefing: Model Safety and Hardware Supply</h1>
            </div>

            <div class="article-body-sections">
              <div class="section-entry">
                <h2>New Safety Safeguards for Frontier Training</h2>
                <div class="section-prose">
                  <p>Research labs announced updated safeguards covering pretraining datasets, tokenizer pipelines, and scaling evaluations for upcoming frontier models.</p>
                  <p>Engineers noted that inline code comments and developer commentary remain unaffected when evaluating production repositories.</p>
                  <pre><code class="language-ts"><span class="hljs-comment">// comment-list helper stays intact inside code blocks</span>
export const comment_list = ["alpha", "beta"];</code></pre>
                </div>

                <div class="comment__list__wrapper">
                  <div class="common__comment__brief">
                    <div class="portrait-box common__comment__brief__author" style="--size:16px;">
                      <a href="/u/reader-one" class="portrait__link">
                        <img src="https://cdn-static.example-digest.org/ui/otter_avatar_placeholder_240511.png" alt="ReaderOne">
                      </a>
                    </div>
                    <div class="brief-text">First leaked reader hot take that must be stripped completely.</div>
                  </div>
                  <div class="common__comment__brief">
                    <div class="portrait-box common__comment__brief__author" style="--size:16px;">
                      <a href="/u/reader-two" class="portrait__link">
                        <img src="https://cdnfile.example-digest.org/2026/04/07/4a11a42aa777c1e896697e534417d202.png?imageMogr2/auto-orient/thumbnail/!32x32r/gravity/center/crop/32x32/ignore-error/1" alt="ReaderTwo">
                      </a>
                    </div>
                    <div class="brief-text">Second leaked reader reply discussing pricing and competition.</div>
                  </div>
                  <div class="common__comment__brief">
                    <div class="portrait-box common__comment__brief__author" style="--size:16px;">
                      <a href="/u/reader-three" class="portrait__link">
                        <img src="https://cdnfile.example-digest.org/2026/04/16/6578bfafc69092c23d634268b2b905e3.gif" alt="ReaderThree">
                      </a>
                    </div>
                    <div class="brief-text">Third leaked commenter GIF avatar reply.</div>
                  </div>
                  <div class="comment__list__more">View all 9 discussions</div>
                </div>

                <div class="comment__footer__wrapper">
                  <div class="emoji__reaction__list">
                    <span class="emoji__reaction__item">
                      <div class="emoji">
                        <img src="https://cdnfile.example-digest.org/2026/community/c5d7069b-a9e1-3a91-532d-0440267e2ecb.png" alt="Like" width="40">
                      </div>
                      <span>3</span>
                    </span>
                  </div>
                </div>
              </div>

              <div class="section-entry">
                <h2>Next-Generation Silicon Packaging Milestones</h2>
                <div class="section-prose">
                  <p>Foundry partners began pilot production of multi-reticle substrates designed to double interconnect density between compute dies and stacked memory.</p>
                  <figure class="editorial-figure" style="border-width: 1px;">
                    <img src="https://cdnfile.example-digest.org/2026/12/21/article/wafer-architecture-diagram.png?imageView2/2/w/1120/q/90" alt="Multi-reticle substrate cross-section" style="border: 1px solid #ccc; width: 720px;">
                    <figcaption>Cross-section of the new multi-reticle substrate package.</figcaption>
                  </figure>
                  <figure class="photo-portrait">
                    <img src="https://cdnfile.example-digest.org/2026/12/21/article/cleanroom-vertical-portrait.jpg" alt="Vertical cleanroom portrait" width="1000" height="1400">
                    <figcaption>Cleanroom inspection line during initial test runs.</figcaption>
                  </figure>
                  <p>Independent analysts expect high-volume shipments to ramp across data center suppliers in the second half of next year.</p>
                </div>
              </div>
            </div>

            <div class="comments__feed">
              <ol class="comment-list">
                <li>
                  <article class="comment-item">
                    <p>${longReplyText}</p>
                  </article>
                </li>
              </ol>
            </div>
          </article>
        </main>
      </body>
      </html>`;

    const res = await extractArticleFromHtml(
      html,
      "https://example-digest.org/post/121121"
    );

    const allText = res.blocks.map((b) => b.plain_text).join("\n");
    const allMedia = res.blocks.map((b) => b.media_ref || "").filter(Boolean);

    // 1. Inline comment blocks, long comment feeds, and reaction widgets are completely stripped
    assert.equal(allText.includes("First leaked reader hot take"), false);
    assert.equal(allText.includes("Second leaked reader reply"), false);
    assert.equal(allText.includes("Third leaked commenter GIF avatar reply"), false);
    assert.equal(allText.includes("View all 9 discussions"), false);
    assert.equal(allText.includes("Reader discussion reply repeating opinions"), false);
    assert.equal(res.markdown_body?.includes("First leaked reader hot take"), false);

    // 2. Tiny commenter avatars and reaction emoji images are completely stripped
    assert.equal(allMedia.some((u) => u.includes("avatar_placeholder")), false);
    assert.equal(allMedia.some((u) => u.includes("32x32")), false);
    assert.equal(allMedia.some((u) => u.includes("6578bfafc69092c23d634268b2b905e3.gif")), false);
    assert.equal(allMedia.some((u) => u.includes("c5d7069b-a9e1-3a91-532d-0440267e2ecb")), false);

    // 3. Genuine article prose, headings, code block with comments, and editorial figures are preserved
    assert.ok(allText.includes("updated safeguards covering pretraining datasets"));
    assert.ok(allText.includes("pilot production of multi-reticle substrates"));
    const codeBlock = res.blocks.find((b) => b.block_type === "code");
    assert.ok(codeBlock, "Expected <pre><code> block to be preserved");
    assert.ok(
      codeBlock.plain_text.includes("// comment-list helper stays intact inside code blocks"),
      `Code comment inside <pre><code> must be preserved, got: ${codeBlock.plain_text}`
    );

    const inlineImages = res.blocks.filter((b) => b.block_type === "image");
    assert.equal(inlineImages.length, 2, `Expected exactly 2 genuine editorial figures, got ${inlineImages.length}`);
    assert.ok(inlineImages.some((b) => b.media_ref?.includes("wafer-architecture-diagram.png")));
    assert.ok(inlineImages.some((b) => b.media_ref?.includes("cleanroom-vertical-portrait.jpg")));

    // 4. Sibling-subdomain cover matches DOM hero and emits uncropped public og:image as cover block
    assert.equal(res.blocks[0].block_type, "cover");
    assert.equal(
      res.blocks[0].media_ref,
      "https://rssfile.example-digest.org/12/21/2026/article/506d4bf8-bf2c-b139-4e11-11318d326981.png?imageMogr2/auto-orient/ignore-error/1"
    );
    assert.equal(res.hero_image_url, res.blocks[0].media_ref);
    assert.equal(
      allMedia.some((u) => u.includes("cdnfile.example-digest.org/12/21/2026/article/506d4bf8")),
      false,
      "Cropped sibling-CDN banner must not duplicate alongside the promoted cover"
    );
    assert.equal(res.quality_signals.raw_img_count, 3);
    assert.equal(res.quality_signals.extracted_image_count, 3);
    assert.equal(res.quality_signals.image_retention_ratio, 1);
  });

  it("filters standalone tiny avatars by inline --size/width/height/placeholder/crop signals while keeping genuine figures", async () => {
    const html = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Standalone Avatar Filtering Safeguards</title>
      </head>
      <body>
        <main>
          <article>
            <h1>Standalone Avatar Filtering Safeguards</h1>
            <p>Modern publishing systems frequently inject small circular author portraits next to callouts or reader notes inside the main article flow.</p>
            <div class="meta-chip" style="--size:16px;">
              <a href="/u/alex"><img src="https://cdn.example-journal.org/uploads/99887766.jpg" alt="Alex"></a>
            </div>
            <div class="inline-badge">
              <img src="https://cdn.example-journal.org/ui/default_avatar_v2.png" alt="Guest">
              <img src="https://cdn.example-journal.org/uploads/44556677.png?imageMogr2/thumbnail/!32x32r/crop/32x32" alt="Mini">
              <img src="https://cdn.example-journal.org/uploads/11223344.png" width="48" height="48" alt="Icon48">
              <img src="https://cdn.example-journal.org/uploads/55667788.png" style="width: 24px; height: 24px;" alt="Tiny24">
            </div>
            <p>Content figures should stay intact whenever they are rendered at editorial scale without tiny avatar dimensions or avatar wrapper signals.</p>
            <figure style="border-width: 1px;">
              <img src="https://cdn.example-journal.org/uploads/avatar-movie-frame-wide.jpg" width="1280" height="720" style="border: 1px solid #ccc; max-width: 100%;" alt="Wide film still">
              <figcaption>Editorial still whose filename contains the word avatar in a non-placeholder title.</figcaption>
            </figure>
            <figure class="author-portrait">
              <img src="https://cdn.example-journal.org/uploads/interview-subject-portrait.jpg" width="1200" height="1600" alt="Interviewee studio portrait">
              <figcaption>Editorial portrait photographed in the author studio.</figcaption>
            </figure>
            <div class="photo-portrait">
              <a href="https://cdn.example-journal.org/uploads/gallery-vertical-full.jpg">
                <img src="https://cdn.example-journal.org/uploads/gallery-vertical-full.jpg" width="1000" height="1400" alt="Clickable lightbox vertical photograph">
              </a>
            </div>
            <p>Ensuring precision on both precision and recall avoids stripping legitimate illustrations about cinema or digital identity.</p>
          </article>
        </main>
      </body>
      </html>`;

    const res = await extractArticleFromHtml(
      html,
      "https://example-journal.org/articles/avatar-filtering"
    );
    const images = res.blocks.filter((b) => b.block_type === "image" || b.block_type === "cover");
    assert.equal(images.length, 3, `Expected all 3 editorial figures/portraits to remain, got ${JSON.stringify(images)}`);
    assert.ok(images.some((b) => b.media_ref?.includes("avatar-movie-frame-wide.jpg")));
    assert.ok(images.some((b) => b.media_ref?.includes("interview-subject-portrait.jpg")));
    assert.ok(images.some((b) => b.media_ref?.includes("gallery-vertical-full.jpg")));
  });

  it("upgrades in-body sibling-CDN lead cover to clean uncropped og:image while preserving watermarked-og DOM preference", async () => {
    const inBodySiblingHtml = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>In-Body Sibling CDN Lead Hero</title>
        <meta property="og:image" content="https://rssfile.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?imageMogr2/auto-orient/ignore-error/1">
      </head>
      <body>
        <article>
          <h1>In-Body Sibling CDN Lead Hero</h1>
          <figure>
            <img src="https://cdnfile.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?imageMogr2/auto-orient/thumbnail/!1536x660r/gravity/center/crop/1536x660/ignore-error/1" alt="Lead hero">
            <figcaption>Original lead hero caption</figcaption>
          </figure>
          <p>When a publisher hosts Open Graph images on a public feed subdomain while serving in-body images from a hotlink-gated CDN subdomain, both URLs refer to the same asset.</p>
          <p>Promoting the clean uncropped Open Graph asset avoids broken direct cover loads while keeping the figure caption intact and eliminating duplicate hero images.</p>
        </article>
      </body>
      </html>`;

    const res = await extractArticleFromHtml(
      inBodySiblingHtml,
      "https://example-media.org/post/121210"
    );
    const covers = res.blocks.filter((b) => b.block_type === "cover");
    const inlineImgs = res.blocks.filter((b) => b.block_type === "image");
    assert.equal(covers.length, 1);
    assert.equal(inlineImgs.length, 0);
    assert.equal(
      covers[0].media_ref,
      "https://rssfile.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?imageMogr2/auto-orient/ignore-error/1"
    );
    assert.equal(covers[0].plain_text, "Original lead hero caption");
    assert.equal(res.hero_image_url, covers[0].media_ref);

    // Watermarked og:image on sibling subdomain must still prefer the clean DOM photo
    const watermarkedSiblingHtml = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Watermarked Sibling OG Image</title>
        <meta property="og:image" content="https://og.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?overlay-base64=abc">
      </head>
      <body>
        <article>
          <h1>Watermarked Sibling OG Image</h1>
          <figure>
            <img src="https://img.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?width=1600" alt="Clean editorial photo">
          </figure>
          <p>Social cards stamped with overlay watermarks should always yield to the clean editorial photograph rendered inside the page DOM.</p>
          <p>This protects visual fidelity across both single-host and multi-subdomain publisher asset pipelines.</p>
        </article>
      </body>
      </html>`;

    const watermarkRes = await extractArticleFromHtml(
      watermarkedSiblingHtml,
      "https://example-media.org/post/watermarked"
    );
    assert.equal(watermarkRes.blocks[0].block_type, "cover");
    assert.equal(
      watermarkRes.blocks[0].media_ref,
      "https://img.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?width=1600"
    );

    // Same-host match keeps high-res DOM primaryUrl instead of downgrading to og:image
    const sameHostHtml = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Same-Host High-Res DOM Preference</title>
        <meta property="og:image" content="https://cdn.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?width=600">
      </head>
      <body>
        <main>
          <div class="lead-slot">
            <figure>
              <picture>
                <source srcset="https://cdn.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?width=1800 1800w" type="image/png">
                <img src="https://cdn.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?width=400" alt="High-res editorial hero">
              </picture>
              <figcaption>High-resolution lead hero</figcaption>
            </figure>
          </div>
          <article>
            <h1>Same-Host High-Res DOM Preference</h1>
            <p>When both Open Graph and the visible DOM hero share the exact same CDN hostname, the extractor must retain the higher-resolution responsive picture candidate.</p>
            <p>This guarantees full-bleed sharpness on Retina displays while avoiding unnecessary downgrades to smaller social preview dimensions.</p>
          </article>
        </main>
      </body>
      </html>`;

    const sameHostRes = await extractArticleFromHtml(
      sameHostHtml,
      "https://example-media.org/post/same-host"
    );
    assert.equal(sameHostRes.blocks[0].block_type, "cover");
    assert.equal(
      sameHostRes.blocks[0].media_ref,
      "https://cdn.example-media.org/2026/12/22/article/6728e7ec-6219-8be4-67ba-b354d78f1753.png?width=1800"
    );
  });

  it("blocks false sibling-subdomain cover matches on short root filenames and shared-hosting apexes", async () => {
    // 1. Short root-level filename (/1.png) must NOT match across sibling subdomains
    const shortRootHtml = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Short Root Filename Isolation</title>
        <meta property="og:image" content="https://static.example-news.org/1.png">
      </head>
      <body>
        <article>
          <h1>Short Root Filename Isolation</h1>
          <p>Short generic root-level filenames like 1.png on one subdomain must never be conflated with an unrelated inline diagram on another subdomain.</p>
          <figure>
            <img src="https://img.example-news.org/1.png" width="800" height="600" alt="Inline chart 1">
            <figcaption>Chart 1 inside body prose</figcaption>
          </figure>
          <p>Requiring either directory depth or a sufficiently specific filename stem prevents accidental cover hijacking across subdomains.</p>
        </article>
      </body>
      </html>`;

    const shortRootRes = await extractArticleFromHtml(
      shortRootHtml,
      "https://example-news.org/articles/short-root"
    );
    assert.equal(
      shortRootRes.blocks.filter((b) => b.block_type === "cover").length,
      0,
      "Short root filename /1.png must not match across sibling subdomains"
    );
    assert.equal(
      shortRootRes.blocks.filter((b) => b.block_type === "image").length,
      1,
      "Inline body image must remain an inline image block"
    );

    // 2. Shared-hosting apexes (e.g. alice.substack.com vs bob.substack.com) must NEVER match as sibling CDNs
    const sharedApexHtml = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>Shared Hosting Apex Isolation</title>
        <meta property="og:image" content="https://alice.substack.com/2026/12/article/506d4bf8-bf2c-b139-4e11-11318d326981.png">
      </head>
      <body>
        <article>
          <h1>Shared Hosting Apex Isolation</h1>
          <p>Independent publications hosted on different subdomains of a multi-tenant publishing platform do not share a single publisher media authority.</p>
          <figure>
            <img src="https://bob.substack.com/2026/12/article/506d4bf8-bf2c-b139-4e11-11318d326981.png" width="1200" height="800" alt="Referenced chart from another newsletter">
            <figcaption>Chart embedded from another independent publication</figcaption>
          </figure>
          <p>Keeping multi-tenant subdomains isolated ensures cross-publication images are never treated as the same publisher cover asset.</p>
        </article>
      </body>
      </html>`;

    const sharedApexRes = await extractArticleFromHtml(
      sharedApexHtml,
      "https://alice.substack.com/p/shared-hosting-isolation"
    );
    assert.equal(
      sharedApexRes.blocks.filter((b) => b.block_type === "cover").length,
      0,
      "Shared-hosting subdomains (alice.substack.com vs bob.substack.com) must not match as sibling publisher CDNs"
    );
    assert.equal(
      sharedApexRes.blocks.filter((b) => b.block_type === "image").length,
      1
    );
  });

  it("D9 anti-hardcoding guard: extract.ts contains zero publisher-specific comment, avatar, or CDN hardcoding", () => {
    const src = fs.readFileSync(path.join(REPO_ROOT, "infra/workers/extract.ts"), "utf8");
    const forbidden = [
      "sspai",
      "morning__paper",
      "ss__portrait",
      "cdnfile",
      "rssfile",
      "otter_avatar",
    ];
    for (const token of forbidden) {
      assert.equal(
        src.toLowerCase().includes(token),
        false,
        `infra/workers/extract.ts must remain 100% generic (found forbidden publisher token "${token}")`
      );
    }
  });
});
