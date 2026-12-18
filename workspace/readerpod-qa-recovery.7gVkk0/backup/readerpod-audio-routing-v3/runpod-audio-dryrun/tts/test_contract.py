"""Synthetic-only checks. CPU arrays stand in for completed audio, never voice samples."""

import hashlib
import json
import tempfile
import unittest
from dataclasses import dataclass, replace
from pathlib import Path
from unittest.mock import Mock

import numpy as np
from starlette.testclient import TestClient

from common.media import Lease, media_key

from .adapter import NamedRuntime, Speech, Unsupported, Wave
from .client import Cancelled, Segment, render, verified_wave
from .gateway import app, application
from .profile import MODELS, TARGETS, check_catalog, check_snapshot, plan, snapshot

JOB = "00000000-0000-4000-8000-000000000003"
OWNER = "00000000-0000-4000-8000-000000000001"
DOC = "00000000-0000-4000-8000-000000000002"
PATH = "/v1/audio/speech"


@dataclass(frozen=True)
class Block:
    locator_id: str
    text: str


def sample(alias="ming"):
    row = MODELS[alias]["voices"][0]
    return Segment(
        OWNER,
        DOC,
        1,
        alias,
        row["language"],
        row["id"],
        (Block("loc-a", "One."), Block("loc-b", "Another paragraph.")),
    )


class ArrayStandIn:
    def __init__(self, value):
        self.value = value
        self.ndim, self.shape = value.ndim, value.shape

    def __getitem__(self, key):
        return ArrayStandIn(self.value[key])

    def detach(self):
        return self

    def float(self):
        return self

    def cpu(self):
        return self

    def numpy(self):
        return self.value


def runtime(alias):
    mime = Mock()
    rate = mime.sample_rate = MODELS[alias]["sample_rate"]
    array = np.linspace(-0.15, 0.15, rate // 10, dtype=np.float32)
    if alias == "ming":
        mime.synthesize.return_value = ArrayStandIn(array[np.newaxis])
    else:
        mime.generate_custom_voice.return_value = ([array], rate)
    return NamedRuntime(alias, mime)


class Inputs(unittest.TestCase):
    def test_existing_fixture(self):
        expected = json.loads(
            (Path(__file__).parents[1] / "common/fixture.json").read_text()
        )
        self.assertEqual(media_key(expected["envelope"]), expected["key"])

    def test_isolation(self):
        item = sample()
        for alternative in (
            replace(item, owner_id=JOB),
            replace(item, article_id=JOB),
            replace(item, content_version=2),
            replace(item, translation_version=3),
            replace(item, blocks=tuple(reversed(item.blocks))),
            sample("qwen"),
            replace(item, language="en-GB", voice_id="UK_Charlotte"),
            replace(item, blocks=(Block("loc-c", "One."), item.blocks[1])),
        ):
            self.assertNotEqual(item.key, alternative.key)
        self.assertNotIn("Another paragraph", repr(item))
        self.assertIsNone(item.private_object(Mock(side_effect=AssertionError)))
        with self.assertRaises(Unsupported):
            item.private_object(lambda **_: "public/" + "a" * 32, retain=True)

    def test_never_slice(self):
        for blocks in (
            (),
            (Block("a", ""),),
            (Block("a", "a" * 1201),),
            (Block("a", "x"), Block("a", "y")),
        ):
            with self.assertRaises(Unsupported):
                replace(sample(), blocks=blocks).envelope()

    def test_no_implicit_change(self):
        item = Speech("ming", "en-US", "US_Emma", "Text")
        for edit in (
            {"model_revision": MODELS["qwen"]["revision"]},
            {"model_key": "other"},
            {"operation": "stt"},
            {"voice_id": "ryan"},
            {"voice_id": "UK_Charlotte"},
            {"language": "zh-CN"},
            {"provider": "runpod"},
            {"speaker": "ryan"},
            {"reference_audio": "not-allowed"},
            {"host": "example.invalid"},
            {"text": " "},
        ):
            with self.assertRaises(Unsupported):
                Speech.parse("ming", item.wire() | edit)
        with self.assertRaises(Unsupported):
            runtime("qwen").speak(item)

    def test_all_named_calls(self):
        for alias, model in MODELS.items():
            for voice in model["voices"]:
                with self.subTest(voice=voice["id"]):
                    service = runtime(alias)
                    item = Speech(
                        alias, voice["language"], voice["id"], "Synthetic block."
                    )
                    wave = service.speak(Speech.parse(alias, item.wire()))
                    self.assertEqual(wave.frames, model["sample_rate"] // 10)
                    if alias == "ming":
                        service.engine.synthesize.assert_called_once_with(
                            task="IP",
                            text=item.text,
                            controls={"ip": item.voice_id},
                            use_zero_spk_emb=True,
                        )
                    else:
                        options = service.engine.generate_custom_voice.call_args.kwargs
                        self.assertEqual(options["speaker"], item.voice_id)
                        self.assertTrue(options["non_streaming_mode"])
                        self.assertNotIn("instruct", options)
                    self.assertNotIn(OWNER, json.dumps(item.wire()))

    def test_silent_nan_and_empty_rejected(self):
        qwen = runtime("qwen")
        for output in (
            np.zeros(3200),
            np.array([float("nan")] * 480),
            np.array([]),
            np.ones((2, 512)),
        ):
            qwen.engine.generate_custom_voice.return_value = ([output], 24000)
            with self.assertRaises(Unsupported):
                qwen.speak(Speech("qwen", "en-US", "ryan", "Synthetic"))

    def test_wrong_sample_rate(self):
        ming = runtime("ming")
        ming.engine.sample_rate = 16000
        with self.assertRaises(Unsupported):
            ming.speak(Speech("ming", "zh-CN", "灵楷", "示例"))


class Transport(unittest.TestCase):
    def setUp(self):
        self.item = Speech("ming", "en-US", "US_Emma", "Not a personal article.")
        self.model = runtime("ming")

    def test_unwired_default(self):
        with TestClient(app) as http:
            self.assertEqual(http.get("/health").status_code, 503)
            self.assertEqual(http.post(PATH, json=self.item.wire()).status_code, 503)
            self.assertEqual(http.get("/docs").status_code, 404)

    def test_full_wave_not_a_stream(self):
        proof = Mock(return_value=lambda: True)
        with TestClient(
            application(self.model, ready=lambda: True, approve=proof)
        ) as http:
            self.assertEqual(http.get("/health").status_code, 200)
            response = http.post(PATH, json=self.item.wire())
            self.assertEqual(response.status_code, 200)
            self.assertEqual(
                proof.call_args.args[1],
                hashlib.sha256(response.request.content).hexdigest(),
            )
            self.assertEqual(response.headers["cache-control"], "private, no-store")
            signal = verified_wave("ming", 200, response.headers, response.content)
            self.assertEqual(signal.frames, 4410)
            for changed in (response.content[:50], b"x" * len(response.content)):
                with self.assertRaises(Unsupported):
                    verified_wave("ming", 200, response.headers, changed)

    def test_refuse_without_grant(self):
        with TestClient(
            application(self.model, ready=lambda: True, approve=lambda *_: None)
        ) as http:
            self.assertEqual(http.post(PATH, json=self.item.wire()).status_code, 403)
        self.model.engine.synthesize.assert_not_called()

    def test_cancel_before_return(self):
        current = Mock(side_effect=[True, True, False])
        with TestClient(
            application(self.model, ready=lambda: True, approve=lambda *_: current)
        ) as http:
            response = http.post(PATH, json=self.item.wire())
            self.assertEqual(response.status_code, 409)
            self.assertFalse(response.content)

    def test_bad_input_never_leaks(self):
        with TestClient(
            application(self.model, ready=lambda: True, approve=lambda *_: lambda: True)
        ) as http:
            for raw in (
                '{"text": "abc", "text":"def"}',
                "[]",
                "{}",
                json.dumps(self.item.wire() | {"token": "NOT-AN-ENTRY"}),
            ):
                result = http.post(
                    PATH, content=raw, headers={"Content-Type": "application/json"}
                )
                self.assertEqual(result.status_code, 422)
                self.assertFalse(result.content)
            self.assertEqual(
                http.post(PATH, json={"text": "x" * 20000}).status_code, 413
            )
        self.model.engine.synthesize.assert_not_called()

    def test_error_never_exposes_input_or_retries(self):
        self.model.engine.synthesize.side_effect = RuntimeError(self.item.text)
        with TestClient(
            application(self.model, ready=lambda: True, approve=lambda *_: lambda: True)
        ) as http:
            response = http.post(PATH, json=self.item.wire())
            self.assertEqual(response.status_code, 503)
            self.assertFalse(response.content)
            self.model.engine.synthesize.assert_called_once()


class Activity(unittest.TestCase):
    def test_cues_and_time(self):
        for alias in MODELS:
            item = sample(alias)
            service = runtime(alias)
            lease = Lease(item.key, JOB, 1)
            clock = Mock(side_effect=[0.0, 0.25, 0.5])
            output = render(
                item,
                lease,
                recheck=lambda l: lease.accepts(l, "running"),
                apply=service.speak,
                clock=clock,
            )
            self.assertEqual(output.first_complete_block_ms, 250)
            self.assertEqual(output.elapsed_ms, 500)
            self.assertEqual(output.duration_ms, 200)
            self.assertEqual(
                output.timestamp_cues,
                (
                    {"locator_id": "loc-a", "start_ms": 0, "end_ms": 100},
                    {"locator_id": "loc-b", "start_ms": 100, "end_ms": 200},
                ),
            )

    def test_cancellation_no_partial_result(self):
        item = sample()
        lease = Lease(item.key, JOB, 1)
        service = runtime("ming")
        checks = Mock(side_effect=[True, True, False])
        with self.assertRaises(Cancelled):
            render(item, lease, recheck=checks, apply=service.speak)
        service.engine.synthesize.assert_called_once()

    def test_stale_job_or_wrong_owner_never_generates(self):
        item = sample()
        old = Lease(item.key, JOB, 1)
        retry = old.retry("failed")
        provider = Mock(side_effect=AssertionError)
        for claim in (old, Lease(replace(item, owner_id=DOC).key, JOB, 2)):
            with self.assertRaises(Cancelled):
                render(
                    item,
                    claim,
                    recheck=lambda l: retry.accepts(l, "running"),
                    apply=provider,
                )
        for state in ("failed", "ready", "cancelled"):
            self.assertFalse(retry.accepts(retry, state))
        provider.assert_not_called()

    def test_wrong_codec(self):
        with self.assertRaises(Unsupported):
            render(
                sample(),
                Lease(sample().key, JOB, 1),
                recheck=lambda _: True,
                apply=lambda _: Wave(b"\0" * 4800, 24000),
            )


class Operations(unittest.TestCase):
    def test_four_non_deployable_profiles(self):
        for alias, model in MODELS.items():
            for target in TARGETS:
                profile = plan(alias, target)
                self.assertFalse(profile["runtime_ready"])
                self.assertFalse(profile["spend_authorized"])
                body = profile["v2_request_shape_only"]
                self.assertIn("registry.invalid/", body["image"])
                self.assertEqual(
                    (body["workers"]["min"], body["workers"]["max"]), (0, 1)
                )
                self.assertNotIn("model", body)
                self.assertNotIn("gpuTypeIds", body)
                self.assertIn(model["revision"], str(snapshot(alias)))
                self.assertNotIn("API_KEY", json.dumps(profile))

    def test_no_ambiguous_h100_or_cuda(self):
        for alias in MODELS:
            for target, (pool, sku, excluded) in TARGETS.items():
                items = [
                    {
                        "pool": pool,
                        "id": name,
                        "price": {"serverless": 1.0},
                        "availability": "HIGH",
                        "cudaVersions": [{"version": "12.8", "available": True}],
                    }
                    for name in (sku, *excluded)
                ]
                check_catalog(alias, target, {"gpus": items})
                with self.assertRaises(ValueError):
                    check_catalog(
                        alias,
                        target,
                        {"gpus": items + [{"pool": pool, "id": "unreviewed"}]},
                    )
                items[0]["cudaVersions"] = [{"version": "12.0", "available": True}]
                with self.assertRaises(ValueError):
                    check_catalog(alias, target, {"gpus": items})

    def test_no_wrong_revision_or_missing_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            for alias, model in MODELS.items():
                for path in (Path(directory), Path(directory) / model["revision"]):
                    with self.assertRaises(ValueError):
                        check_snapshot(alias, path)


if __name__ == "__main__":
    unittest.main()
