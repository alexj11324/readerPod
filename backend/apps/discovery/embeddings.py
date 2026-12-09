from __future__ import annotations

import logging
import math
import os
import time
from collections.abc import Callable, Sequence
from datetime import datetime
from typing import Any

import httpx
from django.conf import settings
from django.db import connection
from django.db.models import QuerySet
from django.utils import timezone

from apps.core.ai_gateway import DEFAULT_VERTEX_PROJECT_ID
from apps.discovery.models import CatalogItem
from apps.library.models import CanonicalArticle

logger = logging.getLogger(__name__)

DEFAULT_EMBEDDING_MODEL = "text-embedding-004"
SUPPORTED_EMBEDDING_MODELS = frozenset({"text-embedding-004", "gemini-embedding-001"})
DEFAULT_EMBEDDING_LOCATION = "us-central1"
EMBEDDING_DIMENSIONS = 768
MAX_BATCH_SIZE = 32
DEFAULT_TIMEOUT_SECONDS = 15.0
DEFAULT_MAX_RETRIES = 3
DEFAULT_RETRY_BASE_SECONDS = 0.5
RETRYABLE_STATUS_CODES = frozenset({429, 500, 502, 503, 504})


class EmbeddingConfigurationError(RuntimeError):
    """Raised when Gemini embedding credentials are missing and strict mode is requested."""


def _read_config(env_key: str, setting_key: str | None = None, default: str = "") -> str:
    env_val = os.environ.get(env_key)
    if env_val is not None:
        return env_val.strip()
    attr_name = setting_key or env_key
    setting_val = getattr(settings, attr_name, "")
    if isinstance(setting_val, str) and setting_val.strip():
        return setting_val.strip()
    return default


def normalize_vector(values: Sequence[float], *, precision: int = 6) -> list[float]:
    """L2-normalize an embedding vector for cosine similarity & pgvector HNSW."""
    floats = [float(v) for v in values]
    if not floats:
        return []
    norm = math.sqrt(sum(v * v for v in floats))
    if norm <= 0.0 or not math.isfinite(norm):
        return [0.0 for _ in floats]
    return [round(v / norm, precision) for v in floats]


def format_pgvector_literal(values: Sequence[float]) -> str:
    """Serialize a float vector into PostgreSQL pgvector literal syntax `[v1,v2,...]`."""
    return "[" + ",".join(f"{float(v):.6f}" for v in values) + "]"


def build_catalog_embedding_text(item: CatalogItem, *, max_chars: int = 2000) -> str:
    """Build deterministic semantic text payload for a CatalogItem."""
    parts: list[str] = []
    if item.title:
        parts.append(item.title.strip())
    if item.summary:
        parts.append(item.summary.strip())
    topics = [str(t).strip() for t in (item.topics or []) if str(t).strip()]
    if topics:
        parts.append(f"Topics: {', '.join(topics)}")
    author_names: list[str] = []
    for entry in item.authors or []:
        if isinstance(entry, dict):
            name = str(entry.get("name") or "").strip()
        else:
            name = str(entry).strip()
        if name:
            author_names.append(name)
    if author_names:
        parts.append(f"Authors: {', '.join(author_names)}")
    if item.source_name:
        parts.append(f"Publication: {item.source_name.strip()}")
    text = "\n".join(parts).strip()
    return text[:max_chars]


class GeminiEmbeddingClient:
    """Client for Google Gemini Embeddings via Vertex AI / Cloudflare AI Gateway.

    Supports:
      1. Cloudflare AI Gateway BYOK -> Google Vertex AI `:predict`
      2. Direct Google Vertex AI `:predict` (OAuth2 bearer token)
      3. Cloudflare AI Gateway OpenAI-compatible `/compat/embeddings`

    Fail-closed when credentials are not configured (zero hardcoded secrets).
    """

    def __init__(
        self,
        *,
        model: str | None = None,
        output_dimensionality: int = EMBEDDING_DIMENSIONS,
        batch_size: int = MAX_BATCH_SIZE,
        account_id: str | None = None,
        gateway_id: str | None = None,
        cf_aig_token: str | None = None,
        byok_alias: str | None = None,
        compat_url: str | None = None,
        provider_api_key: str | None = None,
        vertex_project_id: str | None = None,
        vertex_location: str | None = None,
        vertex_access_token: str | None = None,
        timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS,
        max_retries: int = DEFAULT_MAX_RETRIES,
        retry_base_seconds: float = DEFAULT_RETRY_BASE_SECONDS,
        http_client: httpx.Client | None = None,
        sleep_fn: Callable[[float], None] = time.sleep,
        allow_in_tests: bool = False,
    ) -> None:
        self.model = (
            model.strip()
            if model is not None
            else (
                _read_config("GEMINI_EMBEDDING_MODEL")
                or _read_config("VERTEX_EMBEDDING_MODEL")
                or DEFAULT_EMBEDDING_MODEL
            )
        )
        self.output_dimensionality = max(1, int(output_dimensionality))
        self.batch_size = max(1, min(int(batch_size), MAX_BATCH_SIZE))
        self.account_id = (
            account_id.strip()
            if account_id is not None
            else (_read_config("CF_AI_GATEWAY_ACCOUNT_ID") or _read_config("CF_ACCOUNT_ID"))
        )
        self.gateway_id = (
            gateway_id.strip()
            if gateway_id is not None
            else (_read_config("CF_AI_GATEWAY_ID") or _read_config("CF_AIG_GATEWAY_ID"))
        )
        self.cf_aig_token = (
            cf_aig_token.strip()
            if cf_aig_token is not None
            else (_read_config("CF_AIG_TOKEN") or _read_config("CLOUDFLARE_AI_GATEWAY_TOKEN"))
        )
        self.byok_alias = (
            byok_alias.strip() if byok_alias is not None else _read_config("CF_AIG_BYOK_ALIAS")
        )
        self.compat_url = (
            compat_url.strip()
            if compat_url is not None
            else (
                _read_config("AI_GATEWAY_COMPAT_URL")
                or _read_config("CLOUDFLARE_AI_GATEWAY_COMPAT_URL")
            )
        )
        self.provider_api_key = (
            provider_api_key.strip()
            if provider_api_key is not None
            else _read_config("AI_PROVIDER_API_KEY")
        )
        self.vertex_project_id = (
            vertex_project_id.strip()
            if vertex_project_id is not None
            else (
                _read_config("VERTEX_PROJECT_ID")
                or _read_config("GOOGLE_CLOUD_PROJECT")
                or DEFAULT_VERTEX_PROJECT_ID
            )
        )
        self.vertex_location = (
            vertex_location.strip()
            if vertex_location is not None
            else (
                _read_config("VERTEX_EMBEDDING_LOCATION")
                or _read_config("VERTEX_LOCATION")
                or DEFAULT_EMBEDDING_LOCATION
            )
        )
        self.vertex_access_token = (
            vertex_access_token.strip()
            if vertex_access_token is not None
            else (
                _read_config("VERTEX_ACCESS_TOKEN")
                or _read_config("GOOGLE_CLOUD_ACCESS_TOKEN")
            )
        )
        self.timeout_seconds = timeout_seconds
        self.max_retries = max(0, int(max_retries))
        self.retry_base_seconds = max(0.0, float(retry_base_seconds))
        self._http_client = http_client
        self._sleep_fn = sleep_fn
        self.allow_in_tests = allow_in_tests

    @property
    def mode(self) -> str:
        """Resolve active transport mode or 'unconfigured'."""
        if self.account_id and self.gateway_id and self.cf_aig_token:
            return "cf_vertex"
        if self.vertex_access_token and self.vertex_project_id:
            return "direct_vertex"
        if self.compat_url and (self.cf_aig_token or self.provider_api_key):
            return "cf_compat"
        return "unconfigured"

    @property
    def endpoint_url(self) -> str:
        active_mode = self.mode
        if active_mode == "cf_vertex":
            return (
                f"https://gateway.ai.cloudflare.com/v1/"
                f"{self.account_id}/{self.gateway_id}/google-vertex-ai/v1/"
                f"projects/{self.vertex_project_id}/locations/{self.vertex_location}/"
                f"publishers/google/models/{self.model}:predict"
            )
        if active_mode == "direct_vertex":
            return (
                f"https://{self.vertex_location}-aiplatform.googleapis.com/v1/"
                f"projects/{self.vertex_project_id}/locations/{self.vertex_location}/"
                f"publishers/google/models/{self.model}:predict"
            )
        if active_mode == "cf_compat":
            base = self.compat_url.rstrip("/")
            if base.endswith("/embeddings"):
                return base
            return f"{base}/embeddings"
        return ""

    def is_configured(self) -> bool:
        if self.mode == "unconfigured":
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
        active_mode = self.mode
        if active_mode == "cf_vertex":
            headers["cf-aig-authorization"] = f"Bearer {self.cf_aig_token}"
            headers["cf-aig-byok-alias"] = self.byok_alias or "default"
        elif active_mode == "direct_vertex":
            headers["Authorization"] = f"Bearer {self.vertex_access_token}"
        elif active_mode == "cf_compat":
            if self.cf_aig_token:
                headers["cf-aig-authorization"] = f"Bearer {self.cf_aig_token}"
            if self.byok_alias:
                headers["cf-aig-byok-alias"] = self.byok_alias
            if self.provider_api_key:
                headers["Authorization"] = f"Bearer {self.provider_api_key}"
        return headers

    def _build_payload(self, batch: list[str], *, task_type: str) -> dict[str, Any]:
        if self.mode in {"cf_vertex", "direct_vertex"}:
            return {
                "instances": [
                    {"content": text, "task_type": task_type}
                    for text in batch
                ],
                "parameters": {
                    "outputDimensionality": self.output_dimensionality,
                    "autoTruncate": True,
                },
            }
        compat_model = self.model if "/" in self.model else f"google-ai-studio/{self.model}"
        return {
            "model": compat_model,
            "input": batch,
            "dimensions": self.output_dimensionality,
        }

    def _parse_response(self, data: dict[str, Any], expected_count: int) -> list[list[float]] | None:
        raw_vectors: list[list[float]] = []
        if "predictions" in data and isinstance(data["predictions"], list):
            for pred in data["predictions"]:
                if not isinstance(pred, dict):
                    return None
                emb_obj = pred.get("embeddings") or {}
                values = emb_obj.get("values") if isinstance(emb_obj, dict) else None
                if not isinstance(values, list) or not values:
                    return None
                raw_vectors.append(values)
        elif "data" in data and isinstance(data["data"], list):
            sorted_rows = sorted(
                data["data"],
                key=lambda row: int(row.get("index", 0)) if isinstance(row, dict) else 0,
            )
            for row in sorted_rows:
                if not isinstance(row, dict):
                    return None
                values = row.get("embedding")
                if not isinstance(values, list) or not values:
                    return None
                raw_vectors.append(values)
        else:
            return None

        if len(raw_vectors) != expected_count:
            logger.warning(
                "Gemini embedding batch size mismatch: expected=%d got=%d",
                expected_count,
                len(raw_vectors),
            )
            return None

        normalized: list[list[float]] = []
        for vec in raw_vectors:
            if len(vec) != self.output_dimensionality:
                logger.warning(
                    "Gemini embedding dimension mismatch: expected=%d got=%d",
                    self.output_dimensionality,
                    len(vec),
                )
                return None
            normalized.append(normalize_vector(vec))
        return normalized

    def _post_with_retries(
        self, url: str, headers: dict[str, str], payload: dict[str, Any]
    ) -> dict[str, Any] | None:
        client = self._http_client
        owns_client = client is None
        if client is None:
            client = httpx.Client(timeout=self.timeout_seconds)

        try:
            for attempt in range(self.max_retries + 1):
                try:
                    resp = client.post(
                        url,
                        headers=headers,
                        json=payload,
                        timeout=self.timeout_seconds,
                    )
                except (httpx.TimeoutException, httpx.TransportError) as exc:
                    if attempt < self.max_retries:
                        delay = self.retry_base_seconds * (2**attempt)
                        self._sleep_fn(delay)
                        continue
                    logger.warning("Gemini embedding transport error after retries: %s", exc)
                    return None

                if resp.status_code == 200:
                    try:
                        parsed = resp.json()
                        return parsed if isinstance(parsed, dict) else None
                    except ValueError as exc:
                        logger.warning("Gemini embedding invalid JSON response: %s", exc)
                        return None

                if resp.status_code in RETRYABLE_STATUS_CODES and attempt < self.max_retries:
                    retry_after = resp.headers.get("Retry-After")
                    delay = self.retry_base_seconds * (2**attempt)
                    if retry_after:
                        try:
                            delay = max(0.0, min(float(retry_after), 10.0))
                        except ValueError:
                            pass
                    self._sleep_fn(delay)
                    continue

                logger.warning(
                    "Gemini embedding request failed: status=%d attempt=%d",
                    resp.status_code,
                    attempt + 1,
                )
                return None
        finally:
            if owns_client:
                client.close()
        return None

    def embed_texts(
        self,
        texts: Sequence[str],
        *,
        task_type: str = "RETRIEVAL_DOCUMENT",
        raise_on_unconfigured: bool = False,
    ) -> list[list[float]] | None:
        """Embed a sequence of texts in batches of up to 32, returning L2-normalized 768-dim vectors.

        Returns:
            - `[]` for empty input.
            - `list[list[float]]` matching `len(texts)` on success.
            - `None` (fail-closed clean skip) when unconfigured or on unrecoverable API error.
        """
        if not texts:
            return []

        if not self.is_configured():
            if raise_on_unconfigured:
                raise EmbeddingConfigurationError(
                    "GeminiEmbeddingClient credentials are not configured."
                )
            return None

        cleaned_texts = [(t or "").strip() or "untitled" for t in texts]
        url = self.endpoint_url
        headers = self._build_headers()

        all_vectors: list[list[float]] = []
        for start in range(0, len(cleaned_texts), self.batch_size):
            batch = cleaned_texts[start : start + self.batch_size]
            payload = self._build_payload(batch, task_type=task_type)
            data = self._post_with_retries(url, headers, payload)
            if data is None:
                return None
            vectors = self._parse_response(data, expected_count=len(batch))
            if vectors is None:
                return None
            all_vectors.extend(vectors)
        return all_vectors

    def embed_query(self, query: str) -> list[float] | None:
        """Embed a single retrieval query string."""
        vectors = self.embed_texts([query], task_type="RETRIEVAL_QUERY")
        if not vectors:
            return None
        return vectors[0]


def persist_catalog_embedding(
    item: CatalogItem,
    vector: list[float],
    *,
    model_name: str = DEFAULT_EMBEDDING_MODEL,
    now: datetime | None = None,
) -> None:
    """Persist an embedding into CatalogItem.embedding and PostgreSQL embedding_vec when on Postgres."""
    ts = now or timezone.now()
    normalized = normalize_vector(vector)
    item.embedding = normalized
    item.embedding_model = model_name[:128]
    item.embedding_updated_at = ts
    item.save(update_fields=["embedding", "embedding_model", "embedding_updated_at", "updated_at"])

    if connection.vendor == "postgresql" and len(normalized) == EMBEDDING_DIMENSIONS:
        vec_literal = format_pgvector_literal(normalized)
        with connection.cursor() as cursor:
            cursor.execute(
                "UPDATE discovery_catalog_item SET embedding_vec = %s::vector WHERE id = %s",
                [vec_literal, str(item.id)],
            )


def embed_catalog_items(
    queryset: QuerySet[CatalogItem] | None = None,
    *,
    limit: int = 100,
    client: GeminiEmbeddingClient | None = None,
    force: bool = False,
) -> dict[str, int]:
    """Generate and persist Gemini embeddings for CatalogItems in batches of up to 32.

    Returns counts: {"processed", "updated", "skipped", "failed"}.
    """
    qs = queryset
    if qs is None:
        qs = CatalogItem.objects.select_related("article").filter(
            is_dead_link=False,
            is_suppressed=False,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        )
    if not force:
        qs = qs.filter(embedding__isnull=True)

    items = list(qs.order_by("-published_at")[: max(0, int(limit))])
    if not items:
        return {"processed": 0, "updated": 0, "skipped": 0, "failed": 0}

    emb_client = client or GeminiEmbeddingClient()
    if not emb_client.is_configured():
        return {"processed": 0, "updated": 0, "skipped": len(items), "failed": 0}

    processed = 0
    updated = 0
    failed = 0
    now = timezone.now()

    for start in range(0, len(items), emb_client.batch_size):
        chunk = items[start : start + emb_client.batch_size]
        texts = [build_catalog_embedding_text(item) for item in chunk]
        vectors = emb_client.embed_texts(texts, task_type="RETRIEVAL_DOCUMENT")
        processed += len(chunk)
        if vectors is None or len(vectors) != len(chunk):
            failed += len(chunk)
            continue
        for item, vec in zip(chunk, vectors, strict=True):
            persist_catalog_embedding(
                item,
                vec,
                model_name=emb_client.model,
                now=now,
            )
            updated += 1

    return {
        "processed": processed,
        "updated": updated,
        "skipped": 0,
        "failed": failed,
    }
