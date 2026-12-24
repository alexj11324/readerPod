import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { fetchBlueskyProfile } from "../author-bluesky-identity.ts";
import {
  extractAuthorHydrationSignalsFromHtml,
  MAX_HYDRATION_SCRIPT_CHARS,
} from "../author-hydration.ts";
import {
  AUTHOR_AVATAR_ENRICHMENT_VERSION,
  AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
  AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  computeDeterministicAuthorId,
  hasHealableAvatarSignal,
  lookupAuthorRegistry,
  mirrorAuthorAvatarToR2,
  saveAuthorRegistryRecord,
  shouldRevalidateIncompleteAuthorRecord,
} from "../author-registry.ts";
import {
  handleAuthorEnrichQueue,
  handleAuthorResolve,
} from "../authors.ts";

// Valid 1x1 PNG bytes (passes magic-byte + Content-Type validation in mirrorAuthorAvatarToR2)
const TINY_PNG_BYTES = new Uint8Array([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
  0x89, 0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
  0x42, 0x60, 0x82,
]);

function createMemoryR2() {
  const store = new Map();
  return {
    store,
    async get(key) {
      const val = store.get(key);
      if (val === undefined) return null;
      return {
        key,
        etag: "etag-1",
        httpMetadata: val.httpMetadata || {},
        customMetadata: val.customMetadata || {},
        async json() {
          const text = typeof val.body === "string"
            ? val.body
            : new TextDecoder().decode(val.body);
          return JSON.parse(text);
        },
        async text() {
          return typeof val.body === "string"
            ? val.body
            : new TextDecoder().decode(val.body);
        },
        async arrayBuffer() {
          if (val.body instanceof Uint8Array) {
            return val.body.buffer.slice(val.body.byteOffset, val.body.byteOffset + val.body.byteLength);
          }
          if (val.body instanceof ArrayBuffer) {
            return val.body.slice(0);
          }
          const enc = new TextEncoder().encode(String(val.body));
          return enc.buffer;
        },
      };
    },
    async put(key, body, opts = {}) {
      const normalized = body instanceof ArrayBuffer
        ? new Uint8Array(body.slice(0))
        : body instanceof Uint8Array
          ? new Uint8Array(body)
          : String(body);
      store.set(key, {
        body: normalized,
        httpMetadata: opts.httpMetadata || {},
        customMetadata: opts.customMetadata || {},
      });
      return { key, etag: "etag-1" };
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

function createMemoryQueue() {
  const sent = [];
  return {
    sent,
    async send(body, options) {
      sent.push({ body, options });
    },
  };
}

function createWaitUntilCtx() {
  const pending = [];
  return {
    waitUntil(promise) {
      pending.push(Promise.resolve(promise));
    },
    async flush() {
      await Promise.allSettled(pending);
    },
  };
}

// Sanitized multi-staff WP-React component-tree fixture modeled on real SPA author pages
// (zero <img>, zero og:image, zero JSON-LD Person; target portrait + bio alongside sibling staff portraits)
function buildMultiStaffWpReactSpaHtml() {
  const preloadedState = {
    componentData: {},
    components: {
      defaults: [
        {
          name: "site-header",
          config: {
            logo: {
              src: "https://wp.media-review.example/wp-content/uploads/brand/site-logo.png",
            },
          },
          children: [],
        },
      ],
      page: {
        "/author/casey-crownhart/": [
          { name: "header", config: {}, children: [] },
          {
            name: "body",
            config: { bodyClasses: ["body--author"] },
            children: [
              {
                name: "column-area",
                config: { themeName: "feed" },
                children: [
                  {
                    name: "author-partial",
                    config: {
                      name: "Casey Crownhart",
                      type: "staff",
                      title: "Senior climate reporter",
                      twitter: "casey_crownhart",
                      facebook: "",
                      linkedin: "",
                      postCount: 355,
                    },
                    children: [
                      {
                        name: "image",
                        config: {
                          aspectRatio: false,
                          id: 1030578,
                          alt: "Illustrated portrait of Casey",
                          caption: "",
                          height: 0,
                          width: 0,
                          imageSize: "square",
                          lqipSrc: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7",
                          sources: [
                            { transforms: { fit: [200, 200] }, descriptor: 200 },
                            { transforms: { fit: [700, 700] }, descriptor: 700 },
                          ],
                          src: "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png",
                          srcset: "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png?fit=400,400 400w",
                          url: "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png",
                        },
                        children: [],
                      },
                      {
                        name: "html",
                        config: {
                          content:
                            "I\u2019m a senior climate reporter at Media Review, focusing on renewable energy, transportation, and how technology can fight climate change.",
                        },
                        children: [],
                      },
                    ],
                  },
                  {
                    name: "feed-list",
                    config: {},
                    children: [
                      {
                        name: "story-card",
                        config: {
                          authorName: "Casey Crownhart",
                          postTitle: "Why grid batteries surged this year",
                          postUrl: "https://www.media-review.example/2026/12/20/grid-batteries/",
                          summary: "Grid-scale lithium iron phosphate storage hit record output.",
                        },
                        children: [
                          {
                            name: "image",
                            config: {
                              src: "https://wp.media-review.example/wp-content/uploads/2026/12/grid-battery-hero.jpg",
                              width: 1600,
                              height: 900,
                            },
                            children: [],
                          },
                        ],
                      },
                    ],
                  },
                  {
                    name: "sidebar",
                    config: {},
                    children: [
                      {
                        name: "our-team-module",
                        config: {},
                        children: [
                          {
                            name: "team-module-item",
                            config: {
                              authorName: "Jessica Hamzelou",
                              authorUrl: "https://www.media-review.example/author/jessica-hamzelou/",
                              postTitle: "Longevity research notes",
                              postUrl: "https://www.media-review.example/2026/12/18/longevity/",
                            },
                            children: [
                              {
                                name: "image",
                                config: {
                                  imageSize: "square",
                                  src: "https://wp.media-review.example/wp-content/uploads/2022/03/SA_Jess-frgb-2.png",
                                  url: "https://wp.media-review.example/wp-content/uploads/2022/03/SA_Jess-frgb-2.png",
                                },
                                children: [],
                              },
                            ],
                          },
                          {
                            name: "team-module-item",
                            config: {
                              authorName: "Charlotte Jee",
                              authorUrl: "https://www.media-review.example/author/charlotte-jee/",
                              postTitle: "AI policy update",
                              postUrl: "https://www.media-review.example/2026/12/17/ai-policy/",
                            },
                            children: [
                              {
                                name: "image",
                                config: {
                                  imageSize: "square",
                                  src: "https://wp.media-review.example/wp-content/uploads/2020/01/Charlotte-Jee.png",
                                  url: "https://wp.media-review.example/wp-content/uploads/2020/01/Charlotte-Jee.png",
                                },
                                children: [],
                              },
                            ],
                          },
                        ],
                      },
                    ],
                  },
                ],
              },
            ],
          },
        ],
      },
    },
  };

  return `<!doctype html>
<html>
<head>
  <title>Casey Crownhart | Media Review</title>
  <script defer id="preload">window.__PRELOADED_STATE__ = ${JSON.stringify(preloadedState)};</script>
</head>
<body><div id="root"></div></body>
</html>`;
}

describe("Part A — Generic SPA <script> Hydration JSON Author Extractor", () => {
  it("extracts Casey Crownhart portrait & bio from WP-React component-tree __PRELOADED_STATE__ without picking sibling staff portraits or article hero banners", () => {
    const html = buildMultiStaffWpReactSpaHtml();
    const extracted = extractAuthorHydrationSignalsFromHtml(
      html,
      "https://www.media-review.example/author/casey-crownhart/",
      "Casey Crownhart"
    );

    assert.equal(
      extracted.avatarUrl,
      "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png"
    );
    assert.ok(
      extracted.bio && extracted.bio.includes("senior climate reporter at Media Review"),
      `Expected Casey's bio, got: ${extracted.bio}`
    );
    assert.ok(
      extracted.sameAs.includes("https://x.com/casey_crownhart"),
      `Expected author-scoped X handle in sameAs, got: ${JSON.stringify(extracted.sameAs)}`
    );
    assert.notEqual(
      extracted.avatarUrl,
      "https://wp.media-review.example/wp-content/uploads/2022/03/SA_Jess-frgb-2.png"
    );
    assert.notEqual(
      extracted.avatarUrl,
      "https://wp.media-review.example/wp-content/uploads/2020/01/Charlotte-Jee.png"
    );
    assert.notEqual(
      extracted.avatarUrl,
      "https://wp.media-review.example/wp-content/uploads/2026/12/grid-battery-hero.jpg"
    );

    // Asking for an author NOT on this page must fail closed (never steal Casey's or sibling staff portraits!)
    const absent = extractAuthorHydrationSignalsFromHtml(
      html,
      "https://www.media-review.example/author/alex-rivera/",
      "Alex Rivera"
    );
    assert.equal(absent.avatarUrl, null);
    assert.equal(absent.bio, null);
  });

  it("extracts portrait & bio from nested contributor header+lede __PRELOADED_STATE__ while rejecting newsletter promo traps mentioning the author", () => {
    const preloaded = {
      config: {
        newsletterList: [
          {
            name: "<i>Backchannel</i> by Steven Levy and Lauren Goode",
            socialDataSrc: {
              hed: "Sign up for Backchannel by Steven Levy and Lauren Goode",
              dek: "Tech news every Friday.",
              image: "https://media.tech-mag.example/photos/LaurenGoodexStevenLevy_Backchannel_HUB.png",
            },
          },
        ],
      },
      transformed: {
        contributor: {
          header: {
            name: "Steven Levy",
            title: "Editor at Large",
            url: "/author/steven-levy",
            dangerousBio:
              "<p>Steven Levy covers the gamut of tech subjects for Tech Mag and has been contributing since its inception.</p>",
            socialIconsProps: {
              links: [
                { network: "twitter", handle: "StevenLevy" },
                { network: "email", handle: "mailto:steven@tech-mag.example" },
              ],
            },
          },
          lede: {
            altText: "Steven Levy head shot",
            sources: {
              sm: {
                aspectRatio: "1:1",
                width: 164,
                url: "https://media.tech-mag.example/photos/1:1/w_164/Steven%20Levy.jpg",
              },
              md: {
                aspectRatio: "1:1",
                width: 246,
                url: "https://media.tech-mag.example/photos/1:1/w_246/Steven%20Levy.jpg",
              },
            },
          },
        },
      },
    };
    const html = `<!doctype html><html><head><script type="text/javascript">window.__PRELOADED_STATE__ = ${JSON.stringify(preloaded)};</script></head><body></body></html>`;

    const extracted = extractAuthorHydrationSignalsFromHtml(
      html,
      "https://www.tech-mag.example/author/steven-levy/",
      "Steven Levy"
    );
    assert.equal(
      extracted.avatarUrl,
      "https://media.tech-mag.example/photos/1:1/w_246/Steven%20Levy.jpg"
    );
    assert.ok(
      extracted.bio && extracted.bio.startsWith("Steven Levy covers the gamut of tech subjects"),
      `Expected stripped HTML bio, got: ${extracted.bio}`
    );
    assert.ok(extracted.sameAs.includes("https://x.com/StevenLevy"));
  });

  it("extracts portrait, bio, and corroborated social links from __NEXT_DATA__ (direct node AND 1-level stringified GraphQL cache)", () => {
    const nextDataDirect = {
      props: {
        pageProps: {
          hydration: {
            responses: [
              {
                data: {
                  node: {
                    __typename: "AuthorProfileResourceType",
                    name: "Kelsey Piper",
                    title: "Senior Writer",
                    permalink: "https://www.explainer-news.example/authors/kelsey-piper",
                    profileImage: {
                      thumbnails: {
                        square: {
                          url: "https://cdn.explainer-news.example/authors/kelsey-piper-square.jpg",
                          width: 400,
                          height: 400,
                        },
                      },
                    },
                    longBio: [
                      {
                        html: "<p>Kelsey Piper writes about artificial intelligence, biosecurity, and policy.</p>",
                        plaintext: "Kelsey Piper writes about artificial intelligence, biosecurity, and policy.",
                      },
                    ],
                    socialLinks: {
                      bluesky: "https://bsky.app/profile/kelseypiper.bsky.social",
                      mastodon: "https://mastodon.social/@kelseypiper",
                    },
                  },
                },
              },
            ],
          },
        },
      },
    };
    const directHtml = `<!doctype html><html><body><script id="__NEXT_DATA__" type="application/json">${JSON.stringify(nextDataDirect)}</script></body></html>`;
    const directRes = extractAuthorHydrationSignalsFromHtml(
      directHtml,
      "https://www.explainer-news.example/authors/kelsey-piper",
      "Kelsey Piper"
    );
    assert.equal(
      directRes.avatarUrl,
      "https://cdn.explainer-news.example/authors/kelsey-piper-square.jpg"
    );
    assert.equal(
      directRes.bio,
      "Kelsey Piper writes about artificial intelligence, biosecurity, and policy."
    );
    assert.ok(directRes.sameAs.includes("https://bsky.app/profile/kelseypiper.bsky.social"));
    assert.ok(directRes.sameAs.includes("https://mastodon.social/@kelseypiper"));

    // Stringified GraphQL urqlState payload (1-level nested JSON.parse)
    const urqlPayload = {
      props: {
        pageProps: {
          urqlState: {
            "123456": {
              data: JSON.stringify({
                author: {
                  displayName: "Ed Yong",
                  slug: "ed-yong",
                  bio: "Ed Yong is a Pulitzer Prize-winning science journalist and author.",
                  headshot: {
                    width: 240,
                    height: 240,
                    url: "https://cdn.magazine.example/headshots/ed-yong.jpg",
                  },
                },
              }),
            },
          },
        },
      },
    };
    const urqlHtml = `<!doctype html><html><body><script id="__NEXT_DATA__" type="application/json">${JSON.stringify(urqlPayload)}</script></body></html>`;
    const urqlRes = extractAuthorHydrationSignalsFromHtml(
      urqlHtml,
      "https://www.magazine.example/author/ed-yong/",
      "Ed Yong"
    );
    assert.equal(urqlRes.avatarUrl, "https://cdn.magazine.example/headshots/ed-yong.jpg");
    assert.equal(urqlRes.bio, "Ed Yong is a Pulitzer Prize-winning science journalist and author.");
  });

  it("rejects logos, SVGs, data URIs, wide banners, SSRF private IPs, article cards, and cookie boilerplate", () => {
    const trapState = {
      author: {
        name: "Maya Lin",
        slug: "maya-lin",
        bio: "We use cookies to improve your browsing experience. Accept all cookies to continue.",
        logo: "https://cdn.pub.example/logos/publisher-logo.png",
        avatarSvg: "https://cdn.pub.example/authors/maya.svg",
        avatarData: "data:image/png;base64,iVBORw0KGgo=",
        avatarSsrf: "http://127.0.0.1/internal/maya.png",
        avatarMeta: "http://169.254.169.254/latest/meta-data/avatar.jpg",
        bannerImage: {
          url: "https://cdn.pub.example/banners/maya-wide-1600x900.jpg",
          width: 1600,
          height: 900,
        },
        tinyIcon: {
          url: "https://cdn.pub.example/icons/maya-24x24.png",
          width: 24,
          height: 24,
        },
      },
      articles: [
        {
          headline: "Inside the Modern Architecture Revival",
          postUrl: "https://pub.example/2026/architecture-revival",
          authorName: "Maya Lin",
          image: {
            url: "https://cdn.pub.example/stories/building-cover.jpg",
            width: 800,
            height: 800,
          },
          summary: "Architects are rethinking civic monuments around timber and glass.",
        },
      ],
    };
    const html = `<!doctype html><html><body><script type="application/json">${JSON.stringify(trapState)}</script></body></html>`;
    const res = extractAuthorHydrationSignalsFromHtml(
      html,
      "https://pub.example/author/maya-lin/",
      "Maya Lin"
    );
    assert.equal(res.avatarUrl, null, "Must reject logos, SVGs, data URIs, SSRF URLs, wide banners, tiny icons, and article cards");
    assert.equal(res.bio, null, "Must reject cookie boilerplate and article summaries");
  });

  it("enforces DoS bounds safely on malformed, deeply nested, oversized, and wide hydration scripts", () => {
    // 1. Malformed JSON
    const malformedHtml = `<script id="__NEXT_DATA__" type="application/json">{broken: json,,,</script><script>window.__PRELOADED_STATE__ = {"a": [1,2</script>`;
    const malformed = extractAuthorHydrationSignalsFromHtml(malformedHtml, "https://pub.example/author/ada/", "Ada Lovelace");
    assert.equal(malformed.avatarUrl, null);
    assert.equal(malformed.bio, null);

    // 2. Deeply nested JSON (> 150 levels)
    const deepOpen = '{"a":'.repeat(160);
    const deepClose = "}".repeat(160);
    const deepHtml = `<script type="application/json">${deepOpen}{"name":"Ada Lovelace","avatar":"https://cdn.pub.example/ada.jpg"}${deepClose}</script>`;
    const deepRes = extractAuthorHydrationSignalsFromHtml(deepHtml, "https://pub.example/author/ada-lovelace/", "Ada Lovelace");
    assert.equal(deepRes.avatarUrl, null, "Deeply nested payload beyond depth cap must stop safely");

    // 3. Oversized script (> MAX_HYDRATION_SCRIPT_CHARS)
    const hugePadding = "x".repeat(MAX_HYDRATION_SCRIPT_CHARS + 10_000);
    const oversizedHtml = `<script type="application/json">{"pad":"${hugePadding}","author":{"name":"Ada Lovelace","avatar":"https://cdn.pub.example/ada.jpg"}}</script>`;
    const startMs = Date.now();
    const oversizedRes = extractAuthorHydrationSignalsFromHtml(oversizedHtml, "https://pub.example/author/ada-lovelace/", "Ada Lovelace");
    assert.equal(oversizedRes.avatarUrl, null, "Oversized script must be skipped without parsing");
    assert.ok(Date.now() - startMs < 500, "Oversized script skip must remain fast");

    // 4. Wide payload exceeding node-visit cap finishes quickly and safely
    const wideItems = Array.from({ length: 30_000 }, (_, i) => ({ id: i, k: "v" }));
    const wideHtml = `<script type="application/json">${JSON.stringify({ items: wideItems, tail: { name: "Ada Lovelace", avatar: "https://cdn.pub.example/ada.jpg" } })}</script>`;
    const wideStart = Date.now();
    const wideRes = extractAuthorHydrationSignalsFromHtml(wideHtml, "https://pub.example/author/ada-lovelace/", "Ada Lovelace");
    assert.equal(wideRes.avatarUrl, null, "Nodes past MAX_HYDRATION_NODES_VISITED cap must stop boundedly");
    assert.ok(Date.now() - wideStart < 1_000, "Wide hydration payload traversal must stay bounded in wall-clock time");
  });

  it("extracts nested structured biography objects ({ default, extended }) from stringified GraphQL cache", () => {
    const urqlPayload = {
      props: {
        pageProps: {
          urqlState: {
            "999": {
              data: JSON.stringify({
                author: {
                  displayName: "Ed Yong",
                  headshot: {
                    width: 120,
                    height: 120,
                    url: "https://cdn.magazine.example/headshots/ed-yong.jpg",
                  },
                  biography: {
                    default: "<a href='https://magazine.example/author/ed-yong/'>Ed Yong</a> is a former staff writer.",
                    short: null,
                    extended: "Ed Yong is a former staff writer and Pulitzer Prize-winning science journalist.",
                  },
                },
              }),
            },
          },
        },
      },
    };
    const html = `<script id="__NEXT_DATA__" type="application/json">${JSON.stringify(urqlPayload)}</script>`;
    const res = extractAuthorHydrationSignalsFromHtml(html, "https://magazine.example/author/ed-yong/", "Ed Yong");
    assert.equal(res.avatarUrl, "https://cdn.magazine.example/headshots/ed-yong.jpg");
    assert.equal(res.bio, "Ed Yong is a former staff writer and Pulitzer Prize-winning science journalist.");
  });

  it("blocks sibling staff cross-contamination (url+image, wrapped staff card, CJK names) and article-page hero/title theft", () => {
    // 1a-i. Sibling staff with url + image inside shared pageProps wrapper
    const siblingPageProps = {
      props: {
        pageProps: {
          header: { name: "Casey Crownhart" },
          relatedStaff: [
            {
              name: "Charlotte Jee",
              url: "/author/charlotte-jee",
              image: "https://cdn.pub.example/Charlotte-Jee.png",
            },
            {
              name: "staff-card",
              config: { name: "Jessica Hamzelou", href: "/author/jessica-hamzelou" },
              children: [
                { name: "image", config: { src: "https://cdn.pub.example/SA_Jess-frgb-2.png", width: 300, height: 300 } },
              ],
            },
          ],
        },
      },
    };
    const siblingRes = extractAuthorHydrationSignalsFromHtml(
      `<script id="__NEXT_DATA__" type="application/json">${JSON.stringify(siblingPageProps)}</script>`,
      "https://www.pub.example/author/casey-crownhart/",
      "Casey Crownhart"
    );
    assert.equal(siblingRes.avatarUrl, null, "Must never steal sibling staff portrait via url+image or pageProps lift");

    // 1a-ii. CJK single-token sibling staff names (张伟 vs 李明)
    const cjkPayload = {
      author: {
        header: { name: "李明" },
        colleagues: [
          {
            name: "张伟",
            image: "https://cdn.pub.example/zhangwei.jpg",
            bio: "张伟是资深科技与商业专栏作者，长期关注人工智能与能源转型。",
          },
        ],
      },
    };
    const cjkNegative = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(cjkPayload)}</script>`,
      "https://www.pub.example/author/li-ming/",
      "李明"
    );
    assert.equal(cjkNegative.avatarUrl, null, "Must never steal CJK sibling staff avatar");
    assert.equal(cjkNegative.bio, null, "Must never steal CJK sibling staff bio");

    const cjkPositivePayload = {
      author: {
        header: { name: "李明", url: "/author/li-ming/" },
        avatar: "https://cdn.pub.example/liming.jpg",
        bio: "李明是资深科学记者，专注于新能源材料与气候变化深度报道。",
        colleagues: [
          {
            name: "张伟",
            image: "https://cdn.pub.example/zhangwei.jpg",
            bio: "张伟是资深科技与商业专栏作者，长期关注人工智能与能源转型。",
          },
        ],
      },
    };
    const cjkPositive = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(cjkPositivePayload)}</script>`,
      "https://www.pub.example/author/li-ming/",
      "李明"
    );
    assert.equal(cjkPositive.avatarUrl, "https://cdn.pub.example/liming.jpg");
    assert.ok(cjkPositive.bio?.includes("新能源材料"));

    // 1b. Article-page hero image & article title must NEVER be stolen via `meta` lift or flat byline object
    const articleNestedMeta = {
      title: "How Next-Gen Battery Factories Are Scaling Up",
      meta: { authorName: "Casey Crownhart" },
      lede: { url: "https://cdn.pub.example/battery-factory.jpg", width: 800, height: 600 },
    };
    const artNestedRes = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(articleNestedMeta)}</script>`,
      "https://www.pub.example/2026/12/battery-factories/",
      "Casey Crownhart"
    );
    assert.equal(artNestedRes.avatarUrl, null, "Must never lift article meta to steal 4:3 article lede image");
    assert.equal(artNestedRes.bio, null, "Must never lift article meta to steal article title as bio");

    const articleFlat = {
      title: "How Next-Gen Battery Factories Are Scaling Up",
      authorName: "Casey Crownhart",
      lede: { url: "https://cdn.pub.example/battery-factory.jpg", width: 800, height: 600 },
    };
    const artFlatRes = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(articleFlat)}</script>`,
      "https://www.pub.example/2026/12/battery-factories/",
      "Casey Crownhart"
    );
    assert.equal(artFlatRes.avatarUrl, null, "Flat article byline object must never yield lede image as portrait");
    assert.equal(artFlatRes.bio, null, "Flat article byline object must never yield article title as bio");
  });

  it("blocks dated-article URLs even when hostname/slug contain 'media'/'photos' and prunes nested singular article/post/story containers", () => {
    // Blocker #1 repro 1: hostname contains "media" ("media-review.example")
    const hostMediaCard = {
      card: {
        name: "Casey Crownhart",
        url: "https://www.media-review.example/2026/12/grid-batteries/",
        image: "https://www.media-review.example/uploads/grid-battery.jpg",
      },
    };
    const r1 = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(hostMediaCard)}</script>`,
      "https://www.media-review.example/author/casey-crownhart/",
      "Casey Crownhart"
    );
    assert.equal(r1.avatarUrl, null, "Hostname 'media' must NOT bypass dated-article rejection");

    // Blocker #1 repro 2: article slug contains "photos"
    const slugPhotosTrap = {
      author: {
        name: "Casey Crownhart",
        photo: "https://www.pub.example/2026/12/best-photos-of-the-year",
      },
    };
    const r2 = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(slugPhotosTrap)}</script>`,
      "https://www.pub.example/author/casey-crownhart/",
      "Casey Crownhart"
    );
    assert.equal(r2.avatarUrl, null, "Post-date slug 'photos' must NOT bypass dated-article rejection");

    // Blocker #1 repro 3: nested latestStory with dated social-media slug
    const latestStoryTrap = {
      author: {
        name: "Casey Crownhart",
        latestStory: {
          url: "https://www.pub.example/2026/12/social-media-trends",
          image: { url: "https://cdn.pub.example/story-cover.jpg", width: 800, height: 600 },
        },
      },
    };
    const r3 = extractAuthorHydrationSignalsFromHtml(
      `<script type="application/json">${JSON.stringify(latestStoryTrap)}</script>`,
      "https://www.pub.example/author/casey-crownhart/",
      "Casey Crownhart"
    );
    assert.equal(r3.avatarUrl, null, "Nested latestStory cover must never be stolen as author portrait");

    // Blocker #2: singular article/post/story/featuredArticle/latestPost/arbitrary child containers
    for (const containerKey of ["article", "post", "story", "featuredArticle", "latestPost", "highlight"]) {
      const nested = {
        author: {
          name: "Casey Crownhart",
          [containerKey]: {
            title: "Why Grid Batteries Surged Across Europe This Year",
            lede: { url: "https://cdn.pub.example/article-photo.jpg", width: 800, height: 600 },
          },
        },
      };
      const res = extractAuthorHydrationSignalsFromHtml(
        `<script type="application/json">${JSON.stringify(nested)}</script>`,
        "https://www.pub.example/author/casey-crownhart/",
        "Casey Crownhart"
      );
      assert.equal(res.avatarUrl, null, `Nested '${containerKey}' lede photo must never be stolen`);
      assert.equal(res.bio, null, `Nested '${containerKey}' title must never be stolen as bio`);
    }

    // Blocker #3: English -ies plurals & plural `cards` (latestStories, recentEntries, storyCards)
    for (const pluralKey of ["latestStories", "recentEntries", "storyCards"]) {
      const nestedPlural = {
        author: {
          name: "Casey Crownhart",
          [pluralKey]: [
            {
              image: { url: "https://cdn.pub.example/story-cover.jpg", width: 800, height: 600 },
            },
          ],
        },
      };
      const pluralRes = extractAuthorHydrationSignalsFromHtml(
        `<script type="application/json">${JSON.stringify(nestedPlural)}</script>`,
        "https://www.pub.example/author/casey-crownhart/",
        "Casey Crownhart"
      );
      assert.equal(pluralRes.avatarUrl, null, `Nested '${pluralKey}' story cover must never leak as portrait`);
    }
  });

  it("extracts single-string sameAs and decodes single-quoted JSON.parse('...') escapes without corrupting \\\\n", () => {
    const innerJson = JSON.stringify({
      author: {
        name: "Casey Crownhart",
        avatar: "https://cdn.pub.example/casey-portrait.png",
        bio: "Senior climate reporter.\nCovers grid batteries and O'Connor clean-tech policy.",
        sameAs: "https://bsky.app/profile/caseycrownhart.bsky.social",
      },
    });
    // Encode as a JS single-quoted string literal (`\` -> `\\`, `'` -> `\'`)
    const jsSingleQuoted = innerJson.replace(/\\/g, "\\\\").replace(/'/g, "\\'");
    const html = `<!doctype html><html><head><script>window.__INITIAL_STATE__ = JSON.parse('${jsSingleQuoted}');</script></head><body></body></html>`;
    const res = extractAuthorHydrationSignalsFromHtml(
      html,
      "https://www.pub.example/author/casey-crownhart/",
      "Casey Crownhart"
    );
    assert.equal(res.avatarUrl, "https://cdn.pub.example/casey-portrait.png");
    assert.ok(res.bio?.includes("Senior climate reporter."));
    assert.ok(res.bio?.includes("O'Connor"));
    assert.ok(
      res.sameAs.includes("https://bsky.app/profile/caseycrownhart.bsky.social"),
      `Expected single-string sameAs to be extracted, got: ${JSON.stringify(res.sameAs)}`
    );
  });
});

describe("Part B — Corroborated Public Social Profile Avatar Fallback & SSRF Safety", () => {
  it("fetchBlueskyProfile extracts avatar URL, ignores banner, and rejects SSRF private avatar URLs", async () => {
    const profile = await fetchBlueskyProfile("caseycrownhart.bsky.social", async () => ({
      ok: true,
      status: 200,
      async json() {
        return {
          handle: "caseycrownhart.bsky.social",
          displayName: "Casey Crownhart",
          description: "Senior climate reporter at media-review.example",
          avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:abc123/bafkrei123@jpeg",
          banner: "https://cdn.bsky.app/img/banner/plain/did:plc:abc123/bafkrei999@jpeg",
          did: "did:plc:abc123",
          createdAt: "2024-01-01T00:00:00Z",
        };
      },
    }));
    assert.ok(profile);
    assert.equal(profile.avatar, "https://cdn.bsky.app/img/avatar/plain/did:plc:abc123/bafkrei123@jpeg");

    const ssrfProfile = await fetchBlueskyProfile("evil.bsky.social", async () => ({
      ok: true,
      status: 200,
      async json() {
        return {
          handle: "evil.bsky.social",
          displayName: "Evil Bot",
          avatar: "http://169.254.169.254/latest/meta-data/",
        };
      },
    }));
    assert.ok(ssrfProfile);
    assert.equal(ssrfProfile.avatar, null, "Private/metadata avatar URL must fail closed to null");
  });

  it("mirrorAuthorAvatarToR2 blocks private/loopback URLs and redirects to private IPs", async () => {
    const bucket = createMemoryR2();
    const env = { CONTENT_BUCKET: bucket };
    const origFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://cdn.public-avatar.example/redirect-to-internal.png") {
          return new Response(null, {
            status: 302,
            headers: { Location: "http://127.0.0.1/secret.png" },
          });
        }
        throw new Error(`Unexpected fetch to ${url}`);
      };

      const directSsrf = await mirrorAuthorAvatarToR2(env, "http://127.0.0.1/avatar.png");
      assert.equal(directSsrf.mirrored, false);
      assert.equal(directSsrf.reason, "unsafe_url");

      const redirectSsrf = await mirrorAuthorAvatarToR2(env, "https://cdn.public-avatar.example/redirect-to-internal.png");
      assert.equal(redirectSsrf.mirrored, false);
      assert.equal(redirectSsrf.reason, "unsafe_url");
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("uses strictly corroborated Bluesky avatar fallback (0 Firecrawl) and mirrors to R2 when HTML has no portrait", async () => {
    const bucket = createMemoryR2();
    const ctx = createWaitUntilCtx();
    const env = {
      CONTENT_BUCKET: bucket,
      GOOGLE_NEWS_RECALL_ENABLED: "false",
      FIRECRAWL_API_KEY: "fc-should-never-be-called",
      AUTHOR_QUEUE_FIRECRAWL_ENABLED: "false",
    };

    const existingId = await computeDeterministicAuthorId({
      domain: "climate-review.example",
      authorName: "Casey Crownhart",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    // Pre-seed an existing null-avatar record with a corroborated Bluesky evidence edge (like prod R2!)
    await saveAuthorRegistryRecord(env, {
      schema_version: 2,
      author_id: existingId,
      domain: "climate-review.example",
      display_name: "Casey Crownhart",
      normalized_name: "casey crownhart",
      is_personal_site: false,
      avatar_source_url: null,
      avatar_r2_key: null,
      avatar_source: "multi_author_publication",
      avatar_license: null,
      avatar_attribution: null,
      feed_url: "https://www.climate-review.example/author/casey-crownhart/feed/",
      profile_url: "https://www.climate-review.example/author/casey-crownhart/",
      rsshub_route: null,
      bio: null,
      same_as: ["https://www.climate-review.example/author/casey-crownhart/"],
      cross_platform_evidence: [
        {
          kind: "social_bio",
          publication: "Climate Review",
          publisher_domain: "climate-review.example",
          claim_text: "Senior climate reporter at Climate Review",
          claim_source: "https://bsky.app/profile/caseycrownhart.bsky.social",
          corroboration_url: "https://www.climate-review.example/author/casey-crownhart/",
          corroborated: true,
          tense: "current",
          verified_at: nowIso,
        },
      ],
      articles: Array.from({ length: 20 }, (_, i) => ({
        title: `Climate Grid Story ${i + 1}`,
        url: `https://www.climate-review.example/2026/12/story-${i + 1}/`,
        published_at: "2026-12-20T10:00:00Z",
        content_kind: "article",
      })),
      article_count: 20,
      source: "multi_author_publication",
      enrichment_layer: "native_rss",
      enrichment_status: "partial",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    });

    const origFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("firecrawl.dev")) {
          firecrawlCalls += 1;
          throw new Error("Firecrawl must NOT be called when corroborated Bluesky avatar succeeds");
        }
        if (url === "https://www.climate-review.example/author/casey-crownhart/") {
          // Empty SPA shell with no hydration portrait so social fallback MUST resolve it
          return new Response("<!doctype html><html><head><title>Casey Crownhart</title></head><body><div id='app'></div></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html; charset=utf-8" },
          });
        }
        if (url === "https://www.climate-review.example/author/casey-crownhart/feed/") {
          const items = Array.from({ length: 20 }, (_, i) => `<item><title>Climate Grid Story ${i + 1}</title><link>https://www.climate-review.example/2026/12/story-${i + 1}/</link><dc:creator>Casey Crownhart</dc:creator></item>`).join("");
          return new Response(`<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Casey Crownhart</title>${items}</channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "caseycrownhart.bsky.social",
            displayName: "Casey Crownhart",
            description: "Senior climate reporter at climate-review.example covering clean energy.",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png",
            banner: "https://cdn.bsky.app/img/banner/plain/did:plc:casey/banner.png",
          });
        }
        if (url === "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png") {
          return new Response(TINY_PNG_BYTES, {
            status: 200,
            headers: { "Content-Type": "image/png" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=climate-review.example&author=Casey+Crownhart&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(firecrawlCalls, 0, "Zero Firecrawl calls when corroborated Bluesky resolves portrait");
      assert.equal(data.avatar_source, "bluesky_profile");
      assert.equal(data.avatar_license, "platform_profile");
      assert.ok(
        typeof data.avatar_url === "string" && data.avatar_url.includes("/v1/authors/avatar/"),
        `Expected R2-mirrored avatar URL, got: ${data.avatar_url}`
      );
      assert.ok(data.bio && data.bio.includes("Senior climate reporter"), `Expected fallback bio, got: ${data.bio}`);

      const stored = await lookupAuthorRegistry(env, { authorId: existingId });
      assert.equal(stored.record?.avatar_source_url, "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png");
      assert.ok(stored.record?.avatar_r2_key?.startsWith("authors/avatars/"));
      assert.equal(stored.record?.avatar_enrichment_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("fails closed on uncorroborated guessed Bluesky handles and conflicting Bluesky displayName", async () => {
    const bucket = createMemoryR2();
    const ctx = createWaitUntilCtx();
    const env = {
      CONTENT_BUCKET: bucket,
      GOOGLE_NEWS_RECALL_ENABLED: "false",
    };

    const origFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.uncorroborated-news.example/author/jordan-cole/") {
          return new Response("<!doctype html><html><head><title>Jordan Cole</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        if (url === "https://www.uncorroborated-news.example/author/jordan-cole/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Jordan Cole</title><item><title>Local Transit Update</title><link>https://www.uncorroborated-news.example/2026/transit/</link><dc:creator>Jordan Cole</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          // A guessed jordancole.bsky.social that belongs to a random person with NO backlink to uncorroborated-news.example!
          return Response.json({
            handle: "jordancole.bsky.social",
            displayName: "Jordan Cole",
            description: "Amateur baker in Ohio. Views are my own.",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:stranger/wrong-person.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=uncorroborated-news.example&author=Jordan+Cole&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.avatar_url, null, "Uncorroborated guessed Bluesky handle MUST NEVER supply an avatar");
      assert.notEqual(data.avatar_source, "bluesky_profile");

      // Conflicting Bluesky displayName even on an explicit same_as link must also fail closed,
      // and banner-only Bluesky profiles must never use banner as avatar.
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.conflict-news.example/author/morgan-lee/") {
          return new Response(
            `<!doctype html><html><head><link rel="me" href="https://bsky.app/profile/morganlee.bsky.social"></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.conflict-news.example/author/morgan-lee/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Morgan Lee</title><item><title>Policy Note</title><link>https://www.conflict-news.example/2026/policy/</link><dc:creator>Morgan Lee</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "morganlee.bsky.social",
            displayName: "Someone Completely Different",
            description: "Not Morgan Lee at all",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:other/other.png",
            banner: "https://cdn.bsky.app/img/banner/plain/did:plc:other/banner.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const conflictResp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=conflict-news.example&author=Morgan+Lee&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(conflictResp.status, 200);
      const conflictData = await conflictResp.json();
      assert.equal(conflictData.avatar_url, null, "Conflicting Bluesky displayName MUST fail closed");

      // Multiple distinct Bluesky handles on the same page MUST fail closed (ambiguous identity)
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ambiguous-news.example/author/taylor-kim/") {
          return new Response(
            `<!doctype html><html><head>
              <link rel="me" href="https://bsky.app/profile/taylorkim1.bsky.social">
              <link rel="me" href="https://bsky.app/profile/taylorkim2.bsky.social">
            </head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.ambiguous-news.example/author/taylor-kim/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Taylor Kim</title><item><title>Grid Report</title><link>https://www.ambiguous-news.example/2026/grid/</link><dc:creator>Taylor Kim</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "taylorkim1.bsky.social",
            displayName: "Taylor Kim",
            description: "Reporter at ambiguous-news.example",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:tk1/a.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const ambigResp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ambiguous-news.example&author=Taylor+Kim&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(ambigResp.status, 200);
      const ambigData = await ambigResp.json();
      assert.equal(ambigData.avatar_url, null, "Conflicting multiple Bluesky handles MUST fail closed");

      // Finding #2a: 2 explicit Bluesky handles where handle #2 returns 404 MUST STILL fail closed!
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ambiguous404-news.example/author/taylor-kim/") {
          return new Response(
            `<!doctype html><html><head>
              <link rel="me" href="https://bsky.app/profile/taylorkim1.bsky.social">
              <link rel="me" href="https://bsky.app/profile/taylorkim2.bsky.social">
            </head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.ambiguous404-news.example/author/taylor-kim/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Taylor Kim</title><item><title>Grid Report</title><link>https://www.ambiguous404-news.example/2026/grid/</link><dc:creator>Taylor Kim</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.includes("actor=taylorkim1.bsky.social")) {
          return Response.json({
            handle: "taylorkim1.bsky.social",
            displayName: "Taylor Kim",
            description: "Reporter at ambiguous404-news.example",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:tk1/a.png",
          });
        }
        if (url.includes("actor=taylorkim2.bsky.social")) {
          return new Response("Not Found", { status: 404 });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const ambig404Resp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ambiguous404-news.example&author=Taylor+Kim&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(ambig404Resp.status, 200);
      const ambig404Data = await ambig404Resp.json();
      assert.equal(
        ambig404Data.avatar_url,
        null,
        "Ambiguous 2-handle Bluesky page where handle #2 returns 404 MUST fail closed"
      );

      // Finding #2b: Domain-substring spoofing ("microsoft.com" vs domain="ft.com") AND free-text bio mention on guessed handle MUST fail closed!
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ft.com/author/john-smith/" || url === "https://ft.com/author/john-smith/") {
          return new Response("<!doctype html><html><head><title>John Smith</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        if (url === "https://www.ft.com/author/john-smith/feed/" || url === "https://ft.com/author/john-smith/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>John Smith</title><item><title>Markets Brief</title><link>https://www.ft.com/content/markets-1</link><dc:creator>John Smith</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "johnsmith.bsky.social",
            displayName: "John Smith",
            description: "Software engineer at microsoft.com building cloud tools.",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:msft/stranger.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const spoofResp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ft.com&author=John+Smith&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(spoofResp.status, 200);
      const spoofData = await spoofResp.json();
      assert.equal(
        spoofData.avatar_url,
        null,
        'Guessed Bluesky bio mentioning "microsoft.com" MUST NEVER match domain "ft.com"'
      );
      assert.ok(
        !(spoofData.same_as || []).some((u) => String(u).includes("johnsmith.bsky.social")),
        "Spoofed guessed Bluesky handle MUST NOT enter same_as"
      );

      // Blocker #3: Cross-run guessed Bluesky handle with unrelated-domain social_bio edge (theatlantic.com != ft.com)
      // MUST fail closed on BOTH Run 1 and Run 2 AND must not trigger heal eligibility on ft.com!
      const crossDomainAuthorId = await computeDeterministicAuthorId({
        domain: "ft.com",
        authorName: "John Smith",
        isPersonalSite: false,
      });
      const nowIso = new Date().toISOString();
      const crossDomainRecord = {
        schema_version: 2,
        author_id: crossDomainAuthorId,
        domain: "ft.com",
        display_name: "John Smith",
        normalized_name: "john smith",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "multi_author_publication",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: "https://www.ft.com/author/john-smith/feed/",
        profile_url: null,
        rsshub_route: null,
        bio: null,
        same_as: [],
        cross_platform_evidence: [
          {
            kind: "social_bio",
            publication: "The Atlantic",
            publisher_domain: "theatlantic.com",
            claim_text: "Writer at ft.com and The Atlantic",
            claim_source: "https://bsky.app/profile/johnsmith.bsky.social",
            corroboration_url: "https://www.theatlantic.com/author/john-smith/",
            corroborated: true,
            tense: "current",
            verified_at: nowIso,
            recall_exhausted: true,
          },
        ],
        articles: Array.from({ length: 20 }, (_, i) => ({
          title: `FT Markets Brief ${i + 1}`,
          url: `https://www.ft.com/content/markets-${i + 1}`,
          published_at: "2026-12-20T10:00:00Z",
          content_kind: "article",
        })),
        article_count: 20,
        bibliography_exhausted: true,
        bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        source: "multi_author_publication",
        enrichment_layer: "native_rss",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      };
      assert.equal(
        shouldRevalidateIncompleteAuthorRecord(crossDomainRecord),
        false,
        "Unrelated-domain corroborated Bluesky edge (theatlantic.com != ft.com) must NOT mark ft.com record healable"
      );
      await saveAuthorRegistryRecord(env, crossDomainRecord);

      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ft.com/author/john-smith/" || url === "https://ft.com/author/john-smith/") {
          return new Response("<!doctype html><html><head><title>John Smith</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        if (url === "https://www.ft.com/author/john-smith/feed/" || url === "https://ft.com/author/john-smith/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>John Smith</title><item><title>Markets Brief</title><link>https://www.ft.com/content/markets-1</link><dc:creator>John Smith</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "johnsmith.bsky.social",
            displayName: "John Smith",
            description: "Writer at ft.com and The Atlantic",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:stranger/wrong-avatar.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        if (url === "https://cdn.bsky.app/img/avatar/plain/did:plc:stranger/wrong-avatar.png") {
          throw new Error("Stranger avatar from cross-domain social_bio edge must NEVER be fetched/mirrored");
        }
        return new Response("Not Found", { status: 404 });
      };

      const run2Resp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ft.com&author=John+Smith&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(run2Resp.status, 200);
      const run2Data = await run2Resp.json();
      assert.equal(
        run2Data.avatar_url,
        null,
        "Run 2 with unrelated-domain social_bio edge MUST NOT promote unanchored guessed Bluesky avatar"
      );
      assert.notEqual(run2Data.avatar_source, "bluesky_profile");

      // Review #3 Blocker #1: Guessed Bluesky namesake sharing a same-domain article (`social_post_link`)
      // MUST fail closed on Run 1, Run 2, and hasHealableAvatarSignal (never steal avatar, bio, or enter same_as).
      const postLinkBucket = createMemoryR2();
      const postLinkEnv = { CONTENT_BUCKET: postLinkBucket, GOOGLE_NEWS_RECALL_ENABLED: "false" };
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ft.com/author/john-smith/" || url === "https://ft.com/author/john-smith/") {
          return new Response("<!doctype html><html><head><title>John Smith</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        if (url === "https://www.ft.com/author/john-smith/feed/" || url === "https://ft.com/author/john-smith/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>John Smith</title><item><title>Markets Brief</title><link>https://www.ft.com/content/markets-1</link><dc:creator>John Smith</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://www.ft.com/content/markets-1") {
          return new Response(
            `<!doctype html><html><head><title>Markets Brief</title><meta name="author" content="John Smith"></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "johnsmith.bsky.social",
            displayName: "John Smith",
            description: "Just a guy in Texas who reads the news.",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:texas/stranger.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({
            feed: [
              {
                post: {
                  uri: "at://did:plc:texas/app.bsky.feed.post/3abc",
                  record: {
                    text: "Interesting piece on markets",
                    createdAt: "2026-12-20T12:00:00Z",
                    embed: {
                      $type: "app.bsky.embed.external",
                      external: { uri: "https://www.ft.com/content/markets-1", title: "Markets Brief" },
                    },
                  },
                },
              },
            ],
          });
        }
        if (url === "https://cdn.bsky.app/img/avatar/plain/did:plc:texas/stranger.png") {
          throw new Error("Stranger avatar from social_post_link must NEVER be fetched/mirrored");
        }
        return new Response("Not Found", { status: 404 });
      };

      const postLinkRun1Resp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ft.com&author=John+Smith&refresh=1"),
        ctx,
        postLinkEnv
      );
      await ctx.flush();
      assert.equal(postLinkRun1Resp.status, 200);
      const postLinkRun1 = await postLinkRun1Resp.json();
      assert.equal(postLinkRun1.avatar_url, null, "Run 1: social_post_link from guessed Bluesky handle MUST NOT promote avatar");
      assert.notEqual(postLinkRun1.avatar_source, "bluesky_profile");
      assert.equal(postLinkRun1.bio, null, "Run 1: social_post_link from guessed Bluesky handle MUST NOT steal bio");
      assert.ok(
        !(postLinkRun1.same_as || []).some((u) => String(u).includes("johnsmith.bsky.social")),
        "Run 1: guessed Bluesky handle from social_post_link MUST NOT enter same_as"
      );

      // Run 2 + hasHealableAvatarSignal with persisted same-domain social_post_link edge and empty feed
      const postLinkAuthorId = await computeDeterministicAuthorId({
        domain: "ft.com",
        authorName: "John Smith",
        isPersonalSite: false,
      });
      const postLinkOnlyRecord = {
        ...crossDomainRecord,
        author_id: postLinkAuthorId,
        same_as: [],
        profile_url: null,
        cross_platform_evidence: [
          {
            kind: "social_post_link",
            publication: "ft.com",
            publisher_domain: "ft.com",
            claim_text: "https://www.ft.com/content/markets-1",
            claim_source: "https://bsky.app/profile/johnsmith.bsky.social/post/3abc",
            corroboration_url: "https://www.ft.com/content/markets-1",
            corroborated: true,
            tense: "unknown",
            verified_at: nowIso,
            recall_exhausted: true,
          },
        ],
      };
      assert.equal(
        hasHealableAvatarSignal(postLinkOnlyRecord),
        false,
        "social_post_link edge must NEVER satisfy hasHealableAvatarSignal"
      );
      assert.equal(
        shouldRevalidateIncompleteAuthorRecord(postLinkOnlyRecord),
        false,
        "social_post_link-only null-avatar record must NOT trigger avatar healing"
      );
      await saveAuthorRegistryRecord(postLinkEnv, postLinkOnlyRecord);

      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ft.com/author/john-smith/" || url === "https://ft.com/author/john-smith/") {
          return new Response("<!doctype html><html><head><title>John Smith</title></head><body></body></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        if (url === "https://www.ft.com/author/john-smith/feed/" || url === "https://ft.com/author/john-smith/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>John Smith</title><item><title>Markets Brief</title><link>https://www.ft.com/content/markets-1</link><dc:creator>John Smith</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile")) {
          return Response.json({
            handle: "johnsmith.bsky.social",
            displayName: "John Smith",
            description: "Just a guy in Texas who reads the news.",
            avatar: "https://cdn.bsky.app/img/avatar/plain/did:plc:texas/stranger.png",
          });
        }
        if (url.startsWith("https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed")) {
          return Response.json({ feed: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const postLinkRun2Resp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ft.com&author=John+Smith&refresh=1"),
        ctx,
        postLinkEnv
      );
      await ctx.flush();
      assert.equal(postLinkRun2Resp.status, 200);
      const postLinkRun2 = await postLinkRun2Resp.json();
      assert.equal(postLinkRun2.avatar_url, null, "Run 2: persisted social_post_link MUST NOT promote guessed Bluesky avatar");
      assert.equal(postLinkRun2.bio, null, "Run 2: persisted social_post_link MUST NOT steal bio");
      assert.ok(
        !(postLinkRun2.same_as || []).some((u) => String(u).includes("johnsmith.bsky.social")),
        "Run 2: persisted social_post_link MUST NOT promote Bluesky handle into same_as"
      );
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("resolves corroborated Mastodon and GitHub portraits from explicit rel=me / same_as on multi-author writers and rejects Mastodon SSRF redirects", async () => {
    const bucket = createMemoryR2();
    const ctx = createWaitUntilCtx();
    const env = { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" };
    const origFetch = globalThis.fetch;

    try {
      // 1. Multi-author writer with explicit rel="me" Mastodon link -> resolves Mastodon avatar & mirrors to R2
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.science-press.example/author/nina-patel/") {
          return new Response(
            `<!doctype html><html><head><link rel="me" href="https://mastodon.social/@ninapatel"></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.science-press.example/author/nina-patel/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Nina Patel</title><item><title>Cells in Motion</title><link>https://www.science-press.example/2026/cells/</link><dc:creator>Nina Patel</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://mastodon.social/api/v1/accounts/lookup?acct=ninapatel") {
          return Response.json({
            display_name: "Nina Patel",
            avatar_static: "https://files.mastodon.social/accounts/avatars/nina.png",
          });
        }
        if (url === "https://files.mastodon.social/accounts/avatars/nina.png") {
          return new Response(TINY_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const mastoResp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=science-press.example&author=Nina+Patel&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(mastoResp.status, 200);
      const mastoData = await mastoResp.json();
      assert.equal(mastoData.avatar_source, "rel_me_mastodon");
      assert.ok(mastoData.avatar_url?.includes("/v1/authors/avatar/"));

      // 2. Multi-author writer with explicit rel="me" GitHub link -> resolves GitHub avatar & mirrors to R2
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.systems-press.example/author/linus-chen/") {
          return new Response(
            `<!doctype html><html><head><link rel="me" href="https://github.com/linuschen"></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.systems-press.example/author/linus-chen/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Linus Chen</title><item><title>Kernel IO</title><link>https://www.systems-press.example/2026/io/</link><dc:creator>Linus Chen</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://github.com/linuschen.png?size=200") {
          if (init?.method === "HEAD") {
            return new Response(null, { status: 200, headers: { "Content-Type": "image/png" } });
          }
          return new Response(TINY_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      const ghResp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=systems-press.example&author=Linus+Chen&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(ghResp.status, 200);
      const ghData = await ghResp.json();
      assert.equal(ghData.avatar_source, "json_ld_sameas_github");
      assert.ok(ghData.avatar_url?.includes("/v1/authors/avatar/"));

      // 3. Mastodon lookup redirecting to private IP MUST fail closed (SSRF guard)
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.ssrf-press.example/author/pat-kim/") {
          return new Response(
            `<!doctype html><html><head><link rel="me" href="https://evil-masto.example/@patkim"></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://www.ssrf-press.example/author/pat-kim/feed/") {
          return new Response(
            `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Pat Kim</title><item><title>Security Note</title><link>https://www.ssrf-press.example/2026/sec/</link><dc:creator>Pat Kim</dc:creator></item></channel></rss>`,
            { status: 200, headers: { "Content-Type": "application/rss+xml" } }
          );
        }
        if (url === "https://evil-masto.example/api/v1/accounts/lookup?acct=patkim") {
          return new Response(null, {
            status: 302,
            headers: { Location: "http://169.254.169.254/latest/meta-data/" },
          });
        }
        if (url.includes("169.254.169.254")) {
          throw new Error("SSRF redirect target must never be fetched");
        }
        return new Response("Not Found", { status: 404 });
      };

      const ssrfResp = await handleAuthorResolve(
        new Request("https://api.readerpod.example/v1/authors/resolve?domain=ssrf-press.example&author=Pat+Kim&refresh=1"),
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(ssrfResp.status, 200);
      const ssrfData = await ssrfResp.json();
      assert.equal(ssrfData.avatar_url, null, "Mastodon SSRF redirect MUST fail closed");
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});

describe("Part C — Self-Healing Eligibility & Free Queue Repair for Existing Null-Avatar Records", () => {
  it("marks legacy null-avatar records with healable profile_url or corroborated social evidence eligible, heals via free queue, and stops re-enqueueing once v2 stamped", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ctx = createWaitUntilCtx();
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      GOOGLE_NEWS_RECALL_ENABLED: "false",
      AUTHOR_QUEUE_FIRECRAWL_ENABLED: "false",
      FIRECRAWL_API_KEY: "fc-must-be-stripped-in-queue",
    };

    const authorId = await computeDeterministicAuthorId({
      domain: "media-review.example",
      authorName: "Casey Crownhart",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    const legacyExhaustedNullAvatar = {
      schema_version: 2,
      author_id: authorId,
      domain: "media-review.example",
      display_name: "Casey Crownhart",
      normalized_name: "casey crownhart",
      is_personal_site: false,
      avatar_source_url: null,
      avatar_r2_key: null,
      avatar_source: "multi_author_publication",
      avatar_license: null,
      avatar_attribution: null,
      feed_url: "https://www.media-review.example/author/casey-crownhart/feed/",
      profile_url: "https://www.media-review.example/author/casey-crownhart/",
      rsshub_route: null,
      bio: null,
      same_as: ["https://www.media-review.example/author/casey-crownhart/"],
      articles: Array.from({ length: 22 }, (_, i) => ({
        title: `Climate Tech Report ${i + 1}`,
        url: `https://www.media-review.example/2026/12/report-${i + 1}/`,
        published_at: "2026-12-20T10:00:00Z",
        content_kind: "article",
      })),
      article_count: 22,
      bibliography_exhausted: true,
      bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
      bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
      source: "multi_author_publication",
      enrichment_layer: "native_rss",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };

    // 1. Legacy record (no avatar_enrichment_version) MUST be eligible even when bibliography_exhausted=true & >=20 works
    assert.equal(shouldRevalidateIncompleteAuthorRecord(legacyExhaustedNullAvatar), true);

    // 2. Once stamped with current AUTHOR_AVATAR_ENRICHMENT_VERSION, a truly portrait-less exhausted record MUST NOT loop!
    assert.equal(
      shouldRevalidateIncompleteAuthorRecord({
        ...legacyExhaustedNullAvatar,
        avatar_enrichment_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
      }),
      false
    );

    await saveAuthorRegistryRecord(env, legacyExhaustedNullAvatar);

    // 3. Normal GET /v1/authors/resolve hit enqueues free incomplete_revalidate repair
    const hitResp = await handleAuthorResolve(
      new Request("https://api.readerpod.example/v1/authors/resolve?domain=media-review.example&author=Casey+Crownhart"),
      ctx,
      env
    );
    await ctx.flush();
    assert.equal(hitResp.status, 200);
    assert.equal(queue.sent.length, 1, "Expected 1 incomplete_revalidate job to be enqueued for legacy null-avatar record");
    assert.equal(queue.sent[0].body.trigger, "incomplete_revalidate");

    // 4. Queue consumer executes free heal: extracts hydration portrait + bio, mirrors PNG to R2, zero Firecrawl
    const origFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("firecrawl.dev")) {
          firecrawlCalls += 1;
          throw new Error("Queue heal MUST NOT spend paid Firecrawl credits");
        }
        if (url === "https://www.media-review.example/author/casey-crownhart/") {
          return new Response(buildMultiStaffWpReactSpaHtml(), {
            status: 200,
            headers: { "Content-Type": "text/html; charset=utf-8" },
          });
        }
        if (url === "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png") {
          return new Response(TINY_PNG_BYTES, {
            status: 200,
            headers: { "Content-Type": "image/png" },
          });
        }
        if (url === "https://www.media-review.example/author/casey-crownhart/feed/") {
          const items = Array.from({ length: 6 }, (_, i) => `<item><title>Climate Tech Report ${i + 1}</title><link>https://www.media-review.example/2026/12/report-${i + 1}/</link><dc:creator>Casey Crownhart</dc:creator></item>`).join("");
          return new Response(`<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Casey Crownhart</title>${items}</channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      const msg = {
        id: "msg-heal-1",
        attempts: 1,
        body: queue.sent[0].body,
        ack() {},
        retry() {},
      };
      const qResult = await handleAuthorEnrichQueue([msg], env, ctx);
      await ctx.flush();
      assert.equal(qResult.succeeded, 1);
      assert.equal(firecrawlCalls, 0);

      const healed = await lookupAuthorRegistry(env, { authorId });
      assert.equal(
        healed.record?.avatar_source_url,
        "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png"
      );
      assert.equal(healed.record?.avatar_source, "hydration_json_avatar");
      assert.equal(healed.record?.avatar_license, "first_party");
      assert.ok(healed.record?.avatar_r2_key?.startsWith("authors/avatars/"));
      assert.ok(healed.record?.bio?.includes("senior climate reporter at Media Review"));
      assert.equal(healed.record?.avatar_enrichment_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});
