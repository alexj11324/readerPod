import json
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from typing import Any, Protocol
from uuid import UUID

from django.db import transaction
from django.db.models import F
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.core.ai_gateway import (
    ChatCompletionResult,
    CloudflareAIGatewayClient,
    cloudflare_ai_gateway_metadata,
)
from apps.core.provider_governance import (
    DEFAULT_BUDGET_ADMISSION,
    SKU_REGISTRY,
    BudgetAdmission,
    BudgetLimits,
    PaidFallbackNotApprovedError,
    assert_billing_allowed,
    build_scoped_cache_key,
    usd_to_microusd,
)
from apps.discovery.models import CatalogItem
from apps.extraction.markdown_content import (
    _render_inline_with_rich_spans,
    _serialize_table_block,
    extract_block_markdown_fragment,
    extract_translated_inline_markdown,
    parse_gfm_table_markdown,
)
from apps.extraction.models import TranscriptDocument
from apps.library.models import CanonicalArticle
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    assert_can_read_article,
    content_store,
)
from apps.translation.models import (
    DiscoverCardTranslation,
    TranslationArtifact,
    TranslationJob,
    TranslationQuotaLedger,
    TranslationSegment,
    UserLanguagePreference,
)

BCP47_RE = re.compile(r"^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$")
PASSTHROUGH_BLOCK_TYPES = frozenset({"code", "formula", "divider", "image"})
DEFAULT_PROMPT_VERSION = "v1"
DEFAULT_SEGMENT_SIZE = 6
DEFAULT_MAX_SEGMENT_CONCURRENCY = 3
DEFAULT_PROVIDER_MODEL = "gemini-3.8-flash"
DEFAULT_MONTHLY_TOKEN_QUOTA = 2_000_000

_INFLIGHT_LOCKS_GUARD = threading.Lock()
_INFLIGHT_ARTICLE_LOCKS: dict[tuple[Any, ...], threading.Lock] = {}


def _get_article_translation_lock(key: tuple[Any, ...]) -> threading.Lock:
    with _INFLIGHT_LOCKS_GUARD:
        lock = _INFLIGHT_ARTICLE_LOCKS.get(key)
        if lock is None:
            lock = threading.Lock()
            _INFLIGHT_ARTICLE_LOCKS[key] = lock
        return lock


class InvalidLanguageTagError(ValueError):
    """Raised when a BCP-47 language tag fails validation."""


class QuotaExceededError(RuntimeError):
    """Raised when a user exceeds their monthly translation token quota."""


class TranslationProviderError(RuntimeError):
    """Raised when the upstream translation provider fails for a segment or card."""

    def __init__(self, message: str, error_category: str = "provider_timeout") -> None:
        super().__init__(message)
        self.error_category = error_category


@dataclass
class CardTranslationResult:
    translated_title: str
    translated_summary: str
    provider_model: str = DEFAULT_PROVIDER_MODEL
    input_tokens: int = 0
    output_tokens: int = 0


@dataclass
class SegmentTranslationResult:
    translations_by_locator: dict[str, str]
    glossary_updates: dict[str, str] = field(default_factory=dict)
    provider_model: str = DEFAULT_PROVIDER_MODEL
    input_tokens: int = 0
    output_tokens: int = 0


class TranslationClient(Protocol):
    """Pluggable translation provider interface (ADR 0004)."""

    def translate_card(
        self,
        *,
        title: str,
        summary: str,
        source_lang: str,
        target_lang: str,
    ) -> CardTranslationResult: ...

    def translate_blocks(
        self,
        *,
        blocks: list[dict[str, Any]],
        source_lang: str,
        target_lang: str,
        glossary: dict[str, str],
        segment_index: int,
    ) -> SegmentTranslationResult: ...


class OpenAIGatewayTranslationClient:
    """Generative LLM translation client via Cloudflare AI Gateway.

    Prefers Google Vertex AI `gemini-3.8-flash` (BYOK via Cloudflare AI Gateway,
    governed by `google_vertex_ai:gemini-3.8-flash`) and falls back to `/compat/chat/completions`
    when `AI_GATEWAY_COMPAT_URL` or compat credentials are configured.
    """

    def __init__(
        self,
        *,
        base_url: str | None = None,
        api_key: str | None = None,
        model: str | None = None,
        gateway_client: CloudflareAIGatewayClient | None = None,
        allow_paid_fallback: bool = True,
        budget_cap_usd: float | None = None,
        budget_admission: BudgetAdmission | None = None,
    ) -> None:
        self.base_url = base_url
        self.api_key = api_key
        self.model = model
        self._gateway = gateway_client
        self.allow_paid_fallback = allow_paid_fallback
        self.budget_cap_usd = budget_cap_usd
        self._budget_admission = budget_admission or DEFAULT_BUDGET_ADMISSION

    def _can_call_gateway(
        self,
        policy_key: str = "google_vertex_ai:gemini-3.8-flash",
        *,
        estimated_cost_usd: float = 0.001,
    ) -> bool:
        try:
            assert_billing_allowed(
                policy_key,
                allow_paid_fallback=self.allow_paid_fallback,
                estimated_cost_usd=estimated_cost_usd,
                budget_cap_usd=self.budget_cap_usd,
            )
            return True
        except PaidFallbackNotApprovedError:
            return False

    def _effective_limits(self) -> BudgetLimits | None:
        if self.budget_cap_usd is None:
            return None
        base = self._budget_admission._default_limits
        explicit_cap = usd_to_microusd(self.budget_cap_usd)
        action_cap = (
            min(base.per_action_microusd, explicit_cap)
            if base.per_action_microusd is not None
            else explicit_cap
        )
        return BudgetLimits(
            per_action_microusd=action_cap,
            per_user_daily_microusd=base.per_user_daily_microusd,
            per_user_monthly_microusd=base.per_user_monthly_microusd,
            global_daily_microusd=base.global_daily_microusd,
            global_monthly_microusd=base.global_monthly_microusd,
            per_provider_monthly_microusd=base.per_provider_monthly_microusd,
            max_concurrency=base.max_concurrency,
            credit_offset_pool_microusd=base.credit_offset_pool_microusd,
        )

    @staticmethod
    def _compute_translation_cost_microusd(
        sku_id: str,
        *,
        input_tokens: int,
        output_tokens: int,
    ) -> int | None:
        in_spec = SKU_REGISTRY.get(sku_id)
        if in_spec is None:
            return None
        in_cost = in_spec.estimate_cost_microusd(max(0, input_tokens))
        if in_cost is None:
            return None
        out_spec = SKU_REGISTRY.get(f"{sku_id}:output")
        out_cost = 0
        if output_tokens > 0 and out_spec is not None:
            computed_out = out_spec.estimate_cost_microusd(max(0, output_tokens))
            if computed_out is not None:
                out_cost = computed_out
        return in_cost + out_cost

    def _gateway_client(self) -> CloudflareAIGatewayClient:
        if self._gateway is None:
            self._gateway = CloudflareAIGatewayClient(
                compat_url=self.base_url,
                cf_aig_token=self.api_key,
                model=self.model,
            )
        return self._gateway

    def _invoke_with_budget(
        self,
        *,
        sku_id: str,
        prompt_chars: int,
        call_fn: Any,
    ) -> tuple[dict[str, Any], ChatCompletionResult] | None:
        est_input_tokens = max(1, prompt_chars // 4)
        est_output_tokens = min(2048, max(128, est_input_tokens))
        est_gross = self._compute_translation_cost_microusd(
            sku_id,
            input_tokens=est_input_tokens,
            output_tokens=est_output_tokens,
        )
        try:
            reservation = self._budget_admission.reserve_budget(
                sku_id=sku_id,
                action="translation:gateway",
                user_id="system",
                estimated_units=est_input_tokens,
                estimated_gross_microusd=est_gross,
                allow_paid_fallback=self.allow_paid_fallback,
                routed_via_gateway=True,
                trigger="user_tap_translate",
                limits=self._effective_limits(),
            )
        except PaidFallbackNotApprovedError:
            return None

        reconciled = False
        try:
            result = call_fn()
            if result is None:
                self._budget_admission.reconcile_reservation(
                    reservation.reservation_id,
                    succeeded=False,
                    cancelled=True,
                    reason="translation_gateway_unavailable",
                )
                reconciled = True
                return None
            _data, resp = result
            actual_gross = (
                self._compute_translation_cost_microusd(
                    sku_id,
                    input_tokens=resp.prompt_tokens,
                    output_tokens=resp.completion_tokens,
                )
                if (resp.prompt_tokens > 0 or resp.completion_tokens > 0)
                else None
            )
            self._budget_admission.reconcile_reservation(
                reservation.reservation_id,
                actual_units=resp.prompt_tokens if resp.prompt_tokens > 0 else None,
                actual_gross_microusd=actual_gross,
                succeeded=True,
            )
            reconciled = True
            return result
        finally:
            if not reconciled:
                self._budget_admission.reconcile_reservation(
                    reservation.reservation_id,
                    succeeded=False,
                    cancelled=True,
                    reason="translation_gateway_error",
                )

    def _request_json_translation(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        action: str = "translation:card_metadata",
        omit_log_payload: bool = False,
    ) -> tuple[dict[str, Any], ChatCompletionResult] | None:
        gateway = self._gateway_client()
        prompt_chars = len(system_prompt) + len(user_prompt)
        translation_metadata = cloudflare_ai_gateway_metadata(
            action=action,
            trigger="user_tap_translate",
        )
        headers = {"cf-aig-metadata": translation_metadata}
        if omit_log_payload:
            # Suppress AI Gateway payload logging and cache for full-text translation.
            # These headers do not certify downstream model-provider retention.
            headers.update(
                {
                    "cf-aig-skip-cache": "true",
                    "cf-aig-collect-log-payload": "false",
                }
            )
        if gateway.is_vertex_configured():
            vertex_result = self._invoke_with_budget(
                sku_id="google_vertex_ai:gemini-3.8-flash",
                prompt_chars=prompt_chars,
                call_fn=lambda: gateway.vertex_generate_json(
                    prompt=user_prompt,
                    system_instruction=system_prompt,
                    extra_headers=headers,
                ),
            )
            if vertex_result is not None:
                return vertex_result

        if gateway.is_configured():
            return self._invoke_with_budget(
                sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
                prompt_chars=prompt_chars,
                call_fn=lambda: gateway.chat_json(
                    messages=[
                        {"role": "system", "content": system_prompt},
                        {"role": "user", "content": user_prompt},
                    ],
                    extra_headers=headers,
                ),
            )
        return None

    def translate_card(
        self,
        *,
        title: str,
        summary: str,
        source_lang: str,
        target_lang: str,
    ) -> CardTranslationResult:
        prompt = (
            f"Translate the following article card metadata from {source_lang} to {target_lang}. "
            'Return strict JSON: {"translated_title": "...", "translated_summary": "..."}.\n'
            f"Title: {title}\nSummary: {summary}"
        )
        result = self._request_json_translation(
            system_prompt="You are a precise technical translator. Output valid JSON only.",
            user_prompt=prompt,
            action="translation:card_metadata",
        )
        if result is not None:
            data, resp = result
            return CardTranslationResult(
                translated_title=str(data.get("translated_title") or title),
                translated_summary=str(data.get("translated_summary") or summary),
                provider_model=resp.model,
                input_tokens=resp.prompt_tokens,
                output_tokens=resp.completion_tokens,
            )

        # Graceful deterministic fallback when AI Gateway is unconfigured or unavailable
        return CardTranslationResult(
            translated_title=f"[{target_lang}] {title}",
            translated_summary=f"[{target_lang}] {summary}",
            provider_model="fallback/deterministic",
            input_tokens=0,
            output_tokens=0,
        )

    def translate_blocks(
        self,
        *,
        blocks: list[dict[str, Any]],
        source_lang: str,
        target_lang: str,
        glossary: dict[str, str],
        segment_index: int,
    ) -> SegmentTranslationResult:
        payload = [
            {
                "locator_id": b["locator_id"],
                "text": b.get("source_markdown") or b.get("plain_text", ""),
            }
            for b in blocks
        ]
        prompt = (
            f"Translate each block from {source_lang} to {target_lang}, preserving every locator_id exactly. "
            "Preserve ALL Markdown links `[label](exact_unchanged_url)` (translate label text only; NEVER alter URLs), "
            "inline formatting (`**bold**`, `*italic*`, `` `code` ``, `~~strike~~`), and GFM Markdown tables "
            "(`| col | col |`, separator row `| --- | --- |`, exact column/row counts, and cell links) intact. "
            f"Use this glossary for consistent terminology: {json.dumps(glossary, ensure_ascii=False)}. "
            'Return strict JSON: {"blocks": [{"locator_id": "...", "translated_text": "..."}], "glossary": {}}.\n'
            f"Input: {json.dumps(payload, ensure_ascii=False)}"
        )
        result = self._request_json_translation(
            system_prompt="You are a precise long-form translator. Output valid JSON only.",
            user_prompt=prompt,
            action="translation:article_blocks",
            omit_log_payload=True,
        )
        if result is not None:
            data, resp = result
            raw_items = data.get("blocks")
            if isinstance(raw_items, list) and raw_items:
                translated_map = {
                    str(item["locator_id"]): str(item.get("translated_text", ""))
                    for item in raw_items
                    if isinstance(item, dict) and "locator_id" in item
                }
                if translated_map:
                    for b in blocks:
                        loc_id = b["locator_id"]
                        if loc_id not in translated_map:
                            translated_map[loc_id] = (
                                f"[{target_lang}] {b.get('plain_text', '')}"
                            )
                    return SegmentTranslationResult(
                        translations_by_locator=translated_map,
                        glossary_updates=(
                            dict(data.get("glossary"))
                            if isinstance(data.get("glossary"), dict)
                            else {}
                        ),
                        provider_model=resp.model,
                        input_tokens=resp.prompt_tokens,
                        output_tokens=resp.completion_tokens,
                    )

        # Graceful deterministic fallback when AI Gateway is unconfigured or unavailable
        fallback_map = {
            b["locator_id"]: f"[{target_lang}] {b.get('plain_text', '')}"
            for b in blocks
        }
        return SegmentTranslationResult(
            translations_by_locator=fallback_map,
            glossary_updates={},
            provider_model="fallback/deterministic",
            input_tokens=0,
            output_tokens=0,
        )


_default_client: TranslationClient | None = None


def set_default_translation_client(client: TranslationClient | None) -> None:
    global _default_client
    _default_client = client


def get_default_translation_client() -> TranslationClient:
    if _default_client is not None:
        return _default_client
    return OpenAIGatewayTranslationClient()


def validate_bcp47_tag(tag: str) -> str:
    cleaned = tag.strip()
    if not BCP47_RE.match(cleaned):
        raise InvalidLanguageTagError(f"Invalid BCP-47 language tag: {tag}")
    return cleaned


def build_disclosure_label(source_lang: str) -> str:
    return f"Machine translated from {source_lang}"


def resolve_effective_visibility_zone(article: CanonicalArticle) -> str:
    """Zone Isolation Invariant: private OR non-public_full articles MUST use Zone C private cache."""
    if (
        article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
        or article.access_state != CanonicalArticle.AccessState.PUBLIC_FULL
    ):
        return CanonicalArticle.VisibilityZone.PRIVATE
    return CanonicalArticle.VisibilityZone.PUBLIC


def build_r2_translation_key(
    *,
    article_id: UUID | str,
    content_version: int,
    target_lang: str,
    prompt_version: str = DEFAULT_PROMPT_VERSION,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C permission-scoped Cloudflare R2 translation keys."""
    if visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC:
        return f"public-translations/{article_id}/v{content_version}/{target_lang}/{prompt_version}.json"
    if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE:
        if not owner_user_id:
            raise TenantIsolationError("Zone C private translation requires owner_user_id")
        return f"private/{owner_user_id}/translations/{article_id}/v{content_version}/{target_lang}/{prompt_version}.json"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def build_translation_cache_key(
    *,
    article_id: UUID | str,
    content_version: int,
    target_lang: str,
    provider_model: str = DEFAULT_PROVIDER_MODEL,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Build a deterministic Zone-isolated cache key via the unified provider governance kernel."""
    return build_scoped_cache_key(
        namespace="translation",
        content_id=str(article_id),
        content_version=content_version,
        language=target_lang,
        model_or_voice=provider_model,
        visibility_zone=visibility_zone,
        owner_user_id=str(owner_user_id) if owner_user_id is not None else None,
    )


def get_user_language_preferences(user: UserProfile) -> dict[str, Any]:
    pref, _ = UserLanguagePreference.objects.get_or_create(user=user)
    return {
        "preferred_read_lang": user.preferred_read_lang or "zh-Hans",
        "preferred_audio_lang": user.preferred_audio_lang or "zh-Hans",
        "default_reader_mode": pref.default_reader_mode,
        "translate_discover_cards": pref.translate_discover_cards,
    }


def update_user_language_preferences(
    user: UserProfile,
    *,
    preferred_read_lang: str | None = None,
    preferred_audio_lang: str | None = None,
    default_reader_mode: str | None = None,
    translate_discover_cards: bool | None = None,
) -> dict[str, Any]:
    user_fields: list[str] = []
    if preferred_read_lang is not None:
        user.preferred_read_lang = validate_bcp47_tag(preferred_read_lang)
        user_fields.append("preferred_read_lang")
    if preferred_audio_lang is not None:
        user.preferred_audio_lang = validate_bcp47_tag(preferred_audio_lang)
        user_fields.append("preferred_audio_lang")
    if user_fields:
        user.save(update_fields=[*user_fields, "updated_at"])

    pref, _ = UserLanguagePreference.objects.get_or_create(user=user)
    pref_fields: list[str] = []
    if default_reader_mode is not None:
        pref.default_reader_mode = default_reader_mode
        pref_fields.append("default_reader_mode")
    if translate_discover_cards is not None:
        pref.translate_discover_cards = translate_discover_cards
        pref_fields.append("translate_discover_cards")
    if pref_fields:
        pref.save(update_fields=[*pref_fields, "updated_at"])

    return get_user_language_preferences(user)


def _current_period_key() -> str:
    return timezone.now().strftime("%Y-%m")


def _assert_translation_quota_available(
    user: UserProfile,
    *,
    monthly_quota: int = DEFAULT_MONTHLY_TOKEN_QUOTA,
) -> TranslationQuotaLedger:
    period = _current_period_key()
    ledger, _ = TranslationQuotaLedger.objects.get_or_create(user=user, period_key=period)
    if (ledger.input_tokens + ledger.output_tokens) >= monthly_quota:
        raise QuotaExceededError("Monthly translation quota exceeded.")
    return ledger


def _record_translation_usage(
    user: UserProfile,
    *,
    add_input_tokens: int = 0,
    add_output_tokens: int = 0,
) -> TranslationQuotaLedger:
    period = _current_period_key()
    with transaction.atomic():
        ledger, _ = TranslationQuotaLedger.objects.get_or_create(user=user, period_key=period)
        if add_input_tokens or add_output_tokens:
            cost_delta = int((add_input_tokens * 0.3) + (add_output_tokens * 1.2))
            TranslationQuotaLedger.objects.filter(pk=ledger.pk).update(
                input_tokens=F("input_tokens") + add_input_tokens,
                output_tokens=F("output_tokens") + add_output_tokens,
                estimated_cost_microusd=F("estimated_cost_microusd") + cost_delta,
                updated_at=timezone.now(),
            )
            ledger.refresh_from_db()
    return ledger


def _check_and_record_quota(
    user: UserProfile,
    *,
    add_input_tokens: int = 0,
    add_output_tokens: int = 0,
    monthly_quota: int = DEFAULT_MONTHLY_TOKEN_QUOTA,
) -> TranslationQuotaLedger:
    ledger = _assert_translation_quota_available(user, monthly_quota=monthly_quota)
    if add_input_tokens or add_output_tokens:
        return _record_translation_usage(
            user,
            add_input_tokens=add_input_tokens,
            add_output_tokens=add_output_tokens,
        )
    return ledger


def translate_discover_cards(
    *,
    user: UserProfile,
    catalog_item_ids: list[UUID],
    target_lang: str,
    client: TranslationClient | None = None,
    prompt_version: str = DEFAULT_PROMPT_VERSION,
) -> dict[str, Any]:
    """Bounded on-demand Zone A translation for visible Discover cards with MT disclosure."""
    validated_lang = validate_bcp47_tag(target_lang)
    provider = client or get_default_translation_client()

    items_by_id = {
        item.id: item
        for item in CatalogItem.objects.select_related("article").filter(
            id__in=catalog_item_ids,
            is_dead_link=False,
            is_suppressed=False,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        )
    }

    results: list[dict[str, Any]] = []
    for cid in catalog_item_ids:
        item = items_by_id.get(cid)
        if item is None:
            continue
        source_lang = item.detected_language or "en"
        if source_lang.lower() == validated_lang.lower():
            results.append(
                {
                    "catalog_item_id": item.id,
                    "source_lang": source_lang,
                    "target_lang": validated_lang,
                    "is_translated": False,
                    "translated_title": None,
                    "translated_summary": None,
                    "disclosure_label": None,
                    "cache_hit": False,
                }
            )
            continue

        cached = DiscoverCardTranslation.objects.filter(
            catalog_item=item,
            content_version=item.article.content_version,
            target_lang=validated_lang,
            prompt_version=prompt_version,
        ).first()
        if cached is not None:
            # Cache hits incur 0 provider calls and 0 quota deduction (allowed even when quota is full)
            results.append(
                {
                    "catalog_item_id": item.id,
                    "source_lang": cached.source_lang,
                    "target_lang": cached.target_lang,
                    "is_translated": True,
                    "translated_title": cached.translated_title,
                    "translated_summary": cached.translated_summary,
                    "disclosure_label": cached.disclosure_label,
                    "cache_hit": True,
                }
            )
            continue

        # Check monthly quota BEFORE invoking provider on cache miss; record spent tokens atomically after
        _assert_translation_quota_available(user)
        try:
            translated = provider.translate_card(
                title=item.title,
                summary=item.summary,
                source_lang=source_lang,
                target_lang=validated_lang,
            )
            disclosure = build_disclosure_label(source_lang)
            DiscoverCardTranslation.objects.update_or_create(
                catalog_item=item,
                content_version=item.article.content_version,
                target_lang=validated_lang,
                prompt_version=prompt_version,
                defaults={
                    "source_lang": source_lang,
                    "translated_title": translated.translated_title,
                    "translated_summary": translated.translated_summary,
                    "disclosure_label": disclosure,
                    "provider_model": translated.provider_model,
                },
            )
            _record_translation_usage(
                user,
                add_input_tokens=translated.input_tokens,
                add_output_tokens=translated.output_tokens,
            )
            results.append(
                {
                    "catalog_item_id": item.id,
                    "source_lang": source_lang,
                    "target_lang": validated_lang,
                    "is_translated": True,
                    "translated_title": translated.translated_title,
                    "translated_summary": translated.translated_summary,
                    "disclosure_label": disclosure,
                    "cache_hit": False,
                }
            )
        except TranslationProviderError:
            # Graceful degradation: return untranslated card without failing the batch
            results.append(
                {
                    "catalog_item_id": item.id,
                    "source_lang": source_lang,
                    "target_lang": validated_lang,
                    "is_translated": False,
                    "translated_title": None,
                    "translated_summary": None,
                    "disclosure_label": None,
                    "cache_hit": False,
                }
            )

    return {"target_lang": validated_lang, "items": results}


def _build_source_markdown_for_block(
    block: dict[str, Any],
    *,
    markdown_body: str | None = None,
    sidecar_block: dict[str, Any] | None = None,
) -> str | None:
    """Return canonical Markdown representation for blocks with links, inline formatting, or GFM tables."""
    block_type = str(block.get("block_type") or "paragraph")
    if block_type == "table":
        if markdown_body and sidecar_block:
            frag = extract_block_markdown_fragment(
                markdown_body,
                sidecar_block.get("md_start"),
                sidecar_block.get("md_end"),
            )
            if frag:
                return frag
        md_table, _ = _serialize_table_block(str(block.get("plain_text") or ""))
        return md_table

    rich_spans = block.get("rich_spans")
    plain_text = str(block.get("plain_text") or "")
    if isinstance(rich_spans, list) and rich_spans and plain_text:
        return _render_inline_with_rich_spans(plain_text, rich_spans)
    return None


def _normalize_translated_block_content(
    source_block: dict[str, Any],
    raw_translated: str,
) -> tuple[str, list[dict[str, Any]]]:
    """Preserve clickable Markdown links/inline spans and GFM table structure from LLM output."""
    block_type = str(source_block.get("block_type") or "paragraph")
    if block_type == "table":
        parsed_table = parse_gfm_table_markdown(raw_translated)
        if parsed_table is not None:
            gfm_markdown, _ = parsed_table
            return gfm_markdown, []
        return raw_translated, []

    has_source_spans = bool(source_block.get("rich_spans"))
    has_markdown_link = "](" in raw_translated
    if has_source_spans or has_markdown_link:
        parsed_plain, parsed_spans = extract_translated_inline_markdown(raw_translated)
        if parsed_spans:
            return parsed_plain, parsed_spans
    return raw_translated, []


def _load_source_blocks(article: CanonicalArticle) -> list[dict[str, Any]]:
    """Load canonical ContentBlocks (Markdown-first or v1 fallback) or TranscriptSegments."""
    payload = article_content_repo.read_article_content(article)
    if payload and payload.get("blocks"):
        markdown_body = payload.get("markdown_body")
        sidecar = payload.get("sidecar") if isinstance(payload.get("sidecar"), dict) else None
        sb_by_locator: dict[str, dict[str, Any]] = {}
        if sidecar:
            for sb in sidecar.get("blocks") or []:
                if isinstance(sb, dict) and sb.get("locator_id"):
                    sb_by_locator[str(sb["locator_id"])] = sb

        enriched: list[dict[str, Any]] = []
        for raw in payload["blocks"]:
            blk = dict(raw)
            loc_id = str(blk.get("locator_id") or "")
            src_md = _build_source_markdown_for_block(
                blk,
                markdown_body=markdown_body if isinstance(markdown_body, str) else None,
                sidecar_block=sb_by_locator.get(loc_id),
            )
            if src_md:
                blk["source_markdown"] = src_md
            enriched.append(blk)
        return enriched

    transcript = TranscriptDocument.objects.filter(article=article).order_by("-created_at").first()
    if transcript and transcript.r2_transcript_key:
        t_payload = content_store.get_json(transcript.r2_transcript_key)
        if t_payload and t_payload.get("segments"):
            return [
                {
                    "locator_id": seg["locator_id"],
                    "block_type": "paragraph",
                    "plain_text": seg.get("text", ""),
                    "rich_spans": [],
                }
                for seg in t_payload["segments"]
            ]
    return []


def _partition_blocks(
    blocks: list[dict[str, Any]], segment_size: int = DEFAULT_SEGMENT_SIZE
) -> list[list[dict[str, Any]]]:
    if not blocks:
        return []
    return [blocks[i : i + segment_size] for i in range(0, len(blocks), segment_size)]


def _collect_all_translated_blocks(
    artifact: TranslationArtifact, *, after_segment_index: int | None = None
) -> list[dict[str, Any]]:
    qs = artifact.segments.all().order_by("segment_index")
    if after_segment_index is not None:
        qs = qs.filter(segment_index__gt=after_segment_index)
    blocks: list[dict[str, Any]] = []
    for seg in qs:
        blocks.extend(seg.translated_blocks or [])
    return blocks


def _write_artifact_to_r2(
    artifact: TranslationArtifact,
    *,
    source_blocks: list[dict[str, Any]] | None = None,
    translated_blocks: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    blocks = (
        translated_blocks
        if translated_blocks is not None
        else _collect_all_translated_blocks(artifact)
    )
    written = article_content_repo.write_translation_content(
        artifact,
        translated_blocks=blocks,
        source_blocks=source_blocks,
        write_v1_fallback=True,
        verify_readback=False,
        save_artifact=True,
    )
    return {
        "schema_version": 1,
        "content_format": artifact.content_format or written.get("content_format") or "json_v1",
        "translated_markdown": (
            written.get("markdown_body")
            if artifact.content_format == "markdown_v1"
            else None
        ),
        "content_sha256": written.get("content_sha256"),
        "blocks": written.get("translated_blocks") or blocks,
    }


def _serialize_job(job: TranslationJob, artifact: TranslationArtifact) -> dict[str, Any]:
    return {
        "id": job.id,
        "article_id": job.article_id,
        "target_lang": job.target_lang,
        "status": job.status,
        "completed_segments": artifact.completed_segments,
        "total_segments": artifact.total_segments,
        "first_segment_latency_ms": job.first_segment_latency_ms,
        "error_category": job.error_category,
        "created_at": job.created_at,
        "completed_at": job.completed_at,
    }


def _serialize_artifact_response(
    artifact: TranslationArtifact,
    *,
    cache_hit: bool,
    job: TranslationJob | None = None,
    after_segment_index: int | None = None,
    preloaded_stored: dict[str, Any] | None = None,
) -> dict[str, Any]:
    stored = (
        preloaded_stored
        if preloaded_stored is not None
        else (
            article_content_repo.read_translation_content(artifact)
            if after_segment_index is None
            else None
        )
    )
    if (
        after_segment_index is None
        and stored is not None
        and stored.get("blocks")
        and artifact.status == TranslationArtifact.Status.COMPLETED
    ):
        blocks = list(stored["blocks"])
    else:
        blocks = _collect_all_translated_blocks(
            artifact, after_segment_index=after_segment_index
        )
        if not blocks and stored and stored.get("blocks"):
            blocks = list(stored["blocks"])
    return {
        "article_id": artifact.article_id,
        "content_version": artifact.content_version,
        "source_lang": artifact.source_lang,
        "target_lang": artifact.target_lang,
        "visibility_zone": artifact.visibility_zone,
        "cache_hit": cache_hit,
        "status": artifact.status,
        "completed_segments": artifact.completed_segments,
        "total_segments": artifact.total_segments,
        "failed_segment_indices": list(artifact.failed_segment_indices or []),
        "disclosure_label": build_disclosure_label(artifact.source_lang),
        "job": _serialize_job(job, artifact) if job is not None else None,
        "blocks": blocks,
        "content_format": (
            stored.get("content_format")
            if stored is not None
            else (artifact.content_format or "json_v1")
        ),
        "translated_markdown": (
            stored.get("translated_markdown") if stored is not None else None
        ),
        "content_sha256": (
            stored.get("content_sha256")
            if stored is not None
            else (artifact.translation_sha256 or None)
        ),
    }


def request_article_translation(
    *,
    user: UserProfile,
    article_id: UUID,
    target_lang: str,
    idempotency_key: str,
    priority_locator_id: str | None = None,
    retry_failed_only: bool = False,
    client: TranslationClient | None = None,
    segment_size: int = DEFAULT_SEGMENT_SIZE,
    prompt_version: str = DEFAULT_PROMPT_VERSION,
    max_concurrency: int = DEFAULT_MAX_SEGMENT_CONCURRENCY,
) -> tuple[dict[str, Any], bool]:
    """
    Start, resume, or retry segmented full-text translation.
    Returns (ArticleTranslationResponse dict, is_full_cache_hit).
    """
    validated_lang = validate_bcp47_tag(target_lang)
    article = CanonicalArticle.objects.get(id=article_id)

    # Strict Zone C tenant isolation guard
    assert_can_read_article(
        visibility_zone=article.visibility_zone,
        owner_user_id=article.owner_user_id,
        requesting_user_id=user.id,
    )

    effective_zone = resolve_effective_visibility_zone(article)
    owner = user if effective_zone == CanonicalArticle.VisibilityZone.PRIVATE else None
    r2_key = build_r2_translation_key(
        article_id=article.id,
        content_version=article.content_version,
        target_lang=validated_lang,
        prompt_version=prompt_version,
        visibility_zone=effective_zone,
        owner_user_id=owner.id if owner else None,
    )

    # 1. Fast lock-free cache check (single R2 read, 0 provider calls on full cache hit)
    existing_artifact = TranslationArtifact.objects.filter(
        article=article,
        content_version=article.content_version,
        target_lang=validated_lang,
        prompt_version=prompt_version,
        visibility_zone=effective_zone,
        owner_user=owner,
    ).first()

    if (
        existing_artifact is not None
        and existing_artifact.status == TranslationArtifact.Status.COMPLETED
    ):
        cached_content = article_content_repo.read_translation_content(existing_artifact)
        if cached_content is not None:
            return (
                _serialize_artifact_response(
                    existing_artifact,
                    cache_hit=True,
                    job=None,
                    preloaded_stored=cached_content,
                ),
                True,
            )

    # 2. Single-flight guard per (article, version, target_lang, prompt_version, zone, owner)
    #    so concurrent duplicate requests coalesce instead of running duplicate LLM calls.
    flight_key = (
        str(article.id),
        int(article.content_version),
        validated_lang,
        prompt_version,
        effective_zone,
        str(owner.id) if owner else None,
    )
    flight_lock = _get_article_translation_lock(flight_key)

    with flight_lock:
        # Re-check completed cache after acquiring single-flight lock (coalesced waiter hits cache!)
        existing_artifact = TranslationArtifact.objects.filter(
            article=article,
            content_version=article.content_version,
            target_lang=validated_lang,
            prompt_version=prompt_version,
            visibility_zone=effective_zone,
            owner_user=owner,
        ).first()
        if (
            existing_artifact is not None
            and existing_artifact.status == TranslationArtifact.Status.COMPLETED
        ):
            cached_content = article_content_repo.read_translation_content(existing_artifact)
            if cached_content is not None:
                return (
                    _serialize_artifact_response(
                        existing_artifact,
                        cache_hit=True,
                        job=None,
                        preloaded_stored=cached_content,
                    ),
                    True,
                )

        # 3. Check idempotency key for existing job
        existing_job = TranslationJob.objects.select_related("artifact").filter(
            user=user, idempotency_key=idempotency_key
        ).first()
        if existing_job is not None:
            return (
                _serialize_artifact_response(
                    existing_job.artifact, cache_hit=False, job=existing_job
                ),
                False,
            )

        _assert_translation_quota_available(user)
        provider = client or get_default_translation_client()

        source_blocks = _load_source_blocks(article)
        partitions = _partition_blocks(source_blocks, segment_size=segment_size)
        total_segments = len(partitions)

        with transaction.atomic():
            if existing_artifact is None:
                artifact = TranslationArtifact.objects.create(
                    article=article,
                    content_version=article.content_version,
                    source_lang=article.detected_language or "en",
                    target_lang=validated_lang,
                    visibility_zone=effective_zone,
                    owner_user=owner,
                    prompt_version=prompt_version,
                    status=TranslationArtifact.Status.IN_PROGRESS,
                    total_segments=total_segments,
                    completed_segments=0,
                    failed_segment_indices=[],
                    glossary_json={},
                    r2_translation_key=r2_key,
                )
                TranslationSegment.objects.bulk_create(
                    [
                        TranslationSegment(
                            artifact=artifact,
                            segment_index=idx,
                            locator_ids=[b["locator_id"] for b in seg_blocks],
                            status=TranslationSegment.Status.PENDING,
                            translated_blocks=[
                                {
                                    "locator_id": b["locator_id"],
                                    "segment_index": idx,
                                    "status": "pending",
                                    "is_passthrough": b.get("block_type") in PASSTHROUGH_BLOCK_TYPES,
                                    "translated_text": None,
                                    "translated_rich_spans": [],
                                }
                                for b in seg_blocks
                            ],
                        )
                        for idx, seg_blocks in enumerate(partitions)
                    ]
                )
            else:
                artifact = existing_artifact
                artifact.status = TranslationArtifact.Status.IN_PROGRESS
                artifact.total_segments = total_segments
                artifact.save(update_fields=["status", "total_segments", "updated_at"])

            job = TranslationJob.objects.create(
                idempotency_key=idempotency_key,
                user=user,
                article=article,
                artifact=artifact,
                target_lang=validated_lang,
                priority_locator_id=priority_locator_id,
                status=TranslationArtifact.Status.IN_PROGRESS,
            )

        # Determine which segment indices to process
        existing_segments = {
            seg.segment_index: seg for seg in artifact.segments.all().order_by("segment_index")
        }
        if retry_failed_only:
            target_indices = [
                idx
                for idx in range(total_segments)
                if existing_segments[idx].status == TranslationSegment.Status.FAILED
            ]
        else:
            target_indices = [
                idx
                for idx in range(total_segments)
                if existing_segments[idx].status
                not in {
                    TranslationSegment.Status.COMPLETED,
                    TranslationSegment.Status.SKIPPED_PASSTHROUGH,
                }
            ]

        # Prioritize the segment containing priority_locator_id if specified
        if priority_locator_id:
            for idx in list(target_indices):
                if priority_locator_id in (existing_segments[idx].locator_ids or []):
                    target_indices.remove(idx)
                    target_indices.insert(0, idx)
                    break

        glossary = dict(artifact.glossary_json or {})
        total_start = time.monotonic()
        first_seg_latency: int | None = None
        last_error_category: str | None = None
        total_added_input_tokens = 0
        total_added_output_tokens = 0
        modified_segments: list[TranslationSegment] = []

        def _mark_segment_quota_exceeded(seg_idx: int) -> None:
            nonlocal last_error_category
            seg = existing_segments[seg_idx]
            last_error_category = "quota_exceeded"
            seg.status = TranslationSegment.Status.FAILED
            seg.error_category = "quota_exceeded"
            modified_segments.append(seg)

        def _apply_segment_outcome(
            seg_idx: int,
            res: SegmentTranslationResult | None,
            err: TranslationProviderError | None,
            elapsed_ms: int,
        ) -> None:
            nonlocal first_seg_latency, last_error_category
            nonlocal total_added_input_tokens, total_added_output_tokens
            seg = existing_segments[seg_idx]
            raw_blocks = partitions[seg_idx]

            if err is not None:
                last_error_category = err.error_category
                seg.status = TranslationSegment.Status.FAILED
                seg.error_category = err.error_category
                seg.translated_blocks = [
                    {
                        "locator_id": b["locator_id"],
                        "segment_index": seg_idx,
                        "status": (
                            "skipped_passthrough"
                            if b.get("block_type") in PASSTHROUGH_BLOCK_TYPES
                            else "failed"
                        ),
                        "is_passthrough": b.get("block_type") in PASSTHROUGH_BLOCK_TYPES,
                        "translated_text": (
                            b.get("plain_text", "")
                            if b.get("block_type") in PASSTHROUGH_BLOCK_TYPES
                            else None
                        ),
                        "translated_rich_spans": [],
                    }
                    for b in raw_blocks
                ]
                modified_segments.append(seg)
                return

            assert res is not None
            if first_seg_latency is None:
                first_seg_latency = elapsed_ms
            if res.glossary_updates:
                glossary.update(res.glossary_updates)

            # Verify 1:1 locator_id preservation & preserve Markdown links/tables
            out_blocks: list[dict[str, Any]] = []
            try:
                for b in raw_blocks:
                    loc_id = b["locator_id"]
                    if b.get("block_type") in PASSTHROUGH_BLOCK_TYPES:
                        out_blocks.append(
                            {
                                "locator_id": loc_id,
                                "segment_index": seg_idx,
                                "status": "skipped_passthrough",
                                "is_passthrough": True,
                                "translated_text": b.get("plain_text", ""),
                                "translated_rich_spans": [],
                            }
                        )
                    else:
                        if loc_id not in res.translations_by_locator:
                            raise TranslationProviderError(
                                f"Provider omitted locator_id {loc_id}",
                                error_category="validation_failed",
                            )
                        norm_text, norm_spans = _normalize_translated_block_content(
                            b, res.translations_by_locator[loc_id]
                        )
                        out_blocks.append(
                            {
                                "locator_id": loc_id,
                                "segment_index": seg_idx,
                                "status": "completed",
                                "is_passthrough": False,
                                "translated_text": norm_text,
                                "translated_rich_spans": norm_spans,
                            }
                        )
            except TranslationProviderError as val_exc:
                _apply_segment_outcome(seg_idx, None, val_exc, elapsed_ms)
                return

            seg.status = TranslationSegment.Status.COMPLETED
            seg.translated_blocks = out_blocks
            seg.error_category = None
            seg.latency_ms = elapsed_ms
            seg.input_tokens = res.input_tokens
            seg.output_tokens = res.output_tokens
            modified_segments.append(seg)

            artifact.provider_model = res.provider_model
            job.input_tokens += res.input_tokens
            job.output_tokens += res.output_tokens
            job.estimated_cost_microusd += int((res.input_tokens * 0.3) + (res.output_tokens * 1.2))
            total_added_input_tokens += res.input_tokens
            total_added_output_tokens += res.output_tokens

        def _invoke_provider_for_segment(
            seg_idx: int,
            translatable_blocks: list[dict[str, Any]],
            glossary_snapshot: dict[str, str],
        ) -> tuple[int, SegmentTranslationResult | None, TranslationProviderError | None, int]:
            seg_start = time.monotonic()
            try:
                res = provider.translate_blocks(
                    blocks=translatable_blocks,
                    source_lang=artifact.source_lang,
                    target_lang=validated_lang,
                    glossary=glossary_snapshot,
                    segment_index=seg_idx,
                )
                return seg_idx, res, None, int((time.monotonic() - seg_start) * 1000)
            except TranslationProviderError as exc:
                return seg_idx, None, exc, int((time.monotonic() - seg_start) * 1000)

        # Partition passthrough-only segments vs provider segments while preserving priority order
        provider_queue: list[tuple[int, list[dict[str, Any]]]] = []
        for seg_idx in target_indices:
            seg = existing_segments[seg_idx]
            raw_blocks = partitions[seg_idx]
            translatable = [
                b for b in raw_blocks if b.get("block_type") not in PASSTHROUGH_BLOCK_TYPES
            ]
            if not translatable:
                seg_start = time.monotonic()
                seg.status = TranslationSegment.Status.SKIPPED_PASSTHROUGH
                seg.translated_blocks = [
                    {
                        "locator_id": b["locator_id"],
                        "segment_index": seg_idx,
                        "status": "skipped_passthrough",
                        "is_passthrough": True,
                        "translated_text": b.get("plain_text", ""),
                        "translated_rich_spans": [],
                    }
                    for b in raw_blocks
                ]
                seg.error_category = None
                seg.latency_ms = int((time.monotonic() - seg_start) * 1000)
                modified_segments.append(seg)
                if first_seg_latency is None:
                    first_seg_latency = seg.latency_ms
            else:
                provider_queue.append((seg_idx, translatable))

        # 1) Translate priority / first segment synchronously to minimize TTFT & seed glossary
        if provider_queue:
            first_idx, first_blocks = provider_queue[0]
            _, first_res, first_err, first_ms = _invoke_provider_for_segment(
                first_idx, first_blocks, dict(glossary)
            )
            prev_in, prev_out = total_added_input_tokens, total_added_output_tokens
            _apply_segment_outcome(first_idx, first_res, first_err, first_ms)
            delta_in = total_added_input_tokens - prev_in
            delta_out = total_added_output_tokens - prev_out
            if delta_in or delta_out:
                _record_translation_usage(
                    user,
                    add_input_tokens=delta_in,
                    add_output_tokens=delta_out,
                )

            # 2) Translate remaining segments with bounded concurrency (pure HTTP/LLM in threads;
            #    all Django ORM writes stay safely on the main thread)
            remaining = provider_queue[1:]
            effective_workers = max(1, min(int(max_concurrency), len(remaining)))
            if remaining:
                glossary_snapshot = dict(glossary)
                if effective_workers == 1:
                    for seg_idx, seg_blocks in remaining:
                        try:
                            _assert_translation_quota_available(user)
                        except QuotaExceededError:
                            _mark_segment_quota_exceeded(seg_idx)
                            break
                        _, res, err, elapsed = _invoke_provider_for_segment(
                            seg_idx, seg_blocks, dict(glossary)
                        )
                        p_in, p_out = total_added_input_tokens, total_added_output_tokens
                        _apply_segment_outcome(seg_idx, res, err, elapsed)
                        d_in = total_added_input_tokens - p_in
                        d_out = total_added_output_tokens - p_out
                        if d_in or d_out:
                            _record_translation_usage(
                                user,
                                add_input_tokens=d_in,
                                add_output_tokens=d_out,
                            )
                else:
                    try:
                        _assert_translation_quota_available(user)
                    except QuotaExceededError:
                        _mark_segment_quota_exceeded(remaining[0][0])
                    else:
                        outcomes_by_idx: dict[
                            int,
                            tuple[
                                SegmentTranslationResult | None,
                                TranslationProviderError | None,
                                int,
                            ],
                        ] = {}
                        with ThreadPoolExecutor(max_workers=effective_workers) as executor:
                            futures = [
                                executor.submit(
                                    _invoke_provider_for_segment,
                                    seg_idx,
                                    seg_blocks,
                                    glossary_snapshot,
                                )
                                for seg_idx, seg_blocks in remaining
                            ]
                            for fut in as_completed(futures):
                                r_idx, r_res, r_err, r_ms = fut.result()
                                outcomes_by_idx[r_idx] = (r_res, r_err, r_ms)
                        p_in, p_out = total_added_input_tokens, total_added_output_tokens
                        for seg_idx, _ in remaining:
                            r_res, r_err, r_ms = outcomes_by_idx[seg_idx]
                            _apply_segment_outcome(seg_idx, r_res, r_err, r_ms)
                        d_in = total_added_input_tokens - p_in
                        d_out = total_added_output_tokens - p_out
                        if d_in or d_out:
                            _record_translation_usage(
                                user,
                                add_input_tokens=d_in,
                                add_output_tokens=d_out,
                            )

        if modified_segments:
            now_ts = timezone.now()
            for seg in modified_segments:
                seg.updated_at = now_ts
            TranslationSegment.objects.bulk_update(
                modified_segments,
                [
                    "status",
                    "translated_blocks",
                    "error_category",
                    "latency_ms",
                    "input_tokens",
                    "output_tokens",
                    "updated_at",
                ],
            )

        # Summarize final artifact & job state directly from in-memory segments
        all_segs = [existing_segments[i] for i in sorted(existing_segments)]
        completed_count = sum(
            1
            for s in all_segs
            if s.status
            in {TranslationSegment.Status.COMPLETED, TranslationSegment.Status.SKIPPED_PASSTHROUGH}
        )
        failed_indices = [
            s.segment_index for s in all_segs if s.status == TranslationSegment.Status.FAILED
        ]

        if failed_indices and completed_count > 0:
            final_status = TranslationArtifact.Status.PARTIAL_FAILED
        elif failed_indices and completed_count == 0:
            final_status = TranslationArtifact.Status.FAILED
        else:
            final_status = TranslationArtifact.Status.COMPLETED

        artifact.status = final_status
        artifact.completed_segments = completed_count
        artifact.failed_segment_indices = failed_indices
        artifact.glossary_json = glossary
        artifact.save(
            update_fields=[
                "status",
                "completed_segments",
                "failed_segment_indices",
                "glossary_json",
                "provider_model",
                "updated_at",
            ]
        )

        all_translated_blocks: list[dict[str, Any]] = []
        for s in all_segs:
            all_translated_blocks.extend(s.translated_blocks or [])

        written_stored = _write_artifact_to_r2(
            artifact,
            source_blocks=source_blocks,
            translated_blocks=all_translated_blocks,
        )

        job.status = final_status
        job.first_segment_latency_ms = first_seg_latency
        job.total_latency_ms = int((time.monotonic() - total_start) * 1000)
        job.error_category = last_error_category if failed_indices else None
        job.completed_at = timezone.now()
        job.save(
            update_fields=[
                "status",
                "first_segment_latency_ms",
                "total_latency_ms",
                "input_tokens",
                "output_tokens",
                "estimated_cost_microusd",
                "error_category",
                "completed_at",
            ]
        )

        return (
            _serialize_artifact_response(
                artifact,
                cache_hit=False,
                job=job,
                preloaded_stored=written_stored,
            ),
            False,
        )


def get_article_translation(
    *,
    user: UserProfile,
    article_id: UUID,
    target_lang: str,
    content_version: int | None = None,
    after_segment_index: int | None = None,
    prompt_version: str = DEFAULT_PROMPT_VERSION,
) -> dict[str, Any] | None:
    """Fetch current translated blocks for an article, enforcing Zone C tenant isolation."""
    validated_lang = validate_bcp47_tag(target_lang)
    article = CanonicalArticle.objects.get(id=article_id)

    assert_can_read_article(
        visibility_zone=article.visibility_zone,
        owner_user_id=article.owner_user_id,
        requesting_user_id=user.id,
    )

    effective_zone = resolve_effective_visibility_zone(article)
    owner = user if effective_zone == CanonicalArticle.VisibilityZone.PRIVATE else None
    cv = content_version or article.content_version

    artifact = TranslationArtifact.objects.filter(
        article=article,
        content_version=cv,
        target_lang=validated_lang,
        prompt_version=prompt_version,
        visibility_zone=effective_zone,
        owner_user=owner,
    ).first()
    if artifact is None:
        return None

    latest_job = artifact.jobs.filter(user=user).order_by("-created_at").first()
    return _serialize_artifact_response(
        artifact,
        cache_hit=artifact.status == TranslationArtifact.Status.COMPLETED,
        job=latest_job,
        after_segment_index=after_segment_index,
    )


def get_translation_job_status(*, user: UserProfile, job_id: UUID) -> dict[str, Any] | None:
    job = TranslationJob.objects.select_related("artifact").filter(id=job_id, user=user).first()
    if job is None:
        return None
    return _serialize_job(job, job.artifact)


def cancel_translation_job(*, user: UserProfile, job_id: UUID) -> dict[str, Any] | None:
    """Cancel an in-progress/queued TranslationJob while preserving completed segments."""
    job = TranslationJob.objects.select_related("artifact").filter(id=job_id, user=user).first()
    if job is None:
        return None
    if job.status in {
        TranslationArtifact.Status.QUEUED,
        TranslationArtifact.Status.IN_PROGRESS,
        TranslationArtifact.Status.PARTIAL_FAILED,
    }:
        job.status = TranslationArtifact.Status.CANCELLED
        job.error_category = "cancelled"
        job.completed_at = timezone.now()
        job.save(update_fields=["status", "error_category", "completed_at"])
        if job.artifact.status != TranslationArtifact.Status.COMPLETED:
            job.artifact.status = TranslationArtifact.Status.CANCELLED
            job.artifact.save(update_fields=["status", "updated_at"])
    return _serialize_job(job, job.artifact)
