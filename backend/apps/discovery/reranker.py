from __future__ import annotations

import logging
import math
import os
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

import httpx
from django.conf import settings
from django.utils import timezone

from apps.discovery.models import CatalogItem

logger = logging.getLogger(__name__)

DEFAULT_RANKING_MODEL = "semantic-ranker-default@latest"
DEFAULT_RANKING_LOCATION = "global"
DEFAULT_RANKING_CONFIG = "default_ranking_config"
DEFAULT_RANKING_TIMEOUT_SECONDS = 3.5
DEFAULT_MAX_PER_PUBLISHER = 2
MAX_RANKING_RECORDS = 100


def _read_config(env_key: str, setting_key: str | None = None, default: str = "") -> str:
    env_val = os.environ.get(env_key)
    if env_val is not None:
        return env_val.strip()
    attr_name = setting_key or env_key
    setting_val = getattr(settings, attr_name, "")
    if isinstance(setting_val, str) and setting_val.strip():
        return setting_val.strip()
    return default


def _cosine_similarity(vec_a: Sequence[float] | None, vec_b: Sequence[float] | None) -> float:
    if not vec_a or not vec_b or len(vec_a) != len(vec_b):
        return 0.0
    dot = sum(float(a) * float(b) for a, b in zip(vec_a, vec_b, strict=False))
    norm_a = math.sqrt(sum(float(a) * float(a) for a in vec_a))
    norm_b = math.sqrt(sum(float(b) * float(b) for b in vec_b))
    if norm_a == 0.0 or norm_b == 0.0:
        return 0.0
    return dot / (norm_a * norm_b)


def _freshness_decay(published_at: datetime, now: datetime, half_life_hours: float = 168.0) -> float:
    age_hours = max(0.0, (now - published_at).total_seconds() / 3600.0)
    return math.exp(-math.log(2.0) * age_hours / half_life_hours)


def _default_posthog_capture(
    event_name: str,
    properties: dict[str, Any],
    distinct_id: str = "discovery-reranker",
) -> None:
    """Emit structured PostHog telemetry when POSTHOG_PROJECT_TOKEN is configured."""
    token = _read_config("POSTHOG_PROJECT_TOKEN")
    if not token:
        return
    try:
        import posthog

        if not getattr(posthog, "project_api_key", None):
            posthog.project_api_key = token
            posthog.host = _read_config("POSTHOG_HOST", default="https://us.i.posthog.com")
        posthog.capture(
            distinct_id=distinct_id,
            event=event_name,
            properties=properties,
        )
    except Exception as exc:
        logger.debug("PostHog telemetry skipped (%s): %s", event_name, exc)


def apply_publisher_diversity_cap(
    candidates: Sequence[tuple[CatalogItem, dict[str, Any]]],
    *,
    limit: int | None = None,
    max_per_publisher: int = DEFAULT_MAX_PER_PUBLISHER,
) -> list[tuple[CatalogItem, dict[str, Any]]]:
    """Enforce max N items per publisher (`source_domain`) while preserving relative rank."""
    if max_per_publisher <= 0:
        return list(candidates[:limit]) if limit is not None else list(candidates)

    publisher_counts: dict[str, int] = {}
    selected: list[tuple[CatalogItem, dict[str, Any]]] = []
    seen_ids: set[Any] = set()

    for item, reason in candidates:
        if item.id in seen_ids:
            continue
        domain = (item.source_domain or "").strip().lower()
        if domain and publisher_counts.get(domain, 0) >= max_per_publisher:
            continue
        seen_ids.add(item.id)
        if domain:
            publisher_counts[domain] = publisher_counts.get(domain, 0) + 1
        selected.append((item, reason))
        if limit is not None and len(selected) >= limit:
            break
    return selected


@dataclass(frozen=True)
class RerankCandidate:
    item: CatalogItem
    reason: dict[str, Any]
    stage1_score: float = 0.0


@dataclass(frozen=True)
class RerankResult:
    candidates: list[tuple[CatalogItem, dict[str, Any]]]
    used_api: bool
    fallback_reason: str | None = None
    scores: dict[str, float] = field(default_factory=dict)
    latency_ms: float = 0.0


class GoogleRankingAPIClient:
    """Stage-2 semantic reranker backed by Google Discovery Engine Ranking API.

    Calls:
      POST https://discoveryengine.googleapis.com/v1/projects/{project}/locations/global/
           rankingConfigs/default_ranking_config:rank

    Guarantees:
      - Strict 3.5s default timeout.
      - Structured PostHog telemetry (`ranking_api_rerank_completed` / `ranking_api_fallback`).
      - Deterministic fallback (cosine similarity + freshness decay + publisher diversity cap)
        whenever credentials are unconfigured or the API fails/times out.
      - Zero hardcoded secrets.
    """

    def __init__(
        self,
        *,
        project_id: str | None = None,
        location: str | None = None,
        ranking_config: str | None = None,
        model: str | None = None,
        access_token: str | None = None,
        api_key: str | None = None,
        timeout_seconds: float = DEFAULT_RANKING_TIMEOUT_SECONDS,
        http_client: httpx.Client | None = None,
        telemetry_fn: Callable[[str, dict[str, Any], str], None] | None = None,
        allow_in_tests: bool = False,
    ) -> None:
        self.project_id = (
            project_id.strip()
            if project_id is not None
            else (
                _read_config("GOOGLE_RANKING_PROJECT_ID")
                or _read_config("GOOGLE_CLOUD_PROJECT")
                or _read_config("VERTEX_PROJECT_ID")
            )
        )
        self.location = (
            location.strip()
            if location is not None
            else (_read_config("GOOGLE_RANKING_LOCATION") or DEFAULT_RANKING_LOCATION)
        )
        self.ranking_config = (
            ranking_config.strip()
            if ranking_config is not None
            else (_read_config("GOOGLE_RANKING_CONFIG") or DEFAULT_RANKING_CONFIG)
        )
        self.model = (
            model.strip()
            if model is not None
            else (_read_config("GOOGLE_RANKING_MODEL") or DEFAULT_RANKING_MODEL)
        )
        self.access_token = (
            access_token.strip()
            if access_token is not None
            else (
                _read_config("GOOGLE_RANKING_ACCESS_TOKEN")
                or _read_config("GOOGLE_CLOUD_ACCESS_TOKEN")
            )
        )
        self.api_key = (
            api_key.strip()
            if api_key is not None
            else _read_config("GOOGLE_RANKING_API_KEY")
        )
        self.timeout_seconds = float(timeout_seconds)
        self._http_client = http_client
        self._telemetry_fn = telemetry_fn or _default_posthog_capture
        self.allow_in_tests = allow_in_tests

    @property
    def endpoint_url(self) -> str:
        if not self.project_id:
            return ""
        return (
            f"https://discoveryengine.googleapis.com/v1/"
            f"projects/{self.project_id}/locations/{self.location}/"
            f"rankingConfigs/{self.ranking_config}:rank"
        )

    def has_credentials(self) -> bool:
        return bool(self.project_id and (self.access_token or self.api_key))

    def is_configured(self) -> bool:
        if not self.has_credentials():
            return False
        if (
            os.environ.get("PYTEST_CURRENT_TEST")
            and not self.allow_in_tests
            and self._http_client is None
        ):
            return False
        return True

    def _build_headers(self) -> dict[str, str]:
        headers: dict[str, str] = {"Content-Type": "application/json"}
        if self.access_token:
            headers["Authorization"] = f"Bearer {self.access_token}"
        if self.api_key:
            headers["x-goog-api-key"] = self.api_key
        return headers

    def _build_record(self, item: CatalogItem) -> dict[str, str]:
        topics_str = ", ".join(str(t) for t in (item.topics or []) if str(t).strip())
        content_parts = [item.summary.strip()] if item.summary else []
        if topics_str:
            content_parts.append(f"Topics: {topics_str}")
        if item.source_name:
            content_parts.append(f"Source: {item.source_name.strip()}")
        content = " | ".join(content_parts) or item.title
        return {
            "id": str(item.id),
            "title": (item.title or "")[:256],
            "content": content[:1024],
        }

    def _deterministic_fallback(
        self,
        candidates: Sequence[RerankCandidate],
        *,
        query_embedding: Sequence[float] | None,
        now: datetime,
        top_n: int | None,
        max_per_publisher: int,
    ) -> tuple[list[tuple[CatalogItem, dict[str, Any]]], dict[str, float]]:
        """Deterministic fallback combining Stage 1 / cosine similarity, freshness decay, and diversity cap."""
        scored: list[tuple[float, str, CatalogItem, dict[str, Any]]] = []
        scores: dict[str, float] = {}
        for cand in candidates:
            sim = _cosine_similarity(query_embedding, cand.item.embedding)
            freshness = _freshness_decay(cand.item.published_at, now)
            quality = float(cand.item.quality_score or 0.0)
            if cand.stage1_score > 0.0:
                total = (cand.stage1_score * 0.70) + (sim * 0.15) + (freshness * 0.10) + (quality * 0.05)
            else:
                total = (sim * 0.65) + (freshness * 0.20) + (quality * 0.15)
            scores[str(cand.item.id)] = round(total, 6)
            scored.append((total, str(cand.item.id), cand.item, cand.reason))

        scored.sort(key=lambda row: (-row[0], row[1]))
        ordered = [(item, reason) for _, _, item, reason in scored]
        capped = apply_publisher_diversity_cap(
            ordered,
            limit=top_n,
            max_per_publisher=max_per_publisher,
        )
        return capped, scores

    def _emit_fallback(
        self,
        *,
        section_key: str,
        reason: str,
        candidate_count: int,
        latency_ms: float,
        distinct_id: str,
    ) -> None:
        self._telemetry_fn(
            "ranking_api_fallback",
            {
                "section_key": section_key,
                "reason": reason,
                "candidate_count": candidate_count,
                "latency_ms": round(latency_ms, 2),
                "fallback_strategy": "cosine_freshness_diversity",
            },
            distinct_id,
        )

    def rerank(
        self,
        candidates: Sequence[RerankCandidate],
        *,
        query: str,
        section_key: str,
        query_embedding: Sequence[float] | None = None,
        top_n: int | None = None,
        max_per_publisher: int = DEFAULT_MAX_PER_PUBLISHER,
        now: datetime | None = None,
        distinct_id: str = "discovery-reranker",
    ) -> RerankResult:
        """Rerank Stage-1 candidates via Google Discovery Engine Ranking API with automatic fallback."""
        ts = now or timezone.now()
        if not candidates:
            return RerankResult(candidates=[], used_api=False, fallback_reason="empty_candidates")

        bounded_candidates = list(candidates[:MAX_RANKING_RECORDS])
        clean_query = (query or "").strip()
        start = time.monotonic()

        if not self.is_configured() or not clean_query:
            reason = "unconfigured" if not self.is_configured() else "empty_query"
            fallback_items, fallback_scores = self._deterministic_fallback(
                bounded_candidates,
                query_embedding=query_embedding,
                now=ts,
                top_n=top_n,
                max_per_publisher=max_per_publisher,
            )
            latency_ms = (time.monotonic() - start) * 1000.0
            self._emit_fallback(
                section_key=section_key,
                reason=reason,
                candidate_count=len(bounded_candidates),
                latency_ms=latency_ms,
                distinct_id=distinct_id,
            )
            return RerankResult(
                candidates=fallback_items,
                used_api=False,
                fallback_reason=reason,
                scores=fallback_scores,
                latency_ms=latency_ms,
            )

        payload: dict[str, Any] = {
            "model": self.model,
            "query": clean_query[:1024],
            "records": [self._build_record(c.item) for c in bounded_candidates],
            "topN": len(bounded_candidates),
            "ignoreRecordDetailsInResponse": True,
        }

        client = self._http_client
        owns_client = client is None
        if client is None:
            client = httpx.Client(timeout=self.timeout_seconds)

        fallback_reason: str | None = None
        response_data: dict[str, Any] | None = None
        try:
            resp = client.post(
                self.endpoint_url,
                headers=self._build_headers(),
                json=payload,
                timeout=self.timeout_seconds,
            )
            if resp.status_code != 200:
                fallback_reason = f"http_{resp.status_code}"
                logger.warning(
                    "Google Ranking API non-200 response: status=%d section=%s",
                    resp.status_code,
                    section_key,
                )
            else:
                parsed = resp.json()
                if isinstance(parsed, dict) and isinstance(parsed.get("records"), list):
                    response_data = parsed
                else:
                    fallback_reason = "invalid_response_schema"
        except httpx.TimeoutException:
            fallback_reason = "timeout"
            logger.warning(
                "Google Ranking API timed out after %.2fs (section=%s)",
                self.timeout_seconds,
                section_key,
            )
        except (httpx.TransportError, ValueError) as exc:
            fallback_reason = "transport_error"
            logger.warning("Google Ranking API error (section=%s): %s", section_key, exc)
        finally:
            if owns_client:
                client.close()

        latency_ms = (time.monotonic() - start) * 1000.0

        if response_data is None:
            fallback_items, fallback_scores = self._deterministic_fallback(
                bounded_candidates,
                query_embedding=query_embedding,
                now=ts,
                top_n=top_n,
                max_per_publisher=max_per_publisher,
            )
            self._emit_fallback(
                section_key=section_key,
                reason=fallback_reason or "unknown_error",
                candidate_count=len(bounded_candidates),
                latency_ms=latency_ms,
                distinct_id=distinct_id,
            )
            return RerankResult(
                candidates=fallback_items,
                used_api=False,
                fallback_reason=fallback_reason or "unknown_error",
                scores=fallback_scores,
                latency_ms=latency_ms,
            )

        by_id = {str(c.item.id): c for c in bounded_candidates}
        api_scores: dict[str, float] = {}
        ordered_candidates: list[tuple[CatalogItem, dict[str, Any]]] = []
        seen_ids: set[str] = set()

        for rec in response_data["records"]:
            if not isinstance(rec, dict):
                continue
            rec_id = str(rec.get("id") or "")
            cand = by_id.get(rec_id)
            if cand is None or rec_id in seen_ids:
                continue
            seen_ids.add(rec_id)
            try:
                score = float(rec.get("score", 0.0))
            except (TypeError, ValueError):
                score = 0.0
            api_scores[rec_id] = round(score, 6)
            ordered_candidates.append((cand.item, cand.reason))

        # Preserve any candidates omitted by API at the tail in their Stage 1 order
        for cand in bounded_candidates:
            cid = str(cand.item.id)
            if cid not in seen_ids:
                api_scores.setdefault(cid, 0.0)
                ordered_candidates.append((cand.item, cand.reason))

        capped = apply_publisher_diversity_cap(
            ordered_candidates,
            limit=top_n,
            max_per_publisher=max_per_publisher,
        )

        self._telemetry_fn(
            "ranking_api_rerank_completed",
            {
                "section_key": section_key,
                "model": self.model,
                "provider": "google_discovery_engine",
                "candidate_count": len(bounded_candidates),
                "returned_count": len(capped),
                "latency_ms": round(latency_ms, 2),
            },
            distinct_id,
        )

        return RerankResult(
            candidates=capped,
            used_api=True,
            fallback_reason=None,
            scores=api_scores,
            latency_ms=latency_ms,
        )
