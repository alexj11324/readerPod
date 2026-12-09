# ReaderPod iOS 全端按钮、溢出菜单 (`···`)、交互流与心智模型审计报告

> **审计范围**：`ios/Apps/ReaderPodApp/` 全量 9 大核心页面（22 个 SwiftUI 视图文件，基于真实源码逐行核验，零猜测）
> **评估准则**：Nielsen H2（心智模型匹配）、H4（一致性与去重）、H7（操作效率/点击步数）、H8（极简美学）+ Cowan ≤ 4 认知负荷 + iOS 26 HIG（D8 液态玻璃层级规范）
> **使用方式**：每条建议均带勾选框 `- [ ]`，可直接勾选拍板进入开发排期。

---

## 1. 总览汇总表

| # | 页面 / 模块 | 当前控件总数 | 建议删除 (Cut) | 建议简化/修复 (Simplify & Fix) | 核心痛点一句话总结 |
|---|---|---:|---:|---:|---|
| 1 | **Article Reader**（阅读器） | 88 | 9 | 7 | `···` 菜单臃肿达 **15 项**；Folio AI 3 处重复触发；付费墙 `Remove from Queue` 实为永久删除 |
| 2 | **Folio AI Sheet**（AI 伴读） | 17 类 | 2 | 4 | 首屏堆叠 **9 个**可点推荐项（认知过载）；主动点击 Stop 反而弹橙色报错横幅；引用跳转未接线 |
| 3 | **Queue & Save Link**（队列与存链接） | 71 | 5 | 5 | 顶栏缺 `+` 入口（存链接需 4 步）；`···` 菜单塞 10 项+4 子菜单；`Kindle` 承诺自动发邮实际仅本地导出且断流 |
| 4 | **Inbox & Newsletters**（收件箱） | 61 (+7 死视图) | 5 | 3 | 顶栏 4 按钮拥挤且 `+ → Add Feeds` 与 `Following` 同码重复；Gmail 挂牌死胡同；每个日期头重复塞全局菜单 |
| 5 | **Discover & Similar**（发现与相似推荐） | 52 | 3 | 5 | **点击预览即静默污染 Queue**；收藏按钮单向不可取消且图标 3 套不统一；卡片 `···` 紧挨收藏按钮重复 |
| 6 | **Author Detail**（作者详情） | 15 | 2 | 3 | 顶栏 `···` 内 2/3 项与 Hero 关注/铃铛完全重复；点文章静默入队；多作者域名通知 Key 与设置页失配 |
| 7 | **Search & Subscriptions**（搜索与订阅） | 51 | 3 | 4 | 订阅页 `+` 菜单 3 级嵌套只为绕过死掉的 Gmail；筛选选中后隐藏其余胶囊（切换需 2 步）；`Recents` 显示全库总数 |
| 8 | **Audio Player & Transcript**（音频与转写） | 53 | 4 | 4 | 换音色入口重复 **3 处**；倍速档位与设置页不匹配（选 `1.25x` 无选中勾）；全屏倍速菜单高达 11 项 |
| 9 | **Profile & Settings**（个人与设置） | 104 | 6 | 4 | `API & CLI` 为 0 按钮死页；5 个笔记同步入口全打开同一导出弹窗；Queue/Inbox 展示同一邮箱却宣称不同去向 |
| **合计** | **全 App 9 大表面** | **512** | **39** | **39** | **核心病灶：重复入口多、Coming Soon 死胡同未藏、预览静默改写 Queue、高危/低频按钮常驻干扰阅读** |

---

## 2. 清单 A — 建议直接删除（Cut）

> 共 **39 项**，按页面分组。删减目标：清除重复控件、伪需求/Coming Soon 死胡同、以及违反阅读沉浸感与 Cowan ≤ 4 的干扰元素。

### 2.1 Article Reader（阅读器）— 删 9 项
- [ ] **A1.1** `···` 菜单 `Ask Folio`（`ArticleReaderView.swift:846-853`）— 与同菜单 `Summarize`（`:777-784`）执行 100% 相同 4 行代码且同为 `sparkles` 图标。
- [ ] **A1.2** 正文顶部内联 `Summary` 药丸按钮（`ReaderSupportViews.swift:311-329`）— 打断文章标题与正文排版，且与 Folio 入口三重复。
- [ ] **A1.3** `···` 菜单 `Language: <shortLabel>` 子菜单（`ArticleReaderView.swift:855-886`）— 与顶栏 `Translate` 按钮（`:699-718`）重复，且两处写入不同的语言偏好字段。
- [ ] **A1.4** `···` 菜单 `Open in browser`（`ArticleReaderView.swift:771-775`）— 与 `Web view`（`:750-754`）重复；应用内 `SFSafariViewController` 原生自带一键跳外部 Safari。
- [ ] **A1.5** 底部常驻浮层 `More like this` 胶囊（`ArticleReaderView.swift:911-926`）— 文末低频发现功能不应常驻悬浮遮挡正文（保留 `···` 菜单入口或移至文末）。
- [ ] **A1.6** 底部常驻浮层 `Trash` 删除按钮（`ArticleReaderView.swift:932-942`）— 破坏性高危操作常驻正文右下角易误触，且与 `···` 菜单 `Delete`（`:824-828`）重复。
- [ ] **A1.7** `EmbeddedVideoPlayerSheet` 错误态居中 `Open in Safari`（`ArticleHeroVideoBannerView.swift:433-446`）— 同屏左上角已有常驻 `Open in Safari`（`:453-465`）。
- [ ] **A1.8** `AppearanceSheetView` 亮度滑块（`AppearanceSheetView.swift:115-117`）— 并非调节屏幕真亮度，而是叠加黑色半透明遮罩（`ArticleReaderView.swift:393-396`），违背用户心智。
- [ ] **A1.9** `AppearanceSheetView` 未渲染的死参数 `searchQuery` / `onActivateSearch`（`AppearanceSheetView.swift:11-12`）— 无对应 UI，清理死接线。

### 2.2 Folio AI Sheet（AI 伴读）— 删 2 项
- [ ] **A2.1** 首屏 `Key Entities`（最多 5 个胶囊，`CoReaderSheetView.swift:404-429`）— 与下方 4 条 `Related questions` 叠加导致首屏 9 选 1 认知过载，且对话开始后仍常驻占屏。
- [ ] **A2.2** 主动停止生成后的橙色错误横幅 `Generation stopped. Tap Retry...`（`CoReaderSheetView.swift:549-577, 989-992`）— 用户主动点击 Stop 是正常中断而非系统报错。

### 2.3 Queue & Save Link（队列与存链接）— 删 5 项
- [ ] **A3.1** `···` → `Ways to Save` → `From Computer`（`QueueRowComponents.swift:91-93`, `QueueSheetsView.swift:516-575`）— 点开仅显示 `"Desktop Web Companion Coming Soon"` 死胡同。
- [ ] **A3.2** `···` → `Ways to Save` → `From Phone` 冗余分组（`QueueRowComponents.swift:87-89`）— 与列表顶部 `GetStartedChecklistCard`（`QueueListView.swift:356-364`）重复，引导完成后无需常驻主菜单。
- [ ] **A3.3** `QueueListView` 死滤镜标签 `readStatus`（`QueueListView.swift:485-489`）— Queue 已传 `showReadStatusFilters: false`，该芯片无法由菜单触发。
- [ ] **A3.4** `More Filters` 内语义不明的 `Oldie` 滤镜（`QueueRowComponents.swift:146-154`）— 无天数定义、极低频且增加理解成本。
- [ ] **A3.5** 死代码 `sourceTypeChipLabel`（`QueueListView.swift:524-533`）与 `PublicationMonogramView`（`QueueRowComponents.swift:221-235`）。

### 2.4 Inbox & Newsletters（收件箱）— 删 5 项
- [ ] **A4.1** 顶栏 `+` → `Add Newsletters` → `Connect Gmail`（`InboxListView.swift:311-319`）— 挂 Gmail 图标却只弹 `"Gmail Sync Coming Soon"` 死弹窗。
- [ ] **A4.2** 顶栏 `+` → `Add Feeds`（`InboxListView.swift:330-334`）— 与紧邻的 `Following`（`square.grid.2x2`, `:345-352`）执行完全相同的 `isPresentingSubscriptions = true`。
- [ ] **A4.3** 日期分组头（Today/Yesterday/This week/Earlier）`···` 菜单内的 `Filter Inbox` 与 `Select Items`（`InboxListView.swift:593-603`）— 与顶栏 `···` 完全重复，每个分组头仅需保留针对该分组的 `Move All to Queue` / `Archive All`。
- [ ] **A4.4** 行长按菜单 `Mark as Read`（`InboxListView.swift:153-160`）— Inbox 定位为“分流收件箱”（入队或归档），仅标已读却滞留 Inbox 违背分流心智。
- [ ] **A4.5** 3 个未被引用的孤立 Gmail 视图（`GmailSyncCompleteBanner`, `SyncNewslettersView`, `ManageGmailSyncView`）及无法触发的 `Oldie`/`No tags` 滤镜芯片（`InboxListView.swift:464-473`）。

### 2.5 Discover & Similar Articles（发现页）— 删 3 项
- [ ] **A5.1** 轮播卡片 `···` 菜单内 `Save to Queue`（`DiscoverView.swift:791-798`）— 紧贴 6pt 外就是卡片右上角的 `bookmark` 按钮（`:756-767`），纯属重复。
- [ ] **A5.2** Staff Pick `···` 菜单拆分的 `Like it` / `Love it!` 双项（`DiscoverView.swift:378-390`）— 语义重叠、悄悄改写 Queue/Favorites，且普通卡片无此能力，建议删除（正向信号由收藏/阅读自然捕获）。
- [ ] **A5.3** `FeedDetailView` 双重报错重试区块叠加（`DiscoverWritersAndFeedDetailView.swift:759-794` 与 `:832-853`）— 合并为单一错误提示，删去重复重试按钮。

### 2.6 Author Detail（作者详情）— 删 2 项
- [ ] **A6.1** 顶栏 `···` 菜单内 `Follow / Unfollow`（`AuthorDetailView.swift:350-354`）— 与下方 Hero 区的 `Follow` 胶囊（`:445-456`）100% 重复。
- [ ] **A6.2** 顶栏 `···` 菜单内 `Get / Turn off Notifications`（`AuthorDetailView.swift:356-363`）— 与下方 Hero 区的铃铛按钮（`:462-472`）100% 重复。

### 2.7 Search & Subscriptions（搜索与订阅）— 删 3 项
- [ ] **A7.1** `SubscriptionsView` `+` → `Add Newsletters` → `Connect Gmail`（`SubscriptionsView.swift:330-338`）— 同样是 `"Coming Soon"` 死胡同。
- [ ] **A7.2** `SubscriptionsView` 激活筛选时独立的 `×` 圆形清除按钮（`SubscriptionsView.swift:400-430`）— 紧邻的激活胶囊本身点击也是清除筛选，两相邻按钮同功。
- [ ] **A7.3** `SubscriptionsView` 列表内自定义玻璃搜索框（`:95-122`）及每行 `Following` 按钮的 `.readerPodGlassCapsule`（`:231`）— 违反 D8（内容区禁止使用 Liquid Glass），改原生 `.searchable` 与普通胶囊。

### 2.8 Audio Player & Transcript（音频与转写）— 删 4 项
- [ ] **A8.1** Full Player `···` 菜单内 `Choose Voice`（`AudioPlayerViews.swift:786-790`）— 全屏底部栏（`:638-652`）与 Mini-Player（`:150-163`）已有入口，3 处重复。
- [ ] **A8.2** Full Player `···` 菜单内 `Show Cover Art`（`AudioPlayerViews.swift:818-826`）— 左下角 `quote.bubble.fill` 按钮（`:609-632`）常驻可见且执行相同切换。
- [ ] **A8.3** `TranscriptReaderView` 空态与横幅重复的 `Open Original in Safari`（`TranscriptReaderView.swift:96-100, 137-140`）— 顶栏已有常驻 `Open Original`（`:204-208`）。
- [ ] **A8.4** `TranscriptReaderView` 头部开发调试态等宽标签 `"Audio: EN"` / `"Track: EN"`（`TranscriptReaderView.swift:316-322`）— 内部字段直接裸露给终端用户。

### 2.9 Profile & Settings（个人与设置）— 删 6 项
- [ ] **A9.1** Profile 根页 `API and CLI` 行及整个零交互死页面（`ProfileSheetView.swift:131-139`, `ProfileConnectionsView.swift:654-693`）— 0 按钮，全为 `"Coming Soon"` 和开发者黑话。
- [ ] **A9.2** `Connections` 中 5 个伪高亮同步入口（Notion / Obsidian / Readwise / Roam / Logseq，`ProfileConnectionsView.swift:29-35, 129-152, 440-473`）— 5 个独立详情页全做同一件事（弹出全库导出 Sheet），合并为 1 个 `Export Highlights` 或下线。
- [ ] **A9.3** `Connections` 中 `Connect Gmail` 占位行与死详情页（`ProfileConnectionsView.swift:70-82, 231-266`）— 点击仅提示 OAuth 未启用。
- [ ] **A9.4** `Connections` 中重复展示的第二个转发邮箱（`ProfileConnectionsView.swift:89-103`）— 与上方 Queue 邮箱（`:52-66`）地址完全相同却宣称不同路由目的地。
- [ ] **A9.5** `Customize` 内的 `Voice & Playback Speed` 重复入口（`ProfileNotificationsAndExportView.swift:66-68`）— 直接跳回 Profile 根页已有的 `Language & Audio`。
- [ ] **A9.6** `AppAppearanceSettingsView` 不可达的 `App Icon` 死代码区块（`ProfileAppearanceView.swift:268-313`，`appIcons.count == 1` 永不渲染）。

---

## 3. 清单 B — 建议简化 / 合并 / 修复心智模型（Simplify & Fix）

> 共 **39 项**，聚焦缩短高频路径步数、消除误导文案与修复跨页面状态不一致。

### 3.1 Article Reader（7 项）
- [ ] **B1.1 修复付费墙 `Remove from Queue` 实为永久删除**（`ReaderSupportViews.swift:786-796`, `ArticleReaderView.swift:209`）
  - 现状：文案像“移出队列”，代码却直接调用 `store.deleteItem` 无确认无撤销。
  - 建议：改为 `Delete`（带确认对话框）或真实实现“仅归档 + Undo”。
- [ ] **B1.2 `···` 菜单从 15 项瘦身至 ≤ 6 项，高频功能提权**（`ArticleReaderView.swift:741-888`）
  - 现状：`Appearance`（2 步）、`Share`（2 步）、`Find in article`（2 步）全埋在 15 项超长菜单里。
  - 建议：删除清单 A 重复项后，`···` 仅保留 `Appearance`、`Share`、`Find in article`、`Add tags`、`Open notebook`、`Web view`、`Delete`；或将 `Aa` 提到顶栏（对标 Apple News / Matter 1 步调字号）。
- [ ] **B1.3 统一“打开原文”5 套混乱命名**（`ArticleReaderView.swift:239, 753`, `ReaderSupportViews.swift:60, 753, 928`）
  - 现状：同一动作分别叫 `Web view`、`Open Original in Safari`、`Open in Safari`、`Continue on <host>`、`Open in Safari View`。
  - 建议：全 App 统一为 `Open Original`（应用内 SafariView），外跳交由 SafariView 原生按钮。
- [ ] **B1.4 修复 `AppearanceSheetView` 的 `Margins` 按钮方向反转**（`AppearanceSheetView.swift:221-256`）
  - 现状：标题叫 `Margins`，但左侧窄排版按钮实际增大边距、右侧宽排版按钮实际减小边距。
  - 建议：标签改名 `Line Width`（行宽），左窄右宽与图标直觉 100% 一致。
- [ ] **B1.5 修复笔记弹窗保存时强行覆盖高亮颜色**（`ReaderSheets.swift:382-384`）
  - 现状：`onSave(.yellow, ...)` 会把非黄色高亮静默重置为黄色。
  - 建议：默认沿用 `existingAnnotation?.color ?? .yellow`。
- [ ] **B1.6 同步播放按钮的无障碍标签**（`ArticleReaderView.swift:689-696`）
  - 现状：播放中图标变为 `pause`，`accessibilityLabel` 仍写死 `"Listen to article"` → 改为动态 `"Pause audio"`。
- [ ] **B1.7 `Report an issue` 改为应用内反馈表单**（`ArticleReaderView.swift:756, 1079-1089`）
  - 现状：无系统邮箱时需 3 步（点菜单 → 报错弹窗 → 复制邮箱）。建议直接拉起 `SendFeedbackSheet` 并自动附带文章 URL（1 步）。

### 3.2 Folio AI Sheet（4 项）
- [ ] **B2.1 精简并统一推荐问题样式**（`CoReaderSheetView.swift:440-479` vs `585-619`）
  - 现状：`Related questions`（4 条，分割线卡片）与 `Follow-up suggestions`（3 条，独立描边胶囊）两套样式割裂。
  - 建议：统一为最多 **3 条**统一视觉样式的建议问题（对标 Claude / ChatGPT，符合 Cowan ≤ 4）。
- [ ] **B2.2 摘要语言切换从 3 步减为 1 步**（`CoReaderSheetView.swift:183-232`）
  - 现状：`···` → `Summary Language` → 选语言（3 步）。
  - 建议：在摘要卡片右上角放轻量语言切换胶囊（1 步弹出选择）。
- [ ] **B2.3 接通已传入的 `onJumpToLocator` 引用跳转**（`CoReaderSheetView.swift:22, 56`）
  - 现状：回调已传进 View 但从未调用，用户无法点击 AI 引用回到正文对应段落。
- [ ] **B2.4 摘要与回答增加长按 `Copy` 上下文菜单**（`CoReaderSheetView.swift:381, 510`）
  - 现状：仅支持原生手动拖拽选字，不贴近正文气泡加废话按钮的前提下，提供 `.contextMenu { Button("Copy") }`（1 步复制全文）。

### 3.3 Queue & Save Link（5 项）
- [ ] **B3.1 Save Via URL 从 4 步减为 1–2 步**（`QueueListView.swift`, `QueueSheetsView.swift:56-82`）
  - 现状：无顶栏 `+` 按钮，必须 `···` → `Save Via URL` → 手动长按粘贴 → `Save Link`（4 步）。
  - 建议：顶栏加 `+`（直达保存弹窗）并在 `SaveLinkSheet` 内置原生 `PasteButton` 实现 1 键粘贴保存（对标 Matter / Readwise Reader）。
- [ ] **B3.2 重构 `MatterOverflowMenu` 结构**（`QueueRowComponents.swift:63-216`）
  - 现状：10 项+4 子菜单全塞在一个 `···` 里，且 `Archive`（页面目的地）错放在 `Sort & Filter` 分组下。
  - 建议：剔除死入口后，拆清「视图与排序 / 筛选 / 批量选择 / 前往归档」，顶层控制在 ≤ 6 项。
- [ ] **B3.3 修复 `KindleSetupSheet` 虚假承诺与 6 步断流**（`QueueSheetsView.swift:642`, `QueueListView.swift:256-259, 624-625`）
  - 现状：文案承诺白名单后自动邮件投递，实际只生成本地 HTML 让用户手选 Share Sheet；且首次填完邮箱点 Save 后直接退出，需重新点一次发送。
  - 建议：文案如实改为“导出 HTML 分享至 Kindle App”，并在保存设置后自动续接导出（省 2 步）。
- [ ] **B3.4 批量打标支持选择已有标签**（`QueueListView.swift:283-298`）
  - 现状：批量打标仅弹出裸 `Alert` 文本框，容易拼错产生重复标签。建议复用标签多选 Sheet。
- [ ] **B3.5 全 App 统一 `Profile` 与 `Bulk Done` 规范**
  - 现状：Queue 左上角用实心 `person.fill`，Inbox/Discover 右上角用空心 `person`；批量完成在 Queue 用 `✓` 图标、在 Inbox 用 `"Done"` 文字。
  - 建议：全 App 统一 `Profile` 位置与图标形态，统一批量完成按钮为 `"Done"`。

### 3.4 Inbox & Newsletters（3 项）
- [ ] **B4.1 顶栏 4 按钮瘦身至 ≤ 3 个**（`InboxListView.swift:308-397`）
  - 现状：`+`、`Following`、`···`、`Profile` 四个右侧按钮拥挤，且 `+ → Add Feeds` 与 `Following` 功能重叠。
  - 建议：保留 `Following`（管理订阅与添加源）、`···`、`Profile`，或将 `Forward Newsletter` 收入 `Following` 页顶栏。
- [ ] **B4.2 统一 Inbox 与 Queue 的筛选交互与 Toast 样式**（`InboxListView.swift:230-240, 400-409`）
  - 现状：Queue 用内联菜单、Inbox 用全屏 Form 弹窗（4–5 步）；Toast 一个用玻璃胶囊一个用深色不透明条。
  - 建议：两者统一采用同一套筛选组件与统一 Toast 组件。
- [ ] **B4.3 `ForwardNewslettersView` 取消二级指引弹窗**（`InboxGmailAndNewslettersView.swift:308-362`）
  - 现状：为了看 3 句指引还需再点 `View instructions` 弹第二层 Sheet（全程 5 步）。
  - 建议：直接在当前 Sheet 折叠/内联展示 3 句说明（5 步 → 2 步）。

### 3.5 Discover & Similar Articles（5 项）
- [ ] **B5.1 点击预览文章不再静默写入 Queue（最高优心智修复）**（`DiscoverView.swift:592-596`, `DiscoverWritersAndFeedDetailView.swift:1129-1132`）
  - 现状：用户只是想点开看看某篇推荐文章，却被强制塞进 Queue（对标 Apple News / Matter / Substack：点开即预览，想留再点收藏）。
  - 建议：打开为临时预览态，阅读器顶栏已有 1 键 `Save to Queue`（`bookmark`）。
- [ ] **B5.2 Save 按钮改为双向切换并统一图标**（`DiscoverView.swift:363-375, 756-767`, `DiscoverWritersAndFeedDetailView.swift:904-922`）
  - 现状：已收藏后再次点击只弹 `"Already in your Queue"` 不能取消；且 Discover 用 `bookmark`、菜单用 `checkmark.circle`、Feed 页用 `plus`/`checkmark`。
  - 建议：全站统一 `bookmark` / `bookmark.fill`，支持再次点击移出队列（带 Undo）。
- [ ] **B5.3 `SimilarArticlesSheet` 增加行内 1 键收藏**（`DiscoverView.swift:1062-1116`）
  - 现状：想收藏相似文章必须点开（关闭 Sheet 并丢失浏览位置）。增加行尾 `bookmark` 按钮实现 1 步收藏。
- [ ] **B5.4 `Not Interested` 从 3 步减为 1–2 步**（`DiscoverView.swift:819-839`）
  - 现状：`···` → `Not Interested` 子菜单 → `This Article`（3 步）。建议在 `···` 一级直接放 `Not Interested`（默认屏蔽本篇，Undo Toast 可撤回），作者/来源屏蔽次之。
- [ ] **B5.5 `DiscoverWritersView` 支持 1 键粘贴 & 回车直达 Feed**（`DiscoverWritersAndFeedDetailView.swift:72-81`）
  - 现状：输入 RSS URL 后按回车只收起键盘，不打开也不订阅。

### 3.6 Author Detail（3 项）
- [ ] **B6.1 点击作者文章仅预览，行尾提供可见 1 键收藏**（`AuthorDetailView.swift:579-580, 628-639`）
  - 现状：点行强行入队，不点开收藏又必须长按唤起隐藏菜单。改为预览 + 可见 `bookmark` 按钮。
- [ ] **B6.2 修复多作者域名通知 Key 失配 Bug**（`AuthorDetailView.swift:186-187` vs `ProfileNotificationsAndExportView.swift:239-245`）
  - 现状：作者页读写 `...feed.<domain>::<authorSlug>`，设置页只读写 `...feed.<domain>`，导致两处开关状态互相不同步。
- [ ] **B6.3 移除列表区报错横幅的 Liquid Glass 修饰**（`AuthorDetailView.swift:539-566`）
  - 建议：改为普通浅底圆角提示条，遵守 D8 液态玻璃仅用于浮层控件规范。

### 3.7 Search & Subscriptions（4 项）
- [ ] **B7.1 订阅页筛选胶囊常驻 3 项，切换从 2 步变 1 步**（`SubscriptionsView.swift:399-430`）
  - 现状：选中 `Newsletters` 后另外 2 个胶囊消失，切换至 `RSS Feeds` 必须先点清除再点目标。
  - 建议：3 个胶囊常驻，选中态高亮，点击另一个 1 步直切、再次点击当前项取消。
- [ ] **B7.2 订阅页 `+` 菜单压平嵌套层级**（`SubscriptionsView.swift:328-347`）
  - 现状：删掉死掉的 Gmail 后，`+` → `Add Newsletters` → `Via Forwarding` 无必要套两层菜单。压平为 `+` → `Forward Newsletters` / `Discover Writers & Feeds`（3 步 → 2 步）。
- [ ] **B7.3 订阅列表行内 `Following` 按钮防误触**（`SubscriptionsView.swift:213-236`）
  - 现状：滚动时单点立刻取关，撤销条 3 秒即消失。建议改为需轻确认（如 `confirmationDialog`）或移至右滑取关。
- [ ] **B7.4 修复搜索页 `Recents` 卡片计数语义**（`LibrarySearchView.swift:254-257`）
  - 现状：`Recents` 显示含 Archive 在内的全库总数 `store.items.count`。改为真实近期阅读数或改名 `All Items`。

### 3.8 Audio Player & Transcript（4 项）
- [ ] **B8.1 统一全屏播放器与设置页的倍速档位（修复无选中勾 Bug）**（`AudioPlayerViews.swift:442` vs `ProfileAppearanceView.swift:22`）
  - 现状：全屏播放器 10 档（`0.5/0.8/1.0/1.2/1.3/1.5/1.8/2.0/2.5/3.0x`），设置页 5 档（`0.75/1.0/1.25/1.5/2.0x`）；设置里选 `1.25x` 后播放器菜单里无匹配项。
  - 建议：全 App 统一为 **6 档**（`0.8x / 1.0x / 1.25x / 1.5x / 1.75x / 2.0x`），同时把 11 项超长倍速菜单缩短近一半。
- [ ] **B8.2 Full Player `Audio Language` 改名 `Audio Track`**（`AudioPlayerViews.swift:792-807`）
  - 现状：菜单标题叫“语言”，选项却混排了模式（`Original` / `Bilingual`）与目标语言名。
- [ ] **B8.3 精简 Mini-Player 控件数**（`AudioPlayerViews.swift:149-164`）
  - 现状：Mini-Player 塞了 4 个点击区（含低频的 Voice Orb）。建议移除 Mini-Player 上的 Voice Orb，保留 封面+标题 / 播放暂停 / 关闭（对标 Apple Podcasts）。
- [ ] **B8.4 `TranscriptReaderView` 合规治理**（`TranscriptReaderView.swift:344, 382, 476`）
  - 移除正文区 `Play Audio` / `Re-transcribe` 的 `.readerPodGlassCapsule`（D8），并将裸 `URLSession.shared` 迁至 `ResilientHTTPClient`（D6）。

### 3.9 Profile & Settings（4 项）
- [ ] **B9.1 `Leave a review` 去掉多余二次确认（2 步 → 1 步）**（`ProfileSheetView.swift:185-194, 234-241`）
  - 现状：点击 `Leave a review` 后先弹 `"Enjoying ReaderPod?"` 确认框再调系统评分。点击直接调用 `requestReview()`。
- [ ] **B9.2 将 `Notifications` 从 4 层深处上提，并接通无效开关**（`ProfileNotificationsAndExportView.swift:101`）
  - 现状：`Profile → Customize → Push notifications → New post from writers` 深埋 4 层，且 `pushEnabled` 键值从未被推送逻辑读取。
- [ ] **B9.3 瘦身 Profile 根页（12 项 → ≤ 7 项）**（`ProfileSheetView.swift:60-207`）
  - 砍掉 `API and CLI`，将 `Customize` 中的重叠项合理归并至 `Appearance`、`Language & Audio`、`Notifications`。
- [ ] **B9.4 `Send to Kindle` 明确能力边界或提供文章选择**（`ProfileConnectionsView.swift:311, 386-397`）
  - 现状：只能发 Queue 最新 1 篇且硬截断 6,000 字，体验割裂；建议支持选文章或直接在 Reader 分享。

---

## 4. 清单 C — 建议保留（Keep）

> 以下为核心高频刚需控件与优秀设计，**务必保留并持续打磨**：

| 页面 | 建议保留的核心控件 | 保留理由 |
|---|---|---|
| **Article Reader** | 顶栏 `Listen`（1 键朗读）、`Translate`（1 键双语切换 + 长按切模式/目标语）、条件性 `Save to Queue`（未入队时出现）；底部 `AudioMiniPlayerView`；`Back to current` 回跳当前朗读段落胶囊；划词高亮/记笔记/复制/问 Folio/从此处朗读；`ReaderFindBarView` 文内查找；`AppearanceSheetView` 主题/字号/行距/字体 | 覆盖跨语阅读、听书、标注与查找四大核心高频刚需；`Translate` 主点击 1 键双语 + 长按展开细节是极佳的渐进披露设计 |
| **Folio AI Sheet** | 顶部 `Close`、摘要自动生成、单条 `Regenerate / Stop`、`Clear Conversation`、引用外部来源链接、底部多行输入框与发送/停止按钮 | 核心 AI 伴读闭环清晰克制，保留即可 |
| **Queue & Save Link** | 顶栏 `Unread / Read` 分段切换；`ClipboardLinkPromptBanner` 剪贴板 1 键 `PasteButton`；列表左右滑动（已读/置顶/归档/删除）与手势拖拽排序；底部 `UndoToastBar`；批量操作栏（标签/归档/删除） | 剪贴板主动嗅探 1 键保存和左滑归档/右滑已读是 Matter 级高效核心体验 |
| **Inbox & Newsletters** | 列表左滑 `Queue` / 右滑 `Archive` & `Delete` 快捷分流；日期分组头的 `Move All to Queue` / `Archive All`；下拉刷新 RSS；`ForwardNewslettersView` 一键复制专属转发邮箱 | 完美契合 Newsletter 收件箱“快速分流”与“整组清空”心智 |
| **Discover & Similar** | 卡片右上角 `bookmark` 快捷收藏（改为双向切换后）；`Show Original / Translated Title` 双语标题切换；`UndoToastBar` 撤销不感兴趣；`DiscoverWritersView` 分类浏览与 1 键 `Follow` | 降低跨语发现门槛，支持安全反悔 |
| **Author Detail** | Hero 区 `Follow / Following` + 铃铛通知分体胶囊；下拉刷新作者 Feed；取关撤销 Toast | 视觉焦点清晰、1 步完成关注与新文提醒 |
| **Search & Subscriptions** | 搜索首页 2×2 快捷集合（`Recents`/`Favorites`/`Highlights`/`Archive`）、4 类内容类型入口、标签排序与筛选、搜索结果 `Queue Only / Full Library` 范围切换 | 信息架构清晰，跨库检索与分类直达效率高 |
| **Audio Player & Transcript** | 全屏播放器进度条、`-15s / Play-Pause / +30s` 主控、睡眠定时（按节/按篇/定时）、实时滚动字幕与点击任意段落跳转、章节抽屉、AirPlay、Voice Orb 选音色、`Enhance Dialogue`；转写页 `Transcribe with AI` 与点击段落同步跳转音频 | 达到 Apple Podcasts 级别的核心听书体验 |
| **Profile & Settings** | `Go Pro` / `Subscription`（含恢复购买）、`Account`（改邮箱/导出全库 JSON & Markdown/删号/登出）、`Appearance`（浅色/深色/主题色卡）、`Language & Audio`（母语/默认模式/自动翻译/音色/默认倍速）、`Import a library`（支持 Kindle/CSV/HTML/PDF/EPUB）、`Send feedback`、`Share ReaderPod` | 构成完整的账号、订阅付费、跨语偏好与数据可迁移闭环 |
