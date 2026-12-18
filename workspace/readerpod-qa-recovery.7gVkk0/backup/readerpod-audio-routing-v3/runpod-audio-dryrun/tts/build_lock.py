"""Regenerate SHA pins from reviewed metadata only; never downloads or executes anything."""

import hashlib
import json
import sys
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
PUBLIC, SKILLS, BACKEND = [Path(name).resolve() for name in sys.argv[1:]]
sys.path.insert(0, str(BACKEND))
from apps.audio.speech_catalog import MODELS  # noqa: E402


def data(name):
    return json.loads((PUBLIC / name).read_text())


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def audit_parts():
    skills_rev = data("rp-latest.json")["sha"]
    if skills_rev != "c3ea6d4613cdf776c6caaac5d63abaea01747bd0":
        raise ValueError("Review the new official Runpod plugin revision")
    docs = json.loads((HERE / "sources.json").read_text())
    return {
        "docs": {f: {"url": url, "sha256": sha(PUBLIC / f)} for f, url in docs.items()},
        "runpod": {
            "revision": skills_rev,
            "source": f"https://github.com/runpod/runpod-plugins-official/tree/{skills_rev}/plugins/runpod/skills",
            "skills": {
                s: sha(SKILLS / (s + ".md"))
                for s in (
                    "runpod",
                    "runpod-serverless-deploy",
                    "runpod-build-template",
                    "runpod-cost-audit",
                    "runpod-vllm",
                )
            },
        },
    }


def model_lock(alias, row):
    source = data(alias + "-blobs.json")
    if source["sha"] != row.revision or source["id"] != row.model_id:
        raise ValueError(
            "Registry must match an exact authorized repository and version"
        )
    files = {}
    for item in source["siblings"]:
        name = item["rfilename"]
        if not name.endswith((".safetensors", ".json", ".onnx", ".txt")):
            continue
        object_hash = (
            {"sha256": item["lfs"]["sha256"]}
            if "lfs" in item
            else {"git_blob": item["blobId"]}
        )
        files[name] = {"bytes": item["size"], **object_hash}
    image = data("ming-torch-image.json" if alias == "ming" else "qwen-env-image.json")
    (manifest,) = [
        i for i in image["images"] if (i["architecture"], i["os"]) == ("amd64", "linux")
    ]
    if alias == "ming":
        recipe = data("ming-main.json")["sha"]
        assert recipe == "c88c023ea6ccc08fd1e7a1d289cb6246c21deff1"
        api = "ming_tts.MingTTS.synthesize"
        rate = data("ming-conf.json")["audio_tokenizer_config"]["sample_rate"]
        dependency = "transformers==4.46.3"
        assert rate == 44100 and source["cardData"]["license"] == "mit"
        engine = {
            "repo": "https://github.com/inclusionAI/Ming-3.0-tts",
            "revision": recipe,
        }
    else:
        wheel = PUBLIC / "qwen-stable.whl"
        release = data("qwen-pypi.json")
        (entry,) = [
            x
            for x in release["urls"]
            if x["filename"] == "qwen_tts-0.1.1-py3-none-any.whl"
        ]
        assert sha(wheel) == entry["digests"]["sha256"]
        assert (
            sha(wheel)
            == "11a290d8dabc7ef91a90c54478c8ab19b3edb1d85c0882313721892bdc4af15d"
        )
        assert release["info"]["version"] == "0.1.1"
        with zipfile.ZipFile(wheel) as archive:
            metadata = archive.read("qwen_tts-0.1.1.dist-info/METADATA").decode()
            assert (
                "License: Apache-2.0" in metadata
                and "Requires-Dist: transformers==4.57.3" in metadata
            )
        api = "qwen_tts.Qwen3TTSModel.generate_custom_voice"
        rate = data("qwen-speech-tokenizer.json")["output_sample_rate"]
        dependency = "transformers==4.57.3"
        assert rate == 24000 and source["cardData"]["license"] == "apache-2.0"
        engine = {
            "package": "qwen-tts==0.1.1",
            "revision": sha(wheel),
            "wheel": entry["filename"],
        }
    return {
        "key": row.key,
        "display_name": row.display_name,
        "id": row.model_id,
        "revision": row.revision,
        "license": source["cardData"]["license"],
        "voices": [v._asdict() for v in row.voices],
        "cache_bytes": sum(x["bytes"] for x in files.values()),
        "files": files,
        "sample_rate": rate,
        "api": api,
        "engine": engine,
        "transformers": dependency,
        "base_image": {
            "runtime": "pytorch/pytorch:" + image["name"],
            "platform": "linux/amd64",
            "digest": manifest["digest"],
            "compressed_bytes": manifest["size"],
        },
        "cuda_floor": "12.4" if alias == "ming" else "12.8",
        "service_image_digest": None,
    }


rows = [m for m in MODELS if m.operation == "tts"]
assert len(rows) == 2
lock = {
    "format": 2,
    "production_enabled": False,
    "release_default": None,
    **audit_parts(),
    "models": {
        "ming": model_lock("ming", rows[0]),
        "qwen": model_lock("qwen", rows[1]),
    },
}
(HERE / "lock.json").write_text(
    json.dumps(lock, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
)
