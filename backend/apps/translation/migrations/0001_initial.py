import uuid
from typing import ClassVar

import django.db.models.deletion
from django.db import migrations, models


class Migration(migrations.Migration):
    initial = True

    dependencies: ClassVar[list[tuple[str, str]]] = [
        ("accounts", "0001_initial"),
        ("discovery", "0001_initial"),
        ("library", "0001_initial"),
    ]

    operations: ClassVar[list] = [
        migrations.CreateModel(
            name="UserLanguagePreference",
            fields=[
                (
                    "user",
                    models.OneToOneField(
                        on_delete=django.db.models.deletion.CASCADE,
                        primary_key=True,
                        related_name="language_preference",
                        serialize=False,
                        to="accounts.userprofile",
                    ),
                ),
                (
                    "default_reader_mode",
                    models.CharField(
                        choices=[
                            ("original", "Original"),
                            ("full_translation", "Full Translation"),
                            ("bilingual", "Bilingual"),
                        ],
                        default="original",
                        max_length=24,
                    ),
                ),
                ("translate_discover_cards", models.BooleanField(default=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
            ],
            options={
                "db_table": "translation_user_language_preference",
            },
        ),
        migrations.CreateModel(
            name="DiscoverCardTranslation",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("content_version", models.PositiveIntegerField(default=1)),
                ("source_lang", models.CharField(default="en", max_length=16)),
                ("target_lang", models.CharField(db_index=True, max_length=16)),
                ("translated_title", models.TextField()),
                ("translated_summary", models.TextField(blank=True, default="")),
                ("disclosure_label", models.CharField(max_length=128)),
                ("provider_model", models.CharField(default="cf-ai-gateway/default", max_length=128)),
                ("prompt_version", models.CharField(default="v1", max_length=16)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                (
                    "catalog_item",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="card_translations",
                        to="discovery.catalogitem",
                    ),
                ),
            ],
            options={
                "db_table": "translation_discover_card",
            },
        ),
        migrations.CreateModel(
            name="TranslationArtifact",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("content_version", models.PositiveIntegerField(default=1)),
                ("source_lang", models.CharField(default="en", max_length=16)),
                ("target_lang", models.CharField(db_index=True, max_length=16)),
                (
                    "visibility_zone",
                    models.CharField(
                        choices=[("public", "Zone A (Public)"), ("private", "Zone C (Private)")],
                        default="public",
                        max_length=16,
                    ),
                ),
                ("prompt_version", models.CharField(default="v1", max_length=16)),
                ("provider_model", models.CharField(default="cf-ai-gateway/default", max_length=128)),
                (
                    "status",
                    models.CharField(
                        choices=[
                            ("queued", "Queued"),
                            ("in_progress", "In Progress"),
                            ("partial_failed", "Partial Failed"),
                            ("completed", "Completed"),
                            ("cancelled", "Cancelled"),
                            ("failed", "Failed"),
                        ],
                        default="queued",
                        max_length=24,
                    ),
                ),
                ("total_segments", models.PositiveIntegerField(default=0)),
                ("completed_segments", models.PositiveIntegerField(default=0)),
                ("failed_segment_indices", models.JSONField(default=list)),
                ("glossary_json", models.JSONField(default=dict)),
                ("r2_translation_key", models.TextField()),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                (
                    "article",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="translation_artifacts",
                        to="library.canonicalarticle",
                    ),
                ),
                (
                    "owner_user",
                    models.ForeignKey(
                        blank=True,
                        null=True,
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="private_translation_artifacts",
                        to="accounts.userprofile",
                    ),
                ),
            ],
            options={
                "db_table": "translation_article_cache",
            },
        ),
        migrations.CreateModel(
            name="TranslationSegment",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("segment_index", models.PositiveIntegerField()),
                ("locator_ids", models.JSONField(default=list)),
                (
                    "status",
                    models.CharField(
                        choices=[
                            ("pending", "Pending"),
                            ("completed", "Completed"),
                            ("failed", "Failed"),
                            ("skipped_passthrough", "Skipped Passthrough"),
                        ],
                        default="pending",
                        max_length=24,
                    ),
                ),
                ("translated_blocks", models.JSONField(default=list)),
                ("error_category", models.CharField(blank=True, max_length=64, null=True)),
                ("latency_ms", models.PositiveIntegerField(blank=True, null=True)),
                ("input_tokens", models.PositiveIntegerField(default=0)),
                ("output_tokens", models.PositiveIntegerField(default=0)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                (
                    "artifact",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="segments",
                        to="translation.translationartifact",
                    ),
                ),
            ],
            options={
                "db_table": "translation_segment",
                "ordering": ["segment_index"],
            },
        ),
        migrations.CreateModel(
            name="TranslationJob",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("idempotency_key", models.CharField(db_index=True, max_length=128)),
                ("target_lang", models.CharField(max_length=16)),
                ("priority_locator_id", models.CharField(blank=True, max_length=48, null=True)),
                (
                    "status",
                    models.CharField(
                        choices=[
                            ("queued", "Queued"),
                            ("in_progress", "In Progress"),
                            ("partial_failed", "Partial Failed"),
                            ("completed", "Completed"),
                            ("cancelled", "Cancelled"),
                            ("failed", "Failed"),
                        ],
                        default="queued",
                        max_length=24,
                    ),
                ),
                ("first_segment_latency_ms", models.PositiveIntegerField(blank=True, null=True)),
                ("total_latency_ms", models.PositiveIntegerField(blank=True, null=True)),
                ("input_tokens", models.PositiveIntegerField(default=0)),
                ("output_tokens", models.PositiveIntegerField(default=0)),
                ("estimated_cost_microusd", models.PositiveIntegerField(default=0)),
                ("error_category", models.CharField(blank=True, max_length=64, null=True)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                ("completed_at", models.DateTimeField(blank=True, null=True)),
                (
                    "article",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="translation_jobs",
                        to="library.canonicalarticle",
                    ),
                ),
                (
                    "artifact",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="jobs",
                        to="translation.translationartifact",
                    ),
                ),
                (
                    "user",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="translation_jobs",
                        to="accounts.userprofile",
                    ),
                ),
            ],
            options={
                "db_table": "translation_job",
            },
        ),
        migrations.CreateModel(
            name="TranslationQuotaLedger",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("period_key", models.CharField(max_length=16)),
                ("input_tokens", models.BigIntegerField(default=0)),
                ("output_tokens", models.BigIntegerField(default=0)),
                ("estimated_cost_microusd", models.BigIntegerField(default=0)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                (
                    "user",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="translation_quota_ledgers",
                        to="accounts.userprofile",
                    ),
                ),
            ],
            options={
                "db_table": "translation_quota_ledger",
            },
        ),
        migrations.AddConstraint(
            model_name="discovercardtranslation",
            constraint=models.UniqueConstraint(
                fields=("catalog_item", "content_version", "target_lang", "prompt_version"),
                name="uniq_discover_card_translation",
            ),
        ),
        migrations.AddConstraint(
            model_name="translationartifact",
            constraint=models.UniqueConstraint(
                condition=models.Q(("visibility_zone", "public")),
                fields=("article", "content_version", "target_lang", "prompt_version"),
                name="uniq_public_translation_artifact",
            ),
        ),
        migrations.AddConstraint(
            model_name="translationartifact",
            constraint=models.UniqueConstraint(
                condition=models.Q(("visibility_zone", "private")),
                fields=("owner_user", "article", "content_version", "target_lang", "prompt_version"),
                name="uniq_private_translation_artifact",
            ),
        ),
        migrations.AddConstraint(
            model_name="translationsegment",
            constraint=models.UniqueConstraint(
                fields=("artifact", "segment_index"),
                name="uniq_translation_artifact_segment_index",
            ),
        ),
        migrations.AddConstraint(
            model_name="translationjob",
            constraint=models.UniqueConstraint(
                fields=("user", "idempotency_key"),
                name="uniq_user_translation_idempotency_key",
            ),
        ),
        migrations.AddConstraint(
            model_name="translationquotaledger",
            constraint=models.UniqueConstraint(
                fields=("user", "period_key"),
                name="uniq_user_translation_quota_period",
            ),
        ),
    ]
