"""Render four mutually exclusive Runpod V2 shapes only. No provider client."""

import hashlib
import json
import math
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent
LOCK = json.loads((ROOT / "lock.json").read_text(encoding="utf-8"))
MODELS = LOCK["models"]
HUB = "/runpod-volume/huggingface-cache/hub"
TARGETS = {
    "4090": ("ADA_24", "NVIDIA GeForce RTX 4090", []),
    "h100": (
        "ADA_80_PRO",
        "NVIDIA H100 80GB HBM3",
        ["NVIDIA H100 NVL", "NVIDIA H100 PCIe"],
    ),
}


def snapshot(alias: str) -> Path:
    pin = MODELS[alias]
    return (
        Path(HUB)
        / ("models--" + pin["id"].replace("/", "--"))
        / "snapshots"
        / pin["revision"]
    )


def plan(alias: str, target: str) -> dict:
    pin = MODELS[alias]
    pool, expected, others = TARGETS[target]
    gpu = {"count": 1, "pools": [pool], "minCudaVersion": pin["cuda_floor"]}
    if others:
        gpu["excludedTypes"] = list(others)
    request = {
        "name": f"readerpod-tts-{alias}-{target}",
        "type": "LOAD_BALANCER",
        # Shape placeholder only: never confuse a vendor CUDA base with the finished app image.
        "image": f"registry.invalid/readerpod/tts-{alias}:unbuilt",
        "entrypoint": ["python", "-m", "uvicorn"],
        "cmd": [
            "tts.gateway:app",
            "--host",
            "0.0.0.0",
            "--port",
            "8000",
            "--workers",
            "1",
            "--no-access-log",
        ],
        "ports": ["8000/http"],
        "disk": 50,
        "env": {
            "PORT": "8000",
            "PORT_HEALTH": "8000",
            "HEALTH_CHECK_PATH": "/health",
            "HF_HUB_CACHE": HUB,
            "HF_HUB_OFFLINE": "1",
            "TRANSFORMERS_OFFLINE": "1",
            "HF_HUB_DISABLE_TELEMETRY": "1",
            "HF_DATASETS_OFFLINE": "1",
            "READERPOD_MODEL_KEY": pin["key"],
            "READERPOD_MODEL_REVISION": pin["revision"],
            "READERPOD_EXPECTED_GPU": expected,
        },
        "gpu": gpu,
        "workers": {"min": 0, "max": 1, "idleTimeout": 10, "initTimeout": 300},
        "scaling": {"type": "REQUEST_COUNT", "requestCount": 1},
        "flashboot": "OFF",
        "timeout": 120000,
    }
    return {
        "mode": "offline-shape-only",
        "spend_authorized": False,
        "service_image_built": False,
        "provider_catalog_verified": False,
        "worker_sku_verified": False,
        "price_verified": False,
        "gpu_tested": False,
        "runtime_ready": False,
        "must_not_run_alongside_another_profile": True,
        "expected_gpu_type_id": expected,
        "source_base_not_service": pin["base_image"],
        "required_cached_model_outside_v2_payload": {
            "model": pin["id"],
            "revision": pin["revision"],
            "path": str(snapshot(alias)),
            "bytes": pin["cache_bytes"],
        },
        "v2_request_shape_only": request,
    }


def check_catalog(alias: str, target: str, catalog: dict) -> None:
    """Validate separately obtained current catalog evidence. Does not verify the physical worker."""
    pool, expected, others = TARGETS[target]
    members = [item for item in catalog["gpus"] if item.get("pool") == pool]
    if sorted(item["id"] for item in members) != sorted([expected, *others]):
        raise ValueError("Pool membership changed; no implicit fallback")
    item = next(i for i in members if i["id"] == expected)
    price = item.get("price", {}).get("serverless")
    if type(price) not in (int, float) or not math.isfinite(price) or price <= 0:
        raise ValueError("No verified GPU serverless rate")
    if item.get("availability") not in {"HIGH", "MEDIUM", "LOW"}:
        raise ValueError("No confirmed capacity")
    floor = tuple(map(int, MODELS[alias]["cuda_floor"].split(".")))
    if not any(
        x.get("available") is True
        and re.fullmatch(r"\d+\.\d+", x.get("version", ""))
        and tuple(map(int, x["version"].split("."))) >= floor
        for x in item.get("cudaVersions", [])
    ):
        raise ValueError("No CUDA-compatible stock")


def check_snapshot(alias: str, path: Path) -> None:
    """Hash approved artifacts without unpickling/importing models; fail on extra executable data."""
    pin = MODELS[alias]
    if path.name != pin["revision"]:
        raise ValueError("Wrong cache revision")
    unexpected = (
        p
        for p in path.rglob("*")
        if p.is_file()
        and p.suffix.lower() in {".py", ".pt", ".pkl", ".ckpt", ".bin", ".so"}
    )
    if any(unexpected):
        raise ValueError("Unexpected executable cache asset")
    for name, metadata in pin["files"].items():
        p = path / name
        if not p.is_file() or p.stat().st_size != metadata["bytes"]:
            raise ValueError("Missing or incomplete cache asset: " + name)
        if "sha256" in metadata:
            digest = hashlib.sha256()
            expected = metadata["sha256"]
        else:
            digest = hashlib.sha1(
                ("blob " + str(metadata["bytes"]) + "\0").encode(),
                usedforsecurity=False,
            )
            expected = metadata["git_blob"]
        with p.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise ValueError("Cache content mismatch: " + name)


if __name__ == "__main__":
    print(
        json.dumps(
            {
                f"{alias}/{target}": plan(alias, target)
                for alias in MODELS
                for target in TARGETS
            },
            indent=2,
            sort_keys=True,
        )
    )
