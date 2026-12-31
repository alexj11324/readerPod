import assert from "node:assert/strict";
import test from "node:test";
import { ZH_SEO_PAGES } from "../seo-pages-zh.ts";
import { ZH_HOME_COPY } from "../seo-home-zh-content.ts";

const EXPECTED_PATHS = [
  "/zh",
  "/zh/bilingual-reading",
  "/zh/listen-to-articles",
  "/zh/pocket-alternative",
  "/zh/save-articles-iphone",
  "/zh/rss-newsletter-reader-iphone",
];

const EXPECTED_ALTERNATES = {
  "/zh/rss-newsletter-reader-iphone": [
    { hreflang: "en", href: "https://getreaderpod.app/guides/rss-newsletter-reader-iphone" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/rss-newsletter-reader-iphone" },
    { hreflang: "x-default", href: "https://getreaderpod.app/guides/rss-newsletter-reader-iphone" },
  ],

  "/zh/save-articles-iphone": [
    { hreflang: "en", href: "https://getreaderpod.app/guides/save-articles-iphone" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/save-articles-iphone" },
    { hreflang: "x-default", href: "https://getreaderpod.app/guides/save-articles-iphone" },
  ],

  "/zh": [
    { hreflang: "en", href: "https://getreaderpod.app/" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh" },
    { hreflang: "x-default", href: "https://getreaderpod.app/" },
  ],
  "/zh/bilingual-reading": [
    { hreflang: "en", href: "https://getreaderpod.app/bilingual-reading" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/bilingual-reading" },
    { hreflang: "x-default", href: "https://getreaderpod.app/bilingual-reading" },
  ],
  "/zh/listen-to-articles": [
    { hreflang: "en", href: "https://getreaderpod.app/listen-to-articles" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/listen-to-articles" },
    { hreflang: "x-default", href: "https://getreaderpod.app/listen-to-articles" },
  ],
  "/zh/pocket-alternative": [
    { hreflang: "en", href: "https://getreaderpod.app/alternatives/pocket" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/pocket-alternative" },
    { hreflang: "x-default", href: "https://getreaderpod.app/alternatives/pocket" },
  ],
};

const BANNED_ENGINEERING_JARGON = [
  /\bREST\s+API\b/i,
  /\bAPI\s+Token\b/i,
  /\bAPI\s+Access\b/i,
  /\bCLI\b/,
  /\bTextKit\s*2\b/i,
  /\bGRDB\b/,
  /\bCloudflare\s+R2\b/i,
  /\bDefuddle\b/i,
  /\bRSSHub\b/i,
  /\bStoreKit\s*2\b/i,
  /\bClerk\b/,
  /\bRevenueCat\b/i,
  /\bPostHog\b/i,
  /\bSwiftUI\b/,
  /\bAVQueuePlayer\b/,
  /co[-\s]?reader/i,
  /\bNotion\b/i,
  /\bKindle\b/i,
  /\bOPML\b/i,
  /\b(safari|firefox)\s*(?:浏览器)?(?:扩展|插件|extension)/i,
];

const VOID_HTML_TAGS = new Set(["meta", "br", "hr", "img", "link", "input"]);

function stripHtml(html) {
  return html.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
}

function countCjkChars(text) {
  return (text.match(/[\u4e00-\u9fff]/g) ?? []).length;
}

function collectPageText(page) {
  const parts = [
    page.title,
    page.metaDescription,
    page.eyebrow,
    page.h1,
    page.lead,
    stripHtml(page.bodyHtml),
    page.ctaHeading ?? "",
    page.ctaBody ?? "",
    ...(page.quickAnswers ?? []).flatMap((qa) => [qa.question, qa.answer]),
  ];
  return [...parts, ...(page.path === "/zh" ? [JSON.stringify(ZH_HOME_COPY)] : [])].join("\n");
}

function assertBalancedHtmlTags(route, html) {
  const stack = [];
  for (const match of html.matchAll(/<\/?([a-zA-Z0-9]+)\b[^>]*>/g)) {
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

test("all 6 Simplified Chinese SEO pages exist with lang zh-Hans and unique titles/descriptions", () => {
  assert.deepEqual(
    ZH_SEO_PAGES.map((p) => p.path),
    EXPECTED_PATHS
  );

  const titles = new Set();
  const descriptions = new Set();

  for (const page of ZH_SEO_PAGES) {
    assert.equal(page.lang, "zh-Hans", `${page.path}: lang must be zh-Hans`);
    const expectedPublished = ["/zh/save-articles-iphone", "/zh/rss-newsletter-reader-iphone"].includes(page.path) ? "2026-12-31" : "2026-12-23";
    assert.equal(page.lastModified, "2026-12-31", `${page.path}: lastModified mismatch`);
    assert.equal(page.firstPublished, page.schemaType === "Article" ? expectedPublished : undefined);
    assert.ok(page.title.trim().length > 0, `${page.path}: title required`);
    assert.ok(page.metaDescription.trim().length > 0, `${page.path}: metaDescription required`);
    assert.ok(page.h1.trim().length > 0, `${page.path}: h1 required`);
    assert.ok(page.lead.trim().length > 0, `${page.path}: lead required`);
    assert.ok(page.breadcrumbs.length >= 1, `${page.path}: breadcrumbs required`);
    assert.ok(Array.isArray(page.quickAnswers) && page.quickAnswers.length >= 3, `${page.path}: quickAnswers required`);
    titles.add(page.title);
    descriptions.add(page.metaDescription);
  }

  assert.equal(titles.size, EXPECTED_PATHS.length, "All titles must be unique");
  assert.equal(descriptions.size, EXPECTED_PATHS.length, "All meta descriptions must be unique");
  assert.equal(ZH_SEO_PAGES[0].schemaType, "WebPage");
  for (const articlePage of ZH_SEO_PAGES.slice(1)) {
    assert.equal(articlePage.schemaType, "Article");
  }
});

test("zero em-dashes and zero banned engineering jargon across all Chinese pages", () => {
  for (const page of ZH_SEO_PAGES) {
    const fullText = collectPageText(page);
    assert.ok(!fullText.includes("—"), `${page.path}: must contain zero em-dashes (—)`);
    assert.ok(!page.bodyHtml.includes("—"), `${page.path}: bodyHtml must contain zero em-dashes (—)`);

    for (const pattern of BANNED_ENGINEERING_JARGON) {
      // The official competitor feature name is permitted on its comparison page.
      const text = page.path === "/zh/pocket-alternative" && pattern.source === /co[-\s]?reader/i.source
        ? fullText.replaceAll("Co-Reader", "")
        : fullText;
      assert.doesNotMatch(text, pattern, `${page.path}: matched banned term ${pattern}`);
    }
  }
});

test("every page has substantial Chinese prose (>= 800 CJK chars), balanced HTML, no h1 in bodyHtml, and exact alternates", () => {
  for (const page of ZH_SEO_PAGES) {
    if(page.path==="/zh"){
      assert.equal(page.bodyHtml,"","homepage must not retain a second editorial body");
      assert.ok(countCjkChars(collectPageText(page))>=800);
      assert.equal(ZH_HOME_COPY.plans.plans.length,3);
      assert.deepEqual(page.alternates,EXPECTED_ALTERNATES[page.path]);
      assert.deepEqual(page.quickAnswers,ZH_HOME_COPY.faq.items.map(({question,answer})=>({question,answer:answer.map(part=>typeof part==="string"?part:part.text).join("")})));
      continue;
    }
    assertBalancedHtmlTags(page.path, page.bodyHtml);
    assert.doesNotMatch(page.bodyHtml, /<h1\b/i, `${page.path}: bodyHtml must not contain <h1>`);
    assert.match(page.bodyHtml, /<h2>.+<\/h2>/, `${page.path}: bodyHtml must contain <h2> headings`);
    assert.match(page.bodyHtml, /<table>[\s\S]+<\/table>/, `${page.path}: bodyHtml must contain a comparison <table>`);

    const bodyAndLeadCjk = countCjkChars(`${page.lead}\n${stripHtml(page.bodyHtml)}`);
    assert.ok(
      bodyAndLeadCjk >= 800,
      `${page.path}: expected >= 800 CJK chars in lead+bodyHtml, got ${bodyAndLeadCjk}`
    );

    assert.deepEqual(
      page.alternates,
      EXPECTED_ALTERNATES[page.path],
      `${page.path}: alternates must match bidirectional en / zh-Hans / x-default contract`
    );
  }
});

test("pricing and quota facts match .agents/product-marketing.md accurately", () => {
  const expectedNumbers = [
    /\$0/,
    /\$9\.99/,
    /\$83\.99/,
    /\$19\.99/,
    /\$143\.99/,
    /\b50\b/,
    /\b500\b/,
    /\b2,000\b/,
    /\b15\b/,
    /\b150\b/,
    /\b30\b/,
    /\b200\b/,
    /\b600\b/,
    /5\s*小时/,
    /7\s*天免费试用/,
    /\bFolio\b/,
  ];

  for (const page of ZH_SEO_PAGES) {
    const fullText = collectPageText(page);
    if (page.path === "/zh/save-articles-iphone") {
      assert.match(fullText, /Safari 自带的免费阅读列表/);
      assert.match(page.bodyHtml, /https:\/\/support.apple.com\/guide\/iphone\/save-pages-to-a-reading-list-iph1a4721132\/27\/ios\/27/);
      assert.match(fullText, /保存到 ReaderPod/);
      assert.match(fullText, /免费版包含文章保存、离线阅读/);
      assert.match(fullText, /使用书库需要登录账号/);
      assert.match(fullText, /AI 语音朗读需符合条件的付费套餐或试用资格/);
      assert.match(fullText, /保存链接与正文下载完成不是一回事/);
      assert.match(fullText, /保存链接不代表取得出版方订阅权限/);
      assert.match(fullText, /立即阅读并保存/);
      const saveHelpItems = [...page.bodyHtml.matchAll(/<li>([\s\S]*?)<\/li>/g)].map((match) => stripHtml(match[1]));
      const needsHandoff = saveHelpItems.find((item) => item.startsWith("如果分享窗口提示「尚未保存」"));
      const failedOffline = saveHelpItems.find((item) => item.startsWith("如果分享窗口提示「无法离线保存」"));
      assert.ok(needsHandoff, "尚未保存 must have its own recovery step");
      assert.match(needsHandoff, /立即阅读并保存/);
      assert.doesNotMatch(needsHandoff, /重试离线保存/);
      assert.ok(failedOffline, "无法离线保存 must have its own recovery step");
      assert.match(failedOffline, /重试离线保存/);
      assert.match(failedOffline, /立即阅读并保存/);
    } else if (page.path === "/zh/rss-newsletter-reader-iphone") {
      assert.match(page.bodyHtml, /<td>RSS 订阅与关注来源数量上限<\/td><td>50<\/td><td>500<\/td><td>2,000<\/td>/);
      assert.match(page.bodyHtml, /<td>个人电子报转发地址<\/td><td>不含<\/td><td>包含<\/td><td>包含<\/td>/);
      assert.match(page.bodyHtml, /<td>直接 Gmail 同步<\/td><td>不含<\/td><td>可用时另行授权<\/td><td>可用时另行授权<\/td>/);
      assert.match(fullText, /Gmail 同步暂不可用/);
      assert.match(fullText, /Google 登录不代表 Gmail 已授权/);
      assert.match(fullText, /每日与每月共享 AI 用量限制/);
      assert.match(fullText, /Standard AI 语音是 Plus 和 Pro 的付费权益/);
      assert.match(fullText, /符合资格的 Standard AI 语音不消耗该共享额度/);
      assert.match(fullText, /符合条件的新账号登录后可享 7 天免费试用/);
      assert.match(fullText, /试用有独立的权益和用量上限/);
      assert.match(fullText, /不会自动扣费/);
      assert.match(fullText, /具体邮件接收和朗读权益以账户实际显示为准/);
      assert.match(fullText, /订阅或保存不能绕过出版方的访问要求/);
      assert.match(fullText, /刷新来源和接收新内容需要联网/);
      assert.match(fullText, /添加订阅源/);
      assert.match(fullText, /添加来源/);
      assert.match(page.bodyHtml, /复制这个公开的 RSS 订阅地址/);
      for (const link of ["https://netnewswire.com/", "https://readwise.io/read", "https://readwise.io/pricing", "https://www.getmatter.com/", "https://netnewswire.blog/", "https://netnewswire.blog/feed.xml", "https://www.ruanyifeng.com/blog/weekly/", "/zh/save-articles-iphone", "/zh/bilingual-reading", "/zh/listen-to-articles"]) {
        assert.ok(page.bodyHtml.includes(`href="${link}"`), `Missing verified source or related guide: ${link}`);
      }
      assert.ok(ZH_HOME_COPY.guides.items.some(guide=>guide.href==="/zh/rss-newsletter-reader-iphone"));
    } else {
      for (const pattern of expectedNumbers) {
        assert.match(fullText, pattern, `${page.path}: expected accurate plan/quota fact ${pattern}`);
      }
    }
    assert.doesNotMatch(
      fullText,
      /(?:Free|免费版)[^。\n]{0,20}(?<!不)(?:包含|提供)[^。\n]{0,20}(?:Standard|Frontier)\s*AI\s*语音/,
      `${page.path}: Free must not include AI voices`
    );
    assert.doesNotMatch(fullText, /无限量?\s*(?:双语)?翻译/, `${page.path}: must not claim unlimited translation`);
    assert.doesNotMatch(fullText, /无限量?\s*Folio/, `${page.path}: must not claim unlimited Folio`);
  }

  // Verify Free exclusions (AI voices, Newsletter forwarding/Gmail sync, Discover) are accurately stated
  const [free,plus,pro]=ZH_HOME_COPY.plans.plans;
  assert.equal(free.name,"Free");assert.equal(plus.name,"Plus");assert.equal(pro.name,"Pro");
  assert.ok(free.features.includes("不含 AI 语音、电子报转发、Gmail 同步或 Discover 精选"));
  assert.ok(plus.features.includes("专属电子报转发地址"));
  assert.ok(plus.features.includes("Gmail 只读同步仅在功能可用且另行授权时提供"));
  assert.ok(plus.features.includes("无限量 Standard AI 语音"));
  assert.ok(pro.features.includes("包含 Plus 的功能"));

  // Verify Free 5/day MCP (OAuth) is accurately disclosed on /zh, /zh/listen-to-articles, /zh/pocket-alternative
  for (const path of ["/zh", "/zh/listen-to-articles", "/zh/pocket-alternative"]) {
    const page = ZH_SEO_PAGES.find((p) => p.path === path);
    const text = collectPageText(page);
    assert.match(text, /每天\s*5\s*次/, `${path}: must accurately state Free 5/day MCP (OAuth)`);
    assert.match(text, /MCP（OAuth）/, `${path}: must specify MCP (OAuth)`);
  }
});
