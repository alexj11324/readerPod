"""TypeSafe Jev System One Decision Engine for Discover V2 (Issue #11, ADR-0011).

Architecture follows the official TypeSafe AI Agent Skill (`typesafe-ai`, commit 302eea6):
- Judgments from Jev (`Noul`, `Choice`, `Score`), decisions & truth tables in Python code.
- All question wording, options, criteria, and version IDs centralized in `questions.py`.
- Deterministic truth tables, conflict rules, and composite scoring in `scoring.py`.
- Persistent `typesafe_sdk.TypeSafeClient` wrapper with `$5/mo` hard budget cap, 429 `Retry-After`
  backoff, circuit breaker, privacy guard, and PostgreSQL persistence in `client.py`.
"""

from typing import Any

from apps.discovery.jev.questions import (
    ARTICLE_INTEL_QUESTION_SET_VERSION,
    CANONICAL_TOPICS,
    PAIR_DEDUP_QUESTION_SET_VERSION,
    PERSONALIZED_RERANK_QUESTION_SET_VERSION,
    RELATED_VALUE_QUESTION_SET_VERSION,
    build_article_intel_questions,
    build_article_state,
    build_pair_dedup_questions,
    build_pair_state,
    build_personalized_rerank_questions,
    build_related_value_questions,
)
from apps.discovery.jev.scoring import (
    CompositeWeights,
    PairEvaluation,
    RelatedEvaluation,
    TriageEvaluation,
    TriageThresholds,
    compute_discover_rank_score,
    evaluate_article_triage,
    evaluate_pair_relation,
    evaluate_related_pair,
)

_CLIENT_EXPORTS = frozenset(
    {
        "DEFAULT_JEV_MODEL",
        "DEFAULT_PERSONALIZATION_MONTHLY_BUDGET_USD",
        "DEFAULT_SHARED_MONTHLY_BUDGET_USD",
        "JEV_INPUT_PRICE_PER_MILLION_USD",
        "JevCallResult",
        "JevDecisionClient",
        "estimate_jev_cost_usd",
    }
)


def __getattr__(name: str) -> Any:
    if name in _CLIENT_EXPORTS:
        from apps.discovery.jev import client

        return getattr(client, name)
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")


__all__ = [
    "ARTICLE_INTEL_QUESTION_SET_VERSION",
    "CANONICAL_TOPICS",
    "CompositeWeights",
    "DEFAULT_JEV_MODEL",
    "DEFAULT_PERSONALIZATION_MONTHLY_BUDGET_USD",
    "DEFAULT_SHARED_MONTHLY_BUDGET_USD",
    "JEV_INPUT_PRICE_PER_MILLION_USD",
    "JevCallResult",
    "JevDecisionClient",
    "PAIR_DEDUP_QUESTION_SET_VERSION",
    "PERSONALIZED_RERANK_QUESTION_SET_VERSION",
    "PairEvaluation",
    "RELATED_VALUE_QUESTION_SET_VERSION",
    "RelatedEvaluation",
    "TriageEvaluation",
    "TriageThresholds",
    "build_article_intel_questions",
    "build_article_state",
    "build_pair_dedup_questions",
    "build_pair_state",
    "build_personalized_rerank_questions",
    "build_related_value_questions",
    "compute_discover_rank_score",
    "evaluate_article_triage",
    "evaluate_pair_relation",
    "evaluate_related_pair",
    "estimate_jev_cost_usd",
]
