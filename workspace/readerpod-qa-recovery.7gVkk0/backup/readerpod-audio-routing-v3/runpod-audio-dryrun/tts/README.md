# ReaderPod · 在 Runpod 自部署命名音色

这是**离线验证材料**，不是已建端点、可直接上传的镜像或带密钥的服务。没有创建任何云资源、部署收费 GPU、下载模型权重、生成真实语音或切换 ReaderPod 默认服务。实际音质、首包、吞吐、长文自然度、冷启动和单价均未实测。需要确定选项并获具体费用授权，再做一次真实试音。

## 怎么选

| 顺序 | 模型 | 此适配器允许的预设名 | 出音 |
| --- | --- | --- | --- |
| 首选候选 | [Ming-3.0-tts-0.5B](https://huggingface.co/inclusionAI/Ming-3.0-tts-0.5B)，稠密版，不是 Tiny | en-US: US_Emma；en-GB: UK_Charlotte、UK_George；zh-CN: 灵小柔、灵楷 | 44.1 kHz |
| 主动选择 | [Qwen3-TTS-12Hz-1.7B-CustomVoice](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice) | en-US: ryan、aiden；zh-CN: serena、vivian、uncle_fu、eric、dylan；ja-JP: ono_anna；ko-KR: sohee | 24 kHz |

声音名称与语言来自 ReaderPod 白名单，不代表穷尽上游的能力。仅使用官方命名预设，不接受音频模仿、任意声纹、任意模型路径或第三方音色包。Ming 走 [官方代码](https://github.com/inclusionAI/Ming-3.0-tts) 的 `MingTTS.synthesize(task="IP", controls={"ip": …}, use_zero_spk_emb=True)`；Qwen 走 [qwen-tts 0.1.1](https://pypi.org/project/qwen-tts/0.1.1/) 的 `generate_custom_voice(non_streaming_mode=True)`。为保留命名音色，不用未核验的开发分支代换。Ming 源码/模型卡许可为 MIT，Qwen 见 Apache-2.0；镜像构建、依赖、音色与目标地区条款仍须另行审查。

每个请求生成完整小段，不是实时增量流。正文按应用已有的有序区块分组；每组最多 1,200 字符，单段超限拒绝、不可静默截断。单声道 16-bit PCM 上限 300 秒，44.1 kHz 最大 26,460,000 字节。ReaderPod 桥接层在私有空间编码 MP3。时间定位仅到区块，不伪造逐词时间戳。取消后不发布结果；不承诺立刻中断底层推理或停止计费。原音、设备朗读保留，失败时不可自动改用另一个计费模型或更换音色。

## 先在本地检查

以下命令均从包含 `common/`、`tts/` 的包根目录运行。使用已有 Python 3.11+、NumPy、Starlette、httpx；不需要云账号。

```sh
python3 -B -m unittest -q tts.test_contract
python3 -B -m tts.profile | cmp - tts/dry-run.json
```

第二条只比对本地模板，不向 Runpod 提交。完整上游校验另需 PyYAML、jsonschema，以及 `lock.json` 所列的公开资料在本地的逐字节副本：第一个目录按 `docs` 中的文件名及 URL 放置，第二个目录按 `runpod.revision` 获取 [官方技能库](https://github.com/runpod/runpod-plugins-official/tree/main/plugins/runpod/skills) 中各技能的 `SKILL.md` 并保存为对应的 `<技能名>.md`。上游改变时停止，重新审核变更。第三方文件和模型权重均未打包。

```sh
python3 -B -m tts.verify_inputs /path/to/public-docs /path/to/pinned-skills
# 可选：还需已配置依赖的 ReaderPod Django 工程、FFmpeg 和 ffprobe。
PYTHONPATH=/path/to/ReaderPod/backend python3 -B -m tts.readerpod_check
```

校验只检查公开接口、源码和合成数组，不运行上游权重。`lock.json` 记录运行基底与模型文件 SHA，`dry-run.json` 包含四个互斥的形状。`registry.invalid` 是无法部署的占位地址。CUDA 基底摘要不是最终应用镜像摘要。

## 选定后如何准备一个端点

1. 只取 `ming/4090`、`ming/h100`、`qwen/4090`、`qwen/h100` 中的一个。根据 `lock.json` 单独构建 Linux amd64 服务镜像，固定实际整套依赖和镜像摘要，不能混装两个模型的 Torch/Transformers。Ming 尤其需要补核文本规范化依赖及其二进制兼容性。打包 `common` 和 `tts`，模型文件另存，不内嵌密钥或日志。
2. 镜像内由可信组合入口使用 `load_cached_engine` 加载这一种模型。用 `gateway.application(runtime, ready=…, approve=…)` 显式接入授权与就绪核验，绑定已核准的服务和请求。默认 `tts.gateway:app` 没有这些依赖，`/health` 与合成均返回 503，这样设计是为了防止误启；未完成组合不可当作成品镜像。端点不应打印正文、令牌或读者信息。
3. 在 [Runpod Serverless](https://docs.runpod.io/serverless/load-balancing/overview) 选择 **Load Balancer** 和自定义容器，不是 Queue。参考 [V2 字段](https://docs.runpod.io/api-reference-v2/serverless/create-a-serverless-endpoint) 的 `v2_request_shape_only` 填写已审核的**应用镜像**、服务入口、8000/http、健康路径 `/health`，以及模板中的离线环境。请求路径为 `POST /v1/audio/speech`，服务只接受本应用白名单载荷。设最小 0、最大 1、空闲 10 秒、初始化 300 秒、请求 120,000 毫秒；不保留常驻实例或长期挂载卷。
4. 在 [模型缓存](https://docs.runpod.io/serverless/endpoints/model-caching) 单独设置 `required_cached_model_outside_v2_payload.model`。按完整 revision 检查 `/runpod-volume/huggingface-cache/hub/models--组织--模型/snapshots/修订号` 下文件哈希；缺失或不同则禁止启动，不能偷偷下载最新版。确认缓存实际可用、CUDA 与显存符合要求。
5. 4090 对应 `ADA_24` 中的 `NVIDIA GeForce RTX 4090`。H100 备选对应 `ADA_80_PRO` 中的 `NVIDIA H100 80GB HBM3`，明确排除 PCIe 和 NVL。池名本身不是机型证明。先核对当前目录、可用区、GPU 型号和价格。**在确定机型、预算和试音范围前不要点击 Deploy。** 自动归零只减少空闲用量，不保证免费。
6. 经批准后仅建被选中的那一个端点。将访问凭据保存到 ReaderPod **服务端密钥管理器**，仅让受控调用端读取；不放在 iOS、公开仓库、配置样例、监控或音频元数据。将精确账户、端点 ID、最终镜像摘要、模型和修订、机型、用途、审批编号绑定到服务端 `RegisteredService`。在实际工作实例核验硬件，并提供小于 60 秒的匹配 `DeploymentStatus`。只有同一登记服务允许派发；目录状态不等于费用授权，授权不等于内容共享同意。
7. 核对 `PRIVACY.md` 中的传输、存储和删除要求。用许可范围内的无个人内容样本测试试听、取消、长文接续、首段耗时、错误处理与归零。只有真实计费记录和成功产出的音频时长才能计算每音频小时成本。实际授权、计价和可用性任一不成立时保持不可用，不改默认。

当前尚缺经过批准的服务镜像和调用方、在线就绪证明、计费准入和真机试听。以上是启用前的明确条件，不是宣称这些步骤已经完成。
