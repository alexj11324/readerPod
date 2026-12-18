# ReaderPod · 自部署语音候选（Runpod）

这是离线验收包，不是运行中的服务。无需 Runpod 账号、密钥、真实音频或 GPU，不会更改现用 API、默认模型或发布配置。这里的模型仅用于在 ReaderPod 常规界面展示真实候选与未部署状态；不可试听、不可路由。顺序（含旧字段 `previewPreferred`）只用于展示，不是自动选用的依据。

## 模型选择

- 转写：已有合格的 RSS 创作者文字稿优先。否则按用户明确指定、可信单集语言、未知或混语的顺序决定候选。Cohere Transcribe 2 为多语基线。SOV-Transcribe-1 英文和 Fun-ASR-Nano-2512 普通话均须经用户选择、许可证复核及真实长播客对比通过后才允许替换，粤语不作为普通话处理。详见 [语言策略](stt/ROUTING.md) 与 [转写端点、恢复和成本](stt/README.md)。
- 朗读：Ming 3.0 TTS 0.5B 稠密版的 5 个命名音色列在前面，Qwen3-TTS 12Hz 1.7B CustomVoice 的 9 个命名音色作为另一选择。不是声音克隆，不采集用户样本。当前没有可直接投产的已验证朗读镜像。请先读 [朗读状态、选定后的端点准备与启用条件](tts/README.md) 和 [隐私边界](tts/PRIVACY.md)。

## 复现离线测试

解压后在本目录执行；需要匹配的 ReaderPod backend 源码及 Python 环境，另需 NumPy、Starlette、httpx 和 FFmpeg。详参各子目录文档。

```sh
export PYTHONPATH="$PWD:/path/to/readerpod/backend"
python3 -B -m unittest -q stt.test_routing stt.test_contract tts.test_contract
python3 -B -m stt.dry_run
python3 -B -m tts.profile | cmp - tts/dry-run.json
```

`common/` 统一内容指纹、幂等键和任务租约。所有长音频与失败重放均为合成素材和断网模拟；不证明真实识别质量、音色授权、吞吐、GPU 可用性或最终价格。未包含模型权重或交易凭据。
