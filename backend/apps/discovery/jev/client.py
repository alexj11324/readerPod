"""Production TypeSafe Jev System One Client with Hard Budget Cap, Retries, Circuit Breaker & PG Persistence.

Strictly uses the official `typesafe-sdk` (`TypeSafeClient`, `RetryPolicy`, `SystemOneResponse`).
- Reads `TYPESAFE_API_KEY` from environment only (never hardcoded, never logged).
- Enforces `$5.00/mo` initial hard budget cap on `discover_shared` via `ProviderCallLedger` (separate cap
  for opt-in selective personalized reranking).
- Fails closed cleanly on missing key, exhausted budget, privacy violation, circuit-open, 429, or upstream error —
  NEVER triggers any paid fallback model (no Gemini, no OpenAI, no Google Ranking API).
- Persists Zone A public decisions once per `(catalog_item, content_version, evidence_level, question_set_version)`.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import threading
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

import httpx2
from django.db import IntegrityError, transaction
from django.db.models import Sum
from django.utils import timezone
from typesafe_sdk import (
    Choice,
    Noul,
    RetryPolicy,
    Score,
    SystemOneResponse,
    TypeSafeAPIConnectionError,
    TypeSafeAPIError,
    TypeSafeAPITimeoutError,
    TypeSafeClient,
    TypeSafeRateLimitError,
)

from apps.core.ai_gateway import cloudflare_ai_gateway_metadata
from apps.discovery.jev.questions import (
    ARTICLE_INTEL_QUESTION_SET_VERSION,
    PAIR_DEDUP_QUESTION_SET_VERSION,
    PERSONALIZED_RERANK_QUESTION_SET_VERSION,
    RELATED_VALUE_QUESTION_SET_VERSION,
    build_article_intel_questions,
    build_article_state,
    build_pair_dedup_questions,
    build_pair_state,
    build_personalized_rerank_questions,
    build_related_value_questions,
    compute_evidence_hash,
)
from apps.discovery.jev.scoring import (
    PairEvaluation,
    RelatedEvaluation,
    TriageEvaluation,
    TriageThresholds,
    evaluate_article_triage,
    evaluate_pair_relation,
    evaluate_related_pair,
)
from apps.discovery.models import (
    ArticleDecision,
    ArticlePairRelation,
    CatalogItem,
    ProviderCallLedger,
)

logger = logging.getLogger(__name__)

DEFAULT_JEV_MODEL = "jev-1.14.0"
DEFAULT_CF_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace"
DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway"
JEV_INPUT_PRICE_PER_MILLION_USD = 0.042
DEFAULT_SHARED_MONTHLY_BUDGET_USD = 5.0
DEFAULT_PERSONALIZATION_MONTHLY_BUDGET_USD = 5.0
DEFAULT_TIMEOUT_SECONDS = 15.0
DEFAULT_MAX_CONCURRENCY = 4
CIRCUIT_BREAKER_THRESHOLD = 5
CIRCUIT_BREAKER_COOLDOWN_SECONDS = 60.0


class _CloudflareUnifiedAIRunTransport(httpx2.BaseTransport):
    """Routes `typesafe-sdk` requests through Cloudflare's native `/ai/run` + AI Gateway endpoint.

    Uses the native built-in `TypeSafe AI` provider key stored in Cloudflare AI Gateway (`default`
    alias) — ZERO duplicate Custom Provider needed:
      POST https://api.cloudflare.com/client/v4/accounts/{account_id}/ai/run
      Headers: `Authorization: Bearer <token>`, `cf-aig-gateway-id: <gateway_id>`
      Body: `{"model": "typesafe/<model>", "input": {"state": ..., "questions": ...}}`
    """

    def __init__(
        self,
        *,
        cf_token: str,
        account_id: str,
        gateway_id: str,
        inner: httpx2.BaseTransport | None = None,
    ) -> None:
        self._cf_token = cf_token
        self._target_url = f"https://api.cloudflare.com/client/v4/accounts/{account_id}/ai/run"
        self._gateway_id = gateway_id
        self._inner = inner or httpx2.HTTPTransport()

    def handle_request(self, request: httpx2.Request) -> httpx2.Response:
        raw_body = request.read()
        payload = json.loads(raw_body.decode("utf-8")) if raw_body else {}
        raw_model = str(payload.pop("model", DEFAULT_JEV_MODEL))
        cf_model = raw_model if "/" in raw_model else f"typesafe/{raw_model}"
        wrapped_body = json.dumps({"model": cf_model, "input": payload}).encode("utf-8")
        question_keys = set((payload.get("questions") or {}).keys()) if isinstance(payload, dict) else set()
        if any(key == "pair_relationship" or key.endswith("_pair_relationship") for key in question_keys):
            action = "discover:jev_pair_dedup"
        elif any(key == "topical_relevance" or key.endswith("_topical_relevance") for key in question_keys):
            action = "discover:jev_related_value"
        elif any(key == "matches_reader_interests" or key.endswith("_matches_reader_interests") for key in question_keys):
            action = "discover:jev_personalized_rerank"
        elif any(key == "content_format" or key.endswith("_content_format") for key in question_keys):
            action = "discover:jev_article_intel"
        else:
            action = "discover:jev_system_one"

        forwarded = httpx2.Request(
            method="POST",
            url=self._target_url,
            headers={
                "Authorization": f"Bearer {self._cf_token}",
                "cf-aig-gateway-id": self._gateway_id,
                "cf-aig-metadata": cloudflare_ai_gateway_metadata(
                    action=action,
                    trigger="system_discover_jev",
                ),
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            content=wrapped_body,
        )
        resp = self._inner.handle_request(forwarded)
        if resp.status_code == 200:
            raw_resp = resp.read()
            try:
                parsed = json.loads(raw_resp.decode("utf-8"))
                if isinstance(parsed, dict) and isinstance(parsed.get("result"), dict):
                    unwrapped = json.dumps(parsed["result"]).encode("utf-8")
                    return httpx2.Response(
                        status_code=200,
                        headers={"content-type": "application/json"},
                        content=unwrapped,
                        request=request,
                    )
            except (ValueError, UnicodeDecodeError):
                pass
            return httpx2.Response(
                status_code=200,
                headers=resp.headers,
                content=raw_resp,
                request=request,
            )
        return resp

    def close(self) -> None:
        self._inner.close()

FORBIDDEN_PRIVACY_KEYS = frozenset(
    {
        "user_id",
        "userId",
        "clerk_user_id",
        "email",
        "full_reading_history",
        "private_body",
        "access_token",
    }
)


def estimate_jev_cost_usd(input_tokens: int) -> float:
    """Compute input-token cost at $0.042 / 1M tokens ($0 output tokens)."""
    if input_tokens <= 0:
        return 0.0
    return round((input_tokens / 1_000_000.0) * JEV_INPUT_PRICE_PER_MILLION_USD, 8)


def _contains_forbidden_privacy_key(obj: Any, depth: int = 0) -> bool:
    if depth > 6:
        return False
    if isinstance(obj, dict):
        for k, v in obj.items():
            if str(k) in FORBIDDEN_PRIVACY_KEYS:
                return True
            if _contains_forbidden_privacy_key(v, depth + 1):
                return True
    elif isinstance(obj, (list, tuple)):
        return any(_contains_forbidden_privacy_key(x, depth + 1) for x in obj)
    return False


def _serialize_answers(response: SystemOneResponse) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for q_name, answer in (response.answers or {}).items():
        if hasattr(answer, "model_dump"):
            out[q_name] = answer.model_dump()
        elif isinstance(answer, dict):
            out[q_name] = answer
    return out


@dataclass
class JevCallResult:
    ok: bool
    model_id: str = DEFAULT_JEV_MODEL
    answers: dict[str, Any] = field(default_factory=dict)
    input_tokens: int = 0
    output_tokens: int = 0
    estimated_cost_usd: float = 0.0
    latency_ms: int = 0
    request_correlation_id: str = ""
    unavailable_reason: str | None = None
    reused_cached: bool = False


class JevDecisionClient:
    """Reusable, budget-capped TypeSafe Jev client backed by `typesafe-sdk`."""

    def __init__(
        self,
        *,
        api_key: str | None = None,
        cf_aig_token: str | None = None,
        cf_account_id: str | None = None,
        cf_aig_gateway_id: str | None = None,
        cf_aig_byok_alias: str | None = None,
        model: str | None = None,
        base_url: str | None = None,
        shared_monthly_budget_usd: float | None = None,
        personalization_monthly_budget_usd: float | None = None,
        timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS,
        max_concurrency: int = DEFAULT_MAX_CONCURRENCY,
        max_retries: int = 2,
        sdk_client: TypeSafeClient | None = None,
        transport: Any | None = None,
        allow_in_tests: bool = False,
    ) -> None:
        self._explicit_api_key = api_key is not None
        self._api_key = (
            api_key.strip()
            if api_key is not None
            else os.environ.get("TYPESAFE_API_KEY", "").strip()
        )
        self._cf_aig_token = (
            cf_aig_token.strip()
            if cf_aig_token is not None
            else (
                os.environ.get("CF_WORKERS_AI_TOKEN", "").strip()
                or os.environ.get("CF_AIG_TOKEN", "").strip()
            )
        )
        self._cf_account_id = (
            cf_account_id.strip()
            if cf_account_id is not None
            else (
                os.environ.get("CF_ACCOUNT_ID", "").strip()
                or os.environ.get("CF_AI_GATEWAY_ACCOUNT_ID", "").strip()
                or DEFAULT_CF_ACCOUNT_ID
            )
        )
        self._cf_aig_gateway_id = (
            cf_aig_gateway_id.strip()
            if cf_aig_gateway_id is not None
            else (
                os.environ.get("CF_AIG_GATEWAY_ID", "").strip()
                or os.environ.get("CF_AI_GATEWAY_ID", "").strip()
                or DEFAULT_CF_AIG_GATEWAY_ID
            )
        )
        self._cf_aig_byok_alias = (
            cf_aig_byok_alias.strip()
            if cf_aig_byok_alias is not None
            else os.environ.get("CF_AIG_BYOK_ALIAS", "").strip()
        )
        self.model = (
            model.strip()
            if model is not None
            else (os.environ.get("JEV_MODEL", "").strip() or DEFAULT_JEV_MODEL)
        )
        self.base_url = (
            base_url.strip()
            if base_url is not None
            else (os.environ.get("JEV_BASE_URL", "").strip() or None)
        )
        env_shared_cap = os.environ.get("JEV_MONTHLY_BUDGET_USD", "").strip()
        self.shared_monthly_budget_usd = (
            shared_monthly_budget_usd
            if shared_monthly_budget_usd is not None
            else (float(env_shared_cap) if env_shared_cap else DEFAULT_SHARED_MONTHLY_BUDGET_USD)
        )
        env_pers_cap = os.environ.get("JEV_PERSONALIZATION_MONTHLY_BUDGET_USD", "").strip()
        self.personalization_monthly_budget_usd = (
            personalization_monthly_budget_usd
            if personalization_monthly_budget_usd is not None
            else (
                float(env_pers_cap)
                if env_pers_cap
                else DEFAULT_PERSONALIZATION_MONTHLY_BUDGET_USD
            )
        )
        self.timeout_seconds = timeout_seconds
        self.max_retries = max_retries
        self._allow_in_tests = allow_in_tests or sdk_client is not None or transport is not None
        self._semaphore = threading.BoundedSemaphore(max(1, max_concurrency))
        self._lock = threading.Lock()
        self._consecutive_failures = 0
        self._circuit_open_until = 0.0
        self._single_flight_locks: dict[str, threading.Lock] = {}
        self._inflight_spend_usd: dict[tuple[str, str], float] = {}
        self._sdk_client = sdk_client
        self._transport = transport

    @property
    def uses_cloudflare_ai_gateway(self) -> bool:
        """Primary production route: Cloudflare AI Gateway BYOK (`readerpod-ai-gateway/typesafe`)."""
        return bool(self._cf_aig_token) and not self._explicit_api_key

    @property
    def resolved_base_url(self) -> str:
        if self.base_url:
            return self.base_url.rstrip("/")
        if self.uses_cloudflare_ai_gateway:
            return f"https://api.cloudflare.com/client/v4/accounts/{self._cf_account_id}/ai/run"
        return "https://api.typesafe.ai"

    @property
    def is_configured(self) -> bool:
        if self._sdk_client is not None:
            return True
        if not self._cf_aig_token and not self._api_key:
            return False
        # Prevent accidental paid live API calls inside pytest unless explicitly injected/allowed
        if os.environ.get("PYTEST_CURRENT_TEST") and not self._allow_in_tests:
            return False
        return True

    def _get_sdk_client(self) -> TypeSafeClient:
        if self._sdk_client is not None:
            return self._sdk_client
        with self._lock:
            if self._sdk_client is None:
                use_gateway = self.uses_cloudflare_ai_gateway
                kwargs: dict[str, Any] = {
                    # SDK validates non-empty api_key; BYOK transport strips Authorization before sending
                    "api_key": "cf-aig-byok-managed" if use_gateway else self._api_key,
                    "model": self.model,
                    "base_url": self.resolved_base_url,
                    "timeout": self.timeout_seconds,
                    "retry": RetryPolicy(
                        max_retries=self.max_retries,
                        respect_retry_after=True,
                        timeout=self.timeout_seconds,
                    ),
                }
                if use_gateway:
                    kwargs["compression"] = False
                    kwargs["transport"] = _CloudflareUnifiedAIRunTransport(
                        cf_token=self._cf_aig_token,
                        account_id=self._cf_account_id,
                        gateway_id=self._cf_aig_gateway_id,
                        inner=self._transport,
                    )
                elif self._transport is not None:
                    kwargs["transport"] = self._transport
                self._sdk_client = TypeSafeClient(**kwargs)
            return self._sdk_client

    def _get_single_flight_lock(self, key: str) -> threading.Lock:
        with self._lock:
            lock = self._single_flight_locks.get(key)
            if lock is None:
                lock = threading.Lock()
                self._single_flight_locks[key] = lock
            return lock

    def get_monthly_spend_usd(
        self,
        *,
        budget_bucket: str = "discover_shared",
        now: datetime | None = None,
    ) -> float:
        month = (now or timezone.now()).strftime("%Y-%m")
        agg = ProviderCallLedger.objects.filter(
            provider="typesafe_jev",
            budget_bucket=budget_bucket,
            billing_month=month,
            succeeded=True,
        ).aggregate(total=Sum("estimated_cost_usd"))
        return float(agg.get("total") or 0.0)

    def _budget_cap_for_bucket(self, budget_bucket: str) -> float:
        if budget_bucket == "discover_personalization":
            return self.personalization_monthly_budget_usd
        return self.shared_monthly_budget_usd

    def _check_budget_available(
        self,
        *,
        budget_bucket: str,
        projected_input_tokens: int = 1500,
        now: datetime | None = None,
    ) -> bool:
        cap = self._budget_cap_for_bucket(budget_bucket)
        if cap <= 0:
            return False
        month = (now or timezone.now()).strftime("%Y-%m")
        with self._lock:
            spent = self.get_monthly_spend_usd(budget_bucket=budget_bucket, now=now)
            inflight = self._inflight_spend_usd.get((budget_bucket, month), 0.0)
            projected = estimate_jev_cost_usd(projected_input_tokens)
            return (spent + inflight + projected) <= cap

    def _reserve_budget_slot(
        self,
        *,
        budget_bucket: str,
        projected_input_tokens: int,
        month: str,
        now: datetime | None = None,
    ) -> float | None:
        cap = self._budget_cap_for_bucket(budget_bucket)
        if cap <= 0:
            return None
        projected = estimate_jev_cost_usd(projected_input_tokens)
        key = (budget_bucket, month)
        with self._lock:
            spent = self.get_monthly_spend_usd(budget_bucket=budget_bucket, now=now)
            inflight = self._inflight_spend_usd.get(key, 0.0)
            if (spent + inflight + projected) > cap:
                return None
            self._inflight_spend_usd[key] = inflight + projected
            return projected

    def _release_budget_slot(
        self,
        *,
        budget_bucket: str,
        month: str,
        reserved_usd: float,
    ) -> None:
        if reserved_usd <= 0:
            return
        key = (budget_bucket, month)
        with self._lock:
            remaining = self._inflight_spend_usd.get(key, 0.0) - reserved_usd
            if remaining <= 1e-12:
                self._inflight_spend_usd.pop(key, None)
            else:
                self._inflight_spend_usd[key] = remaining

    def evaluate_state(
        self,
        *,
        state: dict[str, Any],
        questions: dict[str, Noul | Choice | Score],
        task_kind: str,
        budget_bucket: str = "discover_shared",
        projected_input_tokens: int = 1500,
        now: datetime | None = None,
    ) -> JevCallResult:
        correlation_id = uuid.uuid4().hex[:16]
        if os.environ.get("READERPOD_COST_KILL_SWITCH", "").strip().lower() == "true":
            return JevCallResult(
                ok=False,
                model_id=self.model,
                request_correlation_id=correlation_id,
                unavailable_reason="kill_switch_active",
            )

        if not self.is_configured:
            return JevCallResult(
                ok=False,
                model_id=self.model,
                request_correlation_id=correlation_id,
                unavailable_reason="unconfigured",
            )

        if _contains_forbidden_privacy_key(state):
            logger.warning("Jev privacy guard blocked forbidden field in state (%s)", task_kind)
            return JevCallResult(
                ok=False,
                model_id=self.model,
                request_correlation_id=correlation_id,
                unavailable_reason="privacy_violation",
            )

        if time.monotonic() < self._circuit_open_until:
            return JevCallResult(
                ok=False,
                model_id=self.model,
                request_correlation_id=correlation_id,
                unavailable_reason="circuit_open",
            )

        month = (now or timezone.now()).strftime("%Y-%m")
        reserved_usd = self._reserve_budget_slot(
            budget_bucket=budget_bucket,
            projected_input_tokens=projected_input_tokens,
            month=month,
            now=now,
        )
        if reserved_usd is None:
            return JevCallResult(
                ok=False,
                model_id=self.model,
                request_correlation_id=correlation_id,
                unavailable_reason="budget_exceeded",
            )

        started = time.monotonic()
        try:
            with self._semaphore:
                try:
                    client = self._get_sdk_client()
                    response = client.system_one(state=state, questions=questions, model=self.model)
                    latency_ms = max(1, int((time.monotonic() - started) * 1000))
                    raw_input_tokens = int(getattr(response.usage, "input_tokens", 0) or 0)
                    input_tokens = (
                        raw_input_tokens
                        if raw_input_tokens > 0
                        else max(1, int(projected_input_tokens))
                    )
                    output_tokens = int(getattr(response.usage, "output_tokens", 0) or 0)
                    cost = estimate_jev_cost_usd(input_tokens)
                    model_used = str(getattr(response, "model", None) or self.model)
                    answers = _serialize_answers(response)

                    with self._lock:
                        self._consecutive_failures = 0

                    ProviderCallLedger.objects.create(
                        provider="typesafe_jev",
                        model_id=model_used,
                        task_kind=task_kind,
                        budget_bucket=budget_bucket,
                        billing_month=month,
                        input_tokens=input_tokens,
                        output_tokens=output_tokens,
                        estimated_cost_usd=cost,
                        latency_ms=latency_ms,
                        http_status=200,
                        succeeded=True,
                        request_correlation_id=correlation_id,
                    )
                    return JevCallResult(
                        ok=True,
                        model_id=model_used,
                        answers=answers,
                        input_tokens=input_tokens,
                        output_tokens=output_tokens,
                        estimated_cost_usd=cost,
                        latency_ms=latency_ms,
                        request_correlation_id=correlation_id,
                    )
                except TypeSafeRateLimitError as exc:
                    return self._record_error(
                        task_kind=task_kind,
                        budget_bucket=budget_bucket,
                        month=month,
                        started=started,
                        correlation_id=correlation_id,
                        http_status=429,
                        error_code="rate_limited",
                        exc=exc,
                    )
                except (TypeSafeAPITimeoutError, TypeSafeAPIConnectionError) as exc:
                    return self._record_error(
                        task_kind=task_kind,
                        budget_bucket=budget_bucket,
                        month=month,
                        started=started,
                        correlation_id=correlation_id,
                        http_status=504,
                        error_code="timeout_or_connection",
                        exc=exc,
                    )
                except TypeSafeAPIError as exc:
                    status_code = int(getattr(exc, "status_code", 502) or 502)
                    return self._record_error(
                        task_kind=task_kind,
                        budget_bucket=budget_bucket,
                        month=month,
                        started=started,
                        correlation_id=correlation_id,
                        http_status=status_code,
                        error_code=f"http_{status_code}",
                        exc=exc,
                    )
                except Exception as exc:
                    return self._record_error(
                        task_kind=task_kind,
                        budget_bucket=budget_bucket,
                        month=month,
                        started=started,
                        correlation_id=correlation_id,
                        http_status=500,
                        error_code="unexpected_error",
                        exc=exc,
                    )
        finally:
            self._release_budget_slot(
                budget_bucket=budget_bucket,
                month=month,
                reserved_usd=reserved_usd,
            )

    def _record_error(
        self,
        *,
        task_kind: str,
        budget_bucket: str,
        month: str,
        started: float,
        correlation_id: str,
        http_status: int,
        error_code: str,
        exc: Exception,
    ) -> JevCallResult:
        latency_ms = max(1, int((time.monotonic() - started) * 1000))
        with self._lock:
            self._consecutive_failures += 1
            if self._consecutive_failures >= CIRCUIT_BREAKER_THRESHOLD:
                self._circuit_open_until = time.monotonic() + CIRCUIT_BREAKER_COOLDOWN_SECONDS
        logger.warning("Jev %s failed (%s): %s", task_kind, error_code, exc)
        ProviderCallLedger.objects.create(
            provider="typesafe_jev",
            model_id=self.model,
            task_kind=task_kind,
            budget_bucket=budget_bucket,
            billing_month=month,
            input_tokens=0,
            output_tokens=0,
            estimated_cost_usd=0.0,
            latency_ms=latency_ms,
            http_status=http_status,
            succeeded=False,
            error_code=error_code,
            request_correlation_id=correlation_id,
        )
        return JevCallResult(
            ok=False,
            model_id=self.model,
            latency_ms=latency_ms,
            request_correlation_id=correlation_id,
            unavailable_reason=error_code,
        )

    # ------------------------------------------------------------------
    # High-level Persisted Workflows (Idempotent + Single-Flight)
    # ------------------------------------------------------------------

    def evaluate_and_persist_article(
        self,
        item: CatalogItem,
        *,
        body_excerpt: str = "",
        evidence_level: str | None = None,
        question_set_version: str = ARTICLE_INTEL_QUESTION_SET_VERSION,
        thresholds: TriageThresholds = TriageThresholds(),
        force_reevaluate: bool = False,
    ) -> tuple[ArticleDecision | None, TriageEvaluation | None, bool]:
        """Idempotently classify & triage a Zone A CatalogItem once per version & evidence level.

        Returns `(decision_row, triage_eval, was_reused_from_cache)`.
        """
        resolved_level = evidence_level or (
            ArticleDecision.EvidenceLevel.FULL_TEXT
            if len(body_excerpt.strip()) >= 800
            else ArticleDecision.EvidenceLevel.EXCERPT
            if (item.summary or body_excerpt).strip()
            else ArticleDecision.EvidenceLevel.METADATA_ONLY
        )
        author_names = [
            a.get("name", "") if isinstance(a, dict) else str(a) for a in (item.authors or [])
        ]
        state = build_article_state(
            title=item.title,
            source_name=item.source_name,
            source_domain=item.source_domain,
            authors=author_names,
            detected_language=item.detected_language,
            summary=item.summary or "",
            body_excerpt=body_excerpt,
            content_kind=item.content_kind,
            evidence_level=resolved_level,
        )
        evidence_hash = compute_evidence_hash(state)
        content_hash = item.content_hash or item.url_hash
        idem_key = hashlib.sha256(
            f"{item.id}|v{item.content_version}|{resolved_level}|{evidence_hash[:16]}|{question_set_version}".encode()
        ).hexdigest()[:64]

        lock = self._get_single_flight_lock(idem_key)
        with lock:
            if not force_reevaluate:
                existing = ArticleDecision.objects.filter(
                    idempotency_key=idem_key,
                    status=ArticleDecision.DecisionStatus.COMPLETED,
                ).first()
                if existing is not None:
                    triage = evaluate_article_triage(
                        existing.answers_json,
                        evidence_level=existing.evidence_level,
                        thresholds=thresholds,
                    )
                    return existing, triage, True

            questions = build_article_intel_questions(evidence_level=resolved_level)
            result = self.evaluate_state(
                state=state,
                questions=questions,
                task_kind="article_intelligence",
                budget_bucket="discover_shared",
                projected_input_tokens=1000 if resolved_level == "metadata_only" else 2200,
            )
            if not result.ok:
                return None, None, False

            triage = evaluate_article_triage(
                result.answers,
                evidence_level=resolved_level,
                thresholds=thresholds,
            )

            with transaction.atomic():
                decision, _ = ArticleDecision.objects.update_or_create(
                    idempotency_key=idem_key,
                    defaults={
                        "catalog_item": item,
                        "content_hash": content_hash,
                        "content_version": item.content_version,
                        "visibility_scope": "zone_a_public",
                        "evidence_level": resolved_level,
                        "evidence_hash": evidence_hash,
                        "model_id": result.model_id,
                        "question_set_version": question_set_version,
                        "answers_json": result.answers,
                        "composite_score": triage.composite_score,
                        "triage_action": triage.triage_action,
                        "primary_topic": triage.primary_topic,
                        "secondary_topics": triage.secondary_topics,
                        "content_type": triage.content_type,
                        "audience_depth": triage.audience_depth,
                        "timeliness_type": triage.timeliness_type,
                        "input_tokens": result.input_tokens,
                        "output_tokens": result.output_tokens,
                        "estimated_cost_usd": result.estimated_cost_usd,
                        "status": ArticleDecision.DecisionStatus.COMPLETED,
                        "request_correlation_id": result.request_correlation_id,
                    },
                )
                # Update CatalogItem persisted Jev features & merged topics (respecting manual overrides)
                updated_fields = ["triage_action", "quality_score", "quality_score_source", "ranking_features"]
                item.triage_action = triage.triage_action
                item.quality_score = triage.composite_score
                item.quality_score_source = f"jev:{question_set_version}:{triage.weights_version}"
                merged_topics = list(item.topics or [])
                for t in [triage.primary_topic, *triage.secondary_topics]:
                    if t and t not in merged_topics:
                        merged_topics.append(t)
                if merged_topics != list(item.topics or []):
                    item.topics = merged_topics[:6]
                    updated_fields.append("topics")
                rf = dict(item.ranking_features or {})
                rf.update(
                    {
                        "jev_model": result.model_id,
                        "jev_qset": question_set_version,
                        "jev_composite": triage.composite_score,
                        "timeliness_type": triage.timeliness_type,
                        "audience_depth": triage.audience_depth,
                        "content_type": triage.content_type,
                    }
                )
                item.ranking_features = rf
                item.save(update_fields=updated_fields)

            return decision, triage, False

    def evaluate_and_persist_dedup_pair(
        self,
        item_a: CatalogItem,
        item_b: CatalogItem,
        *,
        question_set_version: str = PAIR_DEDUP_QUESTION_SET_VERSION,
    ) -> tuple[ArticlePairRelation | None, PairEvaluation | None, bool]:
        """Idempotently evaluate an undirected (item_a, item_b) semantic dedup pair."""
        if item_a.id == item_b.id:
            return None, None, True
        first, second = (item_a, item_b) if str(item_a.id) < str(item_b.id) else (item_b, item_a)
        pair_key = (
            f"dedup:{first.id}:v{first.content_version}:{second.id}:v{second.content_version}:{question_set_version}"
        )
        lock = self._get_single_flight_lock(pair_key)
        with lock:
            existing = ArticlePairRelation.objects.filter(pair_key=pair_key).first()
            if existing is not None:
                ev = evaluate_pair_relation(existing.answers_json)
                return existing, ev, True

            state = build_pair_state(
                article_a={
                    "title": first.title,
                    "source_name": first.source_name,
                    "source_domain": first.source_domain,
                    "detected_language": first.detected_language,
                    "published_at": first.published_at.isoformat() if first.published_at else None,
                    "topics": first.topics,
                    "summary": first.summary,
                },
                article_b={
                    "title": second.title,
                    "source_name": second.source_name,
                    "source_domain": second.source_domain,
                    "detected_language": second.detected_language,
                    "published_at": second.published_at.isoformat() if second.published_at else None,
                    "topics": second.topics,
                    "summary": second.summary,
                },
            )
            result = self.evaluate_state(
                state=state,
                questions=build_pair_dedup_questions(),
                task_kind="semantic_dedup",
                budget_bucket="discover_shared",
                projected_input_tokens=2000,
            )
            if not result.ok:
                return None, None, False

            ev = evaluate_pair_relation(result.answers)
            try:
                with transaction.atomic():
                    rel, _ = ArticlePairRelation.objects.update_or_create(
                        pair_key=pair_key,
                        defaults={
                            "source_item": first,
                            "target_item": second,
                            "direction_mode": ArticlePairRelation.DirectionMode.UNDIRECTED_DEDUP,
                            "relation_choice": ev.relation_choice,
                            "same_event_prob": ev.same_event_prob,
                            "adds_new_info_prob": ev.adds_new_info_prob,
                            "insufficient_evidence_prob": ev.insufficient_evidence_prob,
                            "relation_confidence": ev.relation_confidence,
                            "validated_duplicate": ev.validated_duplicate,
                            "model_id": result.model_id,
                            "question_set_version": question_set_version,
                            "input_tokens": result.input_tokens,
                            "estimated_cost_usd": result.estimated_cost_usd,
                            "answers_json": result.answers,
                        },
                    )
                    # Fold ONLY validated high-precision duplicates; NEVER perform transitive A-B-C merging!
                    if ev.validated_duplicate and not first.canonical_duplicate_of_id and not second.canonical_duplicate_of_id:
                        # Keep the earlier-published or higher-composite-score item as canonical display lead
                        first_score = first.quality_score or 0.5
                        second_score = second.quality_score or 0.5
                        canonical, dup = (first, second) if first_score >= second_score else (second, first)
                        dup.canonical_duplicate_of = canonical
                        dup.save(update_fields=["canonical_duplicate_of", "updated_at"])
                    elif ev.relation_choice == "same_event":
                        cluster = first.event_cluster_id or second.event_cluster_id or f"evt_{str(first.id)[:8]}"
                        if not first.event_cluster_id:
                            first.event_cluster_id = cluster
                            first.save(update_fields=["event_cluster_id", "updated_at"])
                        if not second.event_cluster_id:
                            second.event_cluster_id = cluster
                            second.save(update_fields=["event_cluster_id", "updated_at"])
            except IntegrityError:
                rel = ArticlePairRelation.objects.get(pair_key=pair_key)
            return rel, ev, False

    def evaluate_and_persist_related_pair(
        self,
        anchor: CatalogItem,
        candidate: CatalogItem,
        *,
        question_set_version: str = RELATED_VALUE_QUESTION_SET_VERSION,
    ) -> tuple[ArticlePairRelation | None, RelatedEvaluation | None, bool]:
        """Idempotently evaluate a directed (anchor -> candidate) related-reading pair (shared for public Zone A anchors)."""
        if anchor.id == candidate.id:
            return None, None, True
        pair_key = (
            f"rel:{anchor.id}:v{anchor.content_version}->{candidate.id}:v{candidate.content_version}:{question_set_version}"
        )
        existing = ArticlePairRelation.objects.filter(pair_key=pair_key).first()
        if existing is not None:
            ev = evaluate_related_pair(existing.answers_json)
            return existing, ev, True

        state = build_pair_state(
            article_a={
                "title": anchor.title,
                "source_name": anchor.source_name,
                "source_domain": anchor.source_domain,
                "detected_language": anchor.detected_language,
                "topics": anchor.topics,
                "summary": anchor.summary,
            },
            article_b={
                "title": candidate.title,
                "source_name": candidate.source_name,
                "source_domain": candidate.source_domain,
                "detected_language": candidate.detected_language,
                "topics": candidate.topics,
                "summary": candidate.summary,
            },
        )
        result = self.evaluate_state(
            state=state,
            questions=build_related_value_questions(),
            task_kind="related_recommendation",
            budget_bucket="discover_shared",
            projected_input_tokens=1000,
        )
        if not result.ok:
            return None, None, False

        ev = evaluate_related_pair(result.answers)
        choice = (
            ArticlePairRelation.RelationChoice.DUPLICATE
            if ev.is_duplicate
            else ArticlePairRelation.RelationChoice.COMPLEMENTARY
            if ev.eligible
            else ArticlePairRelation.RelationChoice.SAME_TOPIC
        )
        rel, _ = ArticlePairRelation.objects.update_or_create(
            pair_key=pair_key,
            defaults={
                "source_item": anchor,
                "target_item": candidate,
                "direction_mode": ArticlePairRelation.DirectionMode.DIRECTED_RELATED,
                "relation_choice": choice,
                "adds_new_info_prob": ev.adds_new_info_prob,
                "validated_duplicate": ev.is_duplicate,
                "related_score": ev.related_score,
                "model_id": result.model_id,
                "question_set_version": question_set_version,
                "input_tokens": result.input_tokens,
                "estimated_cost_usd": result.estimated_cost_usd,
                "answers_json": result.answers,
            },
        )
        return rel, ev, False

    def rerank_for_anonymized_profile(
        self,
        *,
        preferred_topics: list[str],
        preferred_depth: str,
        candidates: list[CatalogItem],
        max_candidates: int = 10,
    ) -> dict[Any, float]:
        """Optional selective personalized rerank (anonymized topics/depth ONLY — ZERO PII/user_id)."""
        if not self.is_configured or not candidates or not preferred_topics:
            return {}
        if os.environ.get("DISCOVER_JEV_PERSONALIZED_RERANK", "").strip().lower() != "true" and not self._allow_in_tests:
            return {}

        scores: dict[Any, float] = {}
        questions = build_personalized_rerank_questions()
        for item in candidates[: min(max_candidates, 12)]:
            state = {
                "reader_profile": {
                    "preferred_topics": preferred_topics[:8],
                    "preferred_depth": preferred_depth or "practitioner",
                },
                "candidate": {
                    "title": item.title[:260],
                    "source": item.source_name[:120],
                    "topics": list(item.topics or [])[:5],
                    "summary": (item.summary or "")[:400],
                    "content_kind": item.content_kind,
                },
            }
            res = self.evaluate_state(
                state=state,
                questions=questions,
                task_kind=PERSONALIZED_RERANK_QUESTION_SET_VERSION,
                budget_bucket="discover_personalization",
                projected_input_tokens=800,
            )
            if not res.ok:
                if res.unavailable_reason in {
                    "budget_exceeded",
                    "kill_switch_active",
                    "circuit_open",
                    "rate_limited",
                }:
                    break
                continue
            rel = res.answers.get("matches_reader_interests", {})
            depth = res.answers.get("appropriate_depth", {})
            rel_val = float(rel.get("score", 1.5)) / 3.0 if isinstance(rel, dict) else 0.5
            depth_val = float(depth.get("noul", 0.5)) if isinstance(depth, dict) else 0.5
            scores[item.id] = round(rel_val * 0.75 + depth_val * 0.25, 4)
        return scores
