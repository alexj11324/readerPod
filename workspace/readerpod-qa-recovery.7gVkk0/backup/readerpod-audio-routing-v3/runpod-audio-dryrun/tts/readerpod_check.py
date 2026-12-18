"""Synthetic-only, exact-Django seam probe. Never read a production database."""

from __future__ import annotations

import json
import os
import subprocess
from dataclasses import replace
from decimal import Decimal

os.environ.setdefault("DJANGO_SETTINGS_MODULE", "readerpod.settings")
os.environ["DATABASE_URL"] = ""

import django  # noqa: E402

django.setup()

from apps.audio.model_registry import AudioModelUnavailable, require_configured_model  # noqa: E402
from apps.audio.service import TTSSynthesisBlock, chunk_blocks_for_tts  # noqa: E402
from apps.audio.speech_catalog import MODELS as BACKEND  # noqa: E402
from apps.core.provider_governance import (  # noqa: E402
    BudgetAdmissionError,
    BudgetRejectionReason,
    assert_billing_allowed,
    build_scoped_cache_key,
)

from common.media import Lease  # noqa: E402

from .bridge import PROVIDERS, measured_cost_per_audio_hour, result_for, short_version  # noqa: E402
from .client import Segment, render  # noqa: E402
from .profile import MODELS  # noqa: E402
from .test_contract import DOC, JOB, OWNER, runtime  # noqa: E402


def check():
    assert short_version("ming") != short_version("qwen")
    assert len([m for m in BACKEND if m.operation == "tts"]) == 2
    canonical = [
        TTSSynthesisBlock(f"p{i}", "Synthetic paragraph. " * 11) for i in range(137)
    ]
    groups = chunk_blocks_for_tts(canonical)
    assert [b for group in groups for b in group] == canonical
    for alias, model in MODELS.items():
        (pin,) = [row for row in BACKEND if row.key == model["key"]]
        assert pin.model_id == model["id"] and pin.revision == model["revision"]
        assert [voice._asdict() for voice in pin.voices] == model["voices"]
        assert len(short_version(alias)) <= 32 and len(PROVIDERS[alias]) <= 32
        speaker = model["voices"][0]
        try:
            require_configured_model(
                pin.key,
                operation="tts",
                revision=pin.revision,
                voice_id=speaker["id"],
                language=speaker["language"],
            )
        except AudioModelUnavailable:
            pass
        else:
            raise AssertionError(
                "Previously unfunded service changed; repeat authorization review"
            )
        try:
            assert_billing_allowed(PROVIDERS[alias], require_commercial_verified=True)
        except BudgetAdmissionError as exc:
            assert exc.reason == BudgetRejectionReason.UNKNOWN_SKU
        else:
            raise AssertionError("Billing defaults changed; must independently verify")
        returned = []
        keys = set()
        engine = runtime(alias)
        for index, blocks in enumerate(groups):
            segment = Segment(
                OWNER, DOC, 1, alias, speaker["language"], speaker["id"], tuple(blocks)
            )
            assert segment.private_object(build_scoped_cache_key) is None
            private = segment.private_object(build_scoped_cache_key, retain=True)
            assert private.startswith("private/" + OWNER + "/tts/v2/")
            assert (
                replace(segment, owner_id=JOB).private_object(
                    build_scoped_cache_key, retain=True
                )
                != private
            )
            assert private not in keys
            keys.add(private)
            lease = Lease(segment.key, JOB, 1)
            rendered = render(
                segment,
                lease,
                recheck=lambda token: lease.accepts(token, "running"),
                apply=engine.speak,
            )
            returned.extend(cue["locator_id"] for cue in rendered.timestamp_cues)
            assert rendered.duration_ms == len(blocks) * 100
            if index == 0:
                # Zero price denotes only the local fixture, never a production SKU.
                result = result_for(rendered, alias, Decimal("0"))
                info = subprocess.run(
                    [
                        "ffprobe",
                        "-v",
                        "error",
                        "-show_entries",
                        "stream=codec_name,channels,sample_rate",
                        "-of",
                        "json",
                        "pipe:0",
                    ],
                    input=result.audio_bytes,
                    stdout=subprocess.PIPE,
                    timeout=10,
                    check=True,
                )
                (stream,) = json.loads(info.stdout)["streams"]
                assert stream == {
                    "codec_name": "mp3",
                    "channels": 1,
                    "sample_rate": str(model["sample_rate"]),
                }
                assert (
                    result.provider_name == PROVIDERS[alias]
                    and result.audio_format == "mp3"
                )
                assert [cue["locator_id"] for cue in result.timestamp_cues] == [
                    block.locator_id for block in blocks
                ]
        assert returned == [block.locator_id for block in canonical]
        print(
            alias,
            len(canonical),
            "ordered synthetic blocks,",
            len(groups),
            "segments; owner keys + no retention, ffprobe MP3",
            model["sample_rate"],
            "Hz; service and billing denied",
        )
    assert measured_cost_per_audio_hour(
        billed_gpu_seconds=[40, 60],
        verified_dollars_per_gpu_second=0.01,
        completed_seconds=1800,
    ) == Decimal("2")
    print("Unit arithmetic verified with a synthetic rate only; not an actual cost.")


if __name__ == "__main__":
    check()
