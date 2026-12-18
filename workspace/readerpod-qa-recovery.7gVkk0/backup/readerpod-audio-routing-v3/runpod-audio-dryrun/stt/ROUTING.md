# ReaderPod 播客转写 · 单集语言分流

**现状：仅离线方案，没有部署或启用模型。** 3 个模型供 ReaderPod 正常界面并列说明，统一标记“自部署 · Runpod / 未部署”，不可试听、调用或切换。用户决定是否保留；不会更改日常转写、默认提供商或账单。模型名和身份只来自固定清单，App 不接受任意推理地址、不保存平台令牌。下表是将来获得授权、完成供给验证之后的安排，不是当前生产配置。

## 先决定需不需要转写

1. 先确认访问权和版本，复用 ReaderPod 的 `TranscriptResolver` 验证 RSS 创作者稿、授权原始字幕和已有适用稿。已有可用文本不派 GPU；超时、授权未确认、非预期状态不能当成“没有”。没有合格稿，且用户已点播、云处理同意、音频授权、预算全部满足，才生成离线路由计划。
2. 确定整集语言。用户明确选英语或普通话优先；否则只用可信的单集语音信息。国家、设备地区、阅读语言、简繁体、节目标题、域名及单独的 `zh` / `zh-Hans` 不证明口语是普通话。已知中英混说或冲突混说证据优先保持自动识别；已知粤语不发 STT，也不当普通话。
3. 同一集一次决定：生成 `Decision`，用 `bind` 绑定已授权的内部身份；把媒体键、版本与租约放入原有任务。断点恢复必须核对原键、授权、版本与 attempt，不能在页面间切模型。用户明确改语种或版本改变时开新任务，旧回执受租约隔离。音频按既有传输页送出，不自行训练语言检测、重写切块、时间对齐或拼接算法。
4. 英语和普通话的未来方案先用多语基线（分别给 `en`、`zh`）；混说/不确定用 `auto`，不发强制语言参数。不知道语言不等于猜英文。返回时只对实际取得 `en` 和 `zh` 两种合法页级结果的 auto 任务使用标准多语标记 `mul`，保留原文、原始时间、非译文身份。只返回一种语言不能证明模型正确识别了混说；不可擅自在句中重标、猜测时间或承诺中英混说质量。其他无法校验组合保持未完成，不伪装成功。客户端是否原生显示 `mul` 仍待验证。

## 哪个模型做什么

|作用|权重与服务证据|为什么暂不成为默认|
|---|---|---|
|多语基线|[CohereLabs/cohere-transcribe-2.0-vllm](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-vllm)，[14 语种、自动识别、原生词级时间戳](https://huggingface.co/CohereLabs/cohere-transcribe-2.0)|没有真实播客质量、实际费用、4090/H100 吞吐和混说数据|
|英文候选|[Salesforce SOV-Transcribe-1](https://huggingface.co/salesforce-sovereign-intelligence/SOV-Transcribe-1) 权重卡 Apache-2.0，随仓 `vllm_plugin` / vLLM 0.32.0，`/v1/audio/transcriptions`|26.6B 总参数，BF16 仅权重约 53 GB，不按单张 24 GB 4090 可运行计算；H100 80 GB 也须先验证。官方 API 默认上限 600 秒，可配置 1800 秒，不是整集请求。未证明具备 ReaderPod 所需的词级时间戳|
|普通话候选|[Fun-ASR-Nano-2512-vllm](https://huggingface.co/FunAudioLLM/Fun-ASR-Nano-2512-vllm) 及[原权重](https://huggingface.co/FunAudioLLM/Fun-ASR-Nano-2512)均标 Apache-2.0；官方 vLLM 0.27.1，`/v1/audio/transcriptions`，别名 `fun-asr-nano`|官方仅记录 H100 测试样例；不等同于 1–3 小时播客、4090、时间戳或不同口音验收。普通话语音与简体输出是两件事，不能假设该接口保证简体或完整对齐。|

这些是指定权重发布者的许可声明，不能由代码库许可证反推所有权重。官方已提供推理服务入口，不代表服务已在 ReaderPod 部署。[云端 fun-asr-realtime](https://www.alibabacloud.com/help/en/model-studio/fun-asr-realtime) 是另一个按服务条款计费的接口，绝不继承 Nano 的开源许可或安装路径，不列为自部署候选。保留上游许可、告知及依赖审核。模型清单与固定 SHA 见 `plan-v2.json`，不是可执行部署脚本。按已锁定的 [Runpod 官方技能](https://github.com/runpod/runpod-plugins-official/tree/c3ea6d4613cdf776c6caaac5d63abaea01747bd0/plugins/runpod/skills) 中 router、serverless-deploy、vllm、build-template 与 cost-audit 逐项验证。沿用原包健康检查、按需启动和空闲归零约束，不能把不同 vLLM 版本当成共用镜像。

## 凭什么以后能切

- 当前没有获授权的真实测试集或 GPU 实测。以下为建议门槛，不是行业标准、已测结果或上线开关。用同一合法内容、同一人工参考稿和规范化方案，按真实节目分组留出。英语 WER、普通话 CER 单独与同版本 Cohere 比；混说以中英混合错误率 MER 和跨语种漏词为独立记录，**不进入单语切换**。
- 单访、多人圆桌、专名密集、嘈杂四类各至少 10 个不同的 60–180 分钟整集、5 个节目。每类必须相对降低错误率至少 5%，按节目聚合后单侧配对符号检验 p ≤ 0.05；不可用总体均值掩盖薄弱类别。按整集另外检查时间戳、长段漏字、边界复读、专有名词、简体输出、P95 延迟、真实 GPU 每有效音频小时成本（含冷启、重试、空闲）。任何未达到门槛的候选都不切。
- `review_only` 只判断脱敏评分摘要，有未完成事项就列出。即使返回空，也没有权力更改运行模型。仍须独立验证数据来源、可审计权重和实际服务可用性、原生回归、隐私与用户是否保留该项；模型不满足时继续使用现有获批路径，不自动跨服务重试。

## 本地复验

在 `runpod-audio-dryrun` 根目录，准备现有 ReaderPod 后端依赖，参见[原复验指引](README.md)。执行：

```sh
export PYTHONPATH="$PWD:/path/to/ReaderPod/backend"
python3 -B -m unittest -v stt.test_routing stt.test_contract
```

`registry.json` 是单独核验的上游信息样例，`previewPreferred` 仅表示基线的对照顺序，不是 UI 开关，也不是首选服务。现有受控注册与可用性决定真实入口。测试全部使用模拟音频和合成统计数据，不验证模型准确率，不向服务发送任何音频。
