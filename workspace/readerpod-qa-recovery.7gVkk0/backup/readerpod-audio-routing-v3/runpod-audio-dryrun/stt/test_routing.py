"""No model calls. Fixtures only. A green run cannot promote either specialist."""
from dataclasses import replace
import json
from pathlib import Path
import unittest

from apps.extraction.transcripts import TranscriptResolver
from stt.adapter import MODEL, as_track, checked_key
from stt.routing import BASELINE, REVISION, SLOTS, EVAL, Pair, decide, review_only

ROOT = Path(__file__).parent
ALLOWED = dict(existing="absent", owner_access=True, requested=True, consent=True, audio_allowed=True, budget=True)
JOB = json.loads((ROOT / "fixture.json").read_text())["server_only"]


def route(**kwargs):
    return decide(**(ALLOWED | kwargs))


def trial(slot="en", **changes):
    spec = SLOTS[slot]
    # Synthetic, intentionally never provide evidence of a real benchmark.
    args = dict(revision=spec["revision"], baseline_revision=REVISION,
                metric=spec["metric"], held_out_authorized_audio=False, pairs=rows())
    return review_only(slot, **(args | changes))


def rows():
    return [Pair(f"{group}{i}", f"s{i}", group, 60 + 12 * i, 10000, 1200, 1100,
                 True, True, True, True)
            for group in EVAL["categories"] for i in range(10)]


class RouteTests(unittest.TestCase):
    def test_rights_before_source_and_source_before_gpu(self):
        self.assertEqual(route(existing="accepted", requested=False).action, "use_existing")
        self.assertEqual(route(existing="accepted", owner_access=False).action, "deny")
        for existing in ("outage", "auth_pending", "unverified", "malformed"):
            self.assertEqual(route(existing=existing).action, "hold")
        for field in ("requested", "consent", "audio_allowed", "budget"):
            for bad in (False, "yes", 1, None):
                self.assertIsNone(route(**{field: bad}).language)

    def test_controlled_language_selection(self):
        for hint in ("en", "en-US", "en_GB"):
            plan = route(user_choice=hint, episode_locale="cmn", trusted_episode=True)
            self.assertEqual((plan.language, plan.candidate, plan.reason), ("en", "en", "user"))
        for hint in ("mandarin", "cmn", "cmn-Hans-CN", "zh-cmn-Hans"):
            plan = route(user_choice=hint, episode_locale="en", trusted_episode=True)
            self.assertEqual((plan.language, plan.candidate, plan.reason), ("zh", "cmn", "user"))
        self.assertEqual(route(episode_locale="cmn", trusted_episode=True).candidate, "cmn")
        self.assertEqual(route(episode_locale="en", trusted_episode=True).candidate, "en")
        self.assertEqual(route(episode_locale="en").language, "auto")

    def test_no_country_script_or_ambiguous_specialization(self):
        for tag in ("zh", "zh-Hans", "zh-HK", "zh-TW", "zh-CN", "en-GB,zh", "JP", "und", "en-not-valid", ""):
            decision = route(episode_locale=tag, trusted_episode=True)
            self.assertEqual((decision.language, decision.candidate), ("auto", None))
        self.assertEqual(route(user_choice="zh", episode_locale="en", trusted_episode=True).language, "auto")

    def test_known_out_of_scope_not_mandarin_or_gpu(self):
        for tag in ("yue", "yue-Hant-HK", "zh-yue", "YUE_CN", "Cantonese", "粵語", "粤语", "en,yue"):
            for decision in (route(user_choice=tag),
                             route(user_choice="cmn", episode_locale=tag, trusted_episode=True)):
                self.assertEqual(decision.action, "unsupported")
                with self.assertRaises(ValueError):
                    decision.bind(JOB)

    def test_whole_episode_no_fallback_or_mid_job_swap(self):
        decision = route(episode_locale="cmn", trusted_episode=True, mixed_speech=True)
        self.assertEqual((decision.language, decision.candidate), ("auto", None))
        self.assertEqual(route(user_choice="mixed").reason, "mixed")
        self.assertEqual(route(user_choice="en", episode_locale="mul", trusted_episode=True).language, "auto")
        auto = JOB | {"language": "auto"}
        self.assertEqual(decision.bind(auto), checked_key(auto))
        for attempt in range(19):
            self.assertEqual(decision.bind(auto), decision.bind(dict(auto)), attempt)
        for changes in ({"language": "en"}, {"model_revision": "f" * 40}, {"model_id": SLOTS["en"]["id"]}):
            with self.assertRaises(ValueError):
                decision.bind(auto | changes)
        self.assertNotEqual(decision.bind(auto), decision.bind(auto | {"content_version": 8}))
        self.assertNotEqual(decision.bind(auto), decision.bind(auto | {"owner_id": auto["article_id"]}))

    def test_dual_language_keeps_original_words_and_timing(self):
        parts = [
            dict(language="en", text="A multilingual episode about space exploration.",
                 segments=[dict(start_ms=0, end_ms=7500, text="A multilingual episode about space exploration.")]),
            dict(language="zh", text="探索太空的中英双语访谈。",
                 segments=[dict(start_ms=600000, end_ms=607000, text="探索太空的中英双语访谈。")]),
        ]
        raw = as_track(JOB | {"language": "auto"}, parts)
        self.assertEqual(raw.transcript_language, "mul")
        resolver = TranscriptResolver()
        result, _ = resolver.resolve_with_status(canonical_url="https://example.org/original",
            audio_url="https://example.org/episode", audio_lawfully_accessible=True,
            inline_tracks=[raw])
        self.assertEqual(result.audio_language, "mul")
        self.assertEqual(result.transcript_language, "mul")
        self.assertFalse(result.is_translated_track)
        self.assertEqual(result.segments[1].start_ms, 600000)
        self.assertEqual(result.segments[1].text, parts[1]["text"])
        for choice, other in (("en", "zh"), ("auto", "de"), ("auto", "yue")):
            with self.assertRaises(ValueError):
                as_track(JOB | {"language": choice}, [parts[0], parts[1] | {"language": other}])

    def test_quality_gate_is_per_category_not_overall_or_metadata(self):
        for slot in ("en", "cmn"):
            self.assertEqual(trial(slot), ("no_real_authorized_benchmark",))
        for variant in (
            [replace(p, candidate_errors=1201) if p.category == "panel" else p for p in rows()],
            [replace(p, candidate_errors=1195) if p.category == "panel" else p for p in rows()],
            [replace(p, show="one") for p in rows()],
            [replace(p, no_truncation=False) for p in rows()],
            [replace(p, minutes=2) for p in rows()],
            [replace(p, times_valid=False) for p in rows()],
            [replace(p, names_not_worse=False) for p in rows()],
            [replace(p, budget_and_latency_ok=False) for p in rows()],
            rows() + rows(), rows()[:-1], [],
        ):
            self.assertGreater(len(trial(pairs=variant)), 1)
        self.assertIn("unpaired_revision_or_metric", trial("cmn", metric="WER"))
        self.assertIn("unpaired_revision_or_metric", trial(revision="f" * 40))
        self.assertEqual(review_only("mixed", revision="", baseline_revision="", metric="",
                         held_out_authorized_audio=False, pairs=[]), ("not_a_specialist",))

    def test_registry_versions_roles_and_disabled_truth(self):
        registry = json.loads((ROOT / "registry.json").read_text())
        self.assertEqual(len(registry), 3)
        self.assertEqual((BASELINE, REVISION), (MODEL["id"], MODEL["revision"]))
        expected = {(BASELINE, REVISION), *((r["id"], r["revision"]) for r in SLOTS.values())}
        self.assertEqual({(r["modelID"], r["revision"]) for r in registry}, expected)
        for row in registry:
            self.assertEqual((row["provider"], row["operation"], row["readiness"]),
                             ("runpod", "stt", "not_deployed"))
            self.assertFalse(row["canPreview"] or row["canRoute"] or row["releaseDefault"] or row["voices"])
            self.assertNotIn("yue", row["languages"])
            self.assertFalse(any("url" in key.lower() or "token" in key.lower() for key in row))
