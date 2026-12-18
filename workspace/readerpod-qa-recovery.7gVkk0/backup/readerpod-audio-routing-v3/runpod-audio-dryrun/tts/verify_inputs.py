"""Static, offline verification only. Do not import upstream code or download weights."""

import ast
import hashlib
import io
import json
import sys
import zipfile
from pathlib import Path

import jsonschema
import yaml

from .profile import LOCK, MODELS, TARGETS, plan


def fields(code, class_name, method):
    cls = next(
        n
        for n in ast.parse(code).body
        if isinstance(n, ast.ClassDef) and n.name == class_name
    )
    fn = next(
        n for n in cls.body if isinstance(n, ast.FunctionDef) and n.name == method
    )
    return {a.arg for a in fn.args.args + fn.args.kwonlyargs}


def verify(public: Path, skills: Path):
    docs = {}
    for file, meta in LOCK["docs"].items():
        docs[file] = (public / file).read_bytes()
        if hashlib.sha256(docs[file]).hexdigest() != meta["sha256"]:
            raise ValueError("Review changed upstream document: " + file)
    for skill, digest in LOCK["runpod"]["skills"].items():
        assert (
            hashlib.sha256((skills / (skill + ".md")).read_bytes()).hexdigest()
            == digest
        )

    body = (
        docs["rp-v2.md"]
        .decode()
        .split("yaml post /v2/serverless\n", 1)[1]
        .split("\n" + chr(96) * 4, 1)[0]
    )
    spec = yaml.safe_load(body)
    assert spec["openapi"] == "3.1.0"
    validator = jsonschema.Draft202012Validator(
        {
            "$ref": "#/components/schemas/CreateEndpointRequest",
            "components": spec["components"],
        }
    )
    pool_doc = docs["rp-gpu.md"].decode().splitlines()
    for alias in MODELS:
        for target, (pool, sku, excluded) in TARGETS.items():
            line = next(
                x for x in pool_doc if x.startswith(f"| {chr(96)}{pool}{chr(96)} |")
            )
            assert sorted(line.split("|")[2].strip().split(", ")) == sorted(
                [sku, *excluded]
            )
            request = plan(alias, target)["v2_request_shape_only"]
            validator.validate(request)
            assert not validator.is_valid(request | {"gpuTypeIds": [sku]})
            assert not validator.is_valid(request | {"model": MODELS[alias]["id"]})
            assert not validator.is_valid(
                request | {"scaling": {"type": "QUEUE_DELAY", "queueDelay": 1}}
            )
        expected = MODELS[alias]["base_image"]
        image = json.loads(
            docs["ming-torch-image.json" if alias == "ming" else "qwen-env-image.json"]
        )
        assert any(
            x["digest"] == expected["digest"]
            and f"{x['os']}/{x['architecture']}" == expected["platform"]
            for x in image["images"]
        )
    print(
        "Runpod: 5 skills, four exact V2 shapes, 12 negative controls, two GPU pool memberships, two CUDA base-only image pins"
    )
    assert {"model_path", "device", "text_normalization", "cache_prompts"} <= fields(
        docs["ming-model.py"], "MingTTS", "__init__"
    )
    assert {"task", "text", "controls", "use_zero_spk_emb"} <= fields(
        docs["ming-model.py"], "MingTTS", "synthesize"
    )
    ming_cfg = json.loads(docs["ming-conf.json"])
    assert (
        ming_cfg["audio_tokenizer_config"]["sample_rate"]
        == MODELS["ming"]["sample_rate"]
    )
    assert (
        b"MIT License" in docs["ming-license.md"]
        and b"MIT License" in docs["ming-hf-license"]
    )
    for voice in MODELS["ming"]["voices"]:
        assert (chr(96) + voice["id"] + chr(96)).encode() in docs["ming-presets.md"]
        if voice["language"].startswith("en"):
            assert voice["id"].encode() in docs["ming-tasks.py"]
    package = zipfile.ZipFile(io.BytesIO(docs["qwen-stable.whl"]))
    code = package.read("qwen_tts/inference/qwen3_tts_model.py")
    assert {"text", "language", "speaker", "non_streaming_mode"} <= fields(
        code, "Qwen3TTSModel", "generate_custom_voice"
    )
    assert "pretrained_model_name_or_path" in fields(
        code, "Qwen3TTSModel", "from_pretrained"
    )
    qwen = json.loads(docs["qwen-conf.json"])
    assert qwen["tts_model_type"] == "custom_voice" and qwen["tts_model_size"] == "1b7"
    assert set(qwen["talker_config"]["spk_id"]) == {
        v["id"] for v in MODELS["qwen"]["voices"]
    }
    assert (
        json.loads(docs["qwen-speech-tokenizer.json"])["output_sample_rate"]
        == MODELS["qwen"]["sample_rate"]
    )
    print(
        "Ming dense 0.5B: 5 official IP names; Qwen CustomVoice 1.7B: 9 named speakers. Static API + sample rates match."
    )


if __name__ == "__main__":
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
