"""No credentials, no network, no GPU. Uses actual ReaderPod backend modules."""

from __future__ import annotations

import json
import socket
import sqlite3
import tempfile
import unittest
import wave
from dataclasses import replace
from decimal import Decimal
from pathlib import Path
from unittest.mock import patch

from apps.core.provider_governance import (
    BudgetAdmissionError,
    BudgetRejectionReason,
    TranscriptAvailabilityState,
    assert_billing_allowed,
)
from apps.extraction.transcripts import TranscriptResolver, TranscriptTrack

from common.media import Lease, media_key
from stt.adapter import (
    MODEL,
    PARAMS,
    PLAN,
    RATE,
    Page,
    as_track,
    checked_key,
    cost,
    multipart,
    native_result,
    pages,
    parse_page,
    private_slot,
    verify_lease,
)
from stt.dry_run import CompleteFixture, Journal, fixture_words, profile, simulate, synthetic_job


class FakeOutage:
    provider_name = "synthetic"

    def fetch_tracks(self, url, **kwargs):
        raise TimeoutError("No caption-provider response")


class NoFallback:
    provider_name = "not-billed"

    def transcribe(self, *args, **kwargs):
        raise AssertionError("Unexpected STT fallback")


class TestSTT(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.source = self.directory / "file-name-not-for-export.wav"
        with wave.open(str(self.source), "wb") as wav:
            wav.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
            wav.writeframes(bytes(RATE * 4))
        self.job = synthetic_job(self.source)
        self.lease = Lease(checked_key(self.job), "00000000-0000-4000-8000-000000000003", 1)
        self.page = Page(0, 0, RATE * 2, self.source)
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.log = Journal(self.db, self.job, self.lease, 2)
        for attr in ("getaddrinfo", "create_connection"):
            guard = patch.object(socket, attr, side_effect=AssertionError("No network"))
            guard.start()
            self.addCleanup(guard.stop)
        blocked = patch.object(socket.socket, "connect", side_effect=AssertionError("No network"))
        blocked.start()
        self.addCleanup(blocked.stop)

    def test_pins_and_scale_zero(self):
        self.assertIs(PLAN["apply"], False)
        self.assertIs(PLAN["live_provider_calls"], False)
        self.assertEqual(PLAN["active_endpoints"], [])
        self.assertEqual(PLAN["volumes"], [])
        for k, pool in (("rtx4090", "ADA_24"), ("h100", "ADA_80_PRO")):
            entry = profile(k)
            self.assertEqual(entry["gpu"]["pools"], [pool])
            self.assertEqual(entry["gpu"]["count"], 1)
            self.assertEqual(entry["gpu"]["minCudaVersion"], "13.0")
            self.assertEqual(entry["workers"]["min"], 0)
            self.assertEqual(entry["workers"]["max"], 1)
            self.assertEqual(entry["type"], "LOAD_BALANCER")
            self.assertEqual(entry["env"]["PORT"], entry["env"]["PORT_HEALTH"])
            self.assertEqual(entry["env"]["HEALTH_CHECK_PATH"], "/health")
            self.assertNotIn("VLLM_API_KEY", entry["env"])
            self.assertRegex(entry["image"], r"@sha256:[0-9a-f]{64}$")
            self.assertEqual(entry["args"].count(MODEL["revision"]), 3)
            self.assertNotIn("--api-key", entry["args"])
            self.assertNotIn("networkVolumes", entry)
            self.assertNotIn("--max-num-seqs", entry["args"])

    def test_production_billing_blocked_until_registered(self):
        with self.assertRaises(BudgetAdmissionError) as result:
            assert_billing_allowed("runpod-cohere-transcribe-2.0-vllm")
        self.assertEqual(result.exception.reason, BudgetRejectionReason.UNKNOWN_SKU)

    def test_rounding_and_cost_not_rtf(self):
        self.assertEqual(cost("rtx4090", [60], 3600), Decimal("1.34") / 60)
        self.assertEqual(cost("h100", [28.1, 30.1], 3600), Decimal("5.89") / 60)
        for args in [([], 3600), ([1.3], 0), ([float("nan")], 1)]:
            with self.assertRaises(ValueError):
                cost("rtx4090", *args)

    def test_common_fixture_and_private_scope(self):
        fixture = json.loads((Path(__file__).parents[1] / "common/fixture.json").read_text())
        self.assertEqual(media_key(fixture["envelope"]), fixture["key"])
        for key, value in {
            "owner_id": self.job["article_id"],
            "article_id": self.job["owner_id"],
            "content_version": 8,
            "source_sha256": "f" * 64,
            "language": "es",
        }.items():
            other = self.job | {key: value}
            self.assertNotEqual(checked_key(other), self.lease.key)
            self.assertNotEqual(private_slot(self.job), private_slot(other))
            with self.assertRaises(PermissionError):
                verify_lease(self.lease, self.lease, "running", other, True)
        for bad in [
            {"model_id": "unknown/model"},
            {"model_revision": "f" * 40},
            {"language": "unrecognized"},
            {"params": PARAMS | {"verbatim": True}},
            {"params": PARAMS | {"verbatim": 0}},
            {"params": PARAMS | {"keyterms": ["private"]}},
            {"operation": "tts"},
            {"audio_url": "not-a-field"},
        ]:
            with self.assertRaises(ValueError):
                checked_key(self.job | bad)

    def test_only_gateway_key_and_bytes_no_url_or_identity(self):
        request = multipart(self.job, self.source, "example123", "not-real-auth")
        self.assertEqual(
            str(request.url), "https://example123.api.runpod.ai/v1/audio/transcriptions"
        )
        self.assertEqual(request.headers["authorization"], "Bearer not-real-auth")
        body = request.read()
        for key in ("file", "model", "response_format", "language", "timestamp_granularities[]"):
            self.assertEqual(body.count(f'name="{key}"'.encode()), 1)
        self.assertIn(b"verbose_json", body)
        self.assertIn(b'filename="audio.wav"', body)
        self.assertIn(self.source.read_bytes(), body)
        for key in (
            "audio_url",
            self.source.name,
            self.job["source_sha256"],
            self.job["owner_id"],
            self.lease.key,
            "not-real-auth",
            "keyterms",
            "verbatim",
            "v1/reader-audio",
        ):
            self.assertNotIn(key.encode(), body)
        for endpoint, auth in (
            ("https://bad.example.org", "not-real-auth"),
            ("unknown", ""),
            ("host:443", "not-real-auth"),
            ("test123", "line\nbreak"),
        ):
            with self.assertRaises(ValueError):
                multipart(self.job, self.source, endpoint, auth)

    def test_auto_omits_language_not_invented(self):
        req = multipart(self.job | {"language": "auto"}, self.source, "offline123", "not-real-auth")
        self.assertNotIn(b'name="language"', req.read())
        unknown = fixture_words()
        del unknown["language"]
        with self.assertRaises(ValueError):
            parse_page(self.page, unknown, "auto")
        with self.assertRaises(ValueError):
            as_track(
                self.job, [{"language": "en", "text": "Hi"}, {"language": "zh", "text": "你好"}]
            )

    def test_changed_bytes_never_resume(self):
        original = self.source.read_bytes()
        self.source.write_bytes(original + b"1")
        with self.assertRaises(ValueError):
            pages(self.source, self.directory / "unused", self.job)
        self.assertFalse((self.directory / "unused").exists())

    def test_no_paid_fallback_for_existing_captions_outage_or_no_grant(self):
        args = {
            "canonical_url": "https://example.org/story",
            "audio_url": "https://example.org/ep",
            "audio_lawfully_accessible": True,
            "audio_language_hint": "en",
        }
        resolver = TranscriptResolver(stt_provider=NoFallback())
        rss = TranscriptTrack(
            "en",
            "en",
            "rss_transcript",
            [{"start_ms": 0, "end_ms": 1200, "text": "A publisher-provided transcript."}],
        )
        resolved, _ = resolver.resolve_with_status(**args, inline_tracks=[rss])
        self.assertEqual(resolved.source_kind, "rss_transcript")
        missing, _ = resolver.resolve_with_status(**(args | {"audio_lawfully_accessible": False}))
        self.assertIsNone(missing)
        resolver.existing_providers = [FakeOutage()]
        empty, state = resolver.resolve_with_status(**args)
        self.assertIsNone(empty)
        self.assertEqual(state, TranscriptAvailabilityState.PROVIDER_TEMPORARY_FAILURE)

    def test_word_values_are_finite_ordered_in_page_no_interpolation(self):
        ok = fixture_words()
        for bad_fields in [
            {"start": -1},
            {"end": 3},
            {"start": "0.02"},
            {"end": None},
            {"end": float("inf")},
            {"start": float("nan")},
            {"word": " "},
            {"end": 0},
        ]:
            row = ok["words"][0] | bad_fields
            with self.assertRaises(ValueError):
                parse_page(self.page, ok | {"words": [row]}, "en")
        for extra in [
            {"words": []},
            {"words": None},
            {"text": ""},
            {"language": "zh"},
            {"words": list(reversed(ok["words"]))},
        ]:
            with self.assertRaises(ValueError):
                parse_page(self.page, ok | extra, "en")
        silent = parse_page(self.page, {"text": "", "language": "en", "words": []}, "en")
        self.assertEqual(silent["segments"], [])
        with self.assertRaises(ValueError):
            as_track(self.job, [silent])

    def test_preserve_chinese_text_and_global_times(self):
        page = replace(self.page, index=4, offset=RATE * 2400)
        response = {
            "text": "你好。",
            "language": "zh",
            "words": [
                {"word": "你", "start": 0.25, "end": 0.4},
                {"word": "好。", "start": 0.4, "end": 0.75},
            ],
        }
        result = parse_page(page, response, "zh")
        self.assertEqual(
            result["segments"],
            [{"start_ms": 2400250, "end_ms": 2400750, "text": "你好。", "speaker": None}],
        )

    def test_resolver_to_existing_sse_done_shape(self):
        result = parse_page(self.page, fixture_words(), "en")
        resolved, _ = TranscriptResolver(
            stt_provider=CompleteFixture(self.job, [result])
        ).resolve_with_status(
            canonical_url="https://example.org/story",
            audio_url="https://example.org/episode",
            audio_lawfully_accessible=True,
            audio_language_hint="en",
        )
        self.assertRegex(resolved.segments[0].locator_id, r"^trn_v1_0000_[0-9a-f]{8}$")
        done = native_result(resolved, [result], self.page.frames)
        self.assertEqual(done["text"], "A synthetic reading test.")
        self.assertEqual(
            done["segments"],
            [
                {
                    "start_ms": 20,
                    "end_ms": 1100,
                    "text": "A synthetic reading test.",
                    "speaker": None,
                }
            ],
        )
        self.assertEqual(
            set(done), {"provider", "model", "duration_seconds", "language", "text", "segments"}
        )

    def test_no_partial_or_owner_leak_or_conflicting_replay(self):
        with self.assertRaises(PermissionError):
            self.log.checkpoint(self.lease, 0, "digest", {}, allowed=False)
        self.log.checkpoint(self.lease, 0, "digest", {"segment": 1})
        self.assertEqual(
            self.log.checkpoint(self.lease, 0, "digest", {"segment": 1}), {"segment": 1}
        )
        with self.assertRaises(ValueError):
            self.log.checkpoint(self.lease, 0, "changed")
        with self.assertRaises(ValueError):
            self.log.checkpoint(self.lease, 0, "digest", {"segment": 2})
        with self.assertRaises(ValueError):
            self.log.finish(self.lease, "ready")
        with self.assertRaises(PermissionError):
            self.log.checkpoint(self.lease, 0, "digest", allowed=False)
        with self.assertRaises(PermissionError):
            self.log.checkpoint(replace(self.lease, job_id=self.job["article_id"]), 1, "digest")
        self.log.checkpoint(self.lease, 1, "digest2", {"segment": 2})
        with self.assertRaises(PermissionError):
            self.log.finish(self.lease, "ready", allowed=False)
        self.log.finish(self.lease, "ready")
        with self.assertRaises(PermissionError):
            self.log.checkpoint(self.lease, 0, "digest")

    def test_cancellation_and_stale_callback_fence(self):
        self.log.checkpoint(self.lease, 0, "digest", {"word": "hello"})
        self.log.finish(self.lease, "failed")
        replacement = self.log.resume(self.lease)
        self.assertEqual(replacement.attempt, 2)
        with self.assertRaises(PermissionError):
            self.log.resume(self.lease)
        with self.assertRaises(PermissionError):
            self.log.checkpoint(self.lease, 1, "late", {"word": "stale"})
        self.assertEqual(self.log.checkpoint(replacement, 0, "digest"), {"word": "hello"})
        self.log.finish(replacement, "cancelled")
        with self.assertRaises(PermissionError):
            self.log.checkpoint(replacement, 1, "late", {"word": "ignored"})
        with self.assertRaises(PermissionError):
            self.log.resume(replacement)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM pages").fetchone()[0], 0)

    def test_nonmultiple_long_audio_and_retry(self):
        result = simulate(self.directory, seconds="1201.25", fail_index=1)
        self.assertEqual(result["page_count"], 3)
        self.assertEqual(result["last_segment_start_ms"], 1200020)
        self.assertEqual(result["prior_pages_resent"], 0)
        self.assertLess(result["largest_request_bytes"], 28_000_000)


if __name__ == "__main__":
    unittest.main()
