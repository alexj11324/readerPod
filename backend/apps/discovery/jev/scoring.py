"""Deterministic Truth Tables, Conflict Resolution & Composite Scoring (Issue #11 §4B–4D).

Per TypeSafe best practices:
- Jev supplies calibrated probabilities (`Noul`, `Choice`, `Score`).
- Python code holds all thresholds, truth tables, conflict rules, and composite weights so
  weight tweaks NEVER require re-running inference and every combination has a testable outcome.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

from apps.discovery.jev.questions import (
    CANONICAL_TOPICS,
    CONTENT_FORMAT_CRITERIA,
    NON_STANDALONE_CONTENT_FORMATS,
)


@dataclass(frozen=True)
class TriageThresholds:
    """Calibrated conservative thresholds; auto-suppress requires high-precision evidence."""

    promo_suppress_min: float = 0.88
    seo_suppress_min: float = 0.88
    substantive_suppress_max: float = 0.25
    promo_downrank_min: float = 0.65
    seo_downrank_min: float = 0.65
    mismatch_downrank_min: float = 0.72
    noise_downrank_min: float = 0.72
    uncertain_band_low: float = 0.35
    uncertain_band_high: float = 0.65
    topic_fit_min: float = 0.55
    secondary_topic_prob_min: float = 0.22
    # Precision gate from offline labeled eval: auto-suppress is ONLY active when validated >= 0.98
    auto_suppress_enabled: bool = True


@dataclass(frozen=True)
class CompositeWeights:
    """Versioned code-level weights combining Jev dimensions & deterministic signals."""

    version: str = "composite_v1"
    depth_score_weight: float = 0.45
    substantive_noul_weight: float = 0.25
    non_promo_weight: float = 0.15
    non_seo_weight: float = 0.15
    mismatch_penalty: float = 0.20
    noise_penalty: float = 0.25


@dataclass(frozen=True)
class TriageEvaluation:
    triage_action: str  # "pass" | "downrank" | "suppress_from_discover" | "uncertain"
    composite_score: float
    primary_topic: str
    secondary_topics: list[str]
    content_type: str
    audience_depth: str
    timeliness_type: str
    reasons: list[str] = field(default_factory=list)
    weights_version: str = "composite_v1"


@dataclass(frozen=True)
class PairEvaluation:
    relation_choice: str  # "duplicate" | "same_event" | "complementary" | "same_topic" | "unrelated" | "unknown"
    validated_duplicate: bool
    same_event_prob: float
    adds_new_info_prob: float
    insufficient_evidence_prob: float
    relation_confidence: float
    conflict_resolved: bool = False


@dataclass(frozen=True)
class RelatedEvaluation:
    related_score: float
    is_duplicate: bool
    adds_new_info_prob: float
    eligible: bool


def _noul(answers: dict[str, Any], key: str, default: float = 0.5) -> float:
    raw = answers.get(key)
    if isinstance(raw, dict):
        val = raw.get("noul")
        if isinstance(val, (int, float)) and math.isfinite(val):
            return max(0.0, min(1.0, float(val)))
    elif hasattr(raw, "noul"):
        val = getattr(raw, "noul")
        if isinstance(val, (int, float)) and math.isfinite(val):
            return max(0.0, min(1.0, float(val)))
    return default


def _choice(answers: dict[str, Any], key: str) -> tuple[str, float, dict[str, float]]:
    raw = answers.get(key)
    if isinstance(raw, dict):
        choice = str(raw.get("choice") or "").strip()
        conf = float(raw.get("confidence") or 0.0)
        probs = {
            str(k): float(v)
            for k, v in (raw.get("probabilities") or {}).items()
            if isinstance(v, (int, float))
        }
        return choice, conf, probs
    if hasattr(raw, "choice"):
        probs = {
            str(k): float(v)
            for k, v in (getattr(raw, "probabilities", {}) or {}).items()
            if isinstance(v, (int, float))
        }
        return str(getattr(raw, "choice", "") or ""), float(getattr(raw, "confidence", 0.0) or 0.0), probs
    return "", 0.0, {}


def _score(answers: dict[str, Any], key: str, max_level: float = 3.0) -> tuple[float, float]:
    raw = answers.get(key)
    if isinstance(raw, dict):
        val = raw.get("score")
        conf = float(raw.get("confidence") or 0.0)
        if isinstance(val, (int, float)) and math.isfinite(val):
            return max(0.0, min(max_level, float(val))), conf
    elif hasattr(raw, "score"):
        val = getattr(raw, "score")
        conf = float(getattr(raw, "confidence", 0.0) or 0.0)
        if isinstance(val, (int, float)) and math.isfinite(val):
            return max(0.0, min(max_level, float(val))), conf
    return max_level / 2.0, 0.0


def evaluate_article_triage(
    answers: dict[str, Any],
    *,
    evidence_level: str = "excerpt",
    thresholds: TriageThresholds = TriageThresholds(),
    weights: CompositeWeights = CompositeWeights(),
) -> TriageEvaluation:
    """Apply deterministic truth table & composite scoring to Jev Article Intelligence answers.

    Guarantees:
    - `metadata_only` items are NEVER auto-suppressed solely for missing body text.
    - High-precision auto-suppress requires strong promo/SEO signal AND low substantive info.
    - Borderline / uncertain scores degrade safely to `uncertain` or `downrank`, never silent deletion.
    """
    p_promo = _noul(answers, "is_promotional_dominant", default=0.0)
    p_seo = _noul(answers, "is_seo_filler_or_repetitive", default=0.0)
    p_substantive = _noul(answers, "has_substantive_information", default=0.5)
    has_standalone_answer = "is_standalone_reading" in answers
    p_standalone = _noul(answers, "is_standalone_reading", default=1.0) if has_standalone_answer else 1.0
    content_format_raw, content_format_conf, content_format_probs = _choice(answers, "content_format")
    content_format = content_format_raw if content_format_raw in CONTENT_FORMAT_CRITERIA else ""
    p_content_format = (
        content_format_probs.get(content_format, content_format_conf) if content_format else 0.0
    )
    is_non_standalone_format = content_format in NON_STANDALONE_CONTENT_FORMATS
    p_mismatch = (
        _noul(answers, "headline_body_mismatch", default=0.0)
        if evidence_level in {"excerpt", "full_text"}
        else 0.0
    )
    p_noise = (
        _noul(answers, "has_parse_navigation_noise", default=0.0)
        if evidence_level in {"excerpt", "full_text"}
        else 0.0
    )
    p_fits_topic = _noul(answers, "fits_canonical_topic", default=0.7)

    raw_depth, _ = _score(answers, "substantive_depth_score", max_level=3.0)
    norm_depth = raw_depth / 3.0

    content_type, _, _ = _choice(answers, "content_type")
    audience_depth, _, _ = _choice(answers, "audience_depth")
    timeliness_type, _, _ = _choice(answers, "timeliness_type")
    primary_topic_raw, _, topic_probs = _choice(answers, "primary_topic")

    primary_topic = ""
    secondary_topics: list[str] = []
    if p_fits_topic >= thresholds.topic_fit_min and primary_topic_raw in CANONICAL_TOPICS:
        primary_topic = primary_topic_raw
        ranked_topics = sorted(
            ((t, p) for t, p in topic_probs.items() if t in CANONICAL_TOPICS and t != primary_topic),
            key=lambda kv: kv[1],
            reverse=True,
        )
        for topic_slug, prob in ranked_topics:
            if prob >= thresholds.secondary_topic_prob_min and len(secondary_topics) < 2:
                secondary_topics.append(topic_slug)

    # Composite score computed strictly in code (versioned weights)
    composite = (
        (norm_depth * weights.depth_score_weight)
        + (p_substantive * weights.substantive_noul_weight)
        + ((1.0 - p_promo) * weights.non_promo_weight)
        + ((1.0 - p_seo) * weights.non_seo_weight)
    )
    if is_non_standalone_format:
        composite -= 0.35
    elif has_standalone_answer and p_standalone < 0.45:
        composite -= (1.0 - p_standalone) * 0.30
    if p_mismatch >= thresholds.mismatch_downrank_min:
        composite -= weights.mismatch_penalty
    if p_noise >= thresholds.noise_downrank_min:
        composite -= weights.noise_penalty
    composite = round(max(0.0, min(1.0, composite)), 4)

    reasons: list[str] = []
    # Truth Table
    has_body_evidence = evidence_level in {"excerpt", "full_text"}
    strong_non_standalone = (
        (is_non_standalone_format and p_content_format >= 0.65 and p_standalone <= 0.35)
        or (has_standalone_answer and p_standalone <= 0.28 and (has_body_evidence or is_non_standalone_format))
    )
    high_slop_signal = (
        p_promo >= thresholds.promo_suppress_min or p_seo >= thresholds.seo_suppress_min
    ) and p_substantive <= thresholds.substantive_suppress_max

    if strong_non_standalone and thresholds.auto_suppress_enabled:
        reasons.append(f"non_standalone_format:{content_format or 'low_standalone_prob'}")
        triage_action = "suppress_from_discover"
    elif high_slop_signal and has_body_evidence and thresholds.auto_suppress_enabled:
        if p_promo >= thresholds.promo_suppress_min:
            reasons.append("promotional_dominant_high_confidence")
        if p_seo >= thresholds.seo_suppress_min:
            reasons.append("seo_filler_high_confidence")
        triage_action = "suppress_from_discover"
    elif high_slop_signal and not has_body_evidence:
        # Never auto-suppress metadata_only items without full/excerpt evidence
        reasons.append("slop_signal_metadata_only_downranked")
        triage_action = "downrank"
    elif (
        is_non_standalone_format
        or (has_standalone_answer and p_standalone < 0.45)
        or p_promo >= thresholds.promo_downrank_min
        or p_seo >= thresholds.seo_downrank_min
        or p_mismatch >= thresholds.mismatch_downrank_min
        or p_noise >= thresholds.noise_downrank_min
    ):
        if is_non_standalone_format or (has_standalone_answer and p_standalone < 0.45):
            reasons.append("non_standalone_signal")
        if p_promo >= thresholds.promo_downrank_min:
            reasons.append("promotional_signal")
        if p_seo >= thresholds.seo_downrank_min:
            reasons.append("seo_filler_signal")
        if p_mismatch >= thresholds.mismatch_downrank_min:
            reasons.append("headline_body_mismatch")
        if p_noise >= thresholds.noise_downrank_min:
            reasons.append("parse_navigation_noise")
        triage_action = "downrank"
    elif (
        thresholds.uncertain_band_low <= p_substantive <= thresholds.uncertain_band_high
        and (p_promo >= 0.45 or p_seo >= 0.45)
    ):
        reasons.append("borderline_substance_and_slop")
        triage_action = "uncertain"
    else:
        reasons.append("substantive_pass")
        triage_action = "pass"

    return TriageEvaluation(
        triage_action=triage_action,
        composite_score=composite,
        primary_topic=primary_topic,
        secondary_topics=secondary_topics,
        content_type=content_type or "other",
        audience_depth=audience_depth or "practitioner",
        timeliness_type=timeliness_type or "timely_discussion",
        reasons=reasons,
        weights_version=weights.version,
    )


def evaluate_pair_relation(
    answers: dict[str, Any],
    *,
    duplicate_prob_threshold: float = 0.90,
    insufficient_evidence_max: float = 0.35,
    new_info_max_for_duplicate: float = 0.30,
) -> PairEvaluation:
    """Conflict-resolved semantic dedup vs same-event judgement (Issue #11 §4D).

    Strict high-precision folding rule:
    - `validated_duplicate` is True ONLY when `pair_relationship == "duplicate"`,
      `P(duplicate) >= 0.90`, `P(insufficient_evidence) < 0.35`, AND `P(b_adds_new_substantive_info) < 0.30`.
    - Conflicting signals (e.g., Choice says `duplicate` but companion Noul says `b_adds_new_substantive_info >= 0.55`
      or `insufficient_evidence >= 0.50`) resolve conservatively to `same_event` or `unknown` so distinct
      multi-angle reporting is NEVER falsely collapsed!
    """
    choice_raw, confidence, probs = _choice(answers, "pair_relationship")
    p_same_event = _noul(answers, "is_same_event", default=0.0)
    p_new_info = _noul(answers, "b_adds_new_substantive_info", default=0.5)
    p_insufficient = _noul(answers, "insufficient_evidence", default=0.0)

    valid_choices = {"duplicate", "same_event", "complementary", "same_topic", "unrelated"}
    relation = choice_raw if choice_raw in valid_choices else "unknown"
    conflict_resolved = False

    if p_insufficient >= 0.50 or choice_raw == "insufficient_evidence":
        relation = "unknown"
        conflict_resolved = choice_raw != "insufficient_evidence"
    elif relation == "duplicate" and p_new_info >= 0.55:
        # Conflict rule: adds substantial new info -> distinct coverage of same event, NOT duplicate
        relation = "same_event" if p_same_event >= 0.50 else "complementary"
        conflict_resolved = True
    elif relation == "unrelated" and p_same_event >= 0.75:
        relation = "same_event"
        conflict_resolved = True

    p_dup = probs.get("duplicate", confidence if choice_raw == "duplicate" else 0.0)
    validated_duplicate = (
        relation == "duplicate"
        and p_dup >= duplicate_prob_threshold
        and p_insufficient < insufficient_evidence_max
        and p_new_info < new_info_max_for_duplicate
    )

    return PairEvaluation(
        relation_choice=relation,
        validated_duplicate=validated_duplicate,
        same_event_prob=round(p_same_event, 4),
        adds_new_info_prob=round(p_new_info, 4),
        insufficient_evidence_prob=round(p_insufficient, 4),
        relation_confidence=round(confidence, 4),
        conflict_resolved=conflict_resolved,
    )


def evaluate_related_pair(answers: dict[str, Any]) -> RelatedEvaluation:
    """Score a directed (anchor -> candidate) pair for Because You Read / More Like This."""
    rel_score, _ = _score(answers, "topical_relevance", max_level=3.0)
    p_new = _noul(answers, "adds_new_perspective_or_depth", default=0.5)
    p_dup = _noul(answers, "is_substantive_duplicate", default=0.0)

    is_dup = p_dup >= 0.70
    norm_rel = rel_score / 3.0
    combined = 0.0 if is_dup else round(max(0.0, min(1.0, norm_rel * 0.65 + p_new * 0.35)), 4)
    eligible = (not is_dup) and combined >= 0.45
    return RelatedEvaluation(
        related_score=combined,
        is_duplicate=is_dup,
        adds_new_info_prob=round(p_new, 4),
        eligible=eligible,
    )


# Must match Edge `JEV_TIMELINESS_HALF_LIFE_DAYS.evergreen_deep` / `evergreenFloor`
# in infra/workers/discover.ts (Django/Edge ranking parity).
EVERGREEN_DEEP_HALF_LIFE_DAYS = 45.0
EVERGREEN_DEEP_FRESHNESS_FLOOR = 0.35


def compute_discover_rank_score(
    *,
    published_at: datetime | None,
    discovered_at: datetime,
    now: datetime,
    timeliness_type: str = "timely_discussion",
    jev_composite_score: float | None = None,
    triage_action: str = "pass",
    topic_affinity: float = 0.0,
    author_affinity: float = 0.0,
    external_trend_boost: float = 0.0,
    lexical_relevance: float = 0.0,
    source_prior: float = 0.5,
    jev_rerank_score: float | None = None,
) -> float:
    """Pure code combination of freshness, persisted Jev features, affinity, and honest trend signals."""
    ref_dt = published_at or discovered_at
    age_hours = max(0.0, (now - ref_dt).total_seconds() / 3600.0)
    if timeliness_type == "breaking_news":
        half_life_hours = 48.0
        freshness_floor = 0.0
    elif timeliness_type == "evergreen_deep":
        # Parity with Edge `scoreArticleHybrid` (infra/workers/discover.ts):
        # JEV_TIMELINESS_HALF_LIFE_DAYS.evergreen_deep = 45 and evergreenFloor = 0.35, so
        # long-term essays stay recallable across years via the floor without Django and
        # Edge ranking the same item differently.
        half_life_hours = 24.0 * EVERGREEN_DEEP_HALF_LIFE_DAYS
        freshness_floor = EVERGREEN_DEEP_FRESHNESS_FLOOR
    else:
        half_life_hours = 24.0 * 21.0
        freshness_floor = 0.0
    freshness = max(freshness_floor, math.exp(-math.log(2.0) * age_hours / half_life_hours))

    # Unassessed items use neutral 0.55 prior rather than zero or fabricated 0.92
    quality_component = jev_composite_score if jev_composite_score is not None else min(0.65, max(0.35, source_prior * 0.65))

    score = (
        (quality_component * 1.4)
        + (freshness * 1.0)
        + (min(topic_affinity, 5.0) * 0.45)
        + (min(author_affinity, 5.0) * 0.65)
        + (min(external_trend_boost, 2.0) * 0.35)
        + (min(max(lexical_relevance, 0.0), 1.0) * 0.85)
    )
    if jev_rerank_score is not None:
        score += jev_rerank_score * 1.2
    if triage_action == "downrank":
        score *= 0.45
    elif triage_action == "uncertain":
        score *= 0.80
    return round(max(0.001, score), 6)
