"""Reviewed model and named-preset allowlist, also used to emit native fallback data.

Model order is discovery order only. A row is not evidence of any deployed route.
"""

from typing import NamedTuple


class Voice(NamedTuple):
    id: str
    name: str
    language: str


class Model(NamedTuple):
    key: str
    operation: str
    provider: str
    model_id: str
    revision: str
    display_name: str
    languages: tuple[str, ...]
    voices: tuple[Voice, ...]


MODELS = (
    Model(
        key="runpod.tts.ming-3.0-tts-0.5b",
        operation="tts",
        provider="runpod",
        model_id="inclusionAI/Ming-3.0-tts-0.5B",
        revision="ffd36ab5764c39c7e5565dfed66a3aeeced58ab9",
        display_name="Ming-3.0-tts-0.5B",
        languages=("en-US", "en-GB", "zh-CN"),
        voices=(
            Voice("US_Emma", "Emma", "en-US"),
            Voice("UK_Charlotte", "Charlotte", "en-GB"),
            Voice("UK_George", "George", "en-GB"),
            Voice("灵小柔", "灵小柔", "zh-CN"),
            Voice("灵楷", "灵楷", "zh-CN"),
        ),
    ),
    Model(
        key="runpod.tts.qwen3-tts-12hz-1.7b-customvoice",
        operation="tts",
        provider="runpod",
        model_id="Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
        revision="0c0e3051f131929182e2c023b9537f8b1c68adfe",
        display_name="Qwen3-TTS-12Hz-1.7B-CustomVoice",
        languages=("en-US", "zh-CN", "ja-JP", "ko-KR"),
        voices=(
            Voice("ryan", "Ryan", "en-US"),
            Voice("aiden", "Aiden", "en-US"),
            Voice("serena", "Serena", "zh-CN"),
            Voice("vivian", "Vivian", "zh-CN"),
            Voice("uncle_fu", "Uncle Fu", "zh-CN"),
            Voice("eric", "Eric · 四川话", "zh-CN"),
            Voice("dylan", "Dylan · 北京话", "zh-CN"),
            Voice("ono_anna", "Ono Anna", "ja-JP"),
            Voice("sohee", "Sohee", "ko-KR"),
        ),
    ),
    Model(
        key="runpod.stt.cohere-transcribe-2",
        operation="stt",
        provider="runpod",
        model_id="CohereLabs/cohere-transcribe-2.0-vllm",
        revision="faabecdb2427a8a7d2ea1715927cb8cf8caf4f25",
        display_name="Cohere Transcribe 2",
        languages=("en", "cmn", "mul", "und"),
        voices=(),
    ),
    Model(
        key="runpod.stt.sov-transcribe-1",
        operation="stt",
        provider="runpod",
        model_id="salesforce-sovereign-intelligence/SOV-Transcribe-1",
        revision="505d8fae243924c0d8acdc622f7f0abab344eba3",
        display_name="SOV-Transcribe-1",
        languages=("en",),
        voices=(),
    ),
    Model(
        key="runpod.stt.fun-asr-nano-2512",
        operation="stt",
        provider="runpod",
        model_id="FunAudioLLM/Fun-ASR-Nano-2512-vllm",
        revision="a4362c943d48951f98ca2a62181cc028970270c5",
        display_name="Fun-ASR-Nano-2512-vllm",
        languages=("cmn",),
        voices=(),
    ),
)
