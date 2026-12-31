# ReaderPod 发版后 AEO/SEO 站外分发、品牌实体建设与运维手册

- 文档版本：`v1.0`
- 适用日期：2026 年 12 月 23 日
- 公开文案参考：`.agents/product-marketing.md`（以现行产品合同、官方资料和实际可用性为准）
- 适用范围：`getreaderpod.app`（官网）、`app.getreaderpod.app`（网页版）、iPhone/iPad 应用（App Store ID `6844244508`）、Chromium 浏览器扩展的发版后冷启动分发、索引运维与 AI 搜索引擎可见度建设。

---

## 执行边界与状态记录

这是一份执行计划，不是站外工作完成清单。提交前应确认渠道当时的规则、产品能力、链接、语言及可发布材料；实际发帖、评论、投稿、目录提交、对外邮件、福利发放或任何付费推广，均需要当次明确授权。仅准备文案或建立链接清单不等于已发布；不以奖励换取评价、投票或反链。不要未经验证就以账号身份宣布新功能或替用户预约推广。

按渠道记录「计划 / 草稿 / 已授权 / 已提交待审 / 已发布（核公开具体 URL） / 被拒或无法核实」，另记录日期和证据。区分 App Store 上架、第三方收录、Google/Bing 发现及索引、AI 引用；一项状态不能证明另一项。历史 PH 和搜索数据是当时记录，不是当前状态；目录与社区的进度需要逐一核实。没有新收据时标未核实，不补造状态。

每篇内容引用最新公开套餐及条款，免费档含最多 50 个 RSS、但不含 Standard/Frontier AI 语音与 Newsletter 转发；翻译和 Folio 数量为上限，仍受每日/月度 AI 用量限制。Gmail 直接同步和全书库自助导出不作为无条件承诺。美国 App Store 基准价不等于全球或网页结账价。

---

## 1. 现状复盘与预期管理

### 1.1 历史观察与待核实基线

截至 2026 年 12 月下旬，ReaderPod 已上线 App Store（`id6844244508`）、配套网页版（`app.getreaderpod.app`）、Chromium 扩展与官网（`getreaderpod.app`）。目前两项早期信号：

- **Product Hunt 首日记录（2026 年 12 月）**：历史手册记载 27 个赞。这不是当前核验结果；实际流量、点赞、有效访问和转化需分别查收据。
- **Google Search Console 历史记录（12 月 17 日至 21 日）**：此前手册记录 7 页和 1 次点击；当前收录、曝光、点击必须以实时报表及对应时间窗为准，不能当作增长预测。

### 1.2 传统 SEO 与 AEO 的底层差异

传统搜索引擎（Google、Bing）按页面相关性与权重排序；AI 搜索引擎（ChatGPT Search、Perplexity、Google AI Overviews、Claude）把检索和推荐拆成两套机制。可以用四级可见度阶梯判断当前所处位置：

| 阶梯 | 含义 | 决定因素 | ReaderPod 当前对应工作 |
|---|---|---|---|
| **1. Retrieved（被检索）** | 引擎抓取并读懂你的页面，但未署名 | 索引覆盖、爬虫放行、静态 HTML 可解析 | 技术基建（`robots.txt`、`sitemap-index.xml`、规范跳转） |
| **2. Cited（被引用）** | AI 在回答中附上你的页面链接作为资料来源 | 页面信息密度、清晰对比表、明确数字与时效性 | 已在主站上线的首批 13 个中英文高意图页、`llms.txt`、`llms-full.txt`、JSON-LD |
| **3. Mentioned（被提及）** | AI 在正文里写出 `ReaderPod` 品牌名 | 跨站实体识别与品牌语境关联 | 官网、App Store、目录站与社区的统一实体描述 |
| **4. Recommended（被推荐）** | AI 把 ReaderPod 放进用户选型短名单 | 全网第三方共识（目录榜单、社区讨论、独立评测、真实用户口碑） | 本手册第 3 节的 4 周站外分发计划 |

还需要警惕隐藏的负面层级：**Recommended against（被建议避开）**。当用户提出具体限制条件（例如“不要需要绑卡的试用”或“支持离线 PDF 和双语对照”）时，如果全网缺少准确信息或存在过时定价，模型会把产品排除在外。

核心原则有三条：

1. **站内页面决定“能不能被引用”，站外共现决定“会不会被主动推荐”。** 主站首批 13 个中英文页面为第 1 级和第 2 级提供内容基础，实际检索和引用需另行验证；第 3 级和第 4 级必须靠第三方页面反复以一致的方式提到 ReaderPod。
2. **新兴品牌不要只写自夸型排行榜。** 在目标提示词上分别记录被引用的网址和被推荐的品牌，验证站内比较页与独立评测的实际作用，不从是否被引用推断是否被推荐。
3. **不要只看网站统计里的 AI 引荐流量。** 引荐可能不完整。将 GSC 品牌词搜索、App Store 品牌搜索和自愿填写的获知渠道与引荐分别测量，不据此假定归因比例。

### 1.3 务实的 30 / 60 / 90 天里程碑

| 阶段 | 时间窗口 | 核心目标 | 可验证信号 |
|---|---|---|---|
| **冷启动建基** | 第 1 至 30 天 | 全量收录、打通 Bing 与 Google、完成首批高信号第三方实体铺底 | 按实际站点地图核查 GSC 与 Bing 的重要规范 URL 收录（初始 17 个为发现清单，不等于已收录）；完成 5+ 目录入驻及 HN/Reddit/少数派/V2EX 首批发布 |
| **长尾曝光** | 第 31 至 60 天 | 非品牌长尾词（Pocket 替代、双语阅读、文章听书）产生持续曝光；AI 开始引用官网页面 | GSC 非品牌曝光周环比增长；20 条监测词中，Perplexity 或 ChatGPT 出现首批引用或提及 |
| **口碑与推荐** | 第 61 至 90 天 | 形成第三方共现，在细分意图（iPhone 双语精读、Pocket iOS 迁移）进入 AI 推荐短名单 | 至少 3 至 5 条核心提示词进入 Mentioned/Recommended；品牌词自然搜索量抬升 |

---

## 2. 发版后 48 小时技术运维检查清单（Ops Checklist）

本节在技术 SEO 基础设施与 13 个中英文内容页合并并部署上线后 48 小时内完成。

### 2.1 上线后 10 个核心 URL 验收表

合并部署完成后，逐项检查以下 10 组线上端点：

| # | 验证 URL | 预期状态码 | 必查内容 |
|---|---|---|---|
| 1 | `https://getreaderpod.app/robots.txt` | `200` | 包含 `User-agent: *`、`Allow: /`，显式放行 `Googlebot`、`Bingbot`、`Applebot`、`OAI-SearchBot`、`GPTBot`、`ChatGPT-User`、`ClaudeBot`、`PerplexityBot`，屏蔽 `/v1/` 和 `/admin/`，末尾带 `Sitemap: https://getreaderpod.app/sitemap-index.xml` |
| 2 | `https://getreaderpod.app/sitemap-index.xml` | `200` | 合法 XML，`Content-Type` 为 XML，指向 `https://getreaderpod.app/sitemap-0.xml`；同时验证 `https://getreaderpod.app/sitemap.xml` 返回 `301` 跳转至此地址 |
| 3 | `https://getreaderpod.app/sitemap-0.xml` | `200` | 列出全部 17 个规范页面（`/`、9 个英文新页、4 个中文新页、`/privacy`、`/terms`、`/support`），无重复条目，含 `xhtml:link` 双向 `hreflang` |
| 4 | `https://getreaderpod.app/llms.txt` | `200` | 简洁 Markdown 索引，链接核心产品页、英文指南与对比页、中文页面、`/llms-full.txt` 和 `/sitemap-index.xml` |
| 5 | `https://getreaderpod.app/llms-full.txt` | `200` | 完整产品事实文档，核对 Free（$0）/ Plus（$9.99/月、$83.99/年）/ Pro（$19.99/月、$143.99/年）、7 天免费试用、`Folio` 命名及 `id6844244508` 准确无误 |
| 6 | `https://getreaderpod.app/` | `200` | HTML `<head>` 含 `SoftwareApplication` 和 `Organization`（`sameAs` 指向 App Store）JSON-LD，以及 `en`、`zh-Hans`、`x-default` 三个 `hreflang` 标签；首页文案无损坏 |
| 7 | `https://getreaderpod.app/guides` | `200` | 英文内容枢纽页正常渲染，内链完整指向全部 8 篇英文指南/对比页及 `/zh` |
| 8 | `https://getreaderpod.app/alternatives/pocket` | `200` | `canonical` 为 `https://getreaderpod.app/alternatives/pocket`，`hreflang="zh-Hans"` 指向 `/zh/pocket-alternative`，正文无乱码与截断 |
| 9 | `https://getreaderpod.app/zh` | `200` | `<html lang="zh-Hans">`，`hreflang="en"` 指向 `https://getreaderpod.app/`，中文定价与配额表准确，链接其余 3 篇中文指南 |
| 10 | `https://www.getreaderpod.app/` 与 `http://getreaderpod.app/` | `301` / `308` | `www` 返回 `301` 跳至 `https://getreaderpod.app/`；`http` 返回 `308` 跳至 `https://`；尾部斜杠如 `/guides/` 规范跳转至 `/guides` |

> 同步抽查其余已上线的 10 个新增页面是否均返回 `200`：`/alternatives/omnivore`、`/compare/readwise-reader`、`/compare/matter`、`/bilingual-reading`、`/listen-to-articles`、`/guides/rss-newsletter-reader-iphone`、`/guides/ai-reading-assistant-folio`、`/zh/bilingual-reading`、`/zh/listen-to-articles`、`/zh/pocket-alternative`。

可执行以下只读命令快速批量验活（无副作用）：

```bash
for path in \
  /robots.txt /sitemap-index.xml /sitemap-0.xml /llms.txt /llms-full.txt \
  / /privacy /terms /support /guides /alternatives/pocket /alternatives/omnivore \
  /compare/readwise-reader /compare/matter /bilingual-reading /listen-to-articles \
  /guides/rss-newsletter-reader-iphone /guides/ai-reading-assistant-folio \
  /zh /zh/bilingual-reading /zh/listen-to-articles /zh/pocket-alternative; do
  code=$(curl -sS -o /dev/null -w "%{http_code}" "https://getreaderpod.app${path}")
  printf "%s  https://getreaderpod.app%s\n" "$code" "$path"
done

# 检查重定向与首页 JSON-LD / hreflang 注入
curl -sSI https://getreaderpod.app/sitemap.xml | grep -iE '^(http/|location:)'
curl -sSI http://getreaderpod.app/guides | grep -iE '^(http/|location:)'
curl -sSI https://www.getreaderpod.app/guides | grep -iE '^(http/|location:)'
curl -sS https://getreaderpod.app/ | grep -oE 'SoftwareApplication|hreflang="zh-Hans"|id6844244508' | sort -u
```

### 2.2 运行 AI 爬虫连通性检查脚本

使用仓库自带脚本检查 `robots.txt` 解析结果与 CDN/WAF 层真实 HTTP 响应，确认没有“robots 放行但防火墙拦截”的隐性问题：

```bash
# 1. 检测首页（robots.txt 规则 + 逐一模拟爬虫 User-Agent 探测）
node .agents/skills/ai-seo/scripts/check-ai-crawlers.mjs https://getreaderpod.app --probe

# 2. 抽检英文对比页与中文枢纽页
node .agents/skills/ai-seo/scripts/check-ai-crawlers.mjs https://getreaderpod.app --probe-url https://getreaderpod.app/alternatives/pocket
node .agents/skills/ai-seo/scripts/check-ai-crawlers.mjs https://getreaderpod.app --probe-url https://getreaderpod.app/zh

# 3. 导出 JSON 留档（便于每次发版或改动 WAF 后对比）
node .agents/skills/ai-seo/scripts/check-ai-crawlers.mjs https://getreaderpod.app --probe --json > /tmp/readerpod-ai-crawlers.json
```

结果判读要点：

- **重点放行分组 `Search Discovery`**：`OAI-SearchBot`、`PerplexityBot`、`Claude-SearchBot`、`meta-webindexer`、`Googlebot`、`Bingbot` 必须全部显示 `robots=allowed` 且 `probe=HTTP 200 (ok)`。
- **定位 CDN/WAF 拦截**：若任一爬虫出现 `FINDING: allowed in robots.txt but blocked/challenged at HTTP layer (CDN/WAF)`，检查 Cloudflare 安全设置（如 Bot Fight Mode、AI Labyrinth 或自定义 WAF 规则）是否误拦合法 AI 搜索爬虫。
- **区分本地伪装限制**：脚本使用本机 IP 发送 `Googlebot` / `Bingbot` User-Agent，Cloudflare 若校验官方反向 DNS 可能会拦截自测请求。遇到 `Googlebot` / `Bingbot` 单项报错时，以 Google Search Console 与 Bing Webmaster Tools 后台的实时测试结果为准。

### 2.3 Google Search Console（GSC）操作步骤

1. **提交站点地图**：进入 GSC 左侧 `Sitemaps`，提交 `https://getreaderpod.app/sitemap-index.xml`。等待状态变为 `Success`，核对已发现网页数是否为 17（如旧版残留 `sitemap.xml` 报错，提交新地址后保留观察即可）。
2. **手动请求索引核心页面**：在顶部“网址检查（URL Inspection）”中，分两天提交以下 10 个优先页的“请求编入索引”（避免触发每日配额上限）：
   - 第 1 天：`/`、`/guides`、`/alternatives/pocket`、`/alternatives/omnivore`、`/compare/readwise-reader`
   - 第 2 天：`/bilingual-reading`、`/listen-to-articles`、`/zh`、`/zh/pocket-alternative`、`/zh/bilingual-reading`
3. **排查现有“5 个未编入索引（Not indexed）”类别**：打开 `索引编制 -> 网页`，点击“为什么网页未编入索引”逐类处理：

| GSC 原因类别 | 常见成因 | 正确处置动作 |
|---|---|---|
| **已发现 - 尚未编入索引** | 新站抓取配额偏低，或页面缺少站内链接入口 | 确认页面已进入 `sitemap-0.xml` 并被 `/guides` 或 `/zh` 内链指向，对高意图页手动请求索引 |
| **已抓取 - 尚未编入索引** | 旧版内容偏短（例如此前约 400 字的功能页），Google 判定信息量不足 | 合并新版 900+ 字深度页后，在 URL Inspection 点击“测试线上网址”并重新请求索引 |
| **网页会自动重定向** | `http://`、`www.`、带尾部斜杠（如 `/privacy/`）或 `/sitemap.xml` | 属于预期规范化跳转，无需修复，只确认最终目标 URL 已编入索引 |
| **替代网页（有适当的规范标记）** | 带 UTM 追踪参数或重定向前的变体链接 | 检查 Google 选定的规范网址是否指向 `https://getreaderpod.app` 对应页面；一致则无需操作 |
| **重复网页，用户未选定规范网页** | 源站域名泄漏或页面缺少 `<link rel="canonical">` | 检查是否出现 `my-site-267c9698.ploy.build` 或缺 canonical，按第 2.5 节修补 |
| **软 404 / 404 / 服务器错误 (5xx)** | 历史废弃路径或上游反代超时 | 若为公开入口路径，立刻检查路由与 Worker 日志；若为废弃测试路径，保持 `404` 自然清理 |

4. **观察 Generative AI 报告**：Google 已于 2026 年 12 月 1 日在 GSC 的生成式 AI 表现报告中加入点击量与平均 CTR。站点曝光量较小时该面板可能暂不显示，属于正常情况；保持常规 Search 表现报告作为基准，待 AI Overviews 曝光积累后按页面与国家拆解。

### 2.4 Bing Webmaster Tools、IndexNow 与 Brave Search

ChatGPT Search 和 Microsoft Copilot 深度依赖 Bing 索引；Claude 搜索检索结果高度关联 Brave Search。只做 GSC 会漏掉关键 AI 入口。

1. **Bing Webmaster Tools（10 分钟完成）**：
   - 登录 [Bing Webmaster Tools](https://www.bing.com/webmasters)，直接选择 **Import from Google Search Console** 一键导入 `getreaderpod.app` 站点验证。
   - 在 `Sitemaps` 提交 `https://getreaderpod.app/sitemap-index.xml`。
   - 使用 `URL Submission` 批量提交本次上线的 13 个新页面与首页。
   - 每两周检查一次左侧 **AI Performance** 报告（2026 年 2 月上线），记录 Copilot 与 Bing AI 回答的引用次数以及 Bing 用来召回你页面的 `grounding queries`（这些查询词能直接反哺下一批专题内容选题）。
2. **接入 IndexNow（后续轻量 PR 建议）**：
   - 生成一个 32 位十六进制密钥（例如 `openssl rand -hex 16`），将纯文本密钥托管在 `https://getreaderpod.app/<key>.txt`（可作为独立轻量改动加入 `seo-meta.ts`）。
   - 每次上线新文章或更新价格、配额后，执行一次批量推送，把 Bing 与支持 IndexNow 的引擎收录周期从数周缩短到小时级：

```bash
curl -sS -X POST "https://api.indexnow.org/indexnow" \
  -H "Content-Type: application/json; charset=utf-8" \
  -d '{
    "host": "getreaderpod.app",
    "key": "<YOUR_INDEXNOW_KEY>",
    "keyLocation": "https://getreaderpod.app/<YOUR_INDEXNOW_KEY>.txt",
    "urlList": [
      "https://getreaderpod.app/",
      "https://getreaderpod.app/guides",
      "https://getreaderpod.app/alternatives/pocket",
      "https://getreaderpod.app/alternatives/omnivore",
      "https://getreaderpod.app/compare/readwise-reader",
      "https://getreaderpod.app/compare/matter",
      "https://getreaderpod.app/bilingual-reading",
      "https://getreaderpod.app/listen-to-articles",
      "https://getreaderpod.app/guides/rss-newsletter-reader-iphone",
      "https://getreaderpod.app/guides/ai-reading-assistant-folio",
      "https://getreaderpod.app/zh",
      "https://getreaderpod.app/zh/bilingual-reading",
      "https://getreaderpod.app/zh/listen-to-articles",
      "https://getreaderpod.app/zh/pocket-alternative"
    ]
  }'
```

3. **Brave Search 核查（面向 Claude）**：
   - 在 `https://search.brave.com` 搜索 `site:getreaderpod.app` 检查收录数。
   - 若核心页缺失，前往 `https://search.brave.com/submit-url` 逐条提交主页、`/guides`、`/alternatives/pocket` 与 `/zh` 触发抓取（Brave 无站长后台，后续通过网站访问日志观察 Brave 来源即可）。

### 2.5 Cloudflare `www.getreaderpod.app` DNS 配置与 Ploy 源站防重复收录

> **生产变更合规红线（依据 `AGENTS.md §3`）**：涉及生产环境 Cloudflare DNS、域名路由、SSL 或上游站点配置的修改，必须先取得 **owner 明确书面确认**，并在变更记录中写明 **Change ID** 与 **回滚方案**，禁止未经确认直接修改生产 DNS。

#### A. Cloudflare `www.getreaderpod.app` 规范跳转配置

虽然 Edge Worker 代码已支持将 `http(s)://www.getreaderpod.app/*` 以 `301` 重定向至 `https://getreaderpod.app/*`，但前提是 Cloudflare DNS 和路由已把 `www` 流量引入边缘层：

1. **变更前准备**：登记本次变更的 `Change ID`（如 `CHG-2026-12-WWW-REDIRECT`），在 Cloudflare 控制台导出当前 `getreaderpod.app` Zone DNS 文件备份。
2. **添加 DNS 记录（需 owner 确认）**：在 `getreaderpod.app` DNS 面板确认 `www` 记录存在且开启橙色云朵代理（Proxied）。若尚无 `www` 记录，添加一条 `AAAA` 记录（Name: `www`，Content: `100::`，Proxy status: `Proxied`）。
3. **绑定路由或 Redirect Rule（二选一，避免冲突）**：
   - 方案一（复用已有 Worker 逻辑）：在 Cloudflare `Workers Routes` 中将 `www.getreaderpod.app/*` 绑定至 `readerpod-edge-gateway`。
   - 方案二（边缘单规则跳转）：在 Cloudflare `Rules -> Redirect Rules` 创建静态/动态规则，匹配 `Hostname equals www.getreaderpod.app`，执行 `301` 跳转至 `concat("https://getreaderpod.app", http.request.uri.path)` 并勾选 `Preserve query string`。
4. **验收**：执行 `curl -sSI https://www.getreaderpod.app/alternatives/pocket?ref=test`，确认返回 `HTTP/2 301` 且 `location: https://getreaderpod.app/alternatives/pocket?ref=test`，无 SSL 报错、无重定向循环。
5. **回滚步骤**：若出现证书校验失败（525/526）、跳转循环或主站异常，立刻删除新增的 `www.getreaderpod.app/*` Worker 路由或停用对应 Redirect Rule，并在 DNS 面板删除或恢复备份的 `www` 记录（代理记录通常在 1 至 5 分钟内生效）。

#### B. Ploy 源站 `my-site-267c9698.ploy.build` 防重复收录

目前官网首页由 Edge Worker 反向代理自 `https://my-site-267c9698.ploy.build`。如果 Google 或 Bing 直接索引源站子域名，会造成跨域名重复内容并稀释主域名信号。按以下顺序加固：

1. **在 Ploy 后台阻断源站索引（需 owner 确认，登记 Change ID）**：检查 Ploy 项目设置是否支持关闭默认子域名的搜索引擎索引（返回 `X-Robots-Tag: noindex, nofollow` 或在源站 `robots.txt` 禁止抓取）。**重要前提**：若源站在响应头中增加 `X-Robots-Tag: noindex`，必须先确认 `infra/workers/ploy-proxy.ts` 在反代回传给 `getreaderpod.app` 时会删除上游的 `x-robots-tag` 响应头，避免把 `noindex` 透传到主域名导致首页掉出索引。
2. **严格阻断源站外泄**：所有公开页面、社媒简介、目录站、GitHub、邮件签名一律只使用 `https://getreaderpod.app`，绝不暴露 `my-site-267c9698.ploy.build`。
3. **定期巡检**：每月在 Google 和 Bing 搜索 `site:my-site-267c9698.ploy.build`。一旦发现已被收录的页面，确认源站已加 `noindex` 且主域名已稳定返回正确 `<link rel="canonical" href="https://getreaderpod.app/" />`，等待搜索引擎自然清除重复副本。

---

## 3. 4 周站外分发与品牌实体建设计划（Off-Page AEO & Backlinks）

### 3.1 执行节奏总览（每周投入 3 至 5 小时）

| 周次 | 核心目标 | 重点动作 |
|---|---|---|
| **第 1 周** | 实体铺底与高信号目录入驻 | 补齐 AlternativeTo、AppRaven、SaaSHub、ToolFinder、GitHub、Product Hunt 档案统一口径；修复官网与 App Store 事实一致 |
| **第 2 周** | 英文高信号社区与开发者口碑 | 发布 Hacker News（`Show HN`）；在 `r/iosapps`、`r/rss` 发布克制真诚的实测帖；启动第一批 iOS 通讯外联 |
| **第 3 周** | 中文渠道验证 | 发布 V2EX `/go/create` 自荐帖；投递少数派深度工作流长文；即刻与小红书启动场景化图文 |
| **第 4 周** | 深化垂直社区与首轮 AEO 复盘 | 在 `r/languagelearning`、`r/productivity` 输出方法论；跟进独立评测媒体；跑完第 1 轮 20 条 AEO 提示词基线监测 |

---

### 3.2 英文高信号渠道

英文社区对营销腔高度敏感，所有文案必须遵守两点：直说解决了什么具体问题，同时坦诚交代产品边界（仅原生 iPhone/iPad + 网页版和 Chromium 扩展，无独立原生 Android 或 macOS 版，绝不绕过付费墙）。

#### 1. Hacker News（Show HN）

[HN 官方社区规则](https://news.ycombinator.com/newsguidelines.html)禁止生成文本投稿、自动投稿及生成或 AI 编辑的评论；[Show HN 官方规则](https://news.ycombinator.com/showhn.html)要求亲自做过且可试用的项目，由作者在场交流，不适用于纯宣传落地页。

仅为作者整理可自行核对的事实和规则入口，不提供可直接发布的标题、正文、评论，不代作者写作或操作投稿：

- 作者本人判断是否有真实个人动机、亲身体验及可交流的技术内容。
- 核对产品真实可试用入口、平台、实际功能、当前限制和登录要求。需要订阅或试用资格的演示需注明适用档位，不能将付费功能说成免费。
- 定价与权限直接引用第 5 节和公开条款，作者自行决定如何表述。
- 如决定参与，由本人按规则撰写、投稿并回复。不拉票、不征集评论、不重复发帖。

#### 2. Reddit 垂直板块打法

Reddit 是待验证的社区来源。记录每次实际检索或引用，遵守各板块当前规则，不假定任何引擎优先引用。

| 板块 | 真实价值切入点 | 标题草稿 | 避坑与防删帖要点 |
|---|---|---|---|
| `r/iosapps` | 原生 iPhone/iPad 体验、免费版上限及另受 AI 用量限制、符合条件的新账号 7 天无卡免费试用；如已获准，可提供 Apple Offer Code 供自愿试用 | `I built ReaderPod, a native iPhone/iPad read-it-later app with offline PDFs, bilingual reading, and synced AI audio` | 允许自荐时按当时版规选择相应 Flair；按第 5 节和最新公开条款交代价格、限制及试用资格；如单独获批且确有有效 Offer Code，可提供给愿意试用的用户；不以好评为条件 |
| `r/rss` | 把高频 RSS/Newsletter 放在 `Feeds`，挑出值得精读的放进 `Queue`，避免未读数焦虑；支持 RSS 与付费档位的 `@mail.getreaderpod.app` 转发 | `How we separated Feeds from Queue in an iOS RSS and newsletter reader (with newsletter forwarding and offline reading)` | 该板块反感堆砌 AI 卖点；重点讲清 RSS 刷新、50/500/2,000 订阅上限和离线阅读质量，把 `Folio` 当作可选辅助功能一笔带过 |
| `r/productivity` | 把“收藏吃灰”变成通勤听完和精读完的实际流程（保存网页与 Newsletter -> Queue 连续 AI 朗读） | `Turning a 200-article backlog into a daily commute routine on iPhone (without fighting tabs)` | 先写完整工作流方法论，只在工具清单中自然列出 ReaderPod 并明确声明 `Disclosure: I built ReaderPod`，不发纯广告贴 |
| `r/languagelearning` | 用英文原版长文、外刊和技术博客做沉浸式精读：逐段双语切换、听原文或译文配同步高亮、用 Folio 解释上下文习语 | `Reading long-form English articles side by side on iPhone without breaking flow for dictionary lookups` | 严禁直接推销付费订阅；先分享 3 条实测有效的原版精读技巧，再披露开发者身份并按第 5 节说明免费版的数量上限及每日/月度 AI 用量限制 |

> **特别避坑：`r/readwise` 等竞品官方板块**。不要在 `r/readwise` 主动发推广新帖，是否允许自荐以当前版规和管理方明确规则为准。正确做法是仅在普通用户明确发帖询问“是否有适合 iOS 的替代品或支持双语阅读的工具”时，以真实开发者身份坦诚回复差异点（例如说明 Readwise Reader 在桌面端和 Android 生态更成熟，ReaderPod 更偏重原生 iPhone/iPad、段内双语对照和内置朗读）。

#### 3. 替代品目录、独立评测与 iOS 生态通讯

面向“Pocket alternative”“Omnivore alternative”等问题，将结构化替代品目录和独立科技通讯作为待验证的第三方渠道。用实际引用和推荐记录衡量价值。

- **候选目录（第 1 周核实资格与真实状态）**：
  - **AlternativeTo**：创建完整产品档案，将 ReaderPod 标记为 **Pocket**、**Omnivore**、**Instapaper**、**Readwise Reader**、**Matter** 的替代品；平台标签勾选 `iPhone`、`iPad`、`Web`、`Chrome Extension`；商业模式标注 `Freemium`。
  - **AppRaven**：面向深度 iOS 用户的应用社区，补充完整 App Store 链接（`id6844244508`）与核心功能标签，便于自然进入用户自建的“Read-it-later”“RSS Readers”合集。
  - **SaaSHub** 与 **ToolFinder**：提交完整介绍与定价，与官网 `/alternatives/pocket`、`/compare/readwise-reader` 形成双向实体共现。
  - **GitHub 与 MCP 生态目录**：若维护公开文档、示例或 MCP 接入说明，在仓库 README 顶部统一写清 `ReaderPod` 定位、官网 `https://getreaderpod.app` 与 OAuth MCP 能力，并提交到主流公开 MCP 目录清单（不假定引擎引用偏好，按实际提示词验证）。
- **iOS 独立媒体与通讯外联（第 2 至 4 周）**：
  - 优先目标：**MacStories**（Federico Viticci 与编辑团队长期关注深度 iOS 阅读、自动化与信息流工具）、**iOS Dev Weekly**（适合从独立开发者与阅读体验角度提交）、**512 Pixels**、**The Sweet Setup**（曾长期评测稍后阅读工具，Pocket 停服后存在榜单更新需求）。
  - **冷邮件投递模板（控制在 120 英文词以内）**：
    - 主题：`Tip: ReaderPod, a native iOS/iPadOS Pocket alternative with bilingual reading and synced audio`
    - 正文三段：第一段说明为什么值得关注（Pocket 退场后，把离线阅读、RSS/Newsletter、无 DRM PDF、段内双语对照、同步字幕 AI 朗读和段落问答 `Folio` 做进同一款原生 iPhone/iPad 应用）；第二段附 3 个直达链接（App Store `id6844244508`、官网 `/alternatives/pocket`、1 张高清产品截图或 30 秒无声演示动图）；第三段如已获授权并确认有有效 Offer Code，可附兑换方式；不催促回复。

---

### 3.3 中文渠道验证

围绕英文长文双语精读、通勤 AI 听文章与 Pocket 停服迁移测试真实中文需求、竞品内容与分发结果，不预设哪个渠道更容易起量。

#### 1. 少数派（sspai.com）深度长文投稿框架

少数派是候选独立发布渠道，需核实当前投稿要求和实际搜索引用表现。

- **推荐选题（优先写第 1 篇，间隔 3 周写第 2 篇）**：
  1. 《Pocket 停服之后，我如何用 iPhone 重建「英文精读 + 通勤听文章」的个人知识库》
  2. 《把 Substack、技术博客和 PDF 放进一个阅读器：iPad 英文长文双语精读工作流》
- **候选文章结构（约 2,500 至 3,500 字）**：
  1. **真实场景开篇**：展示信息过载与 Pocket 停服后的迁移痛点（浏览器开 40 个标签页、Newsletter 塞满邮箱、英文长文读到一半切词典分心）。
  2. **选型方法论与客观对比**：列出核心维度（离线正文质量、RSS/Newsletter 承接、双语对照、听文章自然度、iOS 原生体验、价格），用表格客观对比 **Readwise Reader**、**Matter**、**Instapaper** 与 **ReaderPod**，明确交代每一款适合谁、不适合谁（坦诚说明自己就是 ReaderPod 的开发者）。
  3. **实操工作流拆解（配已实际验证的截图，付费或试用功能注明档位和资格）**：从 Safari / Chromium 扩展一键存进 `Queue` -> 用 `Feeds` 承接 RSS 与 `@mail.getreaderpod.app` Newsletter 订阅 -> 地铁通勤用 AI 语音配合同步字幕听长文 -> 晚上在 iPad 打开逐段双语对照并用 `Folio` 追问背景概念 -> 高亮沉淀到 `Notebook`。
  4. **定价与免费额度透明说明**：直接列明 Free / Plus / Pro 额度，按第 5 节说明独立日月 AI 用量限制及符合条件的新账号 7 天无卡自动停试用，不藏套路。

#### 2. V2EX（`/go/create` 与 `/go/apple`）开发者自荐模板

如作者确认适合分享且符合当前站规，首贴候选节点是 `/go/create`（[分享创造](https://www.v2ex.com/go/create)，作者展示自己的作品），待有重要大版本更新时再发 `/go/apple`。

- **主题候选（由作者核实后本人撰写，不是代发成稿）**：
  - ReaderPod 的稍后阅读与双语精读工作流：离线阅读、适用档位的 AI 听文章、RSS/Newsletter 与 MCP。
- **正文骨架（300 至 450 字，直奔主题）**：
  - **为什么做**：由作者本人核实并写清真实经历、需求及开发动机。未核实就不写第一人称使用经历。
  - **现在已经做完的能力**：原生 iPhone/iPad 应用 + 网页版（`app.getreaderpod.app`）+ Chromium 扩展；`Discover / Feeds / Queue / Search` 四栏分离；逐段双语对照与适用付费档位或试用资格的译文朗读（另受用量限制）；内置段落问答助手 `Folio`；OAuth MCP 连接个人书库；个人库严格隔离，不绕过付费墙。
  - **坦诚说局限**：目前没有 Android 或 macOS 原生版。
  - **价格与免费体验**：按第 5 节与最新公开条款列出各档上限、另受每日/月度 AI 用量限制及适用资格；符合条件的新账号 7 天无卡试用，到期自动停止且不扣费。
  - **自愿试用与反馈**：如单独获批准且确有有效 Apple Offer Code，再说明数量、适用条件与官方兑换方式；欢迎真实反馈，不要求评价或分享。

#### 3. 即刻与小红书场景化切入

- **即刻（圈子：独立开发、效率工具、英语学习、RSS 爱好者）**：
  - 不发单一“上线通告”，改为每周 2 条“产品取舍 + 真实场景”短动态。
  - 选题示例：为什么对符合条件的新账号提供 7 天无卡且到期不扣费的试用；为什么把 `Feeds` 和 `Queue` 分开的设计意图；展示一段真实英文长文逐段双语 + `Folio` 解释专业术语的录屏。
- **小红书（候选图文/30 秒实拍）**：
  - 避开抽象功能清单，供作者核实并自行撰写的 4 个场景主题（不承诺收藏量）：
    1. `通勤 30 分钟：把保存的英文长文和 Newsletter 变成播客听`
    2. `用 iPhone 每天精读一篇英文外刊：不切词典的双语对照方案`
    3. Pocket 停服后的 iPad 稍后阅读与 PDF 笔记迁移主题（实际迁移体验须由作者提供）
    4. `RSS + 邮件通讯合二为一：把邮箱还给工作，把阅读还给周末`
  - 执行要点：真机屏幕实拍或干净录屏，作者本人确认实际步骤，付费功能注明套餐和试用资格，不在主图放生硬二维码，在评论区置顶提示“App Store 搜索 ReaderPod，符合条件的新账号可享 7 天无卡免费试用”。

---

## 4. AEO 提示词监测组合（Prompt Portfolio，共 20 条）

### 4.1 监测纪律与版本管理

- **组合版本**：`v1.0`（冻结期 2026-12 至 2027-03，期间不随意替换核心词，保证月度趋势可比）。
- **四平台覆盖**：`ChatGPT`（开启联网搜索）、`Perplexity`、`Google AI Overviews`（英文词用美区 IP/语言，中文词用简体中文环境）、`Claude`（开启 Web Search）。
- **对抗随机性**：AI 回答存在明显非确定性，单次运行只是偶发样本。每月固定时间（如每月 1 日）在无痕会话或关闭历史记忆下，每条词在每个平台连续运行 **3 次**（`n=3`），记录命中率（如 `2/3`），不要凭单次截图判断涨跌。
- **2 条诊断对照词（不计入 20 条主词，仅用于判断引擎漂移）**：
  - 正向必现对照：`What is ReaderPod and how much does it cost?`（检测品牌实体认知与定价准确度）
  - 负向必不现对照：`Best accounting software for European construction firms`（检测测量脚本或工具是否异常漂移）

### 4.2 12 条英文高意图监测词

| ID | 意图分类 | 买方阶段 | 提示词原文（原样复制输入） |
|---|---|---|---|
| `EN-01` | Pocket 替代 | 方案选型 | `What is the best Pocket alternative for iPhone and iPad in 2026?` |
| `EN-02` | Pocket 迁移 | 方案选型 | `Mozilla shut down Pocket. Which iOS read-it-later app supports offline reading and audio narration?` |
| `EN-03` | Omnivore 替代 | 方案选型 | `What is the best Omnivore alternative for iOS with RSS, newsletters, and highlights?` |
| `EN-04` | iOS 稍后阅读 | 方案选型 | `Best read-it-later app for iPhone and iPad that handles articles, newsletters, and DRM-free PDFs offline` |
| `EN-05` | 竞品对比 | 深度对比 | `ReaderPod vs Readwise Reader: which is better for iPhone and iPad readers?` |
| `EN-06` | 竞品对比 | 深度对比 | `ReaderPod vs Matter for iOS reading, RSS feeds, and listening to articles` |
| `EN-07` | 双语阅读 | 问题感知 | `How can I read English articles with side-by-side Chinese translation on iPhone and iPad?` |
| `EN-08` | 双语阅读 | 方案选型 | `Best bilingual reading app for iOS with paragraph-by-paragraph translation and offline support` |
| `EN-09` | 文章听书 | 问题感知 | `What iPhone app turns saved web articles and Substack newsletters into natural AI audio with synced text?` |
| `EN-10` | 文章听书 | 方案选型 | `Best iOS app to listen to long-form articles and translated articles during a commute` |
| `EN-11` | RSS/Newsletter | 方案选型 | `Best RSS and newsletter reader for iPhone that keeps newsletters out of my inbox and supports Gmail sync` |
| `EN-12` | 品牌/MCP 验证 | 信任验证 | `Does ReaderPod have a free plan, a free trial without a credit card, and MCP OAuth support?` |

### 4.3 8 条中文高意图监测词

| ID | 意图分类 | 买方阶段 | 提示词原文（原样复制输入） |
|---|---|---|---|
| `ZH-01` | Pocket 替代 | 方案选型 | `Pocket 停服后，iPhone 和 iPad 上最好用的稍后阅读替代应用有哪些？` |
| `ZH-02` | Omnivore 替代 | 方案选型 | `Omnivore 关闭之后，支持 RSS、Newsletter 和离线高亮的 iOS 阅读器推荐哪个？` |
| `ZH-03` | iOS 稍后阅读 | 方案选型 | `iPhone 和 iPad 上有什么能同时看网页长文、Newsletter 和无 DRM PDF 的离线阅读软件？` |
| `ZH-04` | 双语阅读 | 问题感知 | `在 iPhone 或 iPad 上精读英文技术博客和外刊，哪款 App 支持逐段中英双语对照和离线阅读？` |
| `ZH-05` | 双语阅读 | 深度对比 | `支持中英双语对照和文章 AI 问答的 iOS 阅读器，ReaderPod 和 Readwise Reader 怎么选？` |
| `ZH-06` | 文章听书 | 问题感知 | `有什么 iPhone App 可以把收藏的网页文章和英文 Newsletter 转成自然 AI 语音，通勤时带同步字幕听？` |
| `ZH-07` | RSS/Newsletter | 方案选型 | `不想把 Substack 和各种 Newsletter 堆在邮箱里，iOS 上有什么好用的 RSS 加邮件通讯阅读器？` |
| `ZH-08` | 品牌验证 | 信任验证 | `ReaderPod 收费标准是什么？免费版和 Plus、Pro 分别有哪些功能和限制？` |

### 4.4 可复制月度跟踪表模板（Notion / Google Sheets）

建议按月复制一个新 Sheet。下表为尚未执行的空白示例，仅说明字段和测量结构；不要当作 2027 年 1 月或任何时期的实际测量。只填写真实收据后统计提及率、推荐率与事实准确率：

```markdown
| Month | Prompt ID | Topic Cluster | Platform | Runs (n) | Mention Rate | Highest Rung | Brand Mentioned? | Citation URL (Owned / 3P) | Competitors Recommended | Sentiment | Fact Accuracy | Gap & Next Action |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| YYYY-MM | EN-01 | Pocket 替代 | ChatGPT | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 根据实测填写 |
| YYYY-MM | EN-01 | Pocket 替代 | Perplexity | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 根据实测填写 |
| YYYY-MM | EN-01 | Pocket 替代 | Google AI Overviews | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 根据实测填写 |
| YYYY-MM | EN-01 | Pocket 替代 | Claude | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 根据实测填写 |
| YYYY-MM | ZH-04 | 双语阅读 | ChatGPT | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 根据实测填写 |
| YYYY-MM | ZH-08 | 品牌验证 | Perplexity | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 待测 | 根据实测填写 |
```

字段填写规范：

- **`Highest Rung`**：只填 5 个标准值：`Recommended`（进入推荐清单）、`Mentioned`（正文提及）、`Cited`（仅作资料链接引用）、`Absent`（未出现）、`Recommended Against`（被明确排除或负面提醒）。
- **`Sentiment`**：`Positive` / `Neutral` / `Hedged`（带保留条件）/ `Negative` / `N/A`。
- **`Fact Accuracy`**：核对定价、平台支持、7 天免费试用、`Folio` 名称与配额是否准确；若出现幻觉，必须记录**模型引用了哪一页**，按第 5 节的顺序回溯源头修正。

---

## 5. App Store + 官网实体一致性核对表（防 AI 幻觉）

大模型在多个来源之间寻找事实交集。只要官网首页、App Store 简介、第三方目录或旧帖里有一处写错价格、漏掉试用规则或乱叫功能名，AI 引擎就可能拼凑出错误答案。

### 5.1 唯一事实账本（Canonical Claims Ledger）

以下 12 项为全渠道必须逐字对齐的单一真相源（来源于 `.agents/product-marketing.md`）：

| 编号 | 核对项 | 唯一标准口径 | 常见错误 / AI 幻觉雷区 |
|---|---|---|---|
| 1 | **产品名与发行商** | `ReaderPod`，发行商 `Aspectly Labs` | 拆写成 `Reader Pod`、混用旧开发代号或个人姓名 |
| 2 | **核心定位与品类** | 面向 iPhone 与 iPad 的个人阅读与知识库应用（Category: `News / Reading & Knowledge Library`） | 泛称为“笔记软件”“播客 App”或虚构桌面/安卓客户端 |
| 3 | **覆盖平台** | 原生 iPhone 与 iPad，配套 iOS Share Sheet、Chromium 浏览器扩展（Chrome/Brave/Edge/Arc）与配套网页版（`app.getreaderpod.app`） | 误称已上线 Android 或独立原生 macOS 应用；不承诺未确认的版本计划 |
| 4 | **导航与功能命名** | 四个主标签页按顺序为 `Discover`、`Feeds`、`Queue`、`Search`；次级入口为 `Notebook` 和 `Archive` | 随意改译或颠倒顺序，例如把 `Queue` 混称为 `Inbox`（`Feeds` 对应收件流） |
| 5 | **AI 阅读助手命名** | 统一命名为 `Folio` | 写成泛称 `AI chat`、`AI chatbot` 或 `ReaderPod Bot` |
| 6 | **支持界面语言** | 7 种应用语言：`en`、`zh-Hans`、`zh-Hant`、`fr`、`ja`、`es`、`ko` | 写错语言数量，或把“支持双语翻译”与“界面语言数量”混淆 |
| 7 | **Free 档位（`$0`）** | Queue、离线阅读器、高亮与笔记、原生无 DRM PDF、iOS 分享菜单与 Chromium 扩展一键保存、最多 `50` 个 RSS 订阅与关注、`5/天` MCP（OAuth）、最多 `15 篇/月` 双语翻译（按唯一文章计数）、最多 `30 次/月` Folio 问答。**明确不含**：Standard/Frontier AI 语音、Newsletter 转发或 Gmail 同步、Discover 精选推荐 | 数量是上限，仍受每日/月度 AI 用量限制；不得误称免费版含 AI 听书和 Gmail 同步 |
| 8 | **Plus 档位** | `$9.99/月` 或 `$83.99/年`（符合条件的新账号可在登录后享有独立 7 天免费试用）。包含 Free 全部功能 + 最多 `500` 个 RSS 订阅与关注、Newsletter 转发（`@mail.getreaderpod.app`），Gmail 直接同步仅在功能可用且用户另行授权时提供、Discover 精选推荐、无限次 MCP（OAuth）、最多 `150 篇/月` 双语翻译、最多 `200 次/月` Folio 问答、无限量 Standard AI 语音 | 数量是上限，仍受每日/月度 AI 用量限制；不要漏掉年付价或把 Standard 语音写成按小时计费 |
| 9 | **Pro 档位** | `$19.99/月` 或 `$143.99/年`（符合条件的新账号可在登录后享有独立 7 天免费试用）。包含 Plus 全部功能 + 最多 `2,000` 个 RSS 订阅与关注、最多 `500 篇/月` 双语翻译、最多 `600 次/月` Folio 问答、最多 `5 小时/月` Frontier AI 语音（仍受共享每日/月度 AI 用量限制，可能提前达到限制；额度用尽切换为无限量 Standard AI 语音） | 不能保证恰好 5 小时或保证翻译、Folio 用满数量上限；须说明共享用量限制和 Standard 回退 |
| 10 | **7 天免费试用口径** | 符合条件的新账号登录即享静默 `7 天` 免费试用，无需绑定支付卡，7 天后自动停止且无自动扣费；仅主动订阅 Plus 或 Pro 才会收费：iOS App Store 订阅由 Apple 计费并按 Apple 规则兑换 Offer Code；在网页结账可用的地区也可通过网站主动订阅，实际价格以付款页面为准 | 写成“需绑卡试用”或与其他常见产品的 14 天/30 天试用混淆 |
| 11 | **版权与隐私立场** | 尊重出版方版权，绝不绕过付费墙；私人书库、高亮、笔记与转发内容按账号严格隔离，不进入公开 Discover 推荐流 | 被社区误传为“去付费墙阅读器” |
| 12 | **官方标识与联系邮箱** | 官网 `https://getreaderpod.app`、网页版 `https://app.getreaderpod.app`、App Store `https://apps.apple.com/us/app/readerpod/id6844244508`（ID `6844244508`）；联系邮箱 `founder@getreaderpod.app`、`support@getreaderpod.app`、`privacy@getreaderpod.app`、`legal@getreaderpod.app` | 留有旧测试域名、Ploy 源站域名或不可用联系邮箱 |

### 5.2 跨触点巡检矩阵（上线第 1 周完成，此后每季度复核）

在以下 6 类公开触点逐项打勾；发现任一不一致，填写“差异记录”并按第 5.3 节顺序修复：

| 核对维度 | 官网首页 + 13 个 SEO 页 | `llms-full.txt` + JSON-LD + 法务页 | App Store（英文 + 简中） | GitHub / MCP 列表 | 社媒（X / 即刻 / 小红书 / LinkedIn） | 第三方目录（PH / AlternativeTo / AppRaven / SaaSHub） |
|---|---|---|---|---|---|---|
| 产品名 `ReaderPod` & `Aspectly Labs` | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| iPhone/iPad + Web + Chromium 扩展范围 | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| 4 主标签页 + `Notebook`/`Archive` | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| AI 助手统一命名 `Folio` | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Free (`$0`) 边界与不含项 | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Plus (`$9.99/月` / `$83.99/年`) 额度 | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Pro (`$19.99/月` / `$143.99/年`) 额度 | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| 7 天无卡自动停试用规则 | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| 7 种语言 & 不绕过付费墙声明 | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| 规范 URL（无 `ploy.build` 泄漏） | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |

### 5.3 发现 AI 事实幻觉时的标准修复顺序

当月度监测发现 ChatGPT、Perplexity、Google AI Overviews 或 Claude 说错价格、额度或功能时，按以下 5 步从源头向外修正：

1. **确认源头**：先用 `site:getreaderpod.app "<错误关键词>"` 搜索自有域名，并点开 AI 回答附带的引用链接，定位到底是自有页面过期还是第三方站点写错。
2. **先修自有可见页**：更新官网对应页面（如首页、`/zh`、对比页或 `/support`、`/terms`），确保价格与限制以纯文本清晰呈现，不只写在图片里。
3. **同步机器可读层**：同步更新 `llms-full.txt`、页面 JSON-LD 中的 `SoftwareApplication` `offers` 字段，并推送 IndexNow / GSC 请求重新抓取。
4. **同步 App Store 与高权重目录**：更新 App Store 商品描述、Product Hunt、AlternativeTo、SaaSHub 等外部档案；如果是第三方评测文章写错，发简短礼貌邮件请作者按最新事实更正（附上官网公开页面作证）。
5. **复测闭环**：待变更被 Google 与 Bing 重新抓取（通常 7 至 14 天）后，重跑同一条提示词 3 次，确认 `Fact Accuracy` 转为准确并在跟踪表记录关闭日期。
