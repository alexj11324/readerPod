// Simplified Chinese (zh-Hans) SEO & AEO landing and guide pages for https://getreaderpod.app.
// Grounded strictly in .agents/product-marketing.md with zero em-dashes and zero internal jargon.

import type { SeoAlternateLink, SeoPageEntry } from "./seo-types";
export type {
  SeoAlternateLink,
  SeoBreadcrumb,
  SeoFaqItem,
  SeoPageEntry,
} from "./seo-types";

const SITE_ORIGIN = "https://getreaderpod.app";
const PLAN_LIMITS_NOTE = `<p>所列价格为美国 App Store 基准价，实际价格及网页结账可用性以付款页面为准。翻译、Folio 与 Frontier AI 语音数量为上限，另受每日及每月共享 AI 用量限制；符合资格的 Standard AI 语音不消耗该共享额度。</p>`;

function buildAlternates(enPath: string, zhPath: string): readonly SeoAlternateLink[] {
  return [
    { hreflang: "en", href: `${SITE_ORIGIN}${enPath}` },
    { hreflang: "zh-Hans", href: `${SITE_ORIGIN}${zhPath}` },
    { hreflang: "x-default", href: `${SITE_ORIGIN}${enPath}` },
  ];
}

export const ZH_SEO_PAGES: readonly SeoPageEntry[] = [
  {
    path: "/zh",
    lang: "zh-Hans",
    title: "ReaderPod：iPhone 与 iPad 稍后阅读、双语对照与 AI 听书应用",
    metaDescription:
      "ReaderPod 是面向 iPhone 与 iPad 的个人阅读与知识库应用，支持离线稍后阅读、RSS 与 Newsletter 订阅、逐段双语对照翻译、AI 语音听文章与 Folio 阅读助手。",
    eyebrow: "简体中文 · iPhone & iPad",
    h1: "ReaderPod：iPhone 与 iPad 稍后阅读、双语对照与 AI 听书应用",
    lead: "ReaderPod 是面向 iPhone 和 iPad 的原生个人阅读与知识库应用，配套 iOS 分享菜单、Chromium 浏览器扩展和网页版（app.getreaderpod.app）。你可以把网页长文、RSS 订阅、Newsletter 和无 DRM 的 PDF 统一收进离线书库，按需开启逐段双语对照或 AI 语音听文章，并在阅读器内直接向 Folio 提问。",
    lastModified: "2026-12-31",
    ogType: "website",
    schemaType: "WebPage",
    breadcrumbs: [{ name: "首页", path: "/zh" }],
    alternates: buildAlternates("/", "/zh"),
    bodyHtml: `<p>ReaderPod 专为高频阅读英文与中文长文的工程师、研究者、学生和双语读者设计。应用支持简体中文、繁体中文、英语、法语、日语、西班牙语和韩语共 7 种界面语言，主导航按顺序分为四个标签页：<strong>Discover</strong>（精选推荐）、<strong>Feeds</strong>（RSS 订阅与 Newsletter）、<strong>Queue</strong>（稍后阅读与收听队列）和 <strong>Search</strong>（目录与个人书库搜索），同时提供 <strong>Notebook</strong>（高亮与笔记）与 <strong>Archive</strong>（归档）作为次级入口。</p>

<h2>核心阅读场景</h2>
<p>刚开始使用 ReaderPod？先阅读<a href="/zh/save-articles-iphone">如何在 iPhone 保存文章稍后阅读</a>，了解分享菜单、电脑保存与离线准备。</p>

<h3>英文长文逐段双语对照</h3>
<p>阅读英文技术博客、外刊深度报道或 Substack Newsletter 时，你可以在阅读器内直接开启逐段双语对照，或者一键切换到纯译文与纯原文视图。翻译按独立文章计数，同一篇文章翻译完成后会留在你的私有离线书库里，之后反复重读不会重复消耗配额。</p>

<h3>AI 语音听文章与同步字幕</h3>
<p>通勤、散步或做家务时，你可以把 Queue 里的长文直接切换成 AI 语音连续收听。无论原文还是已生成的译文都可以朗读，屏幕点亮时正文会随语音同步高亮，方便随时停下来划线或做笔记。</p>

<h3>RSS 订阅、Newsletter 与 Discover 分层管理</h3>
<p>你在 Feeds 中跟踪博客和专栏，避免把日常更新和待精读长文混在一起。Plus 与 Pro 订阅者还可以使用专属的 <code>@mail.getreaderpod.app</code> 邮箱转发来接收 Newsletter（Gmail 只读同步仅在功能可用且另行授权时提供），并通过 Discover 浏览编辑精选内容，挑出值得细读的文章再放入 Queue。</p>

<h3>Folio 阅读助手与原生无 DRM PDF</h3>
<p><strong>Folio</strong> 是内置在阅读器里的 AI 阅读助手。你不需要切出页面复制粘贴，就能针对当前段落或高亮笔记向 Folio 提问，获取背景解释、概念辨析与全文摘要。ReaderPod 同时支持导入原生无 DRM 的 PDF 文档，并允许通过 MCP（OAuth）将个人阅读库安全连接到外部 AI 工具。</p>

<h2>方案与配额对比</h2>
<p>ReaderPod 提供免费版与两档付费订阅方案，可通过 App Store 或在网页结账可用的地区通过网站订阅。符合条件的新账号在登录后会自动开启 7 天免费试用，无需绑定支付卡，到期自动停止且不会自动扣费。</p>

<table>
  <thead>
    <tr>
      <th>功能与配额</th>
      <th>Free（$0）</th>
      <th>Plus（$9.99/月 或 $83.99/年）</th>
      <th>Pro（$19.99/月 或 $143.99/年）</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Queue、离线阅读、高亮与笔记、原生无 DRM PDF</td>
      <td>包含</td>
      <td>包含</td>
      <td>包含</td>
    </tr>
    <tr>
      <td>iOS 分享菜单、Chromium 扩展与网页版保存</td>
      <td>包含</td>
      <td>包含</td>
      <td>包含</td>
    </tr>
    <tr>
      <td>RSS 订阅与关注（Feeds）</td>
      <td>最多 50 个</td>
      <td>最多 500 个</td>
      <td>最多 2,000 个</td>
    </tr>
    <tr>
      <td>双语对照翻译（按独立文章计次）</td>
      <td>每月最多 15 篇</td>
      <td>每月最多 150 篇</td>
      <td>每月最多 500 篇</td>
    </tr>
    <tr>
      <td>Folio AI 阅读助手问答</td>
      <td>每月最多 30 次</td>
      <td>每月最多 200 次</td>
      <td>每月最多 600 次</td>
    </tr>
    <tr>
      <td>AI 语音听文章</td>
      <td>不含</td>
      <td>无限量 Standard AI 语音</td>
      <td>每月最多 5 小时 Frontier AI 语音（用完自动切为无限量 Standard AI 语音）</td>
    </tr>
    <tr>
      <td>Newsletter 邮箱转发与 Gmail 同步</td>
      <td>不含</td>
      <td>含转发；Gmail 同步仅在功能可用时</td>
      <td>含转发；Gmail 同步仅在功能可用时</td>
    </tr>
    <tr>
      <td>Discover 精选推荐</td>
      <td>不含</td>
      <td>包含</td>
      <td>包含</td>
    </tr>
    <tr>
      <td>MCP（OAuth）连接</td>
      <td>每天 5 次</td>
      <td>无限次</td>
      <td>无限次</td>
    </tr>
  </tbody>
</table>

<p>你的个人书库、转发邮件、高亮与笔记按账号严格隔离，不会公开进入推荐池，也不会与其他用户共享。ReaderPod 遵守出版方版权，不提供绕过付费墙功能。你可以通过 <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a> 申请个人书库、高亮和笔记的可携带副本；设备端 Markdown 或 JSON 导出仅在功能开启时提供。你也可以在应用设置内删除账号。</p>

<h2>中文专题指南与英文站导航</h2>
<ul>
  <li><a href="/zh/bilingual-reading">iPhone 与 iPad 英文文章双语对照阅读指南</a>：外刊与技术博客的逐段精读流程与配额说明。</li>
  <li><a href="/zh/listen-to-articles">把网页长文与 Newsletter 变成播客：AI 听文章指南</a>：通勤听长文、同步高亮与语音档位对比。</li>
  <li><a href="/zh/rss-newsletter-reader-iphone">iPhone 与 iPad 如何订阅 RSS 和电子报（Newsletter）</a>：把博客更新和邮件通讯收进订阅列表，再挑出值得细读的文章。</li>
  <li><a href="/zh/pocket-alternative">Pocket 停服后怎么选？iPhone 与 iPad 稍后阅读替代方案对比（2026）</a>：对比 ReaderPod、Readwise Reader、Matter 与 Instapaper。</li>
  <li><a href="/">English Home</a> 与 <a href="/guides">English Reading Guides</a>：浏览英文主页与全部英文专题评测。</li>
</ul>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "ReaderPod 支持哪些设备和浏览器？",
        answer:
          "ReaderPod 提供原生 iPhone 与 iPad 应用，配合 iOS 系统分享菜单、Chromium 浏览器扩展（支持 Chrome、Brave、Edge 和 Arc）以及网页版 app.getreaderpod.app 使用。",
      },
      {
        question: "免费版（Free）和 Plus、Pro 的主要区别是什么？",
        answer:
          "Free（$0）包含 Queue、离线阅读、高亮笔记、无 DRM PDF、50 个 RSS 订阅、每月最多 15 篇双语翻译、每月最多 30 次 Folio 问答和每天 5 次 MCP（OAuth）访问。Plus（$9.99/月或 $83.99/年）增加无限量 Standard AI 语音、Newsletter 转发（Gmail 同步仅在功能可用时）、Discover 精选推荐及更高配额。Pro（$19.99/月或 $143.99/年）进一步提高到 2,000 个 RSS、500 篇翻译、最多 600 次 Folio 问答，并包含每月最多 5 小时 Frontier AI 语音。 翻译、Folio 与 Frontier 数量均为上限，另受每日及每月 AI 用量限制。",
      },
      {
        question: "7 天免费试用会自动扣费吗？",
        answer:
          "不会。符合条件的新账号登录后自动激活 7 天免费试用，无需绑定银行卡或支付方式，到期后自动结束。只有主动订阅 Plus 或 Pro 才会收费：可通过 App Store，或在支持网页结账的地区通过网站订阅。实际价格以付款页面为准。",
      },
      {
        question: "我的个人书库和高亮数据可以导出吗？",
        answer:
          "可以。个人书库、高亮、笔记和转发的 Newsletter 均按账号隔离，可通过 privacy@getreaderpod.app 申请数据副本。设备端 Markdown 或 JSON 导出仅在功能开启时提供；也可以通过 MCP（OAuth）连接外部 AI 工具。",
      },
    ],
    ctaHeading: "在 iPhone 和 iPad 上开始使用 ReaderPod",
    ctaBody: "下载原生应用，符合条件的新账号登录后可开启 7 天免费试用，无需绑定支付卡，随时在 Queue 里离线阅读、双语对照与向 Folio 提问。",
    relatedPaths: [
      "/zh/bilingual-reading",
      "/zh/listen-to-articles",
      "/zh/pocket-alternative",
      "/guides",
    ],
  },
  {
    path: "/zh/bilingual-reading",
    lang: "zh-Hans",
    title: "iPhone 与 iPad 网页英文文章双语翻译与离线阅读指南",
    metaDescription:
      "在 iPhone 与 iPad 上翻译英文网页、外刊与技术博客：比较 Safari 翻译、双语扩展与 ReaderPod 离线书库，了解逐段对照、纯译文切换及使用上限。",
    eyebrow: "双语阅读指南",
    h1: "iPhone 与 iPad 网页英文文章怎么双语翻译、离线阅读？",
    lead: "在 iPhone 和 iPad 上阅读英文技术博客、外刊长文或 Substack Newsletter 时，逐段双语对照让你保留原文表达与专业术语，同时快速跨越长难句障碍。使用 ReaderPod，你可以将文章保存到 Queue，联网获取正文并生成译文后，再离线阅读逐段对照或纯译文，遇到陌生概念可以让 Folio 在有网络、用量允许时结合上下文解释。",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "首页", path: "/zh" },
      { name: "双语对照阅读指南", path: "/zh/bilingual-reading" },
    ],
    alternates: buildAlternates("/bilingual-reading", "/zh/bilingual-reading"),
    bodyHtml: `<p>很多双语读者在手机上读英文长文时都会遇到同一个阻力：全文看英文遇到长难句需要频繁切出去查词，但仅看译文时也可能错过原句里的专业术语、隐喻和论证节奏。ReaderPod 把逐段双语对照直接做进离线阅读器内部，让你在 iPhone 竖屏和 iPad 大屏上用同一套排版读完一篇深度文章。</p>

<h2>什么时候用浏览器翻译，什么时候用稍后阅读应用？</h2>
<p>如果只想翻译眼前的网页，可以优先试用 Safari 自带的翻译。根据 <a href="https://support.apple.com/zh-cn/guide/iphone/iph1fbef4daa/27/ios/27">Apple 官方说明</a>，在 Safari 打开网页后，轻点页面菜单，再选择翻译成目标语言（仅在该网页、语言与地区支持时可用）。不需要 ReaderPod 订阅。</p>
<p>若希望直接在原网页保留两种语言，可考虑 <a href="https://apps.apple.com/cn/app/trancy-ai%E7%BF%BB%E8%AF%91-%E5%8F%8C%E8%AF%AD%E5%AD%97%E5%B9%95/id6475386403">Trancy</a> 等提供 Safari 双语网页扩展的工具。若更专注于把日常文章做成外语学习素材，<a href="https://apps.apple.com/cn/app/clipora-%E7%A8%8D%E5%90%8E%E9%98%85%E8%AF%BB-%E8%AF%BB%E5%90%AC%E8%AE%B0%E5%A4%96%E8%AF%AD%E5%AD%A6%E4%B9%A0%E5%8A%A9%E6%89%8B/id6747252007">Clipora</a> 的开发者也介绍了离线保存、双语对照、查词与生词本功能。以上是开发者公开的功能描述，不代表 ReaderPod 是唯一方案。</p>
<p>如果你在手机和电脑上持续收集公开可访问的英文长文，希望日后按阅读进度找回文章、切换双语或纯译文、保留高亮笔记，可以选择 ReaderPod 的 Queue 与 Notebook。外出前确认正文已经下载、译文已经生成；首次翻译需要联网，也受套餐与独立 AI 用量限制。免费版每月最多翻译 15 篇独立文章，AI 朗读需符合条件的付费套餐或试用资格。</p>

<h2>为什么逐段对照更适合精读英文长文</h2>
<p>看英文工程博客、学术解读、政策分析或深度商业报道时，信息密度往往集中在关键术语与转折句上。逐段对照把英文原段和简体中文译段上下并置，你可以主看英文、余光核对中文，也可以在精力下降时一键切换到纯译文快速通读，遇到关键论断再切回原文核查原话。</p>
<ul>
  <li><strong>保留文章原有结构</strong>：标题层级、列表、引用块、代码块与插图说明在双语视图中保持对应，不会把长文压成一团纯文本。</li>
  <li><strong>离线随时打开</strong>：文章正文和已生成的私有译文保存在你的离线书库中，在地铁、高铁或航班上没有网络时依然可以正常翻阅。</li>
  <li><strong>按独立文章计数</strong>：一篇文章生成双语译文后，你可以反复打开、切换视图或在 iPhone 与 iPad 间同步阅读，重复打开不会再次扣除当月翻译篇数。</li>
</ul>

<h2>从收集到精读的四步工作流</h2>
<ol>
  <li><strong>一键收集到 Queue</strong>：在 Safari 或资讯应用里通过 iOS 分享菜单保存长文，在电脑端使用 Chromium 浏览器扩展（Chrome、Brave、Edge、Arc）或网页版（<code>app.getreaderpod.app</code>）收藏链接。常追的英文专栏与博客可以直接放进 Feeds，避免手动反复搬运。</li>
  <li><strong>按需切换双语视图</strong>：在 Queue 打开已导入的文章，长按阅读器的翻译按钮打开菜单，在显示模式（Display Mode）中选择双语对照（Bilingual），并在翻译为（Translate To）中选择简体中文；可在原文（Original）、双语对照（Bilingual）与已翻译（Translated，纯译文）之间切换。轻点翻译按钮则开启或关闭翻译，不是打开菜单。首次翻译需要联网，等所需译文生成后再准备离线阅读。</li>
  <li><strong>用 Folio 解释术语与背景</strong>：技术文章和英文外刊常常默认读者熟悉特定历史事件、机构简称或行业典故。你可以在阅读器内直接向 <strong>Folio</strong> 提问，Folio 会围绕当前文章段落与你的高亮内容作答，省去手动复制段落去外部聊天窗口的来回切换。有用的理解可以直接记录在划线笔记里，汇总到 Notebook 方便日后用 Search 检索。</li>
  <li><strong>切到原文或译文 AI 朗读</strong>：读完一半需要起身走路或通勤时，Plus 与 Pro 订阅者可以直接在同一篇文章里开启 AI 语音朗读，自由选择听英文原版磨耳朵，或听中文译文继续消化剩余章节。</li>
</ol>

<h2>双语翻译、Folio 与听文章配额对照</h2>
<p>你可以先用 Free（$0）体验完整的逐段双语阅读器与离线保存，确认符合自己的阅读频率后再决定是否升级 Plus 或 Pro。符合条件的新账号登录后会自动获得 7 天免费试用，无需绑定支付卡，到期自动停止。</p>

<table>
  <thead>
    <tr>
      <th>项目</th>
      <th>Free（$0）</th>
      <th>Plus（$9.99/月 或 $83.99/年）</th>
      <th>Pro（$19.99/月 或 $143.99/年）</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>双语对照翻译（独立文章）</td>
      <td>每月最多 15 篇</td>
      <td>每月最多 150 篇</td>
      <td>每月最多 500 篇</td>
    </tr>
    <tr>
      <td>Folio AI 上下文问答</td>
      <td>每月最多 30 次</td>
      <td>每月最多 200 次</td>
      <td>每月最多 600 次</td>
    </tr>
    <tr>
      <td>原文与译文 AI 朗读</td>
      <td>不含</td>
      <td>无限量 Standard AI 语音</td>
      <td>每月最多 5 小时 Frontier AI 语音（用完自动切为无限量 Standard AI 语音）</td>
    </tr>
    <tr>
      <td>RSS 订阅与 Newsletter</td>
      <td>最多 50 个 RSS（不含 Newsletter 转发与 Gmail 同步）</td>
      <td>最多 500 个 RSS + Newsletter 转发（Gmail 同步仅在功能可用时）</td>
      <td>最多 2,000 个 RSS + Newsletter 转发（Gmail 同步仅在功能可用时）</td>
    </tr>
  </tbody>
</table>

<h2>延伸阅读</h2>
<p>如果你希望把双语精读和通勤听书结合起来，可以继续阅读<a href="/zh/listen-to-articles">把网页长文与 Newsletter 变成播客：AI 听文章指南</a>；如果你正在为原 Pocket 书库寻找替代工具，可查看<a href="/zh/pocket-alternative">Pocket 停服后怎么选？稍后阅读替代方案对比</a>，或返回 <a href="/zh">ReaderPod 中文首页</a> 与 <a href="/bilingual-reading">English Bilingual Reading Guide</a>。</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "用 Safari 翻译网页和 ReaderPod 双语阅读有什么区别？",
        answer:
          "如果只想翻译正在浏览的网页，可先试用 Safari 自带的翻译（可用语言、地区及页面有限制）或支持双语对照的网页扩展。ReaderPod 适合把文章保存进稍后阅读书库，联网下载正文并生成译文后，再离线精读、切换原文或双语视图，并保留笔记。",
      },
      {
        question: "同一篇英文文章重复打开会重复扣除每月双语翻译篇数吗？",
        answer:
          "不会。ReaderPod 的双语翻译按独立文章计数。一篇文章翻译完成后会保存在你的私有书库中，之后重新打开或在 iPhone 与 iPad 上继续阅读都不会再次扣次。",
      },
      {
        question: "离线环境下还能查看已经生成的双语对照译文吗？",
        answer:
          "可以。文章正文和已生成的私有译文都会缓存在离线书库中，在地铁或飞行模式下依然可以正常阅读、切换对照视图以及添加高亮与笔记。",
      },
      {
        question: "Folio 和把文章复制到外部 AI 聊天工具有什么不同？",
        answer:
          "Folio 内置在阅读器里，回答直接基于你正在读的文章段落与划线内容，适合即时解释专业术语、背景典故或梳理前后论点，不需要反复复制文本和切换应用。",
      },
      {
        question: "每周只精读三四篇英文长文，Free 免费版够用吗？",
        answer:
          "通常足够起步。Free（$0）每月最多 15 篇独立文章双语翻译、最多 30 次 Folio 问答以及离线阅读和高亮功能。如果你的阅读量上升到每天多篇，或者需要听译文语音与接收 Newsletter，再升级 Plus 或 Pro 即可。 翻译、Folio 与 Frontier 数量均为上限，另受每日及每月 AI 用量限制。",
      },
    ],
    ctaHeading: "用更低阻力精读下一篇英文长文",
    ctaBody: "在 iPhone 或 iPad 上安装 ReaderPod，免费版每月最多翻译 15 篇独立文章（另受 AI 用量限制），符合条件的新账号登录后可享 7 天免费试用。",
    relatedPaths: [
      "/zh",
      "/zh/listen-to-articles",
      "/zh/pocket-alternative",
      "/bilingual-reading",
    ],
  },
  {
    path: "/zh/listen-to-articles",
    lang: "zh-Hans",
    title: "把网页长文与 Newsletter 变成播客：iPhone/iPad AI 听文章指南",
    metaDescription:
      "把积压的网页长文、RSS 订阅和 Newsletter 整理进 Queue，在通勤、散步或健身时用自然 AI 语音连续收听。详解 ReaderPod 原文与译文朗读、同步字幕高亮与语音档位。",
    eyebrow: "AI 听文章指南",
    h1: "把网页长文与 Newsletter 变成播客：iPhone/iPad AI 听文章指南",
    lead: "把网页长文、技术博客和 Substack Newsletter 变成随身播客，关键在于把收集、排队和朗读串成一条顺手的路径。在 iPhone 和 iPad 上使用 ReaderPod，你可以将保存的文章与订阅整理到 Queue 队列，用自然 AI 语音连续收听原文或译文，并支持同步字幕高亮、倍速调节与定时睡眠。",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "首页", path: "/zh" },
      { name: "AI 听文章指南", path: "/zh/listen-to-articles" },
    ],
    alternates: buildAlternates("/listen-to-articles", "/zh/listen-to-articles"),
    bodyHtml: `<p>工作日对着屏幕看了一天代码、文档和邮件，下班路上往往很难再盯着手机读完三千字的长文。如果把积压的网页文章和 Newsletter 放进一个专门的收听队列，通勤四十分钟、晚饭后散步或健身热身时就能稳定消化两到三篇高质量深度内容。</p>

<h2>如何把网页与 Newsletter 整理进连续收听队列</h2>
<p>听文章最怕每次播完一篇就要掏出手机重新找链接。在 ReaderPod 里，<strong>Feeds</strong> 负责接收日常订阅源，<strong>Queue</strong> 负责存放你决定要读或要听的清单，两者分工清楚：</p>
<ol>
  <li><strong>随手收集网页长文</strong>：在手机上通过 iOS 分享菜单一键存入 Queue，在电脑浏览器里使用 Chromium 扩展（Chrome、Brave、Edge、Arc）或网页版（<code>app.getreaderpod.app</code>）保存文章。</li>
  <li><strong>自动汇总订阅与 Newsletter</strong>：把常看的博客和专栏加入 Feeds。Plus 与 Pro 订阅者还可以用专属的 <code>@mail.getreaderpod.app</code> 转发邮箱，或在功能可用时另行授权 Gmail 只读同步，把 Substack、行业周报与研究通讯直接收进 Feeds，早上花两分钟把想听的几篇加入 Queue。</li>
  <li><strong>连续播放整个 Queue</strong>：戴上耳机点开第一篇，系统会自动按队列顺序接续播放下一篇。锁屏界面可以直接暂停、快进或切篇，适合地铁换乘、跑步和做家务场景。</li>
</ol>

<h2>原文朗读、译文朗读与同步字幕跟读</h2>
<p>在支持的网页上可选择 Safari 朗读。若希望管理收藏文章的播放队列、跟随字幕或收听译文，可考虑符合套餐条件的 ReaderPod AI 语音：</p>
<ul>
  <li><strong>原文与译文自由切换</strong>：英文文章既可以直接听原声，也可以先生成双语翻译再听简体中文译文朗读，让你在下班通勤时顺畅消化英文深度报道和技术分析。</li>
  <li><strong>同步字幕高亮</strong>：点亮屏幕时，正文会随朗读进度逐句高亮。听到关键数据、代码示例或值得复用的表述，你可以立刻在对应段落上划线、写批注，或者直接问 <strong>Folio</strong> 补充背景说明。</li>
  <li><strong>倍速与定时睡眠</strong>：根据文章密度调节播放倍速，信息密度高的论文解读用常速，新闻综述和周报可以适当提速；睡前听文章时打开定时睡眠，到点自动停止，不打扰休息。</li>
</ul>

<h2>Standard 与 Frontier AI 语音档位对比</h2>
<p>对于 Safari 支持的网页，可直接使用 <a href="https://support.apple.com/guide/iphone/listen-to-a-webpage-iph449fc616c/ios">Safari 的朗读网页功能</a>，不必订阅 ReaderPod。ReaderPod 的 AI 语音功能包含在 Plus 与 Pro 订阅方案中，Free（$0）专注于离线阅读、Queue、高亮笔记、双语翻译和 Folio 体验，不含 AI 语音朗读。符合条件的新账号登录后会自动开启 7 天免费试用，无需绑定支付卡。</p>

<table>
  <thead>
    <tr>
      <th>方案</th>
      <th>价格</th>
      <th>AI 语音听文章权益</th>
      <th>配套阅读与订阅配额</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Free</td>
      <td>$0</td>
      <td>不含 AI 语音朗读</td>
      <td>50 个 RSS、每月最多 15 篇双语翻译、每月最多 30 次 Folio 问答、每天 5 次 MCP（OAuth）</td>
    </tr>
    <tr>
      <td>Plus</td>
      <td>$9.99/月 或 $83.99/年</td>
      <td>无限量 Standard AI 语音，适合每日高频听新闻、技术博客与 Newsletter</td>
      <td>500 个 RSS、Newsletter 转发（Gmail 同步仅在功能可用时）、Discover 精选、每月最多 150 篇双语翻译、最多 200 次 Folio、无限次 MCP（OAuth）</td>
    </tr>
    <tr>
      <td>Pro</td>
      <td>$19.99/月 或 $143.99/年</td>
      <td>每月最多 5 小时（300 分钟）Frontier AI 语音，语调更自然；用完后自动切换为无限量 Standard AI 语音</td>
      <td>2,000 个 RSS、Newsletter 转发（Gmail 同步仅在功能可用时）、Discover 精选、每月最多 500 篇双语翻译、最多 600 次 Folio、无限次 MCP（OAuth）</td>
    </tr>
  </tbody>
</table>

<h2>配合双语阅读与知识沉淀</h2>
<p>听完文章后，你在同步字幕中划下的重点会自动汇总到 Notebook，之后随时可以通过 Search 检索，也可以通过 MCP（OAuth）接入常用 AI 工具做进一步整理。想了解如何搭配逐段译文精读英文长文，请查看<a href="/zh/bilingual-reading">iPhone 与 iPad 英文文章双语对照阅读指南</a>，或查看<a href="/zh/pocket-alternative">Pocket 停服后稍后阅读替代方案对比</a>、<a href="/zh">ReaderPod 中文首页</a>以及 <a href="/listen-to-articles">English Article Listening Guide</a>。</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "Free 免费版可以使用 AI 语音听文章吗？",
        answer:
          "Free（$0）不包含 Standard 或 Frontier AI 语音朗读，但符合条件的新账号登录后会自动获得 7 天免费试用，你可以先完整试听后再决定是否订阅 Plus 或 Pro。",
      },
      {
        question: "Pro 方案每月 5 小时的 Frontier AI 语音用完后会中断吗？",
        answer:
          "Frontier AI 语音配额或共享 AI 用量上限达到时，系统会切换为无限量 Standard AI 语音。共享用量限制可能使 Frontier 在 5 小时前达到上限。 翻译、Folio 与 Frontier 数量均为上限，另受每日及每月 AI 用量限制。",
      },
      {
        question: "收听英文文章时可以听中文译文吗？",
        answer:
          "可以。将英文长文生成双语翻译后，你可以自由选择朗读英文原文或朗读简体中文译文，同时在屏幕上查看同步高亮文字。",
      },
      {
        question: "如何让日常订阅的 Newsletter 自动进入收听工作流？",
        answer:
          "Plus 与 Pro 用户可以使用个人专属的 @mail.getreaderpod.app 转发地址，或者在功能可用时另行授权 Gmail 只读同步。Google 登录不等于授权邮箱，若该选项不可用仍可用转发地址。新收到的 Newsletter 会统一进入 Feeds，你挑出想听的几篇加入 Queue 即可连续播放。",
      },
    ],
    ctaHeading: "把积压的稍后阅读清单变成每日通勤播客",
    ctaBody: "在 iPhone 和 iPad 上下载 ReaderPod，用 Queue 串起网页长文与 Newsletter，符合条件的新账号登录后可体验 7 天免费试用。",
    relatedPaths: [
      "/zh",
      "/zh/bilingual-reading",
      "/zh/pocket-alternative",
      "/listen-to-articles",
    ],
  },
  {
    path: "/zh/pocket-alternative",
    lang: "zh-Hans",
    title: "Pocket 停服后怎么选？iPhone 与 iPad 稍后阅读替代方案对比（2026）",
    metaDescription:
      "Mozilla 关停 Pocket 后，iPhone 与 iPad 读者该迁往哪里？客观对比 ReaderPod、Readwise Reader、Matter 与 Instapaper 的核心能力、适用人群与迁移步骤。",
    eyebrow: "稍后阅读对比",
    h1: "Pocket 停服后怎么选？iPhone 与 iPad 稍后阅读替代方案对比（2026）",
    lead: "Mozilla 在 2025 年关停 Pocket 后，iPhone 和 iPad 读者最常评估的四款稍后阅读替代方案是 ReaderPod、Readwise Reader、Matter 和 Instapaper。四款产品取向各不相同：以苹果移动设备为主、需要英文双语对照和 AI 听文章的读者适合 ReaderPod；重度桌面与多端知识管理用户适合 Readwise Reader；看重精选推荐与文章朗读的读者可考虑 Matter；只想极简存文章离线读完则适合 Instapaper。",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "首页", path: "/zh" },
      { name: "Pocket 替代方案对比", path: "/zh/pocket-alternative" },
    ],
    alternates: buildAlternates("/alternatives/pocket", "/zh/pocket-alternative"),
    bodyHtml: `<p><a href="https://support.mozilla.org/en-US/kb/future-of-pocket">Mozilla 已于 2025 年 7 月 8 日关闭 Pocket，并于 2025 年 11 月 12 日停止数据导出。</a> 如有旧 CSV 或 HTML 备份，可以保留并重新收藏想读的链接；没有备份则无法再从 Pocket 下载数据。停服提醒了所有重度阅读者两件事：一要选仍在持续迭代、定位清晰的客户端，二要关注数据是否支持清晰导出。下面从 iPhone 与 iPad 读者的日常场景出发，客观对比当前四款主流替代方案的核心能力与适用边界。</p>

<h2>四款 Pocket 替代方案核心能力对比</h2>
<table>
  <thead>
    <tr>
      <th>对比维度</th>
      <th>ReaderPod</th>
      <th>Readwise Reader</th>
      <th>Matter</th>
      <th>Instapaper</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>主力平台</td>
      <td>iPhone、iPad 原生应用 + 网页版 + Chromium 扩展</td>
      <td>iOS、iPadOS、Android、Web、桌面端全平台</td>
      <td>iPhone、iPad、网页端及 <a href="https://github.com/getmatterapp/matter-mac">Mac 测试版</a></td>
      <td>iOS、iPadOS、Android、Web</td>
    </tr>
    <tr>
      <td>离线正文与无 DRM PDF</td>
      <td>支持离线阅读与原生无 DRM PDF</td>
      <td>支持离线阅读、PDF 与 EPUB 等多格式文档</td>
      <td>支持离线正文与 PDF 阅读</td>
      <td>主打网页正文离线排版，重度文档支持较轻</td>
    </tr>
    <tr>
      <td>RSS 与 Newsletter</td>
      <td>Feeds 支持 50 / 500 / 2,000 个 RSS；Plus 与 Pro 含邮箱转发；Gmail 同步仅在功能可用时</td>
      <td>支持 RSS 订阅、Newsletter 邮箱转发与多源汇总</td>
      <td>支持 Newsletter 邮箱与部分订阅源整理</td>
      <td>以手动保存网页链接为主，不主打 RSS 聚合</td>
    </tr>
    <tr>
      <td>逐段双语对照翻译</td>
      <td>原生内置逐段双语对照与纯译文切换（每月最多 15 / 150 / 500 篇）</td>
      <td>手机端 <a href="https://docs.readwise.io/reader/guides/ghostreader/quick-lookup">Quick Lookup</a> 可翻译选中的 1–3 个词，Ghostreader 也支持翻译提示词</td>
      <td>提供 Co-Reader 和朗读；上述官方资料未确认等效的全文逐段双语对照模式</td>
      <td>无原生双语对照翻译</td>
    </tr>
    <tr>
      <td>AI 语音听文章</td>
      <td>Plus 含无限量 Standard AI 语音；Pro 含每月最多 5 小时 Frontier 语音（支持译文朗读）</td>
      <td>提供网页与移动端朗读功能</td>
      <td>内置高质量英文语音朗读与音频队列</td>
      <td>提供基础文字转语音朗读</td>
    </tr>
    <tr>
      <td>文章内 AI 伴读</td>
      <td>内置 Folio，围绕当前段落与高亮问答（每月 30 / 200 / 600 次）</td>
      <td>内置 Ghostreader 文档问答；<a href="https://docs.readwise.io/tools/mcp">Readwise MCP</a> 可连接外部 AI 工具</td>
      <td><a href="https://www.getmatter.com/">Co-Reader</a> 支持文章内问答，由 Perplexity 提供支持</td>
      <td>不主打 AI 阅读助手</td>
    </tr>
    <tr>
      <td>定价与起步门槛</td>
      <td>Free（$0）；Plus（$9.99/月或 $83.99/年）；Pro（$19.99/月或 $143.99/年），符合条件的新账号可享 7 天免费试用</td>
      <td>归入 Readwise 付费订阅体系（提供试用期）</td>
      <td>提供免费基础功能与付费会员订阅</td>
      <td>提供免费版与付费高级版订阅</td>
    </tr>
  </tbody>
</table>

<h2>哪类读者更适合哪一款</h2>

<h3>适合选 ReaderPod 的读者</h3>
<p>你的主力阅读设备是 iPhone 和 iPad，日常阅读混杂着英文技术博客、外刊长文、Substack Newsletter 和无 DRM PDF，并且希望在同一个应用里完成稍后阅读（Queue）、订阅收件（Feeds）、精选发现（Discover）、逐段双语对照、通勤听文章和 <strong>Folio</strong> 伴读。ReaderPod 的 Free（$0）免费版直接覆盖 50 个 RSS、每月最多 15 篇双语翻译、每月最多 30 次 Folio 问答与每天 5 次 MCP（OAuth）访问，适合先用免费档迁移，需要无限量 Standard AI 语音、Newsletter 转发时再升级 Plus（$9.99/月或 $83.99/年），重度阅读与 Frontier 语音需求则对应 Pro（$19.99/月或 $143.99/年）。</p>

<h3>适合选 Readwise Reader 的读者</h3>
<p>你经常在 Windows、macOS、Android 和网页端之间高频切换，手里有大量 EPUB 电子书和研究文档，并且已经深度依赖 Readwise 的高亮同步与间隔重复卡片复习。Readwise Reader 的跨平台工作流和快捷键体系在桌面端很成熟，更适合以电脑为核心知识中枢的用户。</p>

<h3>适合选 Matter 的读者</h3>
<p>你主要在 iPhone 上读英文原版文章，不太需要中英双语对照，同时很看重精选推荐、Co-Reader 文章问答和清爽的英文排版与朗读体验。Matter 还提供 Mac 测试版及 <a href="https://docs.getmatter.com/api/authentication">Pro 书库接口</a>和<a href="https://github.com/getmatterapp/matter-cli">官方命令行客户端</a>。</p>

<h3>适合选 Instapaper 的读者</h3>
<p>你怀念 Pocket 早期最克制的形态：只需要把网页存下来、清掉弹窗和侧边栏、在离线状态下安静读完，不需要 RSS 聚合、Newsletter 收件箱、双语对照或 AI 助手。Instapaper 多年保持轻量稳定的设计，打开即读，不需要额外设置。</p>

<h2>从 Pocket 迁移到 ReaderPod 的实用步骤</h2>
<ol>
  <li><strong>有旧备份则先筛选</strong>：若之前保存了 CSV 或 HTML 备份，可保留原备份并挑出仍值得精读的文章；若没有备份，Pocket 已不能再下载数据，可从新链接、常看作者和 RSS 开始，通过网页版（<code>app.getreaderpod.app</code>）或 Chromium 浏览器扩展分批加入 Queue，让新书库从第一天就保持可控。</li>
  <li><strong>接管日常保存入口</strong>：在 iPhone 和 iPad 上开启 ReaderPod 的 iOS 分享菜单，在桌面端的 Chrome、Brave、Edge 或 Arc 安装 Chromium 浏览器扩展，保持和过去一样的一键收藏习惯。</li>
  <li><strong>把高频来源迁进 Feeds</strong>：过去你可能习惯把常看作者的每一篇文章手动存进 Pocket。现在可以直接在 Feeds 里订阅他们的 RSS，Plus 与 Pro 用户还可以启用 <code>@mail.getreaderpod.app</code> 转发邮箱或在功能可用时另行授权 Gmail 只读同步，把 Newsletter 自动归位，只将精选长文移入 Queue。</li>
  <li><strong>保留数据导出与外部连接</strong>：为了避免以后再次遇到平台关停风险，可通过 <a href="mailto:privacy@getreaderpod.app">privacy@getreaderpod.app</a> 申请书库、高亮、笔记的数据副本。设备端 Markdown 或 JSON 导出仅在功能开启时提供；MCP（OAuth）可连接外部 AI 工具，不等于全库导出。所有个人书库、高亮和笔记均按账号严格隔离，并可在应用内随时删除账号。</li>
</ol>

<h2>继续了解 ReaderPod</h2>
<p>你可以前往 <a href="/zh">ReaderPod 中文首页</a>查看完整功能与配额，或者深入了解<a href="/zh/bilingual-reading">英文文章双语对照阅读指南</a>与<a href="/zh/listen-to-articles">AI 听文章指南</a>；如需阅读英文对比版本，可访问 <a href="/alternatives/pocket">Best Pocket Alternative for iPhone and iPad</a>。</p>
${PLAN_LIMITS_NOTE}`,
    quickAnswers: [
      {
        question: "只用 ReaderPod Free 免费版能替代 Pocket 吗？",
        answer:
          "可以覆盖 Pocket 的核心稍后阅读需求。Free（$0）提供 Queue 队列、离线阅读、高亮与笔记、原生无 DRM PDF、iOS 分享菜单与 Chromium 扩展保存、最多 50 个 RSS 订阅，以及每月最多 15 篇双语翻译与 30 次 Folio 问答。 翻译、Folio 与 Frontier 数量均为上限，另受每日及每月 AI 用量限制。",
      },
      {
        question: "我在电脑上看到长文，怎么快速同步到 iPhone 和 iPad 上看？",
        answer:
          "在桌面端的 Chrome、Brave、Edge 或 Arc 安装 ReaderPod Chromium 浏览器扩展，或打开网页版 app.getreaderpod.app 粘贴链接，文章会自动同步到 iPhone 和 iPad 的 Queue 中供离线阅读。",
      },
      {
        question: "ReaderPod 支持把阅读笔记和高亮导出吗？",
        answer:
          "可通过 privacy@getreaderpod.app 申请个人书库、高亮与笔记的数据副本。设备端 Markdown 或 JSON 导出仅在功能开启时提供；Readwise 高亮同步和 MCP（OAuth）连接不等于全库导出。",
      },
      {
        question: "ReaderPod 会绕过媒体网站的付费墙吗？",
        answer:
          "不会。ReaderPod 尊重出版方版权，不提供任何绕过付费墙的功能。你在私有书库中保存的内容、转发的 Newsletter 与笔记仅限你本人账号可见，不会公开共享。",
      },
    ],
    ctaHeading: "为你的 iPhone 与 iPad 搭建新的离线阅读书库",
    ctaBody: "从 Free（$0）起步即可离线收藏、划线笔记与双语阅读，符合条件的新账号登录后可享 7 天免费试用，无需绑定支付卡。",
    relatedPaths: [
      "/zh",
      "/zh/bilingual-reading",
      "/zh/listen-to-articles",
      "/alternatives/pocket",
    ],
  },
  {
    path: "/zh/save-articles-iphone",
    lang: "zh-Hans",
    title: "iPhone 与 iPad 怎么保存网页文章稍后阅读 | ReaderPod",
    metaDescription: "教你从 iPhone Safari 分享菜单、电脑 Chrome 扩展或网页版保存网页文章，提前下载供离线阅读，并在 ReaderPod 找回已读进度。",
    eyebrow: "ReaderPod · 网页文章稍后阅读",
    h1: "iPhone 与 iPad 怎么保存网页文章稍后阅读",
    lead: "遇到没时间看的长文，可以先把链接保存到 ReaderPod，等手头空下来再打开阅读。这里介绍手机分享、电脑保存、离线准备，以及如何找回之前读到的位置。",
    lastModified: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-31",
    breadcrumbs: [{ name: "首页", path: "/zh" }, { name: "稍后阅读", path: "/zh/save-articles-iphone" }],
    alternates: buildAlternates("/guides/save-articles-iphone", "/zh/save-articles-iphone"),
    bodyHtml: `<p>如果只是想在 iPhone 上收藏网页稍后看，可以先用 Safari 自带的免费阅读列表。打开网页，点击分享按钮，选择添加到阅读列表，还可以按 <a href="https://support.apple.com/guide/iphone/save-pages-to-a-reading-list-iph1a4721132/27/ios/27">Apple 官方说明</a>设置离线保存。若你平时在不同浏览器和设备上收集长文，希望统一维护稍后阅读队列、划线笔记，或按需使用双语对照与付费 AI 朗读，可以选择 ReaderPod。</p>
<p>想在 iPhone 或 iPad 上保存网页文章，先在 Safari 打开文章，点击分享按钮，再选择<strong>保存到 ReaderPod</strong>。等分享菜单显示「已保存到 ReaderPod」，就可以关闭菜单，继续浏览其他网页。之后打开 ReaderPod 的 Queue（稍后阅读队列），便能找到当时保存的文章。ReaderPod 免费版包含文章保存、离线阅读、高亮与笔记，登录后可以使用，不需要先购买订阅。</p>

<h2>一、如何通过 iPhone 分享菜单保存文章</h2>
<ol>
  <li>安装 ReaderPod 并登录，在 Safari 打开想收藏的那篇文章，尽量直接进入正文页面，而不是刊物首页。</li>
  <li>点击 Safari 的分享按钮，在系统分享菜单中选择「保存到 ReaderPod」。如果没有看到这个选项，可以先在分享菜单的其他操作中查找。</li>
  <li>打开这个分享入口后，ReaderPod 会开始保存当前网页链接。请等保存提示出现；如果此前保存过同一链接，也可能看到已经存在的提示。</li>
  <li>有需要的话，在当前分享界面为文章加一个标签，或写下当初想读它的理由。希望稍后阅读时，不要选中归档。</li>
  <li>等你有空时打开 ReaderPod，进入 Queue。新保存的文章如果还没有完成导入，请联网稍等，让正文加载完毕。</li>
</ol>
<p>其他能够通过系统分享菜单分享网页链接的应用也可以使用相同的入口。例如在社交应用里看到一篇专栏文章，可以把文章链接发送给 ReaderPod。若分享的只是单张图片，或者纯文字里没有网页链接，这个入口就无法按文章保存。此时先打开作者提供的原文地址，再分享链接。</p>

<h2>二、在电脑发现长文，怎样发到手机稍后读</h2>
<table>
  <thead><tr><th>你在做什么</th><th>保存方式</th><th>保存后到哪里找</th></tr></thead>
  <tbody>
    <tr><td>在手机 Safari 浏览文章</td><td>使用系统分享菜单，选择保存到 ReaderPod</td><td>Queue</td></tr>
    <tr><td>在电脑 Chrome 等支持的 Chromium 浏览器浏览</td><td>安装 ReaderPod 浏览器扩展，登录后点击扩展保存当前网页</td><td>同一账号的 Queue</td></tr>
    <tr><td>手头只有复制好的文章链接</td><td>在 ReaderPod 网页版登录，将链接粘贴进保存窗口</td><td>同一账号的 Queue</td></tr>
  </tbody>
</table>
<p>比如工作时在电脑读到一篇长文，但现在没有时间看完，可以在支持的电脑浏览器中安装 ReaderPod 扩展，点击扩展图标保存当前网页。也可以进入<a href="https://app.getreaderpod.app">ReaderPod 网页版</a>，登录后粘贴文章地址，按需要加标签和笔记，再保存到 Queue。手机和平板使用同一个 ReaderPod 账号，在书库完成同步后便能找到对应文章。</p>
<p>电脑浏览器扩展适合一边工作一边收集资料。iPhone 和 iPad 上的 Safari 则通过系统分享菜单保存，不需要把电脑扩展安装到手机上。选择符合当前设备的入口即可。</p>

<h2>三、保存链接后，如何在断网时阅读</h2>
<p>保存链接与正文下载完成不是一回事。即便没有网络，系统分享入口也可以尝试将链接保存到本地，等待后续导入；但尚未取得的正文仍需要联网加载。准备坐飞机或前往网络信号不稳定的地方时，建议出发前打开 ReaderPod，确认打算阅读的文章已完成加载并能够离线查看。</p>
<p>第一次尝试时，可以选一篇无需登录即可打开的网页文章。比如 Apple 的<a href="https://support.apple.com/guide/iphone/listen-to-a-webpage-iph449fc616c/ios">Safari 网页朗读说明</a>提供了可供尝试保存的公开网页链接。保存本身不代表获得了出版方的订阅权益。如果原网站需要付费或登录才能查看全文，请遵循它的访问要求；某些网页也可能无法完整导入，需要返回原网站阅读。</p>

<h2>四、保存后如何整理才不会越积越多</h2>
<p>不妨把 Queue 当作近期准备读完的文章列表：看到一篇想读的技术博客或长篇报道，再放入其中。工作与私人阅读可以加不同标签；暂时想不起文章的标题时，也可以使用 Search 搜索书库。读到一半退出以后，下次可以回到保存的阅读进度，重要段落的高亮和笔记可以在 Notebook 中查找，读完的文章可以归档。</p>
<p>如果你关注许多独立作者或订阅 RSS，可在 Feeds 中浏览更新，把确实想细读的内容移到 Queue。需要跨语言阅读时，可以参阅<a href="/zh/bilingual-reading">双语对照阅读指南</a>；希望通勤时把保存的长文变成语音，可参阅<a href="/zh/listen-to-articles">听文章指南</a>。这些阅读功能可以按需使用；翻译受套餐上限及每日、每月独立 AI 用量限制，AI 语音朗读需符合条件的付费套餐或试用资格，不影响免费保存文章。</p>

<h2>五、为什么保存后没有在书库里看到文章</h2>
<ul>
  <li>先核对手机和电脑是否登录同一个 ReaderPod 账号。</li>
  <li>如果分享窗口提示「尚未保存」，点击「立即阅读并保存」，进入 ReaderPod 保存链接。</li>
  <li>如果分享窗口提示「无法离线保存」，可以点击「重试离线保存」再试一次，或者选择「立即阅读并保存」。</li>
  <li>已经保存过的文章，可以先搜索书库或检查 Archive；遇到正文尚未加载的情况，联网后稍等再打开。</li>
</ul>`,
    quickAnswers: [
      { question: "免费版能保存网页文章吗？", answer: "可以。ReaderPod Free 包含稍后阅读队列、离线阅读、高亮与笔记，以及通过 iOS 分享菜单和 Chromium 浏览器扩展保存网页。使用书库需要登录账号。" },
      { question: "没有网络时能保存文章吗？", answer: "iOS 分享菜单可以尝试把网页链接保存到本地，未下载的正文仍需联网获取。出发前请确认所需文章已完成下载。" },
      { question: "保存后的文章在哪里？", answer: "打开 ReaderPod 的 Queue（稍后阅读队列）。如果保存时选了归档，请到 Archive 查找；记不清标题时也可以搜索书库。" },
      { question: "能在电脑 Chrome 保存，再用 iPhone 阅读吗？", answer: "可以。使用支持的 Chromium 浏览器中的 ReaderPod 扩展，或在已登录的 ReaderPod 网页版粘贴链接。两台设备使用同一个账号，等待书库同步。" },
      { question: "保存文章能跳过出版社付费墙吗？", answer: "不能。保存链接不代表取得出版方订阅权限，ReaderPod 尊重原网站的访问要求，也不保证每个网页都能完整导入。" },
    ],
    ctaHeading: "试着保存第一篇想读的文章",
    ctaBody: "在 iPhone 或 iPad 安装 ReaderPod，登录后即可使用免费的稍后阅读队列。",
    relatedPaths: ["/zh/bilingual-reading", "/zh/listen-to-articles", "/zh/pocket-alternative"],
  },
  {
    path: "/zh/rss-newsletter-reader-iphone",
    lang: "zh-Hans",
    title: "iPhone 与 iPad 如何订阅 RSS 和电子报（Newsletter）| ReaderPod",
    metaDescription: "从添加 RSS 订阅源到接收电子报，了解 iPhone 和 iPad 上如何用 ReaderPod 同时管理博客、Newsletter 和稍后阅读队列，以及免费版订阅数量、邮件转发和 Gmail 同步的使用条件。",
    eyebrow: "ReaderPod · RSS 与电子报",
    h1: "iPhone 与 iPad 如何订阅 RSS 和电子报（Newsletter）",
    lead: "每天看完邮箱又去翻技术博客，最后还要到几个稍后阅读应用里找文章？可以先把常看的来源集中到 Feeds（订阅），只把准备细读的文章放入 Queue（队列）。这篇指南从添加 RSS 地址和接收电子报开始，说明哪些功能免费、哪些需要付费，以及订阅内容不出现时应该先检查什么。",
    lastModified: "2026-12-31",
    firstPublished: "2026-12-31",
    ogType: "article",
    schemaType: "Article",
    breadcrumbs: [{ name: "首页", path: "/zh" }, { name: "RSS 和电子报", path: "/zh/rss-newsletter-reader-iphone" }],
    alternates: buildAlternates("/guides/rss-newsletter-reader-iphone", "/zh/rss-newsletter-reader-iphone"),
    bodyHtml: `<p>RSS 是网站把新文章主动提供给读者的订阅格式。Newsletter（电子报或邮件通讯）通常由作者按期发送到读者订阅的邮箱。两者都能用来追踪常读的博客和专栏，却采用不同的获取方式。若只是想免费跟踪公开 RSS，<a href="https://netnewswire.com/">NetNewsWire</a> 是支持 Mac、iPhone 和 iPad 的免费开源 RSS 阅读器，可以直接订阅博客。希望同时管理 RSS、电子报和稍后阅读队列，则可以考虑 ReaderPod，先根据所需功能选择免费版或付费方案。</p>

<h2>一、先分清三种内容的入口</h2>
<table>
  <thead><tr><th>你想读什么</th><th>该从哪里开始</th><th>在 ReaderPod 哪里找</th></tr></thead>
  <tbody>
    <tr><td>经常更新的博客、新闻站</td><td>复制出版方公开的 RSS/Atom 地址，或添加站点地址尝试发现订阅源</td><td>Feeds（订阅）</td></tr>
    <tr><td>作者发送到邮箱的 Newsletter</td><td>有 Plus 或 Pro 或符合资格的试用邮件权益时，通过个人 ReaderPod 邮箱接收或转发；Gmail 同步另行授权且须可用</td><td>Feeds（订阅）</td></tr>
    <tr><td>偶然发现的一篇长文</td><td>复制网页链接，或在系统分享菜单选择保存到 ReaderPod</td><td>Queue（队列）</td></tr>
  </tbody>
</table>
<p>例如你想追踪软件更新，可以打开<a href="https://netnewswire.blog/">NetNewsWire 官方博客</a>，复制这个公开的 RSS 订阅地址：<a href="https://netnewswire.blog/feed.xml">https://netnewswire.blog/feed.xml</a>，再粘贴到添加来源界面。这是发布方公开列出的 RSS 地址示例，订阅是否成功仍需以应用的实际反馈为准。对中文技术内容，<a href="https://www.ruanyifeng.com/blog/weekly/">科技爱好者周刊</a>是另一处公开原文目录；它并不是此处提供的 RSS 地址。优先使用网站自己提供的订阅地址；若只想看某一期，直接保存该期文章即可。</p>

<h2>二、在 iPhone 或 iPad 添加一个 RSS 订阅源</h2>
<ol>
  <li>安装 ReaderPod 并登录，打开 Feeds（订阅）。没有关注任何来源时，使用「添加订阅源」入口；已在关注列表中时，也可以通过「添加来源」进入添加界面。</li>
  <li>复制自己想关注的博客网站公开提供的 RSS 或 Atom 地址，粘贴到添加来源界面的输入框。如果手头仅有博客首页，也可以粘贴首页地址并查看是否发现可用的订阅源。</li>
  <li>核对直接输入的地址或发现的订阅源名称，选择「关注」。不要把同一来源的首页和 RSS 地址都反复添加。</li>
  <li>返回 Feeds，等来源更新和同步。首次添加时可能需要联网等待；若暂时没有文章，检查订阅地址及发布方是否提供有效内容。</li>
</ol>
<p>订阅源可能只提供标题、摘要和原文链接，不保证每一篇都能获取全文。遇到仅限订户的内容，请在发布方网站按其访问规则阅读。不要期待来源能够自动补齐付费内容，或直接订阅所有平台的公众号、私人页面。</p>

<h2>三、怎样把电子报从邮箱移到订阅列表</h2>
<p>当你的账户具备 Plus、Pro 或符合资格的独立试用邮件通讯接收权益时，可使用自己的 ReaderPod 转发地址。先进入添加来源中的「电子报」或相应的连接设置，查看账号是否已提供个人 <code>@mail.getreaderpod.app</code> 地址，使用复制 ReaderPod 邮箱的操作取出完整地址。没有地址或接收权益时，不要猜测邮箱，也不要把稿件发往别人的地址。</p>
<p>订阅新的电子报时，可以在作者允许的订阅页面填写自己的 ReaderPod 邮箱，并按发布方要求处理确认流程。已经订阅的电子报，可从原邮箱选择需要转发的邮件。有关转发内容的处理及账户权限，请查看<a href="/privacy">隐私政策</a>。仅转发你希望进入个人阅读库的通讯；账单、验证码、工作机密和其他非阅读内容应保留在自己的邮箱。</p>
<p>直接 Gmail 同步与个人邮箱转发是两种不同的方式。即使已用 Google 登录 ReaderPod，也未因此授权访问 Gmail。只有在账号具备资格、同步功能当前可用、并另外授予所需只读权限后，才可以使用直接同步。若应用提示「Gmail 同步暂不可用」，可以使用个人转发地址接收电子报，而不必为了读 Newsletter 开启 Gmail 同步。是否会出现具体电子报、需要怎样确认订阅及邮件何时抵达，还取决于发布方与邮箱服务。</p>

<h2>四、把更新列表与稍后阅读分开</h2>
<p>订阅越多，越需要分清「看过标题」和「读完文章」。可以安排早晨浏览 Feeds，先判断哪些更新与当前关注的主题有关。遇到重要的英文技术长文或专题报道，再保存到 Queue。这样晚上打开 iPad 时，看到的是你自己挑过的文章，而不是必须清空的整份订阅列表。</p>
<p>有价值的片段可以划线、记笔记，读到一半时保留阅读进度，下次再继续。没有网络的场合，请事先确认文章已下载。想保存一篇独立文章，可以看<a href="/zh/save-articles-iphone">网页文章稍后阅读指南</a>；想精读海外作者的英语通讯，可在正文中按需切换<a href="/zh/bilingual-reading">双语对照</a>。需要通勤收听时，可以查看<a href="/zh/listen-to-articles">AI 朗读的付费权益和使用方式</a>。</p>

<h2>五、免费版够用吗，什么时候需要订阅？</h2>
<table>
  <thead><tr><th>功能</th><th>Free</th><th>Plus</th><th>Pro</th></tr></thead>
  <tbody>
    <tr><td>RSS 订阅与关注来源数量上限</td><td>50</td><td>500</td><td>2,000</td></tr>
    <tr><td>个人电子报转发地址</td><td>不含</td><td>包含</td><td>包含</td></tr>
    <tr><td>直接 Gmail 同步</td><td>不含</td><td>可用时另行授权</td><td>可用时另行授权</td></tr>
    <tr><td>稍后阅读、已下载内容的离线阅读、高亮笔记</td><td>包含</td><td>包含</td><td>包含</td></tr>
  </tbody>
</table>
<p>主要关注少量公开博客时，可先使用 Free。如果常读的通讯需要邮件转发，再考虑具备相关权益的 Plus 或 Pro。订阅数量上限不同于翻译、Folio 问答和语音朗读的使用额度；翻译、Folio 和 Frontier AI 语音还可能受独立的每日与每月共享 AI 用量限制。Standard AI 语音是 Plus 和 Pro 的付费权益，符合资格的 Standard AI 语音不消耗该共享额度。符合条件的新账号登录后可享 7 天免费试用，无需绑定支付方式，试用结束不会自动扣费。试用有独立的权益和用量上限，具体邮件接收和朗读权益以账户实际显示为准；只有主动选择付费订阅后才会开始计费，实际价格和网页结账可用性以付款页面为准。</p>
<p>也可以对照其他工具：<a href="https://readwise.io/read">Readwise Reader</a> 同样支持 RSS、邮件通讯和阅读标注，<a href="https://readwise.io/pricing">官方订阅页</a>列出当前方案；<a href="https://www.getmatter.com/">Matter</a> 也可以同步 Newsletter、追踪作者并提供音频阅读。若已经使用其他阅读库，先考虑现有的标注习惯和常用设备，再决定是否迁移，不必仅为多一个订阅入口而更换应用。</p>`,
    quickAnswers: [
      { question: "免费版可以订阅多少 RSS？", answer: "ReaderPod Free 最多支持 50 个 RSS 订阅与关注来源，Plus 上限为 500，Pro 上限为 2,000。邮件通讯转发和直接 Gmail 同步不属于免费权益。" },
      { question: "需要连接 Gmail 才能接收电子报吗？", answer: "不需要。具备 Plus、Pro 或符合资格的独立试用邮件权益的账号可以使用自己的 ReaderPod 转发地址。直接 Gmail 同步需要功能当前可用及另外的只读授权；Google 登录不代表 Gmail 已授权。" },
      { question: "RSS 订阅和稍后阅读队列有什么区别？", answer: "Feeds 展示关注来源和电子报的更新；Queue 是你自己挑选保存的文章。读完标题后，可以把打算精读的内容保存到 Queue，不必把每一条订阅更新都阅读完。" },
      { question: "为什么只看到摘要，没有全文？", answer: "有些发布方在 RSS 中只提供标题、摘要和原文链接。订阅或保存不能绕过出版方的访问要求；正文未能完整导入时应回到原网站阅读。" },
      { question: "离线时可以刷新 RSS 和接收新电子报吗？", answer: "刷新来源和接收新内容需要联网。出行前可以打开已保存的文章，确认正文已经下载，再进行离线阅读。" },
    ],
    ctaHeading: "先关注几个你真正想读的来源",
    ctaBody: "在 iPhone 与 iPad 安装 ReaderPod，登录后可以从免费 RSS 和稍后阅读队列起步。",
    relatedPaths: ["/zh", "/zh/save-articles-iphone", "/zh/bilingual-reading", "/zh/listen-to-articles"],
  },
];
