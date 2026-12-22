"""Django Admin curation, source licensing audit, and Jev decision diagnostics (Issue #11 §2 & §4C)."""

from __future__ import annotations

from django.contrib import admin
from django.http import HttpResponse

from apps.discovery.models import (
    ArticleDecision,
    ArticleDiscoveryEvidence,
    ArticlePairRelation,
    AuthorArticle,
    AuthorEnrichmentJob,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    CuratorProfile,
    DiscoverDailyRunLedger,
    DiscoverRecommendationSnapshot,
    DiscoverySource,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    ProviderCallLedger,
    PublisherProfile,
)
from apps.discovery.publication_withdrawal import WithdrawalUnavailable, withdraw_publication


class _PublicationAdmin(admin.ModelAdmin):
    def save_model(self, request, obj, form, change):
        # Use the locked, persisted identity, never an address supplied in this edit.
        target = None
        if change and self.withdraws(obj, form.changed_data):
            target = self.model.objects.select_for_update().get(pk=obj.pk)
        super().save_model(request, obj, form, change)
        if target is not None:
            withdraw_publication(target)

    def changeform_view(self, request, *args, **kwargs):
        try:
            return super().changeform_view(request, *args, **kwargs)
        except WithdrawalUnavailable:
            # Catch outside Django Admin's transaction so a failed CAS rolls the edit back.
            return HttpResponse(
                "Could not confirm the publication withdrawal. Reload and retry the edit.",
                status=503, content_type="text/plain",
            )


@admin.register(DiscoverySource)
class DiscoverySourceAdmin(_PublicationAdmin):
    def withdraws(self, obj, changed):
        return "is_withdrawn" in changed and obj.is_withdrawn

    list_display = (
        "name",
        "source_kind",
        "source_category",
        "site_domain",
        "display_scope",
        "is_active",
        "is_withdrawn",
        "poll_interval_minutes",
        "consecutive_failures",
        "last_polled_at",
    )
    list_filter = ("source_kind", "source_category", "display_scope", "is_active", "is_withdrawn")
    search_fields = ("name", "site_domain", "feed_url")
    readonly_fields = ("created_at", "updated_at")


@admin.register(CatalogItem)
class CatalogItemAdmin(_PublicationAdmin):
    def withdraws(self, obj, changed):
        return (
            obj.content_kind == CatalogItem.ContentKind.ARTICLE
            and "rights_state" in changed
            and obj.rights_state in {
                CatalogItem.RightsState.WITHDRAWN,
                CatalogItem.RightsState.PARTIAL_PREVIEW,
                CatalogItem.RightsState.ACCESS_RESTRICTED,
                CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL,
            }
        )

    list_display = (
        "title",
        "source_domain",
        "content_kind",
        "rights_state",
        "triage_action",
        "quality_score",
        "detected_language",
        "published_at",
        "is_dead_link",
        "is_suppressed",
    )
    list_filter = ("content_kind", "rights_state", "triage_action", "detected_language", "is_timeless_classic", "is_dead_link", "is_suppressed")
    search_fields = ("title", "canonical_url", "source_domain", "source_name", "external_guid")
    readonly_fields = ("created_at", "updated_at", "discovered_at")


@admin.register(ArticleDecision)
class ArticleDecisionAdmin(admin.ModelAdmin):
    list_display = (
        "catalog_item",
        "model_id",
        "question_set_version",
        "evidence_level",
        "triage_action",
        "primary_topic",
        "composite_score",
        "input_tokens",
        "estimated_cost_usd",
        "status",
        "manually_overridden",
        "created_at",
    )
    list_filter = ("status", "triage_action", "evidence_level", "model_id", "question_set_version", "manually_overridden")
    search_fields = ("catalog_item__title", "idempotency_key", "request_correlation_id")
    readonly_fields = ("created_at", "updated_at")


@admin.register(ArticlePairRelation)
class ArticlePairRelationAdmin(admin.ModelAdmin):
    list_display = (
        "source_item",
        "target_item",
        "direction_mode",
        "relation_choice",
        "validated_duplicate",
        "related_score",
        "model_id",
        "manually_overridden",
        "created_at",
    )
    list_filter = ("direction_mode", "relation_choice", "validated_duplicate", "manually_overridden")
    search_fields = ("pair_key", "source_item__title", "target_item__title")


@admin.register(DiscoverDailyRunLedger)
class DiscoverDailyRunLedgerAdmin(admin.ModelAdmin):
    readonly_fields = ("per_source_metrics",)

    list_display = (
        "run_date",
        "status",
        "sources_synced",
        "sources_skipped_inactive",
        "raw_candidates",
        "items_created",
        "jev_calls",
        "jev_estimated_cost_usd",
        "translation_calls",
        "summary_calls",
        "tts_calls",
        "stt_calls",
        "embedding_calls",
        "google_ranking_calls",
        "paid_search_calls",
    )
    list_filter = ("status",)
    ordering = ("-run_date",)


@admin.register(ProviderCallLedger)
class ProviderCallLedgerAdmin(admin.ModelAdmin):
    list_display = (
        "provider",
        "model_id",
        "task_kind",
        "budget_bucket",
        "billing_month",
        "input_tokens",
        "estimated_cost_usd",
        "http_status",
        "succeeded",
        "created_at",
    )
    list_filter = ("provider", "task_kind", "budget_bucket", "billing_month", "succeeded")
    ordering = ("-created_at",)


@admin.register(AuthorProfile)
class AuthorProfileAdmin(admin.ModelAdmin):
    list_display = (
        "display_name",
        "primary_domain",
        "enrichment_layer",
        "enrichment_status",
        "article_count",
        "identity_conflict",
        "last_enriched_at",
        "verified_at",
    )
    list_filter = ("identity_conflict", "enrichment_layer", "enrichment_status")
    search_fields = ("display_name", "normalized_name", "primary_domain")
    readonly_fields = ("created_at", "updated_at")


@admin.register(PublisherProfile)
class PublisherProfileAdmin(admin.ModelAdmin):
    list_display = (
        "display_name",
        "domain",
        "brand_color_hex",
        "brand_color_source",
        "logo_source",
        "is_multi_author",
        "rsshub_namespace",
        "firecrawl_attempted_at",
        "verified_at",
    )
    list_filter = ("is_multi_author", "brand_color_source", "logo_source")
    search_fields = (
        "display_name",
        "domain",
        "rsshub_namespace",
        "brand_color_hex",
        "brand_color_source",
        "logo_source",
        "brand_industry",
    )
    readonly_fields = ("created_at", "updated_at", "firecrawl_attempted_at")


@admin.register(AuthorIdentity)
class AuthorIdentityAdmin(admin.ModelAdmin):
    list_display = (
        "author",
        "domain",
        "platform",
        "profile_slug",
        "rsshub_route",
        "verified_at",
    )
    list_filter = ("platform",)
    search_fields = ("author__display_name", "domain", "profile_slug", "profile_url", "rsshub_route")
    readonly_fields = ("created_at", "updated_at")


@admin.register(AuthorArticle)
class AuthorArticleAdmin(admin.ModelAdmin):
    list_display = (
        "title",
        "author",
        "source_domain",
        "acquisition_layer",
        "published_at",
        "reading_time_minutes",
    )
    list_filter = ("acquisition_layer",)
    search_fields = ("title", "canonical_url", "source_domain", "author__display_name")
    readonly_fields = ("created_at", "updated_at")


@admin.register(AuthorEnrichmentJob)
class AuthorEnrichmentJobAdmin(admin.ModelAdmin):
    list_display = (
        "requested_name",
        "requested_domain",
        "status",
        "layer_used",
        "articles_discovered",
        "started_at",
        "completed_at",
    )
    list_filter = ("status", "layer_used")
    search_fields = ("requested_name", "requested_domain", "requested_article_url", "idempotency_key")
    readonly_fields = ("created_at",)


admin.site.register(CuratorProfile)
admin.site.register(ArticleDiscoveryEvidence)
admin.site.register(ExternalTrendSignal)
admin.site.register(PlatformEngagementSignal)
admin.site.register(DiscoverRecommendationSnapshot)
