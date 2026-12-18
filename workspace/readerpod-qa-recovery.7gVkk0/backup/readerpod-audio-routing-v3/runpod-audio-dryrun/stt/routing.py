"""ReaderPod STT: pure admission/routing plan, not a dispatch or feature flag.

Call after resolving lawful publisher tracks in TranscriptResolver. Language
evidence is episode-level only. No network, accounts, or real audio here.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from math import comb
from pathlib import Path

from common.media import media_key

POLICY = json.loads(Path(__file__).with_name("plan-v2.json").read_text())
SLOTS = POLICY["specialists"]
EVAL = POLICY["paired_eval"]
BASELINE = POLICY["baseline"]
REVISION = POLICY["revision"]


@dataclass(frozen=True)
class Decision:
    action: str
    language: str | None = None
    candidate: str | None = None
    reason: str = ""

    def bind(self, envelope: dict) -> str:
        """One immutable media identity per episode; bind again on every retry."""
        if self.action != "plan" or envelope.get("operation") != "stt" or (
            envelope.get("model_id"), envelope.get("model_revision"), envelope.get("language")
        ) != (BASELINE, REVISION, self.language):
            raise ValueError("Wrong episode plan")
        # Invoke checked_key as well before every request (adapter owns params).
        return media_key(envelope)


def _hint(raw: str) -> str:
    """Accept controlled audio choices, never infer speech from a country/script."""
    if isinstance(raw, str) and (
        re.search(r"(?i)(?:^|[^a-z])(?:yue|cantonese)(?:$|[^a-z])", raw) or raw in {"粤语", "廣東話", "粵語", "广东话"}
    ):
        return "excluded"
    if not isinstance(raw, str) or not re.fullmatch(r"[A-Za-z]{2,8}(?:[-_][A-Za-z0-9]{1,8})*", raw):
        return "unknown"
    tag = raw.lower().replace("_", "-")
    if tag in {"mul", "mixed", "en-zh", "zh-en", "en-cmn", "cmn-en"}:
        return "mixed"
    if re.fullmatch(r"en(?:-[a-z]{2}|-[0-9]{3})?", tag):
        return "en"
    if tag == "mandarin" or re.fullmatch(r"(?:zh-)?cmn(?:-hans|-hant)?(?:-[a-z]{2})?", tag):
        return "cmn"
    return "unknown"


def decide(*, existing: str, owner_access: bool, requested: bool = False, consent: bool = False,
           audio_allowed: bool = False, budget: bool = False, user_choice: str = "auto",
           episode_locale: str = "", trusted_episode: bool = False, mixed_speech: bool = False) -> Decision:
    """Only the server can supply these facts. Existing accepted text bypasses GPU."""
    if owner_access is not True:
        return Decision("deny", reason="access")
    if existing == "accepted":
        return Decision("use_existing", reason="publisher_or_valid_track")
    if existing != "absent":
        return Decision("hold", reason="source_unresolved")
    if not all(x is True for x in (requested, consent, audio_allowed, budget)):
        return Decision("hold", reason="missing_authority")
    user = _hint(user_choice)
    episode = _hint(episode_locale) if trusted_episode is True else "unknown"
    if "excluded" in (user, episode):
        return Decision("unsupported", reason="outside_scope")
    if mixed_speech is not False or "mixed" in (user, episode):
        return Decision("plan", "auto", reason="mixed")
    source = "episode" if user_choice == "auto" else "user"
    hint = episode if source == "episode" else user
    if hint not in SLOTS:
        return Decision("plan", "auto", reason="uncertain")
    # Candidate is for paired evaluation only. No gate can change the active model.
    return Decision("plan", "zh" if hint == "cmn" else "en", hint, source)


@dataclass(frozen=True)
class Pair:
    """An anonymized episode, same source, rights, reference and scoring protocol."""
    episode: str
    show: str
    category: str
    minutes: int
    units: int
    base_errors: int
    candidate_errors: int
    times_valid: bool
    no_truncation: bool
    names_not_worse: bool
    budget_and_latency_ok: bool


def review_only(slot: str, *, revision: str, baseline_revision: str, metric: str,
                held_out_authorized_audio: bool, pairs: list[Pair]) -> tuple[str, ...]:
    """Blockers, not a switch. No API accepts a quality claim as permission to enable."""
    if slot not in SLOTS:
        return ("not_a_specialist",)
    spec = SLOTS[slot]
    issues = set()
    if (revision, baseline_revision, metric) != (spec["revision"], REVISION, spec["metric"]):
        issues.add("unpaired_revision_or_metric")
    if held_out_authorized_audio is not True:
        issues.add("no_real_authorized_benchmark")
    seen = set()
    groups = {k: [] for k in EVAL["categories"]}
    for p in pairs:
        if (not p.episode or not p.show or p.episode in seen or p.category not in groups
                or any(type(n) is not int for n in (p.minutes, p.units, p.base_errors, p.candidate_errors))
                or not EVAL["min_minutes"] <= p.minutes <= EVAL["max_minutes"]
                or p.units < 1 or min(p.base_errors, p.candidate_errors) < 0):
            issues.add("invalid_or_reused_pair")
            continue
        seen.add(p.episode)
        if not all(x is True for x in (p.times_valid, p.no_truncation, p.names_not_worse, p.budget_and_latency_ok)):
            issues.add("timing_coverage_names_cost_or_latency")
        groups[p.category].append(p)
    for category, group in groups.items():
        # Aggregate by show before the one-sided exact paired sign test. Avoid
        # treating 12 episodes of the same show as 12 independent replications.
        by_show = {}
        for pair in group:
            by_show[pair.show] = by_show.get(pair.show, 0) + pair.base_errors - pair.candidate_errors
        if (len(group) < EVAL["min_pairs_per_category"]
                or len(by_show) < EVAL["minimum_independent_shows_per_category"]):
            issues.add(category + ":insufficient")
            continue
        baseline = sum(p.base_errors for p in group)
        gain = sum(by_show.values())
        # Same aligned references: both pooled error rates have the same denominator.
        if baseline <= 0 or gain * 10000 < baseline * EVAL["minimum_relative_gain_bp"]:
            issues.add(category + ":quality")
        n = sum(v != 0 for v in by_show.values())
        wins = sum(v > 0 for v in by_show.values())
        tail = sum(comb(n, i) for i in range(wins, n + 1))
        if tail * 10000 > EVAL["alpha_one_sided_bp"] * (1 << n):
            issues.add(category + ":uncertain")
    return tuple(sorted(issues))
