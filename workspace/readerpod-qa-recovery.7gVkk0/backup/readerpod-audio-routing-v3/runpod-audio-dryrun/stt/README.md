# ReaderPod · Cohere Transcribe 2.0 长播客转写（离线验收包）
> [新增：单集语言分流、候选权重证据与验收门槛](ROUTING.md)

**这不是上线版本。** ReaderPod 的线上 API、提供商、预算、密钥均未修改。没有申请 GPU、购买服务、创建端点或卷，也没有向模型发音频。本包仅复验请求、传输、断点、授权边界与展示结构，不衡量模型准确率或速度。

## 已跑通什么

用 FFmpeg 生成 3 小时 1.25 秒静音，实际编解码 172,820,000 个采样点、19 个传输页。按真实 multipart 格式构造的最大请求 19,200,615 字节。第 9 页模拟 HTTP 503，关闭数据库重开，从第 9 页继续；前 8 页没有重发。总计 20 次内存模拟请求，0 次网络调用。最后一页的模拟词从 10,800,020 ms 开始；经现有 ReaderPod 解析器得到 19 个不同的 locator。模拟词来自测试代码，不是让静音“识别”出了内容。

早期复验在第 100 和 130 分钟暴露 1 个采样点的浮点时间误差。现用 FFmpeg 原生重采样、整数采样时基和 segment muxer；逐页校验实际内容长度，不能用中间 FLAC 头显示的整集时长。测试及长样本均保留，可重复运行。

## 离线复验

在解压后的 `runpod-audio-dryrun` 下执行。需 ReaderPod 的 backend 源码及已有 Python 依赖、FFmpeg；不需要密钥。验收基准：ReaderPod `d1448d53e4af99747726d2477418f61487f39610`，Python 3.12.16、httpx 0.28.1、FFmpeg 7.1.6。单元测试在后端联合候选上另跑一遍。不要使用 `-O` 关闭断言。

```sh
export PYTHONPATH="$PWD:/path/to/ReaderPod/backend"
python3 -B -m unittest -v stt.test_contract
python3 -B -m stt.dry_run
```

可选：已有 PyYAML 6.0.3 和 jsonschema 4.26.0 时，准备[官方 V2 OpenAPI 原文](https://docs.runpod.io/api-reference-v2/serverless/create-a-serverless-endpoint.md)的离线副本。运行 `python3 -B -m stt.dry_run /path/to/rp-ep.md`，输入文件 SHA-256 必须匹配 `evidence.json`。当前静态结果为两个候选请求均合法，六个反例均被拒绝；不代表库存和运行时已通过。FFmpeg 版本变化可导致压缩字节与摘要变化。

- `profiles.json`：固定版本、媒体规格、价格假设和互斥 GPU 方案；`dry-run.json`：仅供审阅的两个 V2 请求结构。
- `fixture.json`：服务端私有合成请求身份、GPU 模拟响应和末页输出；`evidence.json`：三小时验收结果。
- `references.json`：官方文档、技能、镜像、模型和各自的版本记录；`common/` 与 TTS 共享。

## 为什么不另造模型服务

[Runpod 官方技能](https://docs.runpod.io/get-started/agent-skills)按 [2.6.0 / c3ea6d46](https://github.com/runpod/runpod-plugins-official/tree/c3ea6d4613cdf776c6caaac5d63abaea01747bd0/plugins/runpod/skills)核对了 router、serverless-deploy、vllm、build-template、cost-audit 和直连负载均衡说明。使用[官方 Cohere vLLM 检查点](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-vllm/tree/faabecdb2427a8a7d2ea1715927cb8cf8caf4f25)和指定的 [vllm/vllm-openai:cohere-asr-v2](https://hub.docker.com/layers/vllm/vllm-openai/cohere-asr-v2/images/sha256-6aeb193125b6d13449d20a6d85c570a3d3040c8064650a54dcad5a1e62efc03a)，不用通用聊天模板或 latest。索引和 linux/amd64 清单分别固定。模型、代码、分词器指定相同 40 位 revision；启用离线模式和只读模型缓存预期，任何缺失均停止，先审查该版远程代码再允许加载。缓存不在 V2 请求里创建，不能用 main 或另购卷凑合。镜像的构建标签不等于已复验对应源码。

[Runpod 直连](https://docs.runpod.io/serverless/load-balancing/overview)适配现成的 `POST /v1/audio/transcriptions`。文件名固定 audio.wav，上传 16 kHz、单声道、16 位 PCM，model=cohere，response_format=verbose_json，timestamp_granularities[]=word；指定受支持的源语言时传 language，auto 时省略。拒绝缺词级时间、非有限值、混乱的时间、未知语言或未经证实的混合语言；不猜说话人和词边界。真实镜像的自动检测、时间戳格式、标点和多语种须另验。模型自带的 35 秒窗口、5 秒重叠和 vLLM 调度照用，不自行实现声学切分、VAD、词级对齐、批处理或模型服务器。没有将大卡高吞吐示例的 1024 序列直接套给 24 GB 卡。

整集 3 小时 PCM 超过 345 MB。LB 请求/响应上限为 30 MB；这里各保守限 28 MB，用 [FFmpeg segment](https://ffmpeg.org/ffmpeg-formats.html#segment_002c-stream_005fsegment_002c-ssegment) 每 600 秒作为一个独立**传输与重试单元**，不是模型内部的声学窗口。模型无法跨 HTTP 请求共享上下文；上线前必须用有授权的真实长音频检查每个边界前后是否断词/漏词，若不通过，改用已有章节、成熟上游切分器或官方长音频通道重新评估，不编造对齐。应用侧沿用 ReaderPod 的展示分组工具 `FishAudioSTTService._coalesce_word_segments`（只调本地纯方法，不实例化或请求 Fish）及现有 `TranscriptResolver`、`TranscriptTrack` 和原生 done 内容格式。

## 真实接入边界（未开启）

1. 现有字幕、RSS 和发布方稿优先。已有提供方暂时故障不能触发付费转写。仅用户明确点播、同意云处理、权限与预算均通过才允许派单。服务端按可信账户和文章版本解析有权读取的音频，校验每跳地址、重定向、内容类型、时长和字节上限。拒绝任意外部输入地址、清单、文件协议或内网资源；示例只读自身合成的本地文件。
2. 身份与 TTS 共用 `common.media`：用途、账户、文章、版本、原音频字节 SHA-256、模型和 revision、语言、处理参数组成私有 key。两条同一地址的不同录音不可复用；同一音频更换临时签名不改变 key。不能把现有 URL+语言缓存或旧 60 MiB 下载器直接接进来。GPU 只接收音频和必要模型参数，不接收原 URL、账户、文章 ID、私有缓存键或 App 登录令牌。由既有获准的服务端网关注入 Runpod Bearer；不向 vLLM 另设第二个 API key。不记录请求正文、音频、文字稿、URL 或认证头。
3. 复用现有任务、用户和删除事务锁。提交、每页派发、读写结果和交付前重验 owner、内容版本、授权、删除请求以及 (key, job_id, attempt)。相同请求复用同一活动任务；只有明确失败后才能增加 attempt。取消后删除私有暂存，旧响应一律作废，再启动需新 job_id。先在私有短时存储按页摘要保存，全部通过解析后才发布完成态。断线不代表上游未计费，不盲重发。示例 SQLite 只是断电/恢复测试夹具，不能用于生产任务表；未实际写 PG、R2 或 SSE。
4. 原 API 对接时保持状态、心跳、分段、done 或 error。LB 不提供持久异步工作流；不能让 iOS 维持一条三小时连接，也不能在 Worker 内整集缓冲。转写作业独立于播放端，断线按现有账户任务查询已确认的状态。旧服务默认保持不变；未知 SKU 当前会被 ReaderPod 预算策略拒绝，不能绕过。

## 未来实测与预算门槛

- 先单卡 RTX 4090（ADA_24），H100 80GB HBM3（ADA_80_PRO，排除 NVL、PCIe）仅作同模型备选，不能同时创建或自动涨价切换。[V2 GPU 目录](https://docs.runpod.io/sdk/configuration/gpu-types)需再次核对候选池成员、库存、报价、驱动和 CUDA 13.0+，并在获准后核对实际卡型。每个配置最少 0、最多 1 个 worker，空闲 5 秒、初始化 180 秒，关闭 FlashBoot；无常驻 worker、无卷。8000/http、/health；无可用 worker 等待约两分钟与处理上限 5.5 分钟不同。网关/客户端可能更早超时，候选单页读取预算 315 秒；实测冷启动超限就保留失败态，不能报成功。
- [公开价](https://www.runpod.io/pricing)仅作假设：Flex 4090 $1.34/小时，H100 $5.89/小时。每完成一小时音频的算力费 = 时价 × 各实际计费窗口向上取整后的秒数之和 ÷ 成功交付的音频秒数。若交付一小时音频恰好计费 60 秒，分别约 $0.0223、$0.0982，**不是实测转写价格**。H100 的计费秒数需小于 4090 的 22.75% 才有算力成本优势。冷启动、失败重试与空闲计时都算；另核[临时磁盘、网络和网关](https://docs.runpod.io/serverless/pricing)等成本，不以空闲归零推断零费用。
- 只有预算、供应商处理条款、私有入口、应用同意与数据删除流程通过后，才可另做真实验证：核验镜像和模型文件摘要、首个 /health 200、官方 samples 测试、中英短句及 1/3 小时播客；检查时间轴、跨页断词、取消与断点、同账户隔离、全链路空闲归零及费用。先单请求，预算允许再逐档测 8、16、32、64 并发，记峰值显存、冷/暖 p50 和 p95、音频秒/墙钟秒、过载失败、每完成音频小时总价。未通过前不开生产。
