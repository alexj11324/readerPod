"""Offline Evaluation Harness & 7-Day Production-Equivalent Release Gate (Issue #11 §4E & Extra Gate).

Computes verifiable metrics on labeled datasets without calling live paid models:
- Classification macro-F1, coverage, unknown rate
- Anti-slop precision, recall, quality false-positive rate (validates >= 0.98 precision gate)
- Semantic dedup pair precision, recall, false-fold rate (validates >= 0.98 precision gate)
- Recommendation NDCG@10, Recall@20, duplicate rate, domain diversity
- 7-Day Production-Equivalent Zero-Background-AI audit across daily runs + user save/open/refresh/sync
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Any

from apps.discovery.jev.scoring import (
    TriageThresholds,
    evaluate_article_triage,
    evaluate_pair_relation,
)

AUTO_ACTION_MIN_PRECISION = 0.98


@dataclass(frozen=True)
class EvalClassificationMetrics:
    macro_f1: float
    coverage: float
    unknown_rate: float
    slop_precision: float
    slop_recall: float
    quality_false_positive_rate: float
    auto_suppress_gate_passed: bool
    sample_count: int


@dataclass(frozen=True)
class EvalDedupMetrics:
    duplicate_precision: float
    duplicate_recall: float
    false_fold_rate: float
    auto_fold_gate_passed: bool
    pair_count: int


@dataclass(frozen=True)
class EvalRankingMetrics:
    ndcg_at_10: float
    recall_at_20: float
    duplicate_rate: float
    max_domain_share: float


@dataclass(frozen=True)
class SevenDayGateReport:
    days_verified: int
    total_raw_candidates: int
    total_items_created: int
    total_jev_calls: int
    total_jev_cost_usd: float
    zero_background_ai_verified: bool
    prohibited_call_totals: dict[str, int] = field(default_factory=dict)
    violations: list[str] = field(default_factory=list)


def evaluate_article_intelligence_suite(
    labeled_examples: list[dict[str, Any]],
    *,
    thresholds: TriageThresholds = TriageThresholds(),
) -> EvalClassificationMetrics:
    """Evaluate topic classification & anti-slop precision/recall on stratified labeled examples."""
    if not labeled_examples:
        return EvalClassificationMetrics(0.0, 0.0, 1.0, 1.0, 0.0, 0.0, False, 0)

    tp_topic: dict[str, int] = {}
    fp_topic: dict[str, int] = {}
    fn_topic: dict[str, int] = {}
    covered = 0
    unknown = 0

    slop_tp = 0
    slop_fp = 0
    slop_fn = 0
    quality_total = 0

    for ex in labeled_examples:
        res = evaluate_article_triage(
            ex["answers"],
            evidence_level=ex.get("evidence_level", "excerpt"),
            thresholds=thresholds,
        )
        gold_topic = str(ex.get("gold_topic") or "")
        pred_topic = res.primary_topic
        if pred_topic:
            covered += 1
        else:
            unknown += 1
        if gold_topic:
            if pred_topic == gold_topic:
                tp_topic[gold_topic] = tp_topic.get(gold_topic, 0) + 1
            else:
                fn_topic[gold_topic] = fn_topic.get(gold_topic, 0) + 1
                if pred_topic:
                    fp_topic[pred_topic] = fp_topic.get(pred_topic, 0) + 1

        is_gold_slop = bool(ex.get("gold_is_slop", False))
        pred_suppress = res.triage_action == "suppress_from_discover"
        if not is_gold_slop:
            quality_total += 1
        if pred_suppress and is_gold_slop:
            slop_tp += 1
        elif pred_suppress and not is_gold_slop:
            slop_fp += 1
        elif (not pred_suppress) and is_gold_slop:
            slop_fn += 1

    all_topics = set(tp_topic) | set(fp_topic) | set(fn_topic)
    f1s: list[float] = []
    for t in sorted(all_topics):
        tp = tp_topic.get(t, 0)
        fp = fp_topic.get(t, 0)
        fn = fn_topic.get(t, 0)
        prec = tp / (tp + fp) if (tp + fp) > 0 else 0.0
        rec = tp / (tp + fn) if (tp + fn) > 0 else 0.0
        f1s.append((2 * prec * rec / (prec + rec)) if (prec + rec) > 0 else 0.0)

    n = len(labeled_examples)
    slop_precision = slop_tp / (slop_tp + slop_fp) if (slop_tp + slop_fp) > 0 else 1.0
    slop_recall = slop_tp / (slop_tp + slop_fn) if (slop_tp + slop_fn) > 0 else 0.0
    quality_fpr = slop_fp / quality_total if quality_total > 0 else 0.0

    return EvalClassificationMetrics(
        macro_f1=round(sum(f1s) / len(f1s), 4) if f1s else 0.0,
        coverage=round(covered / n, 4),
        unknown_rate=round(unknown / n, 4),
        slop_precision=round(slop_precision, 4),
        slop_recall=round(slop_recall, 4),
        quality_false_positive_rate=round(quality_fpr, 4),
        auto_suppress_gate_passed=(slop_precision >= AUTO_ACTION_MIN_PRECISION and slop_tp > 0),
        sample_count=n,
    )


def evaluate_dedup_suite(labeled_pairs: list[dict[str, Any]]) -> EvalDedupMetrics:
    """Evaluate semantic duplicate precision/recall and false-fold rate."""
    if not labeled_pairs:
        return EvalDedupMetrics(1.0, 0.0, 0.0, False, 0)

    tp = fp = fn = non_dup_total = 0
    for pair in labeled_pairs:
        ev = evaluate_pair_relation(pair["answers"])
        gold_dup = bool(pair.get("gold_is_duplicate", False))
        if not gold_dup:
            non_dup_total += 1
        if ev.validated_duplicate and gold_dup:
            tp += 1
        elif ev.validated_duplicate and not gold_dup:
            fp += 1
        elif (not ev.validated_duplicate) and gold_dup:
            fn += 1

    precision = tp / (tp + fp) if (tp + fp) > 0 else 1.0
    recall = tp / (tp + fn) if (tp + fn) > 0 else 0.0
    false_fold = fp / non_dup_total if non_dup_total > 0 else 0.0
    return EvalDedupMetrics(
        duplicate_precision=round(precision, 4),
        duplicate_recall=round(recall, 4),
        false_fold_rate=round(false_fold, 4),
        auto_fold_gate_passed=(precision >= AUTO_ACTION_MIN_PRECISION and tp > 0),
        pair_count=len(labeled_pairs),
    )


def evaluate_ranking_suite(
    ranked_ids: list[str],
    relevant_grades: dict[str, float],
    domains_by_id: dict[str, str],
    duplicate_clusters_by_id: dict[str, str] | None = None,
) -> EvalRankingMetrics:
    """Compute NDCG@10, Recall@20, duplicate rate, and max single-domain share."""
    top10 = ranked_ids[:10]
    dcg = sum(
        (relevant_grades.get(item_id, 0.0) / math.log2(idx + 2))
        for idx, item_id in enumerate(top10)
    )
    ideal_grades = sorted(relevant_grades.values(), reverse=True)[:10]
    idcg = sum(g / math.log2(idx + 2) for idx, g in enumerate(ideal_grades))
    ndcg10 = (dcg / idcg) if idcg > 0 else 0.0

    positive_set = {k for k, v in relevant_grades.items() if v > 0}
    top20 = ranked_ids[:20]
    hits20 = sum(1 for item_id in top20 if item_id in positive_set)
    recall20 = (hits20 / len(positive_set)) if positive_set else 0.0

    dup_rate = 0.0
    if duplicate_clusters_by_id and top10:
        seen_clusters: set[str] = set()
        dups = 0
        for item_id in top10:
            cid = duplicate_clusters_by_id.get(item_id, item_id)
            if cid in seen_clusters:
                dups += 1
            seen_clusters.add(cid)
        dup_rate = dups / len(top10)

    max_domain_share = 0.0
    if top10:
        counts: dict[str, int] = {}
        for item_id in top10:
            dom = domains_by_id.get(item_id, "unknown")
            counts[dom] = counts.get(dom, 0) + 1
        max_domain_share = max(counts.values()) / len(top10)

    return EvalRankingMetrics(
        ndcg_at_10=round(ndcg10, 4),
        recall_at_20=round(recall20, 4),
        duplicate_rate=round(dup_rate, 4),
        max_domain_share=round(max_domain_share, 4),
    )


def audit_seven_day_ledgers(
    ledgers: list[Any],
    *,
    monthly_budget_cap_usd: float = 5.0,
) -> SevenDayGateReport:
    """Audit 7 consecutive daily run ledgers against the Issue #11 Extra Release Gate."""
    prohibited = {
        "translation_calls": 0,
        "summary_calls": 0,
        "tts_calls": 0,
        "stt_calls": 0,
        "embedding_calls": 0,
        "google_ranking_calls": 0,
        "paid_search_calls": 0,
        "paid_x_api_calls": 0,
    }
    violations: list[str] = []
    raw_total = 0
    created_total = 0
    jev_calls = 0
    jev_cost = 0.0

    if len(ledgers) < 7:
        violations.append(f"Expected >= 7 daily runs, found {len(ledgers)}")

    for ledger in ledgers:
        raw_total += int(getattr(ledger, "raw_candidates", 0) or 0)
        created_total += int(getattr(ledger, "items_created", 0) or 0)
        jev_calls += int(getattr(ledger, "jev_calls", 0) or 0)
        jev_cost += float(getattr(ledger, "jev_estimated_cost_usd", 0.0) or 0.0)
        for key in prohibited:
            val = int(getattr(ledger, key, 0) or 0)
            prohibited[key] += val
            if val > 0:
                violations.append(f"Run {getattr(ledger, 'run_date', '?')}: {key}={val} (must be 0)")

    # Extrapolate 7-day spend to 30-day run rate against $5/mo cap
    projected_30d = (jev_cost / max(1, len(ledgers))) * 30.0
    if projected_30d > monthly_budget_cap_usd:
        violations.append(
            f"Projected 30d Jev spend ${projected_30d:.2f} exceeds hard cap ${monthly_budget_cap_usd:.2f}"
        )

    zero_ok = all(v == 0 for v in prohibited.values()) and not violations
    return SevenDayGateReport(
        days_verified=len(ledgers),
        total_raw_candidates=raw_total,
        total_items_created=created_total,
        total_jev_calls=jev_calls,
        total_jev_cost_usd=round(jev_cost, 6),
        zero_background_ai_verified=zero_ok,
        prohibited_call_totals=prohibited,
        violations=violations,
    )
