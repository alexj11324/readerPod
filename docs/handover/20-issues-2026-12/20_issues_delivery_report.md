# ReaderPod 20 Issues 总交付与验收报告（第一批 + 第二批）

> **最终结论**：全部 **20 / 20 个 Issue** 已完成审计、去过度防御整改、修复、单测/契约校验、通过 Mergify 合并至 `main`（最新提交 `ccfd58a`）、经 `Backend CI` 自动发布至 Cloudflare 生产环境，并全部 **关闭（`OPEN_COUNT = 0`）**。
>
> **严守红线**：全程 **0 新增 Django migration**（`APPLIED_MIGRATION_SOURCE` 未漂移，无一单触发 PlanetScale 变更阻断）、**0 修改 `.github/workflows/`**、**0 修改真实付费墙名单（`discover_owner_paywall.json`）与审批流**、**0 修改 `ios/`**、**0 读取真实用户邮件或生产真实数据**。全部 20 个临时 git worktree 已清理完毕。
>
> **后续只读运维复核与交接说明**：详见同目录 [`README.md`](./README.md)（包含 `#421` 生产密钥绑定/Email Routing 实查阻塞、`#336` 已有证据与外部留存未知项分离，以及 `#7` 可选 Swift 补丁 [`issue7_ios_optional.patch`](./issue7_ios_optional.patch) 交接说明）。

---

## 一、三态诚实区分（CI Passed / Deployed / Live-Verified）

遵循 `AGENTS.md §7 D7`，严格区分三种状态：

1. **CI Passed**：全部 **20 / 20 PR** 在合并前均通过 `Backend CI Gate`（Django lint + Postgres 16 + OpenAPI/Edge contract-check + Cloudflare Worker Guard/Golden Corpus/AI Eval）、`Verify Spec Kit`、`GitGuardian` 与 Mergify Merge Queue。
2. **Deployed（自动发布）**：全部 **19 / 19** 涉及线上后端/Worker 代码的合并均自动触发并成功完成 `Backend CI` -> `Publish ReaderPod Backend`（`#346` 仅涉及隔离 QA 目录 `infra/qa/cloudflare-sandbox/`，不触及主生产部署，CI 全绿）。
   - Cloudflare 生产部署确认：`readerpod-edge-gateway` 最新部署 ID `af1c15ca-fc5e-48c6-8f69-fdc960d05e30`（version `c7bd4fa9-00fa-4ef8-a3bc-24a9abbc76cf`，`2026-12-17T01:10:40Z`），绑定自定义域名 `getreaderpod.app` 与 `api.getreaderpod.app`。
3. **Live-Verified（线上只读回读，基于最新 `ccfd58a`）**：
   - `GET https://api.getreaderpod.app/v1/health` 与预览域 `/v1/health` -> **`200`**（`{"status": "ok", "service": "readerpod-backend", "version": "0.7.0"}`）
   - `GET https://getreaderpod.app/privacy` 与 `https://api.getreaderpod.app/privacy` -> **`200`**（`3885` bytes，直接由 [`infra/workers/legal-pages.ts`](../../../infra/workers/legal-pages.ts) 输出版本化披露，`#336` 已生效）
   - `GET https://api.getreaderpod.app/v1/integrations/forwarding/inbox`（未登录）-> **`401`**（`#421` fail-closed 已生效）
   - `POST https://api.getreaderpod.app/v1/sync/account/erasure-requests`（未登录）-> **`401`**（`#336` fail-closed 已生效）
   - `GET` & `POST https://api.getreaderpod.app/v1/discover/catalog/operating-policy`（无密钥）-> **`401`**（`#301` fail-closed 已生效）
   - `GET /v1/discover/feed?limit=5` -> **`200`**（`3.62s`，`#292`/`#294`/`#299`/`#301` 在线正常）
   - `GET /v1/reader-audio/audio/voices?language=zh` -> **`200`**（`#6` 音色目录与 R2 试听命中在线正常）
   - 注：涉及真实用户账号、真实付费商用模型 API（STT/LLM/TTS）、第三方服务商留存承诺、Cloudflare 生产密钥/Email Routing 补齐以及签名 iOS/TestFlight 真机验收的项目，在隔离合成数据与自动化门禁中已验证，**生产实人/外部链路保持诚实标记为 Unverified（见第四节及 [`README.md`](./README.md)）**。

---

## 二、第二批 10 个 Issue 交付明细（全部已合并、自动发布、关单）

> 严格遵守执行顺序：**`#294` 先于 `#292`**，**`#341` 先于 `#301`**。

| # | Issue | PR | Merge Commit | `Backend CI` & Publish Run | 交付核心与去除的过度防御 | 关单状态 |
| --- | --- | --- | --- | --- | --- | --- |
| 11 | [#421 邮件收件箱归属](https://github.com/alexj11324/readerPod/issues/421) | [PR #450](https://github.com/alexj11324/readerPod/pull/450) | `90a99da` | `49940300611`（Deployed） | 以 Django `NewsletterAlias` 为唯一归属权威，移除 Worker 侧不安全/未鉴权透传与默认通配；新增双合成账号（Alice/Bob）跨账号隔离与防伪造验证（0 读真实邮件），见 [`backend/apps/extended/tests/test_forwarded_newsletter_ownership.py`](../../../backend/apps/extended/tests/test_forwarded_newsletter_ownership.py)。后续只读运维实查发现生产端 `EMAIL_WORKER_SECRET`、`READERPOD_NEWSLETTER_DOMAIN` 与 Email Routing Worker 规则尚未绑定（详见 [`README.md`](./README.md) 及 Issue `#421` 记录）。 | **CLOSED**（线上未登录 `401` 已验证；生产绑定缺口已登记） |
| 12 | [#354 正文保存](https://github.com/alexj11324/readerPod/issues/354) | [PR #395](https://github.com/alexj11324/readerPod/pull/395) | `23af23a` | `49938787067`（Deployed） | 接续 PR `#395` 后端，确保仅在可读正文持久落盘/R2 可读后 API 才返回“已保存”；移除顶层 `botocore` 冷启导入污染（改用 [`backend/apps/library/storage.py`](../../../backend/apps/library/storage.py) 懒检查 `is_storage_read_error` 守住冷启门禁）。 | **CLOSED** |
| 13 | [#294 推荐分页](https://github.com/alexj11324/readerPod/issues/294) | [PR #449](https://github.com/alexj11324/readerPod/pull/449) | `821126d` | `49940798996`（Deployed） | 消除刷新重复全表读与游标漏条，新增请求级去重缓存、完整无漏遍历及失败后原游标续跑；修复空 `recent_signals` 时 `signal_ref_now` 泄露墙钟导致 PG16 游标偏移的隐蔽 Bug，见 [`infra/workers/__tests__/discover-pagination-issue294.test.mjs`](../../../infra/workers/__tests__/discover-pagination-issue294.test.mjs)。 | **CLOSED** |
| 14 | [#292 推荐目录超时](https://github.com/alexj11324/readerPod/issues/292) | [PR #454](https://github.com/alexj11324/readerPod/pull/454) | `279ee0c` | `49942495517`（Deployed） | 在 `#294` 之后定位并根治热路径缩放瓶颈（而非单纯拉大超时）：并行化 `matchesCatalogJevEvidence` 与共享 `loadFacts()`、将 `source-directory` 的作者/Substack 查询改为有界 `IN (...)` 常量次查询、用相关 `EXISTS` 替代全表 `IN` 子查询。 | **CLOSED**（线上 feed `200` / `3.62s` 已验证） |
| 15 | [#291 抓取积压续跑](https://github.com/alexj11324/readerPod/issues/291) | [PR #278](https://github.com/alexj11324/readerPod/pull/278) | `5a00c74` | `49941697755`（Deployed） | 接续 PR `#278`，实现分批审稿检查点与中断后原位续跑，确保积压稿件不丢失、不触碰手动触发入口，且移除原草案中过度耦合的阻断逻辑。 | **CLOSED** |
| 16 | [#341 来源自动恢复](https://github.com/alexj11324/readerPod/issues/341) | [PR #440](https://github.com/alexj11324/readerPod/pull/440) | `d3f1884` | `49936932261`（Deployed） | 统一 Worker 与 Django 的付费墙覆盖恢复逻辑，验证仅被付费墙规则拦下的来源移出后自动恢复采集，同时保证手动停用/撤回来源保持停用；不修改真实付费墙名单。 | **CLOSED** |
| 17 | [#301 运营配置热更新](https://github.com/alexj11324/readerPod/issues/301) | [PR #313](https://github.com/alexj11324/readerPod/pull/313) | `ccfd58a` | `49947746934`（Deployed） | 在 `#341` 之后接续 PR `#313`：去除原草案越界修改付费墙名单/双人审批仪式与新增表迁移，复用现有 `DiscoveryFeedSnapshot` 实现 **0 迁移** 的 `source_overrides` / `publisher_tiers` / `concentration_limits` 热更新、乐观锁（409）、瞬时回滚、跨语言 SHA-256 摘要校验与持久化审计（[`backend/apps/discovery/operating_policy.py`](../../../backend/apps/discovery/operating_policy.py)、[`infra/workers/discover-operating-policy.ts`](../../../infra/workers/discover-operating-policy.ts)）。 | **CLOSED**（线上无密钥 `401` 已验证） |
| 18 | [#299 媒体占比验收](https://github.com/alexj11324/readerPod/issues/299) | [PR #444](https://github.com/alexj11324/readerPod/pull/444) | `0e00f46` | `49938803583`（Deployed） | 不重写既有规则，补齐别名归一化、跨页、刷新时的 `5%`/`10%` 上限与独立站每日 2 篇上限端到端验收，并修复实测发现的边界 key 拆分缺陷，见 [`infra/workers/__tests__/discover-publisher-ceilings-acceptance.test.mjs`](../../../infra/workers/__tests__/discover-publisher-ceilings-acceptance.test.mjs)。 | **CLOSED** |
| 19 | [#337 PDF/EPUB 读取](https://github.com/alexj11324/readerPod/issues/337) | [PR #344](https://github.com/alexj11324/readerPod/pull/344) | `a90b200` | `49936201228`（Deployed） | 接续 PR `#344`（不碰 iOS），验证签名 Library 响应原样保留 PDF/EPUB 文件类型、同账号可稳定重开与下载原文件、跨账号严格拒绝。 | **CLOSED** |
| 20 | [#336 翻译保留与删号](https://github.com/alexj11324/readerPod/issues/336) | [PR #377](https://github.com/alexj11324/readerPod/pull/377) | `4175ecc` | `49946448121`（Deployed） | 沿用 PR `#377` 并关闭已废止的草稿 PR `#371`：去除阻塞发布的 `0003` migration 与加密仪式，保留 `#8` Zone A 公共译文缓存，隔离 Alice/Bob/Zone A 实测证明删号只清目标账号私有译文与文件；补齐 AI Gateway 隐私请求头、`GET /privacy` 直出披露，并在 [`specs/006-ios-ipados-sync-and-data-portability/account-erasure-verification.md`](../../../specs/006-ios-ipados-sync-and-data-portability/account-erasure-verification.md) 及 [`README.md`](./README.md) 单列已有证据与 5 项服务商留存未知项（0 动真实数据）。 | **CLOSED**（线上 `/privacy` `200` 已验证） |

---

## 三、第一批 10 个 Issue 交付明细（全部已合并、自动发布、关单）

详细逐项审计见同目录 [`10_issues_audit_and_delivery.md`](./10_issues_audit_and_delivery.md)；以下为最终落库与发布凭证：

| # | Issue | PR | Merge Commit | `Backend CI` & Publish Run | 关单状态 |
| --- | --- | --- | --- | --- | --- |
| 1 | [#7 播客转写](https://github.com/alexj11324/readerPod/issues/7) | [PR #423](https://github.com/alexj11324/readerPod/pull/423) | `2d76c21` | `49939614382`（Deployed，纯后端+Edge） | **CLOSED** |
| 2 | [#8 长文翻译](https://github.com/alexj11324/readerPod/issues/8) | [PR #429](https://github.com/alexj11324/readerPod/pull/429) | `096f838` | `49931475366`（Deployed） | **CLOSED** |
| 3 | [#5 流式朗读](https://github.com/alexj11324/readerPod/issues/5) | [PR #432](https://github.com/alexj11324/readerPod/pull/432) | `9bcd729` | `49933975320`（Deployed） | **CLOSED** |
| 4 | [#6 音色目录](https://github.com/alexj11324/readerPod/issues/6) | [PR #362](https://github.com/alexj11324/readerPod/pull/362) | `14a0572` | `49930580785`（Deployed + 线上试听 R2 MISS->HIT 验证） | **CLOSED** |
| 5 | [#297 Markdown 提取](https://github.com/alexj11324/readerPod/issues/297) | [PR #275](https://github.com/alexj11324/readerPod/pull/275) | `4346bf9` | `49930609482`（Deployed + 线上 Wikipedia 表格/图片提取验证） | **CLOSED** |
| 6 | [#12 作者目录](https://github.com/alexj11324/readerPod/issues/12) | [PR #420](https://github.com/alexj11324/readerPod/pull/420) | `88cb093` | `49930310016`（Deployed） | **CLOSED** |
| 7 | [#14 Discover 共享缓存](https://github.com/alexj11324/readerPod/issues/14) | [PR #436](https://github.com/alexj11324/readerPod/pull/436) | `f32c52a` | `49936687586`（Deployed） | **CLOSED** |
| 8 | [#32 后端计量](https://github.com/alexj11324/readerPod/issues/32) | [PR #443](https://github.com/alexj11324/readerPod/pull/443) | `5884e7d` | `49938696755`（Deployed） | **CLOSED** |
| 9 | [#346 Linux 测试结果](https://github.com/alexj11324/readerPod/issues/346) | [PR #348](https://github.com/alexj11324/readerPod/pull/348) | `31dc25a` | `49929768746`（CI Passed，隔离 QA 零发布门禁） | **CLOSED** |
| 10 | [#351 Cloudflare 超时](https://github.com/alexj11324/readerPod/issues/351) | [PR #422](https://github.com/alexj11324/readerPod/pull/422) | `7aa8c7e` | `49930296619`（Deployed + 已关废止 PR `#352`/`#356`） | **CLOSED** |

---

## 四、交接分工与未越界事项

1. **Dot 负责轨道（本交接不重复处理）**：正式登录、签名 TestFlight（含 Apple TN3194 / Clerk 删号完整链路）、iOS 端验收、`#399` 付费墙统一（`discover_owner_paywall.json` 未改动）。
2. **`#7` 可选 3 文件 iOS 防重转写补丁**：原样保存在 [`issue7_ios_optional.patch`](./issue7_ios_optional.patch)，仅交接不合并、未应用到 `ios/`。
3. **`#421` 生产转发端到端前提阻塞**（详见 [`README.md`](./README.md)）：`readerpod-edge-gateway` 生产环境尚未绑定 `EMAIL_WORKER_SECRET`、`READERPOD_NEWSLETTER_DOMAIN`、`getreaderpod.app` 的 Email Routing Worker 规则及 `mail.getreaderpod.app` MX，且无授权隔离测试地址。
4. **`#336` 外部留存未知项**：已在 [`README.md`](./README.md) 与 [`specs/006-ios-ipados-sync-and-data-portability/account-erasure-verification.md`](../../../specs/006-ios-ipados-sync-and-data-portability/account-erasure-verification.md) 中将已有证据（含只读 `readerpod-ai-gateway` `collect_logs: true` / `zdr: false` 快照）与 5 项仍未证实的外部留存未知项分开列明。
