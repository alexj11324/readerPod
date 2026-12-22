# ReaderPod Chrome 文章剪藏插件调研与技术架构报告

- **日期**：2026-12-22
- **调研分支 / Worktree**：`matter_extension_research`
- **关联规格与 ADR**：[`specs/007-extended-sources-and-epub/spec.md`](spec.md)（User Story 2 / FR-003）、[`contracts/extended-sources-api.yaml`](contracts/extended-sources-api.yaml)、[`ADR-0019`](../../docs/adr/ADR-0019-unified-defuddle-extraction-and-ssot.md)、[`ADR-0033`](../../docs/adr/ADR-0033-markdown-first-content-architecture.md)、[`ADR-0301`](../../docs/adr/ADR-0301-runtime-policy-and-durable-action-audit.md)、[`ADR-0307`](../../docs/adr/ADR-0307-signed-in-product-access.md)、[`ADR-0013`](../../docs/adr/ADR-0013-ploy-marketing-site-cloudflare-worker-proxy.md)
- **调研方式**：Swarm 5 路并行一手资料调研（竞品源码/Manifest/官方文档、GitHub 开源可复用项目与许可证逐一核验、Chrome MV3 与剪藏大坑、ReaderPod 内部代码库审计、2026 技术栈与测试选型）

---

## 1. 调研核心结论（Executive Summary）

1. **交互范式（学 Matter 的“零摩擦一键保存”，避开常驻浮层干扰）**：
   - 行业最佳实践正在收敛到**「点击即自动保存 + 可选补充标签/备注/归档」**（Matter、Omnivore、Karakeep、Wallabagger），并明确避免常驻选中文本弹出菜单（Matter 官方博客曾明确反对自动注入划词菜单）。
   - v1 推荐采用 **Auto-Save Toolbar Popup（打开即自动提交 `url_only`）+ 快捷键/右键触发轻量 Shadow DOM 提示条**。这样无需 `<all_urls>` 权限、不注入宿主页面、100% 覆盖受限页/PDF 标签页，同时完全兼容 Chrome / Firefox / Safari，且符合 ReaderPod Constitution Principle II（浏览器插件仅作导入入口，不做独立 Web Reader）。
2. **内容抓取策略（严格遵守 ADR-0019 / ADR-0033 单一真相源）**：
   - **默认 `url_only`**：插件只发送归一化 URL + 页面标题 + 标签/备注；由 ReaderPod 现有 Edge Gateway（`defuddle@0.19.13` + `@mozilla/readability@0.6.0`）单次抓取并产出 R2 `markdown_v1` + sidecar（Zone A）。
   - **用户显式触发 `authorized_dom`（解决已登录/付费订阅页与重度 SPA）**：和 Matter、Readwise Reader、Wallabagger 一样，仅在用户主动点击「保存当前页正文」时，通过 `activeTab` + `chrome.scripting.executeScript` 克隆当前已渲染 DOM，在客户端做轻量预处理（扁平化 Shadow DOM、提权懒加载图片、相对路径转绝对路径、去噪、DOMPurify 清洗、限制体积 ≤ 2 MB），上传到私有 **Zone C**，仍由服务端/Edge Defuddle 统一生成 `markdown_v1`。绝不在 v1 把 `defuddle/full`（763 KB raw）塞进插件造成双解析器漂移，也绝不绕过付费墙。
3. **GitHub 开源复用与许可证红线（直接复用，绝不造轮子，也不踩 CI 雷）**：
   - 本仓库 CI 供应链门禁（[`scripts/supply-chain-and-release-guard.sh`](../../scripts/supply-chain-and-release-guard.sh)）对第三方 **GPL / AGPL / SSPL / LGPL** 实行 fail-closed 拦截。
   - **可直接复用（100% 宽松许可 MIT / Apache-2.0 / BSD）**：`wxt@0.21.5`（MIT）、`@wxt-dev/browser` + `@wxt-dev/storage`（MIT，取代已于 2026-07-30 归档的 MPL-2.0 `webextension-polyfill`）、`@webext-core/messaging@4.0.2`（MIT）、`preact@11.3.0`（MIT）、`dompurify@3.5.2`（双许可选 `Apache-2.0`）；并可直接移植 `obsidianmd/obsidian-clipper`（MIT）的 Shadow DOM 扁平化与多浏览器配置、`raindropio/app`（MIT）的 SPA 软路由与元数据提取器；v2 若做网页划线，直接基于浏览器原生 **CSS Custom Highlight API（`CSS.highlights`）** + 适配 `raindropio/highlight`（MIT）和 `hypothesis/client` anchoring（BSD-2-Clause）。
   - **严禁抄代码/引入依赖（AGPL/GPL 雷区）**：`SingleFile` / `single-file-core`（AGPL-3.0）、`karakeep`（AGPL-3.0）、`omnivore`（AGPL-3.0）、`readeck/browser-extension`（GPL-3.0）、`webclipper/web-clipper`（raw LICENSE 为 GPL-2.0-or-later）、`joplin` clipper（AGPL-3.0）。
4. **认证与“连接我们的网站”（拒绝 Session Cookie，采用可撤销 `BrowserExtensionToken`）**：
   - 不要用 `@clerk/chrome-extension` 的 `syncHost` 或第三方 Cookie（触发 `cookies` + 宽泛 `host_permissions` 审核风险、Chrome 第三方 Cookie 限制、Safari 17+ Profile 空 Cookie 罐问题、无法单设备撤销）。
   - 推荐 **Web Connect Handoff**（在 `https://getreaderpod.app/connect-extension` 用现有 Clerk 登录 → 签发 60s 一次性 PKCE 交换码 → Chrome/Safari 经严格限定源的 `externally_connectable` 回传、Firefox 用极窄回调脚本 → 换取可撤销的 `rp_ext_*` `BrowserExtensionToken` 存入 `TRUSTED_CONTEXTS` 隔离的 `chrome.storage.local`），同时保留 **iOS 设置页手动复制 Token** 作为立即可用的兜底路径。
5. **仓库内部已提前定位 5 个必解缺口（开工前必须先修后端/网关）**：
   - 仓库已有 `/v1/extended/extensions/tokens` 和 `/v1/extended/extensions/imports`，但审计发现：**（1）`saved_via="browser_extension"` 缺失于 Django/iOS 枚举，会导致库列表接口 500 和旧 iOS 解码崩溃；（2）`url_only` 是死胡同空桩，永远卡在 `queued`；（3）`authorized_dom` 走了原始 BS4+markdownify 没走 Edge Defuddle；（4）Worker 网关无 CORS/`OPTIONS` 预检返回 401，且缺少限流和体积上限；（5）目前 `getreaderpod.app` 只是 Ploy 营销站，无 Web 登录/连接页，iOS 也无扩展 Token 管理界面**。

```mermaid
flowchart LR
    Tab["Chrome 活跃标签页<br/>(activeTab + scripting)"]
    Popup["WXT + Preact Popup<br/>打开即自动保存 / 补标签备注"]
    SW["MV3 Service Worker<br/>(无状态 + storage.local 队列)"]
    Connect["getreaderpod.app/connect-extension<br/>(Clerk 现有账号登录 + PKCE)"]
    Edge["Cloudflare Edge Gateway<br/>CORS / 限流 / 体积限制 / Defuddle SSOT"]
    Django["Django Ninja Backend<br/>/v1/extended/extensions/*"]
    R2A["R2 Zone A<br/>(公开 markdown_v1)"]
    R2C["R2 Zone C<br/>(private/user_id 私有 markdown_v1)"]
    iOS["ReaderPod iPhone / iPad<br/>Queue + 离线阅读 + 翻译 + TTS + Folio"]

    Tab -->|"url_only (默认)"| Popup
    Tab -->|"authorized_dom (用户显式点击)<br/>Clone + ShadowDOM + 懒图提权 + DOMPurify"| Popup
    Popup -->|"typed messaging"| SW
    Connect -.->|"externally_connectable<br/>PKCE 换取 rp_ext_* Token"| SW
    SW -->|"POST /v1/extended/extensions/imports<br/>Bearer rp_ext_* + Idempotency-Key"| Edge
    Edge --> Django
    Edge -->|"url_only 提取"| R2A
    Edge -->|"authorized_dom 私有提取<br/>(跳过 Zone A 缓存)"| R2C
    Django -->|"SyncChangeLog"| iOS
```

---

## 2. 竞品深度拆解：Matter 与同类文章收集插件是怎么做的

本节基于一手源码、`manifest.json`、Chrome Web Store / Mozilla AMO 清单与官方工程文档，对 **Matter** 及 9 款主流竞品进行了横向拆解（未在一手源中直接观测到的细节均标注 `[推断]`）。

### 2.1 产品交互形态与触发流对比

| 产品 | 主触发行为 | 界面载体 | 保存后可执行的动作 | 是否使用 Chrome `sidePanel` |
| :--- | :--- | :--- | :--- | :--- |
| **Matter** (`v4.9.1` Chrome / `v4.5.0` FF XPI) | **点击即保存**（manifest 无 `default_popup`） | 页内浮动卡片（`popover.html` / `modal.html`） | 加标签、加备注、直接归档（跳过 Queue）、进入页内阅读模式 (`Ctrl+R`) | 否 |
| **Readwise Reader** (`v0.18.4`) | **点击/快捷键 (`Alt+R`) 即保存** | 页面顶部可折叠 **Extension Bar** | 打开 Reader、显示划线数、开关自动划线、文档标签、文档备注、移动分组 (Inbox/Later/Archive) | 否 |
| **Omnivore** (`v2.10` / MV3 `v3.0`) | **点击即保存**（`action.onClicked`） | 页面右上角自动消失 **Shadow DOM Toast** (`#omnivore-extension-root`) | 编辑标签、加备注、改标题、归档、删除、在 Omnivore 打开 | 否 |
| **Obsidian Web Clipper** (`v1.8.6`) | **保存前预览确认**（支持 `quick_clip` 快捷键） | Toolbar **Popup** 或 **Side Panel** 或页内可拖拽 **iframe 侧栏** | 选模板、编辑 frontmatter 属性、AI Interpreter 变量、开关划线/阅读模式、写入 Obsidian/复制 MD | **是** |
| **Raindrop.io** (`v5.8.7`) | **Popup**（支持设置 `add_auto_save` 打开即存） | Toolbar **Popup** + **Side Panel** (`Ctrl+.`) / 独立窗口 | 选收藏夹、推荐标签、备注、星标、删除、保存所有标签页 | **是** |
| **Karakeep / Hoarder** (`v1.2.14`) | **打开 Popup 即自动保存**（`SavePage.tsx` `useEffect` 触发） | Toolbar **Popup** | 改标题、加列表、编辑标签（含后台 AI 标签实时刷新）、加备注、删除 | 否 |
| **Wallabagger** (`v1.25.3`) | **打开 Popup 即自动保存** / 静默快捷键 (`Alt+Shift+W`) | Toolbar **Popup** | 改标题、加删标签、星标、归档、删除、切换该站本地抓取白名单 | 否 |
| **Cubox** (`v7.6.1`) | 点击即保存 + 常驻划词菜单/拖拽角标 | Toolbar **Popup** + 页内浮窗 + 搜索侧边栏 | 推荐标签/封面、收藏夹、更新已有条目、AI 摘要/Ghost Highlight | 否 |
| **Instapaper** (`v3.1.2`, 仅 180 KiB) | **点击即保存** | 极简顶部确认条 | 选文件夹、标签、保存后归档、重载页内划线 | 否 |
| **SingleFile** (`v1.48.0`) | **点击即归档下载**（再点取消） | 角标进度 + 页内 Shadow DOM 信息栏/编辑器 + Side Panel | 暂停/取消、选区保存、保存前批注编辑、配置档 | **是** |

**核心产品洞见**：
- **Matter vs Readwise Reader（侵入性分水岭）**：Readwise 默认开启顶部工具条且默认**划词即高亮**（正常复制反而要按住 `Alt`/`Option`）；Matter 在官方博客明确批判了这种侵入体验，改用**右键菜单 Highlight**（或在 `Ctrl+R` 阅读模式下按 `H`），完全不污染日常网页浏览。
- **已收藏去重与角标检测的 4 种方案**：
  1. **Raindrop.io（零延迟最佳实践）**：在用户勾选可选 `tabs` 权限后，拉取轻量纯文本 URL 列表，做 URL 归一化（去 `www.`、去 `utm_*`/`ref`/`ref_src`/`source`、去 YouTube `t=`、保留 SPA `#hash`），`tabs.onUpdated` 时 $O(1)$ 本地查表显示 `✓` 角标。
  2. **Wallabagger（隐私保护最佳实践）**：向服务端查询是否已保存时，使用 **`AllowExistSafe`（URL SHA-256 哈希查询）**，绝不向服务器明文发送用户未收藏的浏览历史。
  3. **Karakeep**：TanStack Query SWR 缓存 `checkUrl`。
  4. **Readwise / Matter**：保存时服务端幂等去重——但 Readwise 存在反面教材：**未清洗 `utm_*` 等追踪参数导致同一文章重复入库**。
- **网页划线在 2026 年的代际跃迁**：
  - 传统 `<span class="highlight">` 包裹 DOM 节点会直接破坏 React/Next.js 水合与页面布局。
  - **Obsidian Web Clipper** 和 **Raindrop.io**（`raindropio/highlight`）均已全面迁移到浏览器原生 **CSS Custom Highlight API（`CSS.highlights` + `::highlight()`，Baseline 2025，Chrome 105+ / Safari 17.2+ / Firefox 140+）**——**零 DOM 变更**。且 Obsidian 使用极小的 `content-loader.ts` 仅在「本地记录存在划线的 URL」上按需加载完整划线脚本；Raindrop 则把 `*://*/*` 放进 `optional_host_permissions`，只有用户首次主动划线时才弹窗请求。

### 2.2 四种正文抓取方法深度对比

| 抓取方式 | 代表产品 | 核心机制 | 优点 | 缺点与适用边界 |
| :--- | :--- | :--- | :--- | :--- |
| **A. URL-Only 服务端抓取** | Raindrop（默认）、Wallabagger（默认）、Karakeep（默认）、Omnivore（Twitter/YouTube）、Matter 公共 API | 插件仅上报归一化 URL（+ 轻量客户端 meta），服务端异步拉取并解析 | 载荷极小、无需 `<all_urls>`、可命中公共缓存（Matter 公开约 40% 命中缓存） | **对登录态、付费订阅页、反爬站点（Cloudflare Challenge/403）和重度客户端渲染 SPA 会失败** |
| **B. 活跃标签页渲染 DOM 上传（服务端统一解析）** | **Readwise Reader（主力）**、**Matter（付费墙页）**、**Omnivore（`savePage`）**、**Wallabagger（按域名开关 `sitesToFetchLocally`）**、**Instapaper** | 用户主动点击后，Content Script 克隆已渲染 DOM、清理噪声/提权懒图/扁平化 Shadow DOM，上传 HTML 给后端统一解析 | **合法覆盖用户已登录的付费订阅内容**与 SPA；后端保持单一解析器 SSOT（完美契合 ReaderPod `ADR-0019`/`ADR-0033`） | 需控制 HTML 体积上限、做好 XSS 清洗、客户端绝对化相对 URL，且必须严格租户隔离（Zone C） |
| **C. 客户端提取 + 转 Markdown** | **Obsidian Web Clipper（主力）** | 在 Content Script 里直接运行 `flatten-shadow-dom` + `Defuddle` + `createMarkdownContent`，产出 Markdown | 离线可用、无服务端算力开销、上传体积最小 | 云同步阅读器若同时存在服务端解析，会引入**双解析器版本漂移**（违反 `ADR-0019`）；且 `defuddle/full` 体积大（763 KB raw） |
| **D. 全页单文件归档（SingleFile）** | SingleFile、Karakeep（可选客户端抓取） | 注入 `world: "MAIN"` + `all_frames: true`，把 CSS/图片/字体/Shadow DOM 内联成单个 HTML | 视觉保真度最高（网页存档级） | 动辄 5–20 MB、耗时高（Karakeep 超时设到 60s），且 `single-file-core` 是 **AGPL-3.0**（本仓库禁用） |

### 2.3 真实技术栈、权限与认证方式汇总

| 插件 | 技术栈 / 构建器 | Shadow DOM | 已发布核心权限 | 鉴权模式 | 许可证 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Matter** | Next.js 静态导出（FF `4.5.0` XPI） | `[推断]` iframe | `storage`, `activeTab`, `tabs`, `contextMenus`, `cookies`, `<all_urls>` (MV2 XPI) | Web Session Cookie（公共 API 用 `mat_*` PAT） | 闭源 |
| **Readwise** | `[推断]` React/TS (`3.22 MiB`) | `[推断]` 顶部条+高亮层 | `activeTab`, `contextMenus`, `storage`, `tabs`, `unlimitedStorage`, `<all_urls>` | `read.readwise.io` Web Session | 闭源 |
| **Obsidian Clipper** | Vanilla TS + SCSS + Defuddle + DOMPurify；Webpack 5 | 读宿主 Shadow DOM；`CSS.highlights` | `activeTab`, `clipboardWrite`, `commands`, `contextMenus`, `sidePanel`, `storage`, `scripting`, `declarativeNetRequest`, `<all_urls>` | 无鉴权（`obsidian://` URI + 剪贴板） | **MIT** |
| **Raindrop.io** | React + Redux-Saga (app) / Svelte 5 + Vite (`highlight`) | **是**（`<rdh-app>` open Shadow DOM） | `contextMenus`, `activeTab`, `scripting`, `storage`, `sidePanel`；**可选**：`tabs`, `*://*/*` | First-party Cookie（需用 `fix-safari-profile-cookies.js` + `nativeMessaging` 绕 Safari 17+ Profile Cookie 坑！） | **MIT**（前端/插件源码） |
| **Wallabagger** | Vanilla JS + Spectre.css（原生 ESM，无打包器） | 否（纯 Popup） | `storage`, `contextMenus`, `activeTab`, `scripting`；**可选**：`tabs`, `*://*/api/*` | OAuth2 Token 存 `storage.local` | **MIT** |
| **Karakeep** | React 19 + Radix + Tailwind v3 + TanStack Query + tRPC；Vite 8 + CRXJS 3 | 否（按需 `executeScript`） | `storage`, `tabs`, `contextMenus`, `activeTab`, `scripting`；**可选**：`<all_urls>` | 登录换取 API Key 或手动粘贴 API Key | **AGPL-3.0** |
| **Omnivore (MV3)** | Vanilla TS；Webpack 5 | **是**（Toast open Shadow DOM） | `activeTab`, `scripting`, `storage`, `<all_urls>` | Session Cookie + 可选 API Key | **AGPL-3.0** |
| **SingleFile (MV3)** | Vanilla JS + `single-file-core`；Rollup 4 | **是**（`content-ui.js`） | `activeTab`, `scripting`, `offscreen`, `sidePanel`, `downloads`, `declarativeNetRequest`, `<all_urls>` | 本地下载 + 可选 OAuth2 云盘 | **AGPL-3.0+** |

> **关键教训**：Raindrop.io 源码中的 `fix-safari-profile-cookies.js` 直接印证了**基于 Session Cookie 鉴权在跨浏览器时代的灾难**——Safari 17+ 非默认 Profile 会给插件分配空的临时 Cookie 罐，迫使他们写了一套 `nativeMessaging` + `cookies` + DNR 补丁。而 Karakeep 与 ReaderPod 现有的**可撤销 Bearer Token（`rp_ext_*`）**彻底免疫 Cookie 隔离与第三方 Cookie 禁用。

---

## 3. GitHub 开源项目复用清单与许可证合规矩阵

### 3.1 本仓库许可证红线（核验自 [`scripts/supply-chain-and-release-guard.sh`](../../scripts/supply-chain-and-release-guard.sh)）

- **严格禁止（CI Fail-Closed）**：任何第三方 **`GPL` / `AGPL` / `SSPL` / `LGPL`** 依赖或代码复制（即使 ReaderPod 自身根仓库是 AGPL v3，第三方 Copyleft 仍会被门禁与 Spec 007 FR-009 拦截）。
- **允许直接依赖与二开复用**：**`MIT` / `MIT-0` / `Apache-2.0` / `BSD-2-Clause` / `BSD-3-Clause` / `ISC` / `Unlicense`**。
- **双许可 `OR` 表达式**（如 DOMPurify `(MPL-2.0 OR Apache-2.0)`）：**允许**，在 ADR/清单一律显式声明选用 `Apache-2.0`。
- **独立 `MPL-2.0`**：尽量避免二开/引入；特别注意 `mozilla/webextension-polyfill`（MPL-2.0）已于 **2026-07-30 正式归档**，无需再引入。

### 3.2 五层 GitHub 开源复用总表（全部直验原始 `LICENSE` 文件）

#### Layer 1：完整开源剪藏 / 稍后阅读插件仓库

| 项目 | GitHub / 仓库 | Stars · 最近活跃 | 实测许可证 | 复用结论 | 可直接复用的具体资产 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Obsidian Web Clipper** | [`obsidianmd/obsidian-clipper`](https://github.com/obsidianmd/obsidian-clipper) | ★5,934 · `2026-11-29` (`v1.8.6`) | **MIT** | **直接参考/移植模块** | `src/utils/flatten-shadow-dom.ts`（Shadow DOM 扁平化）、`src/utils/highlighter-overlays.ts`（`CSS.highlights`）、`src/manifest.{chrome,firefox,safari}.json` 与 `xcode/` Safari 包装工程 |
| **Raindrop.io Extension** | [`raindropio/app`](https://github.com/raindropio/app) | ★1,653 · `2026-12-18` | **MIT**（`LICENSE.md`） | **直接移植模块** | `src/target/extension/getMeta/parse.js`（SPA 软路由检测 + `.at(-1)` 最新 `<meta>` + JSON-LD）、`links.js` URL 归一化规则、`captureTab.js` |
| **Linkwarden Extension** | [`linkwarden/browser-extension`](https://github.com/linkwarden/browser-extension) | ★514 · `2026-09-08` (`v1.5.4`) | **MIT** *(独立于 AGPL 服务端)* | **参考/移植** | 干净的 MV3 标签/收藏交互与 `manifest.safari.json` + `safari/` Xcode 包装 |
| **Wallabagger** | [`wallabag/wallabagger`](https://github.com/wallabag/wallabagger) | ★475 · `2026-12-05` (`v1.25.3`) | **MIT**（`COPYING.md`） | **参考/移植** | `AllowExistSafe`（哈希查重防历史泄露）、`sitesToFetchLocally`（按域名自动走客户端 DOM 抓取白名单）、Vitest + `happy-dom` 单测结构 |
| **Qiaomu Clipper** | [`joeseesun/qiaomu-clipper`](https://github.com/joeseesun/qiaomu-clipper) | ★426 · `2026-12-19` (`v1.19.6`) | **MIT** | **参考（中文场景）** | Obsidian Clipper 的活跃中文/CJK 生态 MIT 分支，适合参考微信/中文站点剪藏边界处理 |
| **MaoXian Web Clipper** | [`mika-cn/maoxian-web-clipper`](https://github.com/mika-cn/maoxian-web-clipper) | ★1,231 · `2026-08-23` | **MIT** | **参考** | 交互式 DOM 选区与资源路径解析 |
| **Karakeep / Omnivore / SingleFile / Readeck / web-clipper / Joplin** | `karakeep-app/karakeep` · `omnivore-app/omnivore` · `gildas-lormeau/SingleFile*` · `readeck/browser-extension` · `webclipper/web-clipper` · `laurent22/joplin` | ★55–★57k | **AGPL-3.0 / GPL-3.0 / GPL-2.0+** | **严禁复用代码（仅读架构思想）** | 特别预警：`webclipper/web-clipper` 在 GitHub 显示 `NOASSERTION`，但原始 `LICENSE` 实为 **GPL-2.0-or-later**；`single-file-core` 也为 **AGPL-3.0** |

#### Layer 2–5：核心依赖库（构建、清洗、抓取、划线、测试）

| 层级 | 库 / 项目 | 实测版本（2026-12） | 实测许可证 | 复用结论 | 用途与说明 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **框架/脚手架** | [`wxt-dev/wxt`](https://github.com/wxt-dev/wxt) + `@wxt-dev/browser` + `@wxt-dev/storage` | `wxt@0.21.5` · `browser@0.3.10` · `storage@1.4.0` | **MIT** | **直接 npm 依赖** | Chrome/Firefox/Safari MV3 一套代码构建、`wxt zip`、类型安全存储、替代归档的 `webextension-polyfill` |
| **通信/单测** | [`aklinker1/webext-core`](https://github.com/aklinker1/webext-core) (`@webext-core/messaging`, `fake-browser`, `isolated-element`) | `4.0.2` / `2.0.2` / `3.0.1` | **MIT** | **直接 npm 依赖** | WXT 同作者，强类型 Popup↔SW↔CS 通信与 Vitest Mock（取代 2023 年停更的 `webext-bridge`） |
| **UI 层** | `preact` + `@preact/preset-vite` + `tailwindcss` | `preact@11.3.0` · `tailwind@4.3.5` | **MIT** | **直接 npm 依赖** | 约 5 KB gz 极小体积（React 的 1/8），Tailwind v4 仅用于隔离的 Popup HTML |
| **DOM 清洗** | [`cure53/DOMPurify`](https://github.com/cure53/DOMPurify) | `dompurify@3.5.2` | **(MPL-2.0 OR Apache-2.0)** | **直接 npm 依赖（选 Apache-2.0）** | `authorized_dom` 上传前客户端 XSS 清洗（~11 KB gz） |
| **正文抽取** | [`kepano/defuddle`](https://github.com/kepano/defuddle) + [`mozilla/readability`](https://github.com/mozilla/readability) | `0.19.13` / `0.6.0` | **MIT** / **Apache-2.0** | **继续留在 Edge/服务端 SSOT** | 仓库 `infra/package.json` 已有！v1 客户端仅复用 Defuddle 的 ~40 行懒图/相对 URL 规则，不在插件端打包 763 KB `defuddle/full` |
| **v2 网页划线** | 原生 `CSS.highlights` + [`raindropio/highlight`](https://github.com/raindropio/highlight) + [`hypothesis/client`](https://github.com/hypothesis/client) (`anchoring/`) | Baseline 2025 / `2026-12` | Web 标准 / **MIT** / **BSD-2-Clause** | **v2 移植/复用** | 零 DOM 变更渲染 + `safe-css-highlights.ts`（修 Firefox 隔离世界 Bug）+ W3C `TextQuoteSelector` 模糊锚定；也可选 `@recogito/text-annotator@4.4.0`（BSD-3）或 `penciled@0.5.3`（MIT） |
| **明确跳过** | `Plasmo` (`0.90.5`), `webextension-polyfill` (`0.12.0`), `webext-bridge`, `apache/incubator-annotator`, `alienzhou/web-highlighter`, `metascraper`, `pdfjs-dist` (v1) | — | — | **不选用** | Plasmo 停更 19+ 月；`webextension-polyfill` 与 Apache Annotator 已归档；`web-highlighter` 仍改 DOM 破坏 SPA；`pdfjs-dist` 36 MB 过重（v1 直接传 PDF URL/Blob 给后端和 iOS `PDFKit`） |

### 3.3 推荐“零造轮子”复用组合配方

- **v1 MVP**：`wxt` + `@wxt-dev/browser` + `@wxt-dev/storage` + `@webext-core/messaging` + `preact` + `dompurify`（全部直接 `npm install`），再移植约 150 行 MIT 代码（Obsidian Clipper 的 `flatten-shadow-dom.ts` ~30 行 + Raindrop 的 `getMeta/parse.js` ~80 行 + Defuddle 的懒图提权与相对 URL 绝对化 ~40 行），其余解析与 `markdown_v1` 存储 **100% 复用 ReaderPod 现有 Edge Defuddle 管线**。
- **v2 进阶**：原生 `CSS.highlights` + 移植 `raindropio/highlight`（MIT）和 `hypothesis/client` anchoring（BSD-2-Clause）实现 Matter 风格的右键非侵入式网页划线。

---

## 4. Chrome MV3 与文章剪藏工程避坑清单（19 个高发大坑）

每条均按 **现象 → 根因 → 已验证解法** 给出，覆盖 MV3 运行时、内容抽取、鉴权网络、UI 与应用商店审核四大类。

### 4.1 Manifest V3 运行时与生命周期陷阱

| # | 大坑 | 现象 | 根因 | 已验证解法 |
| :--- | :--- | :--- | :--- | :--- |
| 1 | **Service Worker 30 秒休眠丢状态** | 上传队列静默丢失、重试定时器不触发、内存状态归零 | Chrome 在空闲 **30s** 后终止 SW，单事件超过 **5 分钟**强杀，卡顿 >30s 的 `fetch()` 超时；全局变量和 `setTimeout` 全清 | SW 严格无状态：重试队列持久化到 `chrome.storage.local`（10 MB），临时态放 `chrome.storage.session`；用 `chrome.alarms`（最小 30s）替代 `setTimeout`；控制单次上传 <15s |
| 2 | **异步注册监听与 `async onMessage` 通道提前关闭** | 偶发丢事件或报错 `The message port closed before a response was received` | 异步注册的事件监听在冷启动唤醒时来不及挂上；`async` 监听器返回 Promise 而非布尔 `true`，Chrome 立刻关闭 `sendResponse` | 所有 `chrome.*.addListener` 必须在 SW 顶层同步注册；`onMessage` 保持同步函数、内部跑 async IIFE 并显式 `return true;`（或直接用 `@webext-core/messaging` 封装） |
| 3 | **Service Worker 无 `DOMParser` / `window`** | 后台调用 HTML 解析报 `ReferenceError: DOMParser is not defined` | MV3 SW 无 DOM 上下文 | DOM 克隆、清理、DOMPurify 全部放在按需注入的 Content Script 中完成（天然具备活 DOM、计算样式与 `document.baseURI`）；仅在确无标签页时才考虑 `chrome.offscreen`（单实例限制） |
| 4 | **静态 `<all_urls>` 注入 vs `activeTab` 按需注入** | 安装弹窗警告「读取和更改您在所有网站上的所有数据」、商店审核拖数周、拖慢所有标签页 | 静态 `content_scripts: ["<all_urls>"]` 永久申请全网读写权限 | **v1 严格用 `activeTab` + `scripting`**（`chrome.scripting.executeScript`），零安装警告、过审极快；v2 若做被动角标或自动恢复划线，再走 `optional_permissions` / `optional_host_permissions` 按需授权 |
| 5 | **MV3 严格 CSP 与远程代码（RHC）禁令** | 商店因「Blue Argon / Remotely Hosted Code」拒审或运行报 CSP 错误 | MV3 强制 `script-src 'self'`，禁止任何远程 JS/WASM、`eval`、`new Function` 与内联脚本 | 100% JS/CSS 本地打包，CI 静态扫描产物禁止 `eval(` / `new Function(` / 远程 script URL |

### 4.2 现代网页内容捕获与解析陷阱

| # | 大坑 | 现象 | 根因 | 已验证解法 |
| :--- | :--- | :--- | :--- | :--- |
| 6 | **现代 SPA 软路由与陈旧 `<meta>`** | 在 Next.js / X / Substack / GitHub / YouTube 点击内链后剪藏，抓到上一页标题、旧 `canonical` / `og:url` 或空白骨架 | `pushState` 不刷新文档，很多 SPA 会把新 `<meta>` 追加在旧 SSR `<meta>` 后方或延迟更新 JSON-LD | 按需执行时始终以实时 `window.location.href` 为准；复用 Raindrop 技巧：比对 `performance.getEntriesByType('navigation')[0].name` 识别软路由并取**最后一个**匹配 `<meta>`（`.at(-1)`）；正文中若仅见骨架则短暂等待水合 |
| 7 | **懒加载图片、相对路径、`blob:` 与微信防盗链 `Referer`** | 保存后图片空白、1×1 占位、Medium 模糊缩略图、相对路径 404，或微信公众号图片变「此图片来自微信公众平台」 | 真实地址藏在 `data-src` / `data-actualsrc` / `data-original` / `<picture><source>` / `<noscript>` / Substack `data-attrs`；`blob:` 跨出标签页即失效；**`Referer` 是 WHATWG Fetch 禁止修改的请求头**，浏览器 JS `fetch` 无法伪造 | 克隆 DOM 后先提权 `data-src`/`data-actualsrc`/`data-original`→`src`，选最高清 `srcset`，解包 `<noscript>` 图片，去除 `filter: blur(...)` 占位图，全部 `href`/`src` 用 `new URL(val, document.baseURI).href` 绝对化；微信 `mmbiz.qpic.cn` 等防盗链图片**统一交给 Edge Worker 服务端代理/镜像补 `Referer`**，不要在插件申请全网 `declarativeNetRequest` |
| 8 | **Shadow DOM 与跨域 `<iframe>`** | 依赖 Web Components 的站点（如 MSN）抽取出空正文 | `document.cloneNode(true)` 与 `outerHTML` 不会序列化 Shadow DOM；同源策略阻止读取跨域 iframe | 移植 Obsidian Clipper 思路：遍历打开的 `el.shadowRoot`（在 Chrome Content Script 中还可用 `chrome.dom.openOrClosedShadowRoot(el)` 或 `world: "MAIN"` 标记）扁平化写入克隆体；同源 iframe 内联其 `body` |
| 9 | **特殊页面：Chrome 内置 PDF 查看器 / X 虚拟列表 / 付费墙** | 在 PDF 标签页点剪藏脚本直接报错；长 X 线程漏推文 | Chrome 内置 PDF 查看器是内部扩展页 `chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai`，即使 `<all_urls>` 也无法注入脚本；X 长线程用虚拟滚动卸载屏外推文 | 预检 `tab.url` / `.pdf` / `contentType === 'application/pdf'`，直接走 `url_only`（v2 支持抓缓存 PDF Blob 直传 Zone C PDF 管线）；YouTube / X 链接默认走服务端管线（借鉴 Omnivore `FORCE_CONTENT_FETCH_URLS`）；付费订阅页由用户显式触发 `authorized_dom` 进 Zone C |
| 10 | **超大 DOM（5–20 MB）、污染活 DOM、XSS 与 CJK 阈值** | 报 `400 RequestDataTooBig`（Django 默认 2.5 MB）或超 `sendMessage` 64 MiB 限制；破坏用户当前网页；短中文文章抽取失败 | 直接序列化 `outerHTML` 夹带几 MB `__NEXT_DATA__` JSON、内联样式、大 SVG 与 base64 图；Readability 会直接修改传入的 DOM 且不做 XSS 过滤；默认 `charThreshold: 500` 对中文偏高 | 永远先 `cloneNode(true)`；在克隆前标记 `display:none`/`visibility:hidden` 节点；删 `<script>/<style>/<template>/<iframe/form>`、大内联 `<svg>`（>8 KB）与超大 `data:` URI；强制 **≤ 2 MB UTF-8** 客户端预算 + `DOMPurify.sanitize()`；保留 `document.characterSet` 并由 Edge Defuddle 处理 CJK |

### 4.3 鉴权、网络与安全陷阱

| # | 大坑 | 现象 | 根因 | 已验证解法 |
| :--- | :--- | :--- | :--- | :--- |
| 11 | **Content Script 发跨源请求被 CORS / CORB 拦截** | 在内容脚本 `fetch('https://getreaderpod.app/v1/...')` 报 CORS/CORB，即使声明了 `host_permissions` | Chrome 85+ / MV3 规定内容脚本继承宿主网页源，受严格 CORS/CORB 约束 | **100% 后端 API 请求只能从 Background Service Worker（或 Popup）发出**，Content Script 仅负责采集并通过消息回传 |
| 12 | **Service Worker `Origin: chrome-extension://<id>` 与 `OPTIONS` 预检失败** | 带 `Authorization` + `Idempotency-Key` + JSON 的 `POST` 在预检失败或返回 401/405 | 扩展请求会携带 `Origin: chrome-extension://<id>`；若无对应 `host_permissions` 或服务端拒绝 `OPTIONS`（**当前 ReaderPod Worker 就会返回 401！**）则请求失败 | 扩展声明极窄 `host_permissions: ["https://getreaderpod.app/v1/*"]` **且** Edge Worker 显式放行指定扩展/官网源的 `OPTIONS` 与 CORS 响应头 |
| 13 | **Cookie `SameSite` 与第三方 Cookie 限制** | 复用网站登录态 Cookie 发请求静默 401，Safari Profile 失效 | `chrome-extension://` 到 `https://getreaderpod.app` 属于跨站请求，`SameSite=Lax/Strict` 不发送，第三方 Cookie 被拦截 | 彻底放弃 Cookie 鉴权，统一使用 `Authorization: Bearer rp_ext_*` 独立可撤销 Token |
| 14 | **`chrome.storage.local` 默认对内容脚本可读（安全漏洞！）** | 存放在 `chrome.storage.local` 的 Token 可能被不可信宿主页面上下文里的脚本侧录 | 与默认 `TRUSTED_CONTEXTS` 的 `storage.session` 不同，**`chrome.storage.local` 默认权限是 `TRUSTED_AND_UNTRUSTED_CONTEXTS`** | 在 SW 顶层及 `onInstalled`/`onStartup` 强制调用 `chrome.storage.local.setAccessLevel({ accessLevel: 'TRUSTED_CONTEXTS' })`，确保 Content Script 绝对读不到 Token |
| 15 | **切号串数据、`401` 死循环与重试重复入库** | 撤销 Token 后后台无限重试；断网重试产生多条重复文章 | 队列未按账号隔离、未区分鉴权错误、重试时重新生成了 `Idempotency-Key` | 按 Token 指纹隔离本地缓存，登出/切号立即清空队列；遇 `401` 立刻清 Token 并停止重试、引导重连；每次保存意图生成唯一稳定 `Idempotency-Key`（如 `ext_<uuid>`），仅对网络错误/`429`/`5xx` 退避重试 |

### 4.4 页面内 UI 与 Chrome Web Store 审核陷阱

| # | 大坑 | 现象 | 根因 | 已验证解法 |
| :--- | :--- | :--- | :--- | :--- |
| 16 | **Tailwind v4 `@property` / `:root` / `rem` 在 Shadow DOM 失效** | 注入网页的 Toast 样式丢失阴影/边框/位移，或在 `html { font-size: 62.5% }` 站点整体缩小变形；甚至 WXT 提升 `@property` 到宿主 `<head>` 会弄坏使用 Tailwind v3 的宿主网站（WXT #1955） | 浏览器规范忽略 Shadow Root 内部的 `@property`；`:root` 不匹配 `:host`；`rem` 始终参考宿主 `<html>` 字体大小 | **Tailwind v4 只用在独立的 Popup HTML 页面**；极简的页内确认 Toast 使用 `:host { all: initial; }` + 独立纯 CSS + `px` 单位（零 `@property`、零 `rem`） |
| 17 | **`z-index` 失灵与严格宿主 CSP / Trusted Types** | 页内提示条被宿主 `<dialog>.showModal()` 遮挡，或在 `x.com`、`github.com`、Google Docs 报内联 `<style>` / `innerHTML` CSP 错 | `z-index: 2147483647` 打不过浏览器 Top Layer；严格站点开启 `style-src 'nonce-...'` 和 `require-trusted-types-for 'script'` | 样式用 `new CSSStyleSheet()` + `shadowRoot.adoptedStyleSheets` 注入；严禁原始 `innerHTML` 拼接；非模态提示条使用 Top Layer `popover="manual"`；图标全用内联 SVG |
| 18 | **Chrome Web Store 审核拒审与延迟** | 因「Use of Permissions / Single Purpose / Limited Use」被拒或卡人工审核数周 | 申请 `<all_urls>` / `tabs` / `cookies` / `webNavigation` 或多余“备用权限”；隐私政策未覆盖扩展或未提供测试账号 | v1 权限严格最小化：`["activeTab", "scripting", "storage", "contextMenus", "alarms"]` + 窄 `host_permissions: ["https://getreaderpod.app/v1/*"]`；逐项写清权限用途；上线前更新 `getreaderpod.app/privacy` 涵盖插件数据处理并声明 Limited Use |
| 19 | **受限浏览器 URL 与 `file://` 未预检崩溃** | 在 `chrome://`、Chrome Web Store、Edge 内置页、`about:`、`file://` 点击保存报未捕获异常 | Chrome 硬禁止在这些源执行脚本；`file://` 默认关闭需用户手动授权 | 点击前先白名单校验 `tab.url`（仅 `http:`/`https:` 且排除 `chromewebstore.google.com` / `chrome.google.com/webstore`），在 Popup 展示友好提示而非报错 |

---

## 5. ReaderPod 仓库现状审计与必解缺口

内部审计全面核查了 `backend/apps/extended/`、`backend/apps/library/`、`infra/workers/`、`ios/` 及全部相关 ADR，确认**仓库已有插件后端骨架，但距离真实可用还有 5 个关键缺口（含 1 个会直接打挂线上库的 Showstopper 级缺陷）**。

### 5.1 已有资产盘点
- **数据库模型**：`BrowserExtensionToken` 已建表（`accounts_browser_extension_token`，[`backend/apps/extended/models.py:68-90`](../../backend/apps/extended/models.py#L68-L90)），支持 `browser in {safari, chrome, firefox}`、SHA-256 `token_hash`、软撤销 `revoked_at`，并已接入账号注销清理链路（[`backend/apps/sync/service.py:1726-1741`](../../backend/apps/sync/service.py#L1726-L1741)）与 `ADR-0307` 活跃用户校验。
- **已有 REST 接口**（挂载在 `/v1/extended`）：
  - `GET /v1/extended/extensions/tokens`、`POST /v1/extended/extensions/tokens`（签发 `rp_ext_<32B>`）、`DELETE /v1/extended/extensions/tokens/{token_id}`（走 `ClerkBearerAuth`）。
  - `POST /v1/extended/extensions/imports`（走独立 `ExtensionImportAuth`，带必需的 `Idempotency-Key` 8–128 字符，已在 [`infra/workers/product-access.ts:3-7`](../../infra/workers/product-access.ts#L3-L7) 加入 `SERVICE_WRITES` 信任边界）。
- **已有 Edge Defuddle 提取能力**：[`infra/workers/extract.ts:5835-6025`](../../infra/workers/extract.ts#L5835-L6025) 已经原生支持传入 `{ url, html, visibility_zone: "private", context: "import" }` 并自动绕过 Zone A R2 缓存——**只是扩展接口目前还没接上去**！
- **生产域名与网站现状**：
  - 生产 API 根路径为 `https://getreaderpod.app/v1`（[`ios/Config/Release.xcconfig:8`](../../ios/Config/Release.xcconfig#L8)），Clerk FAPI 域名已配好 `https://clerk.getreaderpod.app`（[`infra/wrangler.jsonc:9-10`](../../infra/wrangler.jsonc#L9-L10)）。
  - **关键事实**：`getreaderpod.app` 目前**仅是营销落地页（Ploy 代理，`ADR-0013`）+ `/privacy` `/terms` `/support` 静态法律页**，仓库内目前**没有** Web Reader、Web Dashboard、Clerk Web 登录页或 `/connect-extension` 页面；iOS 端也尚无 `/v1/extended/extensions/tokens` 的设置页（目前设置页里只有 `rp_live_*` Personal API Token）。

### 5.2 开发插件前必须先补齐的 5 个关键缺口

1. **【Showstopper】修复 `saved_via="browser_extension"` 引发的 Django 500 与 iOS 解码崩溃**：
   - [`backend/apps/extended/service.py:828`](../../backend/apps/extended/service.py#L828) 写入 `saved_via="browser_extension"`，但 [`backend/apps/library/models.py:88-93`](../../backend/apps/library/models.py#L88-L93) 的 `SavedVia`、[`backend/apps/library/api.py:75`](../../backend/apps/library/api.py#L75) 的 `SavedViaLiteral`、以及 iOS [`Models.swift:30-36`](../../ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift#L30-L36) 的 `SavedVia` 枚举**全都没有 `browser_extension`**！只要用户通过插件保存一篇文章，该用户的 `GET /v1/library/items` 就会直接 Pydantic 500，且旧版 iOS 端会 `Codable` 解码失败。
   - **修复方案**：后端与 iOS 同步补齐 `browser_extension`（且 iOS 枚举增加向后兼容未知值兜底，参考 Spec 007 FR-011 经验）；若需兼容已发版的旧 iOS 客户端，先考虑将入库值对齐或协同升级。
2. **打通真实的 `ADR-0019` + `ADR-0033` 抽取与同步链路**：
   - **`url_only` 死胡同**：当前 [`service.py:807-835`](../../backend/apps/extended/service.py#L807-L835) 只插入空标题记录并设为 `import_status="queued"`，既不建 `ImportJob` 也不触发 Edge 抓取，文章永远空内容卡死；且第 829 行还有逻辑 Bug（`url_only` 带 `dom_html` 时丢弃正文却标成 `ready`）。
   - **`authorized_dom` 绕过 Defuddle**：当前 [`service.py:787`](../../backend/apps/extended/service.py#L787) 调的是 `_extract_newsletter_blocks`（原始 BeautifulSoup + markdownify），不抽主正文（导航栏/页脚/广告全泄露）、不传 `base_url` 导致相对链接/图片全丢、丢弃作者/发布时间/语言检测、CJK 字数统计错误。
   - **其他缺失**：未设置 `queue_order`、未写 `SyncChangeLog`（iOS 增量同步感知不到！）、未检查 `evaluate_extraction_policy`、重存同 URL 时未合并新 `tags`/`note`、未校验 `authorized_dom` 缺少 `dom_html`。
   - **修复方案**：在 Edge Worker 拦截 `/v1/extended/extensions/imports`（复用 `handleLibraryImportWithEdgeSSOT` 与 `extract.ts` 的 `Defuddle + Readability + markdown_v1`，对 `authorized_dom` 传 `html: dom_html, visibility_zone: "private"` 绕过 Zone A 缓存），后端补齐 `queue_order`、`SyncChangeLog`、`Cache-Control: private, no-store` 与 2 MB 体积校验。
3. **Edge Gateway 安全加固与 CORS**：
   - 当前零 `Access-Control-Allow-*` 与 `OPTIONS` 处理，且 `isSignedProductRoute("OPTIONS", "/v1/extended/extensions/imports")` 返回 `true`，导致任意预检直接 `401`。
   - 需在 `isSignedProductRoute` 前增加白名单源（`chrome-extension://`、`https://getreaderpod.app`）的 `OPTIONS` 与 CORS 处理；为 `/v1/extended/extensions/*` 接入 `checkEdgeRateLimit` 限流桶与 `readBoundedBytes` 体积限制（防大包 OOM）。
4. **配对登录路径（Web Connect 页 & iOS Token 管理页）**：
   - 注意 **`ADR-0307` 约束**：当前规定新用户建档只能通过 iOS 原生初始化（`POST /v1/users/session/initialize`），Django 普通路由为只读，未在 iOS 登录过的新账号调 `POST /v1/extended/extensions/tokens` 会返回 `401 sign_in_required`。
   - 需要决定：Web Connect 页（`getreaderpod.app/connect-extension`）是否仅面向**已有 ReaderPod 账号**（未建档用户提示先在 iOS App 登录），以及是否同步在 iOS「设置 → 连接」中补上浏览器插件 Token 管理与撤销界面。
5. **治理与法务测试对齐**：
   - 修正 [`specs/007-extended-sources-and-epub/contracts/extended-sources-api.yaml`](contracts/extended-sources-api.yaml) 路径漂移（文档写 `/extensions/*`，线上是 `/v1/extended/extensions/*`）。
   - 编写专门的 Phase 0 架构与依赖许可证 ADR（`docs/adr/`）。
   - 注意 [`infra/workers/__tests__/legal-pages.test.mjs:53-55,94-98`](../../infra/workers/__tests__/legal-pages.test.mjs#L53-L55) 明确断言 `/extension` 为 `null` 且公开页面不得宣传未上线的浏览器扩展；需在插件正式发布前同步更新隐私政策与该回归测试。

---

## 6. 推荐技术方案与工程落地蓝图（2026 最佳实践）

### 6.1 扩展框架选型对比（2026-12 实测）

| 维度 | **WXT (`0.21.5`) — 推荐** | CRXJS (`@crxjs/vite-plugin@3.0.0`) | Plasmo (`0.90.5`) | 原生 Vite + TS |
| :--- | :--- | :--- | :--- | :--- |
| **维护活跃度** | **极高**（2026 年发 20 版，最近提交 `2026-12-21`，★10.9k） | 2025 险些归档后复活（`3.0.0` 于 `2026-09` 发布，★4.2k） | **停滞**（最后提交 `2025-05-17`，锁死旧 Parcel，★13.4k） | Vite 活跃，但全部扩展胶水手写 |
| **跨浏览器（Chrome/FF/Safari）** | **最佳**：一套源码输出三端 MV3 + `wxt zip`（含 Firefox 源码包）+ Safari Xcode 转换 | Chrome 为主，**无 Safari 管线** | 维护停滞，新特性跟不上 | 全手写 |
| **测试生态** | 内置 `wxt/testing` + `WxtVitest` + `@webext-core/fake-browser` | 需自配 | 需自配 | 需自配 |
| **许可证** | **MIT** | MIT | MIT | MIT |

### 6.2 推荐技术栈总览

- **目录位置**：`extensions/readerpod-clipper/`（对应 [`plan.md`](plan.md#L62-L67) 规划的 `extensions/` 顶层目录，单一 WXT 工程输出 `chrome-mv3`、`firefox-mv3`、`safari-mv3`）
- **核心依赖（100% 宽松许可）**：
  - 构建与扩展 API：`wxt@0.21.5` (MIT)、`@wxt-dev/browser` (MIT)、`@wxt-dev/storage` (MIT)、`@webext-core/messaging@4.0.2` (MIT)
  - UI：`preact@11.3.0` (MIT) + `@preact/preset-vite` (MIT) + `tailwindcss@4` (MIT，**仅用于 Popup HTML**)；页内按需确认 Toast 使用纯 scoped CSS + `px`
  - 清洗与捕获：`dompurify@3.5.2`（选 **Apache-2.0**）+ 移植约 150 行 MIT DOM 预处理工具（Shadow DOM 扁平化 + SPA 元数据 + 懒图提权与相对 URL 绝对化）
- **最小权限清单（v1）**：
  - `permissions`: `["activeTab", "scripting", "storage", "contextMenus", "alarms"]`
  - `host_permissions`: `["https://getreaderpod.app/v1/*"]`
  - `externally_connectable`: `{ "matches": ["https://getreaderpod.app/connect-extension*"] }`（仅 Chrome/Safari 构建输出）
  - **坚决不申请**：`<all_urls>`、`tabs`、`cookies`、`webNavigation`、`sidePanel`
- **认证流程（Web Connect Handoff + 手动 Token 兜底）**：
  1. 插件生成随机 `state` + PKCE `code_verifier`/`code_challenge`（存入 `chrome.storage.session`，5 分钟过期），打开 `https://getreaderpod.app/connect-extension?browser=chrome&state=...&code_challenge=...`。
  2. 用户在 `getreaderpod.app` 用现有 Clerk 账号登录，后端校验现有账号后签发 60 秒一次性 `code`（原始 `rp_ext_*` 绝不进 URL 或 DOM）。
  3. 页面通过 `chrome.runtime.sendMessage(EXT_ID, { type: "READERPOD_CONNECT_CODE", state, code })` 传回插件 SW；SW 严格校验 `sender.origin === "https://getreaderpod.app"` 和 `state` 后，带 `code_verifier` 向后端换取长期可撤销 `BrowserExtensionToken` (`rp_ext_*`)，存入已锁定 `TRUSTED_CONTEXTS` 的 `chrome.storage.local`。
  4. 同步提供「从 iOS 设置页粘贴 Token」的零依赖兜底入口。
- **测试与 CI 门禁**：
  - **单元测试**：`vitest@5.1.2` + `WxtVitest` + `@webext-core/fake-browser@2.0.2` + `happy-dom`（覆盖 URL 归一化、SPA 元数据提取、懒图提权、DOMPurify XSS 清洗、体积截断、离线队列与 `401` 清理）。
  - **真实浏览器 MV3 E2E**：`@playwright/test@1.66.1` `launchPersistentContext` — **特别避坑：Chrome 137/142 品牌版已移除 `--load-extension`，CI 必须使用 Playwright 内置 `channel: 'chromium'`**，针对本地测试站点验证点击自动保存、幂等重复 `200`、SW 休眠重启恢复、`authorized_dom` 抓取与 `401` 失效重连。
  - **Manifest & 合规静态门禁**：自动校验产物为 MV3、无禁止权限、无 `eval`/`new Function`/远程脚本、Gzip 总包 < 150 KB、SPDX 许可证全为允许列表。

### 6.3 建议分期路线

- **Phase 0（前置治理与契约对齐）**：补齐 Chrome 插件架构与依赖许可证 ADR、修正 Spec 007 OpenAPI 路径、确认产品边界。
- **Phase 1（后端 & Edge Gateway 补齐）**：修复 `saved_via="browser_extension"` 跨端兼容；将 `/v1/extended/extensions/imports` 接入真实 Edge Defuddle `markdown_v1` 管线（`url_only` 进 Zone A，`authorized_dom` 进 Zone C 绕过公共缓存）；补齐 `queue_order`、`SyncChangeLog`、CORS/`OPTIONS`、限流与 2 MB 体积上限。
- **Phase 2（认证配对）**：实现 `getreaderpod.app/connect-extension` Clerk 登录 + PKCE 一次性换码端点，并在 iOS 设置页补齐浏览器插件 Token 查看与撤销（或分 PR 先上手动 Token 再上 Web 一键连接）。
- **Phase 3（Chrome 插件 v1 MVP 开发与 E2E 验证）**：基于 WXT + Preact 搭建 `extensions/readerpod-clipper/`，实现一键自动保存 Popup、标签/备注/归档、显式「保存当前页正文 (`authorized_dom`)」、右键菜单、快捷键 + 轻量 Toast、离线队列重试、全套单测与 Playwright Chromium E2E。
- **Phase 4（v2 能力按需演进）**：可选 `tabs` 权限的隐私哈希“已收藏”角标；可选全网权限的 Matter 风格右键 + `CSS.highlights` 网页划线；PDF Blob 直传；按域名自动 `authorized_dom` 白名单；Firefox & Safari Web Extension 发布。

---

## 7. 进入开发前需要确认的 4 个关键决策

1. **「发布到我们的网站上」的具体范围**：
   - ReaderPod 当前架构（Constitution Principle II / Spec 007 FR-003）定义浏览器插件**仅作导入入口**，保存到云端 `Queue` 后同步到 **iPhone / iPad 原生 App** 阅读（目前 `getreaderpod.app` 只有营销站，没有 Web 阅读器）。
   - **请确认**：我们是保持**「保存到 ReaderPod 云端 Queue → 同步至 iOS/iPadOS 阅读」**（+ 仅在官网加一个极简 `/connect-extension` 授权连接页），还是你也打算新做一个能直接在网页浏览/管理已收集文章的 **Web 端页面**？
2. **v1 是否包含“网页内直接划线（Web Highlighting）”**：
   - **推荐（方案 A）**：v1 先做极致打磨的**一键保存 + 标签/备注/归档 + 付费页/登录页 `authorized_dom` 正文抓取**（零 `<all_urls>` 权限，体验快、审核极快）；v2 再用原生 `CSS.highlights` + `optional_host_permissions` 上 Matter 风格右键划线。
   - 还是希望 v1 就把网页划线一起做进去？
3. **v1 登录配对方式**：
   - **推荐（方案 A）**：同时支持 **Web 一键连接**（`getreaderpod.app/connect-extension` Clerk 登录自动回传 `rp_ext_*`）+ **手动 Token 兜底**（并在 iOS 设置里加上管理/撤销）。注：按现行 `ADR-0307`，Web 连接仅允许已有 iOS 账号登录，是否维持这一限制？
   - 或者 **方案 B**：v1 第一步先在本地/测试阶段用手动粘贴 Token 跑通全链路，第二步再补 Web 连接页？
4. **目标交付范围**：
   - 本轮是先只交付 **Chrome MV3 插件 + 对应的后端/Edge Gateway 修复**，还是顺带直接跑通 **Firefox / Safari** 构建目标和 **iOS 设置页 Token 管理**？

---

## 8. 一手参考来源汇总

- **竞品官方与源码**：
  - Matter：Chrome Web Store (`v4.9.1`), Firefox XPI (`matter-4.5.0.xpi`), [new-matter-browser-extension](https://www.getmatter.com/updates/new-matter-browser-extension), [matter-highlight-the-open-web](https://www.getmatter.com/updates/matter-highlight-the-open-web), [how-matter-approaches-parsing](https://www.getmatter.com/how-matter-approaches-parsing), [docs.getmatter.com/api/items/create.md](https://docs.getmatter.com/api/items/create.md)
  - Readwise Reader：Chrome Web Store (`v0.18.4`), [docs.readwise.io/llms.txt](https://docs.readwise.io/llms.txt)
  - Obsidian Web Clipper (`MIT`, `v1.8.6`)：[obsidianmd/obsidian-clipper](https://github.com/obsidianmd/obsidian-clipper)
  - Raindrop.io (`MIT`)：[raindropio/app](https://github.com/raindropio/app), [raindropio/highlight](https://github.com/raindropio/highlight), [raindropio/help](https://github.com/raindropio/help)
  - Wallabagger (`MIT`, `v1.25.3`)：[wallabag/wallabagger](https://github.com/wallabag/wallabagger)
  - Linkwarden Extension (`MIT`, `v1.5.4`)：[linkwarden/browser-extension](https://github.com/linkwarden/browser-extension)
  - Qiaomu Clipper (`MIT`, `v1.19.6`)：[joeseesun/qiaomu-clipper](https://github.com/joeseesun/qiaomu-clipper)
  - 仅作架构参考（AGPL/GPL 不可复制代码）：[omnivore-app/omnivore](https://github.com/omnivore-app/omnivore), [karakeep-app/karakeep](https://github.com/karakeep-app/karakeep), [gildas-lormeau/SingleFile](https://github.com/gildas-lormeau/SingleFile), [gildas-lormeau/SingleFile-MV3](https://github.com/gildas-lormeau/SingleFile-MV3), [readeck/browser-extension](https://codeberg.org/readeck/browser-extension), [webclipper/web-clipper](https://github.com/webclipper/web-clipper)
- **开源核心库与规范**：
  - [wxt-dev/wxt](https://github.com/wxt-dev/wxt) (`0.21.5`, Issue #1955), [aklinker1/webext-core](https://github.com/aklinker1/webext-core), [kepano/defuddle](https://github.com/kepano/defuddle) (`0.19.13`), [mozilla/readability](https://github.com/mozilla/readability) (`0.6.0`, #299, #926), [cure53/DOMPurify](https://github.com/cure53/DOMPurify) (`3.5.2`), [hypothesis/client](https://github.com/hypothesis/client) (`src/annotator/anchoring/`), [recogito/text-annotator-js](https://github.com/recogito/text-annotator-js), [marcellosso/penciled](https://github.com/marcellosso/penciled), [mozilla/webextension-polyfill](https://github.com/mozilla/webextension-polyfill) (archived 2026-07-30)
- **Chrome MV3 / Web 标准 / 测试官方文档**：
  - Chrome for Developers：[Service Worker Lifecycle](https://developer.chrome.com/docs/extensions/develop/concepts/service-workers/lifecycle), [activeTab](https://developer.chrome.com/docs/extensions/develop/concepts/activeTab), [chrome.scripting](https://developer.chrome.com/docs/extensions/reference/api/scripting), [chrome.storage (`setAccessLevel`)](https://developer.chrome.com/docs/extensions/reference/api/storage), [chrome.alarms](https://developer.chrome.com/docs/extensions/reference/api/alarms), [chrome.offscreen](https://developer.chrome.com/docs/extensions/reference/api/offscreen), [chrome.dom](https://developer.chrome.com/docs/extensions/reference/api/dom), [Network Requests](https://developer.chrome.com/docs/extensions/develop/concepts/network-requests), [MV3 CSP](https://developer.chrome.com/docs/extensions/reference/manifest/content-security-policy), [CWS Program Policies](https://developer.chrome.com/docs/webstore/program-policies/policies), [CWS Limited Use FAQ](https://developer.chrome.com/docs/webstore/program-policies/user-data-faq)
  - Tailwind v4 Shadow DOM Issues：[tailwindcss#15005](https://github.com/tailwindlabs/tailwindcss/issues/15005), [#15799](https://github.com/tailwindlabs/tailwindcss/issues/15799), [#16025](https://github.com/tailwindlabs/tailwindcss/issues/16025)
  - [MDN CSS Custom Highlight API](https://developer.mozilla.org/en-US/docs/Web/API/CSS_Custom_Highlight_API), [WHATWG Fetch Forbidden Request Headers](https://fetch.spec.whatwg.org/#forbidden-request-header), [Playwright Chrome Extensions Docs](https://playwright.dev/docs/chrome-extensions)
- **ReaderPod 仓库内部证据**：
  - `backend/apps/extended/{api.py,models.py,service.py,tests/test_extended.py}`
  - `backend/apps/library/{api.py,models.py,storage.py,import_processing.py}`
  - `backend/apps/accounts/auth.py`、`backend/apps/sync/service.py`
  - `infra/workers/{index.ts,extract.ts,product-access.ts,ploy-proxy.ts,legal-pages.ts,integrations.ts,__tests__/legal-pages.test.mjs}`
  - `infra/wrangler.jsonc`、`ios/Config/Release.xcconfig`、`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift`
  - `scripts/supply-chain-and-release-guard.sh`、`docs/governance/native-first-oss-inventory.md`


---

## 9. Phase 1.5 深度核验、Web 端交互分析与最终锁定架构决策（2026-12-22）

在第一轮调研基础上，团队针对 Owner 提出的四个关键问题开展了 Phase 1.5 专项核验（一手源码抓包 + Mobbin 实测界面拆解 + 仓库双划线表深度审计 + Cloudflare Workers Static Assets / OAuth 2.0 PKCE 架构设计），所有结论与最终锁定决策记录如下，并已转化为正式规格 [`specs/010-web-app-and-chromium-extension/`](../010-web-app-and-chromium-extension/spec.md)。

### 9.1 Matter `v4.9.1` 开放网页直接划线一手实证

经核验 Matter 官方发布公告（[`matter-highlight-the-open-web`](https://www.getmatter.com/updates/matter-highlight-the-open-web)，2022-11-04；[`web-highlighter`](https://www.getmatter.com/updates/web-highlighter)，2022-02-10）及当前线上同版本 MV3 安装包（`v4.9.1`，2026-11 发布），确认 **Matter 浏览器插件确实具备“开放网页直接划线”能力**，但具备两个极易让用户误以为不存在的 UX 设计细节：

1. **刻意零侵入触发**：
   - 不在正常划词时弹出浮动工具条（官方明文反对传统划线插件干扰普通文本复制）；Chrome Web Store 列表也仅笼统提及“Fluid highlighting”。
   - 开放网页触发方式为**选中文本 → 右键菜单 `Highlight`**（`contextMenus` ID `HIGHLIGHT_TEXT`，contexts `["selection"]`，另配 `SHARE_QUOTE`）；无独立开放网页快捷键（阅读模式 `Ctrl+R` 内才支持按 `H` 划线）。
2. **渲染、备注与删除**：
   - 将选中 `Range` 包裹为 `<mark data-annotation-id="..." data-open-web-highlight>`（浅暖黄 `#fff8c6`；当附带笔记时加上 `[data-annotation-has-note="true"]` 与 `2.5px #ffd02a` 底部下划线）并 `POST /annotations/`。
   - 点击页面上已存在的 `<mark>` 会触发 `MATTER:MARK_CLICK`，打开锚定于划线处的浮层（`popover.html`），支持**添加/编辑笔记**或**删除划线**（`DELETE /annotations/:id/` 并还原 DOM）。
3. **关键局限（ReaderPod 超越点）**：
   - Matter `v4.9.1` 仅把开放网页划线缓存在 `chrome.storage.session` 供当前会话编辑/删除，**刷新或再次访问同一网页时不会自动恢复历史划线**（划线仅持久保存在 Matter App / Web 端）。
   - 同时，Matter 使用 `<mark>` 变更宿主 DOM，容易在 React/Next.js 水合站点引发冲突。ReaderPod 采用 **Matter 的非侵入触发哲学**（默认右键 + `Alt+Shift+H` + 可选单标签页 Highlighter Mode）叠加 **Readwise / Raindrop 的零 DOM 变更 `CSS.highlights` + W3C `TextQuoteSelector` 模糊锚定 + 可选权限回访恢复与双向同步**。

### 9.2 ReaderPod 原创视觉体系与多源 Web 交互融合（明确避免单一竞品 Trade Dress）

在完成竞品功能验证后，基于法务与品牌原创性审视，**明确禁止**照搬任何单一竞品的界面结构或视觉商业外观（例如禁止复刻 Matter 的 224px 左侧栏 + 680px 居中栏 + 320px 右抽屉 + 暗色 3 键浮条配色布局）。ReaderPod Web App 与浏览器插件的全部视觉、设计令牌与交互文案必须遵循以下**原创基线**：

1. **视觉与文案源自 ReaderPod 自身 iOS / Figma 设计体系**：
   - 直接继承 [`DesignTokens.swift`](../../ios/Apps/ReaderPodApp/SharedUI/DesignTokens.swift)、`ReaderPodPalette`（浅色分组画布 `#F3F3F5` / 卡片 `#FFFFFF` `rounded-2xl` / 深色画布 `#0B0B0D` / 卡片 `#1C1C1E` / `readableLink` 链接蓝 `#0052AD` & `#6BB8FF`）、`QueueListView`（`Unread | Read` 分段、行元数据与空/加载/离线/错误状态）、`LibrarySearchView`（无查询时展示全宽分组目录：`Collections` / `Sources` / `Formats` / `Tags`）、`NotebookView`（**文章笔记置顶优先**、含纯文章笔记条目、明确空状态文案）与 `TextKit2SelectionMenuBuilder`（`ADR-0047` 四色高亮 `Yellow`/`Blue`/`Green`/`Pink` + 独立实线下划线 + 带笔记点状下划线 `text-decoration-style: dotted` 三态语义分离）。
2. **融合多元非 Matter Web 交互范式**：
   - **Pocket**：56px 粘性顶部导航栏（`Discover` / `Feeds` / `Queue` / `Search` + `+ Save URL` + 主题 + 账号）与页内快捷链接保存条。
   - **Craft**：分组浅灰/深黑画布上托起圆角编辑纸张卡片（`max-w-[740px]` `rounded-2xl`）。
   - **Substack**：阅读器顶部粘性工具栏与滚动进度条（替代任何左缘竖向悬浮轨）。
   - **Superhuman Docs**：自适应多色选区浮条（4 色圆点 + 下划线切换 + 笔记 + 复制）。
   - **Notion**：克制可关闭提示条与整洁卡片化 `Notebook` 面板（桌面 `>= 1100px` 停靠圆角卡片 / 窄屏抽屉）。
3. **100% 浏览器中立文案（Browser-Neutral Copy）**：
   - 因本轮同时支持 Chrome、Brave、Edge、Arc，所有用户可见文案与默认 OAuth 客户端标签统一采用 **`"Save from your browser"`**、**`"ReaderPod Browser Extension"`** 与 **`"your browser extension"`**，严禁在 UI 中硬编码 Chrome 专属字样（仅线缆 `browser: "chrome"` 枚举保持后端向后兼容）。

### 9.3 仓库内部双划线表（Dual-Highlight-Table）统一审计结论

Phase 1.5 代码审计发现 ReaderPod 存在**两张互不同步的后端划线表 + 一套更先进的本地 iOS GRDB 表**：

1. **后端表 A — `library_annotation`（`backend/apps/audio/models.py:12-104`，`audio.Highlight` + `audio.AnnotationNote`）**：服务 `/v1/reader-audio/library/items/{item_id}/annotations`、`/v1/reader-audio/notebook/annotations` 以及 Edge MCP，但原先**未写 `SyncChangeLog`**、强校验 `LOCATOR_ANY_RE`（无法承接未解析的开放网页划线），且缺失 `ADR-0047` 字段。
2. **后端表 B — `sync_highlight`（`backend/apps/sync/models.py:79-133`，`sync.Highlight` + `sync.Note`）**：仅挂在批量 `/v1/sync/push` 下，无 REST CRUD，对 `/v1/reader-audio/*` 和 MCP 不可见，且 `SyncCursor.Platform` 仅允许 `ios | ipados`（拒绝 `web`）。
3. **iOS 本地 GRDB 表 — `highlights`（`v8_notebook_highlights`，`ADR-0047`）**：已具备完整的精确 UTF-16 + `prefix_context` / `suffix_context` + `track` + `presentation_style` fail-closed 锚定模型。
4. **统一方案（Expand-Contract，单一真相源）**：
   - 以 **`library_annotation`（`audio.Highlight`）作为跨端唯一权威划线表**，通过向后兼容迁移新增 `prefix_context`、`suffix_context`、`track`、`presentation_style`、`source_context` (`reader | web`)、`web_selector_json`（W3C `TextQuoteSelector` + `TextPositionSelector` + `page_url`），并仅在 `source_context == "web"` 且暂未唯一匹配到 `markdown_v1` 块时允许 `start_locator_id` / `end_locator_id` 为空串。
   - 复用 Django 已有的 `verify_text_quote_selector`（`backend/apps/extraction/markdown_content.py:91-189`）在开放网页划线入库时自动投影到 `blk_v1_*` + UTF-16 偏移（失败则 fail-closed 保留在 Notebook，绝不扩充为整段）。
   - 在 `audio.Highlight` 的增删改以及扩展导入保存 / `PATCH /v1/extended/extensions/items/{item_id}` 时统一写入 `SyncChangeLog`，并将 `"web"` 加入 `SyncCursor.Platform` / `PlatformLiteral`，实现 Extension ↔ Web Reader ↔ iOS/iPadOS 双向同步。

### 9.4 Issue `#961` 认证准入、Pure OAuth 2.0 + PKCE (`S256`) 与三环境严格隔离决策

1. **三环境严格隔离矩阵（零通配符、零跨环境绑定）**：
   - **Production**：Web Worker `readerpod-web`（`web/wrangler.jsonc`，`https://app.getreaderpod.app`）经 Service Binding `API_GATEWAY` 代理至 `readerpod-edge-gateway`（`https://getreaderpod.app/v1`）；插件构建 `npm run build`（`.output/chrome-mv3/`，名称 `"ReaderPod"`）；Django 与 Edge 仅放行精确生产回调/源（`app.getreaderpod.app` / `getreaderpod.app`），**严格拒绝** Staging 与任何 `*.workers.dev`。
   - **Staging**：独立 Web Worker `readerpod-web-staging`（`web/wrangler.staging.jsonc`，`https://readerpod-web-staging.orvilo-preview.workers.dev`）经 Service Binding 代理至 `readerpod-staging`（`https://readerpod-staging.orvilo-preview.workers.dev/v1`）；独立插件构建 `WXT_STAGING_MODE=1` -> `npm run build:staging`（`.output/chrome-mv3-staging/`，名称 `"ReaderPod Staging"`）；Django（`READERPOD_ENVIRONMENT=staging`）与 Edge 仅放行精确 Staging 回调/源（`readerpod-web-staging.orvilo-preview.workers.dev` + 可选非通配精确 HTTPS `READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS`），**严格拒绝**生产源与任何 `*.workers.dev` 通配。
   - **Local Dev / E2E Test Only**：`http://localhost:*` / `http://127.0.0.1:*` 仅在 `settings.DEBUG=True` / `WXT_TEST_MODE=1` / `import.meta.env.DEV` 启用，绝不进入生产或 Staging 产物。
   - 两个环境均配置 `run_worker_first: ["/v1/*", "/oauth/*"]` 与 `web/public/_headers`，确保 `/oauth/authorize` 与 `/oauth/callback` 强制下发 `X-Frame-Options: DENY`、`Content-Security-Policy: frame-ancestors 'none'`、`Cache-Control: no-store` 与 `Referrer-Policy: no-referrer`。
2. **Issue `#961` `@clerk/react@6.22.4`（Core 3）与显式 `ProductAccountGate`**：
   - Web App 升级至 `@clerk/react@6.22.4`，并同时用 `ProductAccountGate` 包裹所有库页面与 `/oauth/authorize` 授权页：先探测 `GET /v1/users/me/onboarding`，若尚未建档则引导用户显式触发 `POST /v1/users/session/initialize` 并严格校验响应头（`Cache-Control: private, no-store`、`Vary: Authorization`）及载荷（`{policy: "readerpod-account-v1", ready: true}`）后放行。
3. **纯 Web OAuth 2.0 + PKCE (`S256`) 认证流（彻底废除手动粘贴 Token）**：
   - 插件 SW 生成 32B `state` + 64B `code_verifier` + `S256` `code_challenge`（存入 `chrome.storage.session`，10 分钟过期），打开对应环境的 `${WEB_APP_ORIGIN}/oauth/authorize`。
   - 用户通过 Clerk 登录并完成 `ProductAccountGate` 后，在浏览器中立授权页确认最小权限范围（`import:write`、`highlights:read`、`highlights:write`）→ Web App 调用 `POST /v1/extended/extensions/oauth/authorize`（`ClerkBearerAuth`，默认标签 `"ReaderPod Browser Extension"`）签发 120s 一次性 `ExtensionOAuthCode`（SHA-256 存库）→ 重定向 `/oauth/callback` 通过严格限定单环境源的 `externally_connectable` 回传 `{code, state}`。
   - 插件 SW 常量时间核验 `state` 并立即销毁会话条目，调用 `POST /v1/extended/extensions/oauth/token` 原子消费授权码（`select_for_update` + `S256` 校验 + `active_product_profile` 校验），换取可撤销的 `BrowserExtensionToken`（`rp_ext_*`）并写入已锁定 `TRUSTED_CONTEXTS` 的 `chrome.storage.local`。登出调用 `POST /v1/extended/extensions/oauth/revoke` 服务端即时吊销。

### 9.5 最终锁定 Owner 决策（解决第 7 节全部 4 项待定问题）

| 第 7 节原问题 | 最终锁定决策（2026-12-22） | 权威规格与治理文件 |
| :--- | :--- | :--- |
| **1. 网站与 Web 端范围** | **新增第一方 ReaderPod Web App**（`web/`，Cloudflare Workers Static Assets 分别隔离部署生产 `app.getreaderpod.app` 与 Staging `readerpod-web-staging.orvilo-preview.workers.dev`），严格基于 ReaderPod 自有 iOS/Figma 设计体系 + 多元非单一竞品 Web 模式（零 Trade Dress 模仿）、`@clerk/react@6.22.4` + `ProductAccountGate`、完整图书馆目录、编辑级 `markdown_v1` 阅读器与 `Notebook` 面板 | Constitution `v1.3.0`、`AGENTS.md` §1、`docs/architecture/governance.md` §1、`specs/010-web-app-and-chromium-extension/` |
| **2. v1 是否包含开放网页划线** | **纳入本轮交付**：Chromium 扩展原生支持开放网页直接划线——默认非侵入触发（右键 + `Alt+Shift+H` + 可选单页 Highlighter Mode，永不劫持普通选词）+ 零 DOM 变更 `CSS.highlights`（对齐 ReaderPod `ADR-0047` 四色 + 带笔记点状下划线）+ W3C `TextQuoteSelector` + 可选回访自动恢复，并与 Web Reader / iOS 双向同步 | `specs/010-web-app-and-chromium-extension/spec.md` (US3) & `data-model.md` |
| **3. 认证与配对方式** | **纯 Web OAuth 2.0 + PKCE (`S256`) 唯一路径 + 三环境零通配严格隔离**——明确禁止在 Web App 或扩展 UI 任何位置提供手动粘贴 API Token 输入框；全部用户可见文案采用浏览器中立表达（`"Save from your browser"` / `"ReaderPod Browser Extension"`） | `ADR-0307`（2026-12-22 修订）、`specs/010-web-app-and-chromium-extension/contracts/web-extension-oauth-highlights-api.yaml` |
| **4. 浏览器覆盖范围** | **本轮仅交付 Chromium 系列**（Chrome、Brave、Edge、Arc，位于 `extensions/readerpod-chromium/`，含隔离的 `npm run build` 生产包与 `npm run build:staging` 预发包）；Safari 与 Firefox 明确延后至后续独立规格 | `specs/ROADMAP.md`、`specs/010-web-app-and-chromium-extension/plan.md` |
