# ReaderPod Issue #12 交接文档(Devin → Codex)

生成时间:2026-12-11 19:05 EST。本文件是 Issue #12(多源作者书目聚合)未竟工作的完整交接。

## 1. 任务目标(未变)

Matter 式人物关注:作者书目必须准确聚合作者真实的跨平台作品——不收普通 X 帖子/评论、不错收他人作品、不浅尝辄止只抓第一页、不以"一个作者成功"为完成标准。终态:实现合并(绿灯)、经 CI/CD 部署、release 最新版本、生产端真实数据+真机验证、关闭 Issue #12。

Alex 的硬性要求:
- 文章要抓全(穷尽,至少 20+),评论/普通 X 帖不抓,只抓 X article
- 不允许 mock/fake,必须走通正式流程
- PR 在可用之前保持 draft;merge 后须 release 最新版本
- 一切生产 seed/部署/合并/付费跑量需要明确授权

## 2. PR 栈与分支现状

- [PR #181](https://github.com/alexj11324/readerPod/pull/181) open,栈位置 1
- [PR #197](https://github.com/alexj11324/readerPod/pull/197) open,栈位置 2
- [PR #205](https://github.com/alexj11324/readerPod/pull/205) DRAFT,栈位置 3,分支 `feat/issue12-multi-source-author-feeds`,头 `3191b28`——主实现分支
- `feat/issue12-deadline-continuation`(头 `2a6b2c9`)——deadline 工程第一迭代+harness 批次保真
- `feat/issue12-deadline-v2`(头 = 最新)——协调端六项审查缺口的修复,**未完成的最新工作**
- 本交接分支 `handoff/issue12-evidence`——全部证据产物

注意:deadline 两个分支的工作**尚未合并回 #205 分支**,需要 rebase/合并。

## 3. Matrix A(全量召回 pilot)——已完成

1000 种子冷启动全量运行,93 分钟全保真(零时间压缩),2001/2001 消息,**零失败零重试零丢失**,队列账目精确对平(1000 首轮+1000 重验+1 触发)。

核心数据:
- admitted 547 / incomplete 453 / missing_registry 0
- 分类:substack 207/250、independent_blog 120/150、traditional_media 149/350、medium 21/200
- 1029 条身份记录共产出 **65,675 部作品**;100 位作者书目 ≥100 部,363 位 ≥20 部
- 顶部深书目:Patrick Breyer 2944、Zack Beauchamp 2008、Anil Dash 1979、Scott Alexander 1956、Cory Doctorow 1769、Constance Grady(跨平台合并)1704、Daring Fireball 1732
- exhausted 53 / partial 944(partial=续爬台账开放,matrix 单轮边界,非失败)/ failed 3

**正确标签**:Matrix A 是"串行召回 pilot at intended runtime 6cf7b6e with narrowly analyzed lazy-import contamination surface"——不是 pristine frozen runtime,不能作为最终生产保真证据。污染面:vox/atlantic 适配器在运行中增加了 +4/+7 行纯 deadline 守卫(冻结调用方永不传 deadlineMs,行为字节级等价);x-articles/bluesky 零 diff。

产物(本分支 `handoff/matrix-a/`):
- `matrix-a-summary.json` 原始(sha256 d10365cce165523c…,其中 git_head_sha 错误地报了运行后分支头)
- `matrix-a-summary-corrected.json` 溯源修正版(显式 runtime_frozen_sha 6cf7b6e + 污染面标注)
- `matrix-a-r2.json.gz`(77MB,解压后 310MB,sha256 b959b49e…,8331 个 R2 对象)
- `matrix-frozen-checkout-hashes.txt`(冻结检出 62 文件哈希)
- `matrix-postlaunch-commits.txt`(运行后 13 个提交的机械清单)

## 4. 覆盖层试点(中间试点,非最终验收)

34 行固定样本(v3b 种子)在 `2a6b2c9` 运行完成(325 秒):admitted=29 incomplete=1 missing=0,清单 sha256 `554beefb0bf6812517c41a62ca90e87c68e8f25b77c84665fc48ab9678d3d734`(已经协调端审计:34/34 键精确、零虚构 feed、零答案泄漏)。

**已知账目问题**(未查):total_rows 30 vs 种子 34;进程 325 秒即退出(重验消息未入队,原因未查)。

**最终 B 阶段必须在最终 SHA 的专用不可变验证副本重跑**,对比 pinned 基线(`proofs/issue12-external-baselines.json`,34 行/30618 URL,sha256 0144b3655fac…),用 `infra/scripts/matrix-baseline.mjs` + `BASELINE_EXTERNAL_PATH` 环境变量。

## 5. 协调端验收要求(必须全部满足才能 merge)

协调会话 `c4d3b384f43d4f31b3d6005a5929a405` 是独立验收方,其全部要求:

### 5.1 证据包四部分
- A. 全量冷启动动态运行(已完成,上述标签)
- B. 34 行覆盖层固定样本对比 pinned 基线(**未完成**——两层分离:动态交集统计标注 discovery-miss;固定样本跑 enrichment 验证召回/精度/身份合并/续爬/成本)
- C. X 机制控制单独成区:@X 85、@github 17、@balajis 3、@Sven_Beckert 0 + 普通帖负控(**balajis 5 + github 2 条目标句柄语义拒绝**,修正后计数,证据在 `proofs/x-negative-real-gate-v2.json`,协调端独立复核通过)
- D. 聚焦证明(healing/并发/续爬)引用或重跑于最终头

### 5.2 deadline 工程六项硬缺口(实现要求)
1. **checkpoint 指纹校验**——陈旧/重复续爬与当前台账指纹比对,不符即 ack 不重跑(v2 已实现)
2. **原始 job shaping 传播**——disablePaidFallback/seed 证据必须进 continuation,免费校验块不得链入付费回退(v2 已实现)
3. **语义链触发**——按观测到的开放续爬状态链接,非墙钟邻近(v2 已实现:开台账即链+深度帽 50)
4. **deadline 覆盖不全**——WordPress/Ghost 分页、discoverHtmlIndexArticlesWithPagination 接受参数但不执行;google/跨平台/feed/identity 大阶段无协作预算(**未实现**)
5. **畸形消息先校验**——批次准入前 validation,毒消息 ack/drop 不重试(v2 已实现)
6. **租约时序证明**——续爬入队在租约释放前,聚焦证明须展示有界竞争后精确恢复(**证明未写**)

### 5.3 冷启动 harvest 也须 15 分钟覆盖
`author_cold_start` 选择/收割本地 9.5-11 分钟已逼近墙钟。生产模型须两阶段覆盖:(a) selection/harvest deadline-aware/有界并行/检查点拆分,或显式降级+manifest 分类 quota gaps;(b) enrichment 分块续爬(已基本完成)。(**未实现**)

### 5.4 聚焦证明最终须演示
checkpoint 指纹陈旧/重复 ack、免费源传播、精确游标恢复(非重启)、终态链抑制、畸形消息处理、多消息批次未启动重排、有界租约竞争后恢复。

## 6. 已验证的关键机制(可直接引用)

- 同作者租约:R2 CAS(create-if-absent/etagMatches),重叠重验重调度而非并发重复写,30min TTL 防崩溃残留——耐久测试 `infra/workers/__tests__/author-enrich-lease.test.mjs` 3/3
- deadline 批次准入/续爬链/穷尽抑制:`author-enrich-deadline.test.mjs` 4/4(在 continuation 分支;v2 改动后需重跑)
- 普通帖负控:真实 verifyXArticleCandidates 对 balajis/github 普通帖 0 收录
- 比较器:personId 永不作身份证据、同名 slug 撞键降级诊断、cutoff 三分裂(post_cutoff_unscored/proven_false_positive/temporal_unknown)、合并语义精确(merged 须 ≥2 平台验证同人)
- constance 生产形态正例 1699/1699 召回(协调端独立复核)
- 类型检查 0 错误,全套件此前 692/692(7166837 时)

## 7. 工程纪律(部署门硬性)

- 禁止 `Math.random(`(用 crypto.randomUUID)、禁止 `passThroughOnException` 字面量(包括测试)、禁止 `as unknown as` 双转——infra/workers 全域扫描
- CI-only 生产部署,禁止本地 wrangler deploy
- 一任务=一 worktree=一分支=一 PR
- 验证运行必须在**冻结副本**进行,启动时捕获 SHA+dirty 态,不得在运行中编辑同树文件(本次 matrix 污染的教训)

## 8. 下一步操作序列(建议)

1. v2 分支 rebase 到 #205 分支或合并;重跑 deadline/lease 测试
2. 实现 gap 4(剩余循环 enforcement)+ harvest 15min 模型
3. 写聚焦证明套件(5.4 全部要件)
4. 全套件+typecheck 于最终头
5. 专用不可变副本重跑最终 B 阶段覆盖层 + matrix-baseline 对比
6. 组装四区终稿产物(含 X 控制区修正计数 balajis5+github2)
7. 交协调端验收 → Alex 授权 → merge → CI/CD 部署 → release → 生产验证 → 关 Issue #12

## 9. 关键文件位置

- harness:`infra/scripts/coldstart-validation.mjs`(批次保真版在 continuation/v2 分支)
- 比较器:`infra/scripts/matrix-baseline.mjs`
- 消费者:`infra/workers/author-registry.ts` processAuthorEnrichQueueBatch + enqueueAuthorDeadlineContinuation
- 富化核心:`infra/workers/authors.ts` enrichAuthorAndPersist / handleAuthorEnrichQueue(13000+ 行,续爬游标架构:substack /api/v1/archive cursor、deepwalk:// token、x-articles:// token,consumedLedgerTokens 消费语义)
- 适配器:`author-vox-archive.ts` / `author-atlantic-archive.ts`(懒加载)
- 队列生产配置:`infra/wrangler.jsonc`——max_batch_size 10/max_batch_timeout 5/max_retries 5/DLQ 有,cpu_ms 默认
