# ReaderPod 10 Issues 全量审计、去过度防御整改与交付报告

> **基线提交**：所有 10 个独立分支均已干净 rebase 到最新 `origin/main`（`1c153a4`），`dirty=0`，**0 新增 Django migration**（合并后均可由 `Backend CI` 自动发布，不触发 PlanetScale 变更阻断），**0 `.github/workflows/` 改动**，尚未 `git push` 或修改远端 PR/Issue，等待你确认推送与合并顺序。

---

## 一、总体诊断：Codex 过度防御性模式与业内主流 App 对比

### 1. 这 10 个 Issue 暴露出的 6 类系统性“Codex 过度防御反模式”

对比大厂后端工程实践（Stripe / OpenAI / Cloudflare）及主流阅读/播客产品（Matter、Readwise Reader、Snipd、Speechify、Apple Podcasts、Pocket），仓库中反复出现以下 **6 类脱离最佳实践的过度防御写法**，本次已系统清理：

| 反模式类型 | 典型案例（本次已清理/指出） | 真实危害 | 大厂正确做法 |
| --- | --- | --- | --- |
| **1. “一颗老鼠屎毁全锅”全量 Fail-Closed** | `#6` PR #362 中 `voices.ts` 遇到微软 315 个音色中**任意 1 条**格式异常（甚至在 24 条上限之后），直接抛错丢弃全部 24 条正常中文音色并返回 `unavailable` + `no-store`；`#297` `feed-parser.ts` 遇到 1 条无效链接就 `return []` 抹掉全篇摘要链接。 | 第三方上游轻微抖动直接演变为全站功能不可用。 | 仅在真正上游故障（网络失败/非 2xx/非数组/0 条有效数据）时报错；脏数据按行/按链接跳过并记日志。 |
| **2. 线上热路径“公证式”二次校验** | `#8` `storage.py` 每次在线写译文后强制做 **2 次顺序 R2 GET + 2 次 SHA-256 回读校验**（原本是离线迁移脚本用的），且 Django 缓存命中时做双倍 R2 读 + 双倍 Markdown AST 解析；`#297` PR #275 在 `markdown-content.ts` 堆砌 5 处 `block_type !== "table"` 反伪造 sidecar 守卫。 | 线上首屏/长文延迟白白增加 2x–3x、R2 账单翻倍，且并未提升安全性。 | 离线迁移按需显式开启回读；线上热路径信任对象存储原子写入 + 单次 AST 权威解析。 |
| **3. 形式主义“取证/仪式感”替代可用工具** | `#346` PR #348 给一条 `uname -s` 探针写了 `receiptVersion` / 4 个 SHA-256 公证哈希，却让 `fetch()` 写死 404 导致运维根本读不到结果、singleton DO 跑一次就永久变砖、`alarm()` 无限抛错重试；`#351` 历史遗留 ~4,400 LOC Ed25519 custody 脚手架（`1c153a4` 已刚删掉其中两份 workflow）。 | 形式极其严密，但出故障时连最基本的 `X-Request-Id` 跨跳关联和可读回执都没有。 | 结构化阶段日志 + 受保护只读查询端点 + 有界重试 + 端到端 `X-Request-Id` 透传。 |
| **4. “假安全/假门禁”掩盖真漏洞** | `#5`/`#32` Worker 在 `fetch()` **之前**新建一个一次性 `EdgeBudgetAdmissionGuard` 并抢先 `reconcile(succeeded: true)` 后丢弃实例，既挡不住并发超卖又吞掉拒绝码；`#14` 代码硬编码 `translation_calls: 0` 自己断言自己为 0，而真正的 `/v1/stt/transcribe` R2 缓存读取却**跳过了鉴权**、5 个 Edge R2 缓存全部**漏检 Zone B/C 隐私隔离**。 | 安全感和成本门禁都是假的，真正的鉴权绕过和并发超卖反而漏网。 | 真正关键的底线（鉴权、SSRF、Zone B/C 隔离、原子预占+finally 对账退款）做扎实，删除无用样板。 |
| **5. 手抄复制粘贴导致的规则漂移** | `#32` `cost-budget-guard.ts` 手抄了 485 行 `provider_pricing_registry.json` 且已字段漂移；`#12` `author-registry.ts` 与 `registry.py` 各自维护 3 套不同步的 `STRONG_ANCHOR` 正则与 `namesConflict`。 | 改一处漏一处，维护成本暴涨且出现前后端/TS-Python 行为分裂。 | 单一事实来源（SSOT）直接导入 JSON / 共用 canonical 判定函数，配 parity 单测锁死。 |
| **6. 把运营/选型/跨端大杂烩塞进单个工程 Issue** | `#12` 膨胀到 **44 KB**（塞入 1000 人抓取配额、普利策/Bluesky/Kagi/30 个 HN 博客清单、Matter 截图审计）；`#32` 把后端热路径计量、StoreKit、GitHub Actions 分钟数、PlanetScale 磁盘成本揉成单一门禁；`#14` 用“连续 7 天人工观测”阻塞 ADR 关单。 | 工程边界失焦，Issue 永远关不掉，诱导 Agent 不断堆砌防御代码（如 5,195 行 `author-cold-start.ts`）。 | 拆清“运行时代码正确性”“CI 永久门禁”“上线后持续观测”“独立 iOS 发版/FinOps 账单”。 |

---

## 二、10 个 Issue 总览（全部已 Rebase 至 `origin/main` `1c153a4`）

| Issue | 交付目标结论 | 行业主流 App 一致性 / Issue 本身问题 | 本地分支 & 最新 SHA | 本地验证状态 | 建议 GitHub 动作 |
| --- | --- | --- | --- | --- | --- |
| [#7 播客转写](https://github.com/alexj11324/readerPod/issues/7) | ✅ 代码+单测完成（含 22:30Z 补充防覆盖点） | ⚠️ Issue 内部自相矛盾：旧“动态广告重校验”与“完成后只读复用”冲突；6 家免费 STT 选型已过时。Snipd/Apple Podcasts/Matter 均是原稿优先、写入即只读。 | `fix/7-podcast-transcript` @ `4eb9d82` | `tsc` + `ruff` + 227 pytest + Worker + `contract-check` + 69 条 iOS 架构门禁全绿 | 新开 PR；合并部署后用 1 条有稿 + 1 条无稿真实播客验收后关单 |
| [#8 长文翻译](https://github.com/alexj11324/readerPod/issues/8) | ✅ 分段测出瓶颈并提速 2.1x–3x，缓存 0 推理 | ⚠️ Issue 仍残留已废弃的 `Batch API` 条款，且混杂了 iOS 端渲染缺口。Readwise/沉浸式翻译均为小首块流式 + 有限并发 + 稳定缓存键。 | `fix/8-longform-translation` @ `fb2c5dc` | `tsc` + `ruff` + 60 Worker + 69 提取 + 36 AI Eval + 49 pytest + `contract-check` 全绿 | 新开 PR（服务端热修）；保留 Issue 跟踪部署后真 LLM `Server-Timing` 及 iOS 端待改项 |
| [#5 流式朗读](https://github.com/alexj11324/readerPod/issues/5) | ✅ 修复取消泄漏/长段切分/429 退避并补齐验收 | ⚠️ Issue 把供应商采购/Startup 赠金审计与播放器混在一起；Speechify/Matter/ElevenReader 聚焦 TTFA、断句、取消与重试。 | `fix/5-streaming-tts` @ `5f3586b` | `tsc` + `ruff` + 45 pytest + 1234 Worker + `contract-check` 全绿 | 新开 PR；合并部署后跑 1 次真机/Staging 流式试听与取消验证即可关单 |
| [#6 音色目录](https://github.com/alexj11324/readerPod/issues/6) | ✅ 承接 PR #362，去过度防御并补齐试听与服务端对齐 | ⚠️ 原 Issue 要求新造 PG 音色表+复杂撤销流偏重；PR #362 过度防御且漏掉 Django 目录同步、韩/西语与试听接口。 | `fix/6-mandarin-voice-catalog` @ `41f14a3` | `tsc` + `ruff` + 1240 Worker + 45 pytest + `contract-check`（90 路径）全绿 | **更新并合并 PR #362**（解决 Cubic 2 条评论）；#6 仅留 iOS 端消费新字段的小收尾 |
| [#297 Markdown 提取](https://github.com/alexj11324/readerPod/issues/297) | ✅ 承接 PR #275 后端，修好图片丢失/403/纯文本崩溃 | ✅ 核心目标与 Readwise/Matter/Omnivore 一致；但 PR #275 过度聚焦 `cell_links_v1` 防伪，遗漏 4 个真后端 Bug（内联图丢失、AVIF 覆盖、alt 误杀、纯文本 502）。 | `fix/markdown-table-cell-links-1215` @ `27a1e6e` | `tsc` + `ruff` + 86 提取门禁 + 149 pytest + 34 AI Eval + `contract-check` 全绿 | **更新并合并 PR #275**（转非 Draft）；#297 仅留独立 iOS 渲染构建验证 |
| [#12 作者目录](https://github.com/alexj11324/readerPod/issues/12) | ✅ 修复跨站识别与防误合并（未改抓取调度） | ❌ **过度膨胀最严重（44 KB）**：混入 1000 人抓取配额、14 站爬虫与 Matter 截图审计；Matter/Readwise/Substack 均将策展与身份消歧严格分离。 | `fix/12-author-catalog` @ `136d33f` | `tsc` + `ruff` + 475 Worker + 125 pytest + `contract-check` 全绿 | 新开 PR；大幅瘦身 #12（将冷启动抓取拆分/归档），本 PR 合入即达标核心目标 |
| [#14 Discover 共享缓存](https://github.com/alexj11324/readerPod/issues/14) | ✅ 清除 132 行预热死代码，补齐真实 Spy 证明与鉴权/隐私漏洞 | ⚠️ “连续 7 天人工观测才能关 ADR”属于过度流程；行业标准是“CI 静态+运行时防回归门禁 + 上线后持续监控”。 | `fix/14-discover-shared-cache` @ `b45034c` | `tsc` + `ruff` + 1226 Worker + 89 pytest + ADR/提取/AI Eval/`contract-check` 全绿 | 新开 PR；**合入后即可关闭 #14**（将 7 天观测转为常规监控） |
| [#32 后端计量](https://github.com/alexj11324/readerPod/issues/32) | ✅ 删除 485 行重复注册表，修复并发/重试/拒绝/缓存真实 Bug | ⚠️ Issue 过度打包（StoreKit + CI 分钟数 + DB 磁盘 + 热路径预算揉在一起）；Stripe/OpenAI 严格拆分热路径准入与离线 FinOps。 | `fix/32-backend-metering` @ `b092fe7` | `tsc` + `ruff` + 1229 Worker + 159 pytest + `contract-check` + 单位经济脚本全绿 | 新开 PR（0 定价/StoreKit 改动）；合入后关闭 #32 后端计量范围，FinOps/StoreKit 另立单 |
| [#346 Linux 测试结果](https://github.com/alexj11324/readerPod/issues/346) | ✅ 承接 PR #348，删加密公证仪式，修好可读回执与 15 个单测 | ❌ **过度防御典型**：一条 `uname -s` 探针被写成黑洞公证机（`fetch` 死返 404、DO 跑一次变砖）；行业常规做法是轻量结构化日志 + 受控只读查询 + 单测。 | `chore/isolated-cloudflare-qa` @ `e9b87aa` | `tsc` + `ruff` + 15 新单测 + 1243 Worker 全绿（0 发布门禁） | **更新并合并 PR #348**（解决全部 Cubic 评论）；运维按需跑 1 次隔离槽后关 #346 |
| [#351 Cloudflare 超时](https://github.com/alexj11324/readerPod/issues/351) | ✅ 精准定位卡死在 Hop 3，证实 `main` 已修复并再降冷启 2.2–3.4s | ⚠️ 历史 PR #352/#356 已冲突且违背新直发规范（`AGENTS.md` §7 D7），属于过期发布仪式代码。 | `fix/351-cf-timeout` @ `5657c99` | Docker `lite`/`basic` 实测复现 + `tsc` + `ruff` + 166 pytest + 46 Worker + `ci-governance-guard` + `contract-check` 全绿 | **关闭过期 PR #352 & #356**；新开 `fix/351-cf-timeout` PR（含 `X-Request-Id` 与冷启优化），**合入即可证据结案关闭 #351** |

> **状态诚实分离**：以上均为本地隔离环境/Docker 配额实测与自动化测试通过；涉及真实外部商用 API 密钥（Fish/MiMo/Vertex AI Gateway）、生产 PlanetScale/Cloudflare 实网回读及 macOS Xcode 物理真机运行的部分，保持**未在生产实测（Unverified in live cloud / macOS）**状态，合入部署后按需抽检即可。

---

## 三、逐 Issue 详细审计与整改记录

### 1. [#7 播客转写](https://github.com/alexj11324/readerPod/issues/7) — `fix/7-podcast-transcript` (`4eb9d82`)
- **删掉/简化的过度防御与矛盾逻辑**：
  - 删除 `backend/apps/extraction/transcripts.py` 中用 `audio_version_hash` 参与缓存键的逻辑（现代播客平台 Megaphone/Acast/ART19 动态插播广告每次请求字节都不同，会导致无限缓存击穿和重复付费转写，且直接违背 Issue 顶部“完成后只读复用”要求）。
  - 删除 iOS `TranscriptReaderView.swift` / `AudioPlayerController.swift` 中已完成转写稿的“Transcribe Again”按钮与二次确认弹窗，并在 `ReaderPodAppStore.swift` 中补齐两个防覆盖点（含你 22:30Z 新评论指出的精确路径）：(1) 已有 `transcriptSegments` 的播客/视频不再进入 `needsExtraction` 重抓原站；(2) `applyExtractedWebArticle` 仅在 `updated.transcriptSegments.isEmpty` 时才写入解析出的转写段，绝不覆盖已入库稿。
  - 合并 `tts_providers.py` 中重复的 22 项语言映射表和复制粘贴的 Fish fallback 分支；移除了对 MP3/WAV 一刀切拒收 `>60 MiB` 的硬墙（改用帧级分片）。
- **核心修复**：
  - 实现 WebVTT / SRT / Podcasting 2.0 JSON / 纯文本原站稿解析与 RSS `<podcast:transcript>` 优先级排序（`json > vtt > srt > text > html`，并过滤 SSRF 链接），命中原稿时 **0 STT 调用**。
  - 新增 `backend/apps/audio/transcript_store.py`，按账号隔离（Zone A/C）实现写一次即只读复用（原站 404 后仍返回同一稿与时间轴，错账号 404 拒绝，首次失败可真实重试）。
  - 实现纯 Python 帧级 MP3（支持 ID3v2/Xing/MPEG1-2-2.5）与 WAV 长播客分片（单片 `<=12 MiB` 且 `<=20 min`，总下载上限 200 MiB）+ 单调递增时间戳拼接，保留说话人轮次。
  - **补齐真安全漏洞**：`download_audio_url` 原先没有 SSRF 校验且开启了 `follow_redirects=True`，现已改为逐跳校验公网 IP（最多 5 跳）；Edge `/v1/stt/transcribe` 改为先鉴权再查 R2 缓存，带 `library_item_id` 时绕过全局 URL 缓存交由 Django 做账号隔离。
- **变更规模**：13 文件（含 3 处轻量 iOS 防重转写守卫；**注意**：因此会触发 macOS `iOS CI` 检查）。

### 2. [#8 长文翻译](https://github.com/alexj11324/readerPod/issues/8) — `fix/8-longform-translation` (`fb2c5dc`)
- **分段实测瓶颈定位（真实公开长文：Wikipedia `HTTP/3` 75 块含 3,066 字符真表格 + Martin Fowler `Microservices` 167 块）**：
  - **取正文（Stage 1）**：实网冷抓取 ~0.6–1.25s（缓存命中 ~115ms），**不是主瓶颈**。
  - **真正慢在哪里（Stage 2 & 3）**：
    1. Edge 端单请求曾被截断在 12 块，迫使客户端切成 ~70 个小批，而 `translation` 限流设死在 `40 req/min`，长文翻译跑到一半自己触发 **HTTP 429 卡死**；
    2. Prompt 静默截断在 2400 字符，直接把 3,066 字符的真表格从链接中间腰斩，触发校验失败反复重试；
    3. 网关超时 20s 与 AI SDK 超时 45s 不一致，造成重块提前超时 + 3x 重试风暴；
    4. Django 端完全串行逐段翻译 + 每段独立建 `boto3.client` + 写入后强制 2 次 R2 SHA-256 回读 + 缓存命中时读 2 次 R2、解析 2 次 Markdown AST。
- **删掉/简化的过度防御与核心修复**：
  - `backend/apps/library/storage.py`：`write_translation_content` 默认关闭线上 `verify_readback`（保留离线迁移显式开启），复用连接池化的 `boto3.client`。
  - `backend/apps/translation/service.py`：消除缓存命中时的二次 R2 读与二次 AST 解析；启用首段优先 + `ThreadPoolExecutor(max_workers=3)` 有界并发 + 批量 DB 写入 + 同请求单飞（single-flight），完整保留 Markdown 链接与 GFM 表格。
  - Edge Worker：单请求支持 64 块（首批 `<=4` 块快速出首段 + 后续 `conc=3` 并发流式）、冷路径含 Markdown 语法时跳过必 miss 的旧 `v1` R2 GET（R2 GET **-37.5%**）、翻译限流提至 `120 req/min`、网关超时对齐 `45s`、Prompt 截断提至 `8000` 字符、用 `markdown-it` AST 替换脆正则链接/表格校验、质量校验剔除 URL/代码避免误杀短链接句，新增 `Server-Timing` 与 `X-ReaderPod-Cache` 响应头。
- **实测效果**：Edge 36 块全文从 7.3–8.8s 降至 **3.79–3.89s（2.1x–2.3x 提速）**，缓存命中 **45ms 首段 / 0 次推理**；Django 模拟 250ms/段从 2.18s 降至 **1.22s（真实 3s LLM 下 ~3x 提速）**，R2 GET **-67%**，链接与表格 100% 保留。
- **服务端热修 vs iOS 发版拆分**：只读审计发现 iOS 端 `ReaderModels.swift` / `ReaderContentBlockView.swift` 仍传纯文本、跳过 `table` 块、`articleContext` 在冷热启动间不一致会击穿缓存键、且逐块在 `@MainActor` 重写整个 `translations_v1.json`，需独立 iOS PR 跟进。

### 3. [#5 流式朗读](https://github.com/alexj11324/readerPod/issues/5) — `fix/5-streaming-tts` (`5f3586b`)
- **删掉/简化的过度防御**：
  - 删除 `infra/workers/index.ts` 中每次 hedge 临时 `new EdgeBudgetAdmissionGuard()` 并在 `fetch()` 前就写死 `reconcile(succeeded: true)` 的伪防御代码（还会把 `403` 吃成误导性的 `503`），统一为前置 O(1) `evaluateEdgeTtsPolicy`。
  - 删除破坏取消机制的 `ReadableStream.tee()` + `drainStreamToArrayBuffer()`（客户端取消后 `cacheBranch` 仍在后台继续拉上游并占着 Fish 并发槽），改为单通透传流：首字节立刻下发，仅在干净 EOF 且 `<=25 MiB` 时写 R2，取消/出错立即 `abort()` 上游且丢弃残缺数据。
  - 抽取重复的 Fish payload/header 组装与重试逻辑；修复 `api.py` 粗暴 `except Exception -> 502` 吞掉 `403`/`429` 的问题。
- **核心修复**：
  - **首音延迟 & 长文连续播放**：`backend/apps/audio/service.py` 新增中英文超长段落无损按句切分（`split_oversized_text_for_tts`）+ 首段快速切块（`first_segment_max_chars`）；修复指定 `start_locator_id` 时把持久化 `segment_index` 轮转搞乱的 Bug；`retry_audio_segment` 支持重试切分后的子段。
  - **取消与并发/重试**：全链路透传 `request.signal`（修复首字节后提前解绑信号的问题）+ `abortableSleep`；Edge 端增加单实例 5 槽 Fish 并发门，第 6 个并发自动走同音色 Vercel 路由而非硬撞 429；Python 端修复 `_post_with_bounded_backoff` 盲目重试 `400/401/403/404` 及 `stream_edge_tts` 提前关闭线程泄漏的问题；退避睡眠前释放并发槽；补齐 Edge `xiaomi_mimo` 绕过 `COST_KILL_SWITCH` 与未批准检查的漏洞。
  - 新增 8 项端到端流式验收单测（TTFB、12 段中英混排连续播放+0 调用复用、流中取消、TTFB 前取消、错误不写缓存、5 槽并发、429 `Retry-After` 恢复、fail-closed 拒绝）。

### 4. [#6 音色目录](https://github.com/alexj11324/readerPod/issues/6)（承接 PR #362）— `fix/6-mandarin-voice-catalog` (`41f14a3`)
- **删掉/简化的过度防御 & Cubic 评论闭环**：
  - 撤销 PR #362 的全量 `!rawList.every(Locale)` 和 commit `3a42495`（1 条脏记录就作废整个语言切片、甚至越过 24 条展示上限强扫全表），改为标准行级校验跳过脏数据；仅在真正上游故障或 0 条有效音色时返回 `edge_catalog: "unavailable"` + `no-store`。
  - 修复 Cubic #1（`v.ShortName.trim()` 在非字符串上崩溃）与 Cubic #2（重写 `edge-voice-catalog-slices.md` 明确契约定义）。
  - 请求粤语（`yue` / `yue-*` / `zh-yue` / `zh-yue-*`）直接 0 上游请求返回空列表与 `edge_catalog: "complete"`；过滤微软已知粤语音色与 `FriendlyName` 含 `Cantonese` 的条目，完整保留台湾国语（`zh-TW-*` + `fish_bohan`）及其他语言。
- **补齐服务端真缺口**：
  - 对齐 Django `OFFICIAL_TTS_VOICES` 与 Worker `OFFICIAL_PARTNER_VOICES`（清理假 ID `mimo_v26_aria`/`orion`/`luna`，补齐官方 MiMo 音色、Fish 英文 8 音色及法/日/韩/西语，加 Worker↔Django SSOT 一致性单测）。
  - 服务端统一输出 `default_voice_id`、`is_default`、`preview_url`，并新增 R2 缓存试听端点 `GET/HEAD /v1/reader-audio/audio/voices/:voiceId/preview`（复用静态缓存 `X-ReaderPod-Cache: HIT` 实现 0 重复 TTS 费用，`HEAD` 绝不触发合成）。
  - 在 Worker 与 Django 合成接口统一拦截粤语、已下架别名和未在目录中的任意外部音色 ID（拒绝未授权社区/名人克隆音色，且绝不静默切换旁白）。

### 5. [#297 Markdown 提取](https://github.com/alexj11324/readerPod/issues/297)（承接 PR #275 后端）— `fix/markdown-table-cell-links-1215` (`27a1e6e`)
- **删掉/简化的过度防御**：
  - 移除 PR #275 在 `markdown-content.ts` 散落的 5 处 `block_type !== "table"` 反伪造 sidecar 特判，统一为通用块类型兼容规则 + 表格 AST 权威；移除武断的 `128` 条表格链接截断上限。
  - 将 PR #275 只支持 Atom 且二次解析 DOM 的 `atomSummaryLinkSpans` 简化为单遍 O(N) `extractHtmlSummaryTextAndSpans`，同时覆盖 **Atom HTML / Atom XHTML / RSS 2.0 HTML `<description>`**，支持相对 URL 解析、去掉武断的 16 条链接上限，单条坏链接 `continue` 跳过不再抹掉全部链接。
  - 将 `NOISE_IMAGE_ATTR_RE` 拆离 `alt`/图注文本，避免把“Google Pixel 9 camera sample”这类正文图片当成追踪像素删除。
- **修复 4 个 PR #275 遗漏的真后端缺陷（零付费墙规则改动）**：
  1. **图片保留**：启用 `splitInlineImages: true`（修好 `<p>` 内联/并排图 100% 丢失），清理 `<picture><source>` + `srcset` 阻止 Defuddle 把已选好的 JPEG 覆盖回 AVIF。
  2. **Origin 403 单次抓取与结构化分类**：`handleWebExtract` 不再对已获 `http_403` 的源站二次抓取，并在错误载荷中返回 `upstream_status`、`error_category: "http_403"`、`access_state: "access_restricted"`、`fallback_reason: "http_403"`。
  3. **纯文本防崩溃与防误标**：拒收 `Content-Type: text/plain`（`422 UNSUPPORTED_CONTENT_TYPE`），并在 `extractArticleFromHtml` 中拦截无标签纯文本，避免 `linkedom` 502 崩溃或伪装成富文本解析。
  4. **Django 表格单元格链接对齐 & 译后链接保真**：在 `backend/apps/extraction/markdown_content.py` 补齐 `cell_links_v1` UTF-16 对齐，并将 `verifyMarkdownMarkerIntegrity` 升级为 `markdown-it` AST + 多重集 URL 校验；将两套新单测纳入 `scripts/extraction-regression-gate.sh`（86/86 全绿）。

### 6. [#12 作者目录](https://github.com/alexj11324/readerPod/issues/12) — `fix/12-author-catalog` (`136d33f`)
- **Issue 批评**：44 KB 的 Issue 把核心能力（跨站识别同一作者 + 证据不足不误合并）和 1,000 人冷启动爬虫配额、14 个榜单来源、Matter 截图审计全部揉在一起，直接导致仓库里长出 5,195 行的 `author-cold-start.ts`。建议拆分/归档冷启动运营清单，本 Issue 聚焦核心身份消歧。
- **删掉/简化的代码重复与 D9 违规**：
  - 合并 `author-registry.ts` 中 3 套不一致的 `STRONG_ANCHOR`/`STRONG_PROFILE` 正则、2 处重复 R2 扫描、3 处重复 `works_snapshot_hash`、重复的 `namesConflict`（原先只要共享一个词就把“David Brooks”和“David Leonhardt”判为不冲突！）及 `registry.py` 中 3 份 25 行复制粘贴的 `create_kwargs`。
  - 移除 `authors.ts` 中的硬编码 `newyorker.com` 正则与 `author_api.py` 中的硬编码报纸品牌名（修复 D9 违规）。
- **核心修复（零抓取调度改动）**：
  - **防误合并**：修复 TS `disambiguateAuthorIdentityWithJev` 与 Python `is_domain_multi_author` 在 `medium.com`/`substack.com`/`x.com`/`bsky.app` 等共享托管主域上因同域/冷库将同名异人误合并的漏洞；禁止裸主域（`https://medium.com`、`x.com/share`）、猜测的 `${slug}.bsky.social` 和 `/post/...` 帖子链接成为强身份锚点；跨站合并前统一执行姓名/Wikidata QID/Substack UID 冲突一票否决。
  - **跨站准确识别**：修复 `same_as` 按字母序截断前 8 条导致 `wikidata.org`(`w`) 和 `x.com`(`x`) 被静默裁掉的 Bug（改为按身份锚点强度排序）；补齐 Wikidata `P856` 官方个人网站识别（此前只查 `P800`）；对齐 Python 端 `twitter.com`↔`x.com`、小写 QID 和兼容姓名变体（如 `Scott Alexander` ↔ `Scott Alexander Siskind` 同 QID）归并。

### 7. [#14 Discover 共享缓存](https://github.com/alexj11324/readerPod/issues/14) — `fix/14-discover-shared-cache` (`b45034c`)
- **删掉/简化的过度防御与历史遗留**：
  - 删除 `infra/workers/discover-prewarm.ts` 中 **132 行零调用的死预热常量/桩函数**（`169 -> 64 LOC`），仅保留 `410 Gone` 禁用原因与安全排空旧队列消息的 `drainLegacyPrewarmMessages()`。
  - 同步更新 `docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md`，将“7 天人工观测阻塞关单”调整为“永久 CI 静态+运行时防回归门禁 + 上线后常规观测”。
- **修复审计中挖出的 3 个真安全/隐私漏洞**：
  1. `/v1/stt/transcribe` 与 `/v1/reader-audio/audio/transcribe` 曾在鉴权和限流之前读取 R2 缓存（未登录/吊销 token 可直接读缓存转写稿）→ 改为先鉴权 + 限流再查缓存。
  2. `/v1/tts` 与 `/v1/reader-audio/audio/synthesize` 补齐 `verifyOptionalEdgeAuth`、限流与标准 `fetchDjangoContainer`。
  3. 全部 5 个 Edge R2 缓存（翻译、摘要、TTS、STT、正文提取）均未校验 `visibility_zone`/`privacy_zone`，可能导致 Zone B/C 私有内容读写公共 Zone A 缓存 → 统一通过 `isPrivateVisibilityZone(...)` 强制 `BYPASS` + `Cache-Control: private, no-store`。
- **真证明而非自证**：新增覆盖 15+ Worker 模块与 Django `discovery`/`ingestion`/`library`/`sync` 的**静态导入边界测试 + 运行时 Provider Spy 测试**，证明采集、推荐、卡片展示、保存、打开、同步触发 **0 次**翻译/摘要/TTS/STT 调用，官方播客 RSS enclosure 直连透传，用户主动点击按需功能与 Zone A 缓存命中完全正常。

### 8. [#32 后端计量](https://github.com/alexj11324/readerPod/issues/32) — `fix/32-backend-metering` (`b092fe7`)
- **删掉/简化的过度防御（0 定价/StoreKit 改动）**：
  - 删除 `infra/workers/cost-budget-guard.ts` 中 485 行手抄副本 `EDGE_SKU_REGISTRY`，直接 ESM 导入 `backend/apps/core/provider_pricing_registry.json` 作为唯一数据源（净减 ~850 行重复代码，消除漂移）。
  - 合并 `ai_companion/service.py` 与 `jev.ts` 中同一请求重复执行 2–4 次的冗余准入检查；将 `$0` 免费调用与已授权 `cache_hit=True` 读取从货币上限/kill-switch 误杀中解放（不再因为开启付费 kill-switch 就连缓存都读不了）；将 JS 浮点费用计算改为与 Python 一致的 `BigInt` 精确微美元向上取整。
- **修复 7 处真实计量与预算缺陷**：
  1. **失败退款后重试绕过计费**：旧实现复用 `idempotency_key` 时直接返回已退款记录，导致重试成功却计费 `\$0` 并绕过并发/预算；同时修复 LRU 驱逐导致的 `reconcile` `KeyError`。
  2. **缺少单 SKU 并发限制 & `reconcile` 异常泄漏**：补齐 O(1) `max_concurrency` 原子追踪（超限返回 429），并改为先校参再弹出活跃预占；TS 端升级为 O(1) 有界 LRU。
  3. **Edge 一次性守卫与提前记账**：切换为实例共享 `DEFAULT_EDGE_BUDGET_GUARD`，把 `reconcileEdgeAdmission` 移至 `try/finally`（上游失败/429/取消/超时均正确退款，`ai/summary.ts`、`ai/folio-chat.ts`、`firecrawl-recovery.ts` 补齐提前返回退款网）。
  4. **Folio 429 预算拒绝触发 HTTP 500 崩溃**：`CoReaderQuotaExceededErrorSchema.code` 漏了 `"budget_exceeded"` 导致 Pydantic 校验炸 500；延后创建用户消息防止拒绝留孤儿消息；按 `status=COMPLETED` 去重修复超时后无法重试；补齐并发配额锁与解析异常退款。
  5. **Jev 并发 `\$5/mo` 超卖**：补齐线程锁保护的 `_inflight_spend_usd`、kill-switch 与去重单飞锁。
  6. **翻译缓存命中在 100% 配额时被误拒**：改为先查缓存（命中 0 扣费），配额更新改用 `transaction.atomic()` + `F()` 原子累加，并接入 `BudgetAdmissionController`。
  7. **TTS/STT**：停掉 4xx 盲目重试风暴、重试休眠前释放 Fish 并发槽、给 STT 传入基于字节数的真实估算成本使 `budget_cap_usd` 生效。

### 9. [#346 Linux 测试结果](https://github.com/alexj11324/readerPod/issues/346)（承接 PR #348）— `chore/isolated-cloudflare-qa` (`e9b87aa`)
- **删掉/简化的过度防御**：
  - 去掉无法读回的黑洞设计（`fetch` 死返回 404、`scheduled` 丢弃返回值）、吞掉所有异常阶段的空 `catch {}`、跑一次就永久锁死 DO 的单次开关、`alarm()` 无限抛错重试和无意义的加密公证术语。
- **修复全部有效 Cubic 审查意见 & 补齐可查结果（0 发布门禁）**：
  - `wrangler.jsonc` 显式开启 `observability.logs.enabled`、`invocation_logs: true` 与 `traces.enabled: true`，并保持默认休眠、无公网路由/cron/生产绑定、`enableInternet: false`。
  - 新增纯只读不唤醒容器的 `getReceipt(slot?)` DO RPC 与受 `QA_RECEIPT_TOKEN` 保护（未配置默认 404）的 `GET /receipt[?slot=<ms>]`；所有跳过原因（`disabled` / `slot_mismatch` / `cron_mismatch` 等）与执行阶段（`startup_failed` / `exec_failed` / `command_failed` / `timed_out` / `passed`）及清理结果（`confirmed` / `unconfirmed`）均输出结构化 JSON 并持久化。
  - 修复 Cubic #1（`setAlarm` 失败回滚 `STORAGE_KEY` 不锁死 DO）、Cubic #2（所有清理日志/回执严格读取持久化 `state.slot` 与 `state.cron`）、Cubic #3（可查回执）、Cubic #4/#5（同步 README 与 `cron` 字段）；对于 Cubic #6（要求 pin `cloudflare/debian-trixie` digest），核实为 Cloudflare Containers 官方预分发托管基础镜像标识（非 Docker Hub 可变 tag），保留为默认值并记录在每条回执中。
  - 在 `infra/workers/__tests__/cloudflare-sandbox-smoke.test.mjs` 新增 **15 个自动单测**，由现有 `Backend CI` 自动运行，不改任何 workflow、不加任何发布门禁。

### 10. [#351 Cloudflare 超时](https://github.com/alexj11324/readerPod/issues/351) — `fix/351-cf-timeout` (`5657c99`)
- **精准逐跳诊断（日志 + Git 历史 + 精确 Docker cgroup 复现）**：
  - **Hop 1（Client → Worker → DO）**：~100–200ms（早期 DO 版本偏移已由 `--durable-objects-code-update-mode immediate` 解决）。
  - **Hop 2（容器启动 → Gunicorn `listen(8000)`）**：~1.2–2.5s，不是瓶颈。
  - **Hop 3（Gunicorn `listen(8000)` → Worker WSGI 导入 + 首次请求懒加载 `ROOT_URLCONF` → 进入 Django handler）**：**精确卡死在这一跳（28.4s–62.1s）！**
    - 铁证（Run `49885627210`）：`GET /v1/health` 在 +13.4s 暖了 Gunicorn Worker #1；4 秒后签名请求打到冷的 **Worker #2**，在隐式 `lite` 配额（`0.0625 vCPU = 1/16 核 / 256 MiB`）+ `--workers 2` 抢核 + 无 `.pyc` + 重型顶层导入叠加下，**62.1s 后才进入 Django handler**（早已撞穿 DO 的 31s 本地超时），而进入 Django 后 SQL + 迁移校验仅耗时 **2.1s**。
    - **本地精确 Docker 配额复现**：
      - 模拟旧 `lite`（`0.0625 vCPU / 256m`, `2w×4t`）：`req1_total = 62.73s`，**`req2_wait = 24.60s`**（精确复现第二 Worker 冷启悬崖）。
      - 现行 `origin/main` 在 `basic`（`0.25 vCPU / 1g`, `1w×8t`, `fd29c2e` + `67f42f4`）：`req1_total = 13.44–15.09s`，`req2_wait = 0.003s`，内存 `103 MiB / 1 GiB`。**31s/44s 超时在现行 `main` 已不复现！**
  - **Hop 4（Django → PlanetScale PG → HTTP 200）**：2.1s–5.2s（SQL 本身 0.3s–1.1s），不是瓶颈。
- **本分支顺手修好的 3 个真实冷启/可观测缺口（A/B 实测冷启再降 2.2–3.4s）**：
  1. **修好断裂的 `X-Request-Id` 跨跳关联**：Worker 此前对无头请求调用了两次 `resolveSafeRequestId`，发给 Django 的 UUID 和返给客户端的不一样，且 Django 从未回显或记录该头 → 用 `AsyncLocalStorage` 保证 1:1 透传，新增隐私安全的 `RequestIdMiddleware`（仅在慢请求 `>=1s` 或 `5xx` 记录无 PII 结构化日志）。
  2. **设置 `DjangoBackendContainer.pingEndpoint = "localhost/v1/health"`**：消除 `@cloudflare/containers` 启动探测每次打 `GET /` 吃 404 的噪音（同时特意未加 Gunicorn `--preload`，避免冷启抖动撞穿 `waitForPort` 的 20.1s `ECONNREFUSED` 硬上限）。
  3. **延迟 8 个重型 SDK 冷导入**（`typesafe_sdk`、`httpx2`、`boto3`/`botocore`、`bs4`/`soupsieve`/`markdownify`、`feedparser`）：启动加载模块 `1328 -> 1011`（**-317 模块**），Docker `basic` 实测 `req1_total` 从 `13.44–15.09s` 降至 **`11.64–11.89s`（-12% ~ -23%）**，RSS 从 `103 MiB` 降至 **`88.5 MiB`（-14.5 MiB）**。
  4. 删除零调用的废弃脚本 `scripts/render-pair-staging-config.mjs`。（注：`1c153a4` 已刚移除了 `readerpod-release-eligibility.yml` 和 `resume-readerpod-worker.yml`；剩余的 held custody 脚本暂保留，建议 #351 结案后单独走一次清理 PR）。
- **过期 PR 处置**：**PR #352** 与 **PR #356** 均已冲突、存在未解决 Cubic 缺陷、且修补的是已被 `AGENTS.md` §7 D7 废止的旧发布校验流程，建议**直接关闭不合并**。

---

## 四、共享文件重叠与推荐合并顺序

因为 10 个任务是并行在独立分支完成的，部分核心入口文件存在重叠（最主要为 `infra/workers/index.ts` 被 8 个分支触及，`backend/apps/audio/tts_providers.py` 被 4 个分支触及，`infra/workers/markdown-content.ts` 被 `#8` & `#297` 触及，`infra/workers/extract.ts` 被 `#297` & `#14` & `#32` 触及）。

为确保每次合并冲突最小、语义互补不互踩，推荐按以下 **4 个波次** 推进：

1. **Wave 1（零冲突 / 已有 PR，立即可推可合）**：
   - 更新并合并 **PR #348** (`chore/isolated-cloudflare-qa` @ `e9b87aa`) — 完全独立，零文件重叠
   - 打开并合并 **#12** (`fix/12-author-catalog` @ `136d33f`) — 完全独立，零文件重叠
   - 关闭过期 **PR #352** 与 **PR #356**
2. **Wave 2（基础设施底座与现有 PR）**：
   - 打开并合并 **#351** (`fix/351-cf-timeout` @ `5657c99`) → 合入后直接结案关闭 #351
   - 更新并合并 **PR #275** (`fix/markdown-table-cell-links-1215` @ `27a1e6e`)
   - 更新并合并 **PR #362** (`fix/6-mandarin-voice-catalog` @ `41f14a3`)
3. **Wave 3（核心 AI / 媒体链路，按序 rebase 合并）**：
   - **#8** (`fix/8-longform-translation` @ `fb2c5dc`) — 承接 PR #275 的 AST 链接校验
   - **#5** (`fix/5-streaming-tts` @ `5f3586b`) — 承接 PR #362 的音色目录校验
   - **#7** (`fix/7-podcast-transcript` @ `4eb9d82`) — 含 3 处轻量 Swift 守卫，走一次 macOS `iOS CI`
4. **Wave 4（全局治理与跨模块收口）**：
   - **#14** (`fix/14-discover-shared-cache` @ `b45034c`) — 合并 #7/#5 的 STT/TTS 鉴权与 Zone B/C 隔离 → 合入即关闭 #14
   - **#32** (`fix/32-backend-metering` @ `b092fe7`) — 承接 #5/#7/#8/#14，统一接入 `DEFAULT_EDGE_BUDGET_GUARD` 与原子计量

> 如果你确认，我可以直接帮你执行上述远端推送、更新 PR #362 / #275 / #348、创建其余 7 个 PR，并关闭过期的 PR #352 / #356（或按 Wave 1 → Wave 4 分批推进，确保每个 PR 在合并队列中 0 冲突通过 CI）。
