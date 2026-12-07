import uuid
from typing import ClassVar

import django.db.models.deletion
import django.utils.timezone
from django.db import migrations, models


class Migration(migrations.Migration):
    initial = True

    dependencies: ClassVar[list[tuple[str, str]]] = [
        ("accounts", "0001_initial"),
        ("library", "0001_initial"),
    ]

    operations: ClassVar[list] = [
        migrations.CreateModel(
            name="DiscoverySource",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                (
                    "source_kind",
                    models.CharField(
                        choices=[
                            ("rss", "RSS / Atom Feed"),
                            ("hn_api", "Hacker News Public API"),
                            ("editorial_seed", "Editorial Seed"),
                        ],
                        default="rss",
                        max_length=24,
                    ),
                ),
                ("name", models.CharField(max_length=255)),
                ("feed_url", models.TextField(unique=True)),
                ("site_domain", models.CharField(db_index=True, max_length=255)),
                ("default_topics", models.JSONField(default=list)),
                ("language_hint", models.CharField(default="en", max_length=16)),
                ("is_active", models.BooleanField(db_index=True, default=True)),
                ("poll_interval_minutes", models.PositiveIntegerField(default=60)),
                ("etag", models.CharField(blank=True, max_length=255, null=True)),
                ("last_modified", models.CharField(blank=True, max_length=255, null=True)),
                ("consecutive_failures", models.PositiveIntegerField(default=0)),
                ("last_polled_at", models.DateTimeField(blank=True, null=True)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
            ],
            options={
                "db_table": "discovery_source",
            },
        ),
        migrations.CreateModel(
            name="CatalogItem",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("canonical_url", models.TextField()),
                ("url_hash", models.CharField(max_length=64, unique=True)),
                ("title", models.TextField()),
                ("summary", models.TextField(blank=True, default="")),
                ("cover_image_url", models.TextField(blank=True, null=True)),
                ("authors", models.JSONField(default=list)),
                ("source_name", models.CharField(max_length=255)),
                ("source_domain", models.CharField(db_index=True, max_length=255)),
                ("detected_language", models.CharField(db_index=True, default="en", max_length=16)),
                ("topics", models.JSONField(default=list)),
                ("reading_time_minutes", models.PositiveIntegerField(default=5)),
                ("published_at", models.DateTimeField(db_index=True, default=django.utils.timezone.now)),
                ("quality_score", models.FloatField(db_index=True, default=0.75)),
                ("is_timeless_classic", models.BooleanField(db_index=True, default=False)),
                ("is_dead_link", models.BooleanField(db_index=True, default=False)),
                ("is_suppressed", models.BooleanField(db_index=True, default=False)),
                ("last_checked_at", models.DateTimeField(blank=True, null=True)),
                ("embedding", models.JSONField(blank=True, null=True)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                (
                    "article",
                    models.OneToOneField(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="catalog_item",
                        to="library.canonicalarticle",
                    ),
                ),
                (
                    "source",
                    models.ForeignKey(
                        blank=True,
                        null=True,
                        on_delete=django.db.models.deletion.SET_NULL,
                        related_name="catalog_items",
                        to="discovery.discoverysource",
                    ),
                ),
            ],
            options={
                "db_table": "discovery_catalog_item",
            },
        ),
        migrations.CreateModel(
            name="EditorialPick",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                (
                    "section_key",
                    models.CharField(
                        choices=[("top_picks", "Top Picks"), ("timeless_classics", "Timeless Classics")],
                        db_index=True,
                        default="top_picks",
                        max_length=32,
                    ),
                ),
                ("curator_note", models.CharField(blank=True, default="", max_length=200)),
                ("priority", models.IntegerField(default=100)),
                ("starts_at", models.DateTimeField(db_index=True, default=django.utils.timezone.now)),
                ("ends_at", models.DateTimeField(blank=True, db_index=True, null=True)),
                ("is_active", models.BooleanField(default=True)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                (
                    "catalog_item",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="editorial_picks",
                        to="discovery.catalogitem",
                    ),
                ),
            ],
            options={
                "db_table": "discovery_editorial_pick",
                "ordering": ["priority", "-starts_at"],
            },
        ),
        migrations.CreateModel(
            name="ExternalTrendSignal",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                ("provider", models.CharField(db_index=True, default="hacker_news", max_length=32)),
                ("external_item_id", models.CharField(max_length=64)),
                ("external_rank", models.PositiveIntegerField(default=1)),
                ("external_score", models.IntegerField(default=0)),
                ("captured_at", models.DateTimeField(db_index=True, default=django.utils.timezone.now)),
                (
                    "catalog_item",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="external_trend_signals",
                        to="discovery.catalogitem",
                    ),
                ),
            ],
            options={
                "db_table": "discovery_external_trend_signal",
            },
        ),
        migrations.CreateModel(
            name="PlatformEngagementSignal",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                (
                    "window_bucket",
                    models.CharField(choices=[("24h", "24 Hours"), ("7d", "7 Days")], default="24h", max_length=16),
                ),
                ("unique_valid_reads", models.PositiveIntegerField(default=0)),
                ("unique_completions", models.PositiveIntegerField(default=0)),
                ("unique_favorites", models.PositiveIntegerField(default=0)),
                ("unique_highlights", models.PositiveIntegerField(default=0)),
                ("unique_shares", models.PositiveIntegerField(default=0)),
                ("unique_valid_listens", models.PositiveIntegerField(default=0)),
                ("decayed_score", models.FloatField(db_index=True, default=0.0)),
                ("meets_min_threshold", models.BooleanField(db_index=True, default=False)),
                ("computed_at", models.DateTimeField(default=django.utils.timezone.now)),
                (
                    "catalog_item",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="engagement_signals",
                        to="discovery.catalogitem",
                    ),
                ),
            ],
            options={
                "db_table": "discovery_engagement_signal",
            },
        ),
        migrations.CreateModel(
            name="UserPreference",
            fields=[
                (
                    "user",
                    models.OneToOneField(
                        on_delete=django.db.models.deletion.CASCADE,
                        primary_key=True,
                        related_name="discovery_preference",
                        serialize=False,
                        to="accounts.userprofile",
                    ),
                ),
                ("personalization_enabled", models.BooleanField(default=True)),
                ("preferred_topics", models.JSONField(default=list)),
                ("interest_embedding", models.JSONField(blank=True, null=True)),
                ("last_reset_at", models.DateTimeField(blank=True, null=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
            ],
            options={
                "db_table": "discovery_user_preference",
            },
        ),
        migrations.CreateModel(
            name="UserSignal",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                (
                    "event_type",
                    models.CharField(
                        choices=[
                            ("valid_read", "Valid Read"),
                            ("completion", "Completion"),
                            ("favorite", "Favorite"),
                            ("highlight", "Highlight"),
                            ("share", "Share"),
                            ("valid_listen", "Valid Listen"),
                        ],
                        max_length=24,
                    ),
                ),
                ("dwell_seconds", models.PositiveIntegerField(blank=True, null=True)),
                ("is_anomaly_flagged", models.BooleanField(db_index=True, default=False)),
                ("created_at", models.DateTimeField(db_index=True, default=django.utils.timezone.now)),
                (
                    "catalog_item",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="user_signals",
                        to="discovery.catalogitem",
                    ),
                ),
                (
                    "user",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="discovery_signals",
                        to="accounts.userprofile",
                    ),
                ),
            ],
            options={
                "db_table": "discovery_engagement_dedup",
            },
        ),
        migrations.CreateModel(
            name="UserDiscoveryFeedback",
            fields=[
                ("id", models.UUIDField(default=uuid.uuid4, editable=False, primary_key=True, serialize=False)),
                (
                    "target_type",
                    models.CharField(
                        choices=[("article", "Article"), ("author", "Author"), ("source", "Source"), ("topic", "Topic")],
                        max_length=16,
                    ),
                ),
                ("target_value", models.CharField(max_length=255)),
                ("feedback_kind", models.CharField(default="not_interested", max_length=24)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                (
                    "user",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="discovery_feedback",
                        to="accounts.userprofile",
                    ),
                ),
            ],
            options={
                "db_table": "discovery_user_feedback",
            },
        ),
        migrations.AddConstraint(
            model_name="externaltrendsignal",
            constraint=models.UniqueConstraint(
                fields=("provider", "external_item_id"),
                name="uniq_external_trend_provider_item",
            ),
        ),
        migrations.AddConstraint(
            model_name="platformengagementsignal",
            constraint=models.UniqueConstraint(
                fields=("catalog_item", "window_bucket"),
                name="uniq_engagement_catalog_window",
            ),
        ),
        migrations.AddConstraint(
            model_name="usersignal",
            constraint=models.UniqueConstraint(
                fields=("user", "catalog_item", "event_type"),
                name="uniq_user_catalog_event_type",
            ),
        ),
        migrations.AddConstraint(
            model_name="userdiscoveryfeedback",
            constraint=models.UniqueConstraint(
                fields=("user", "target_type", "target_value"),
                name="uniq_user_feedback_target",
            ),
        ),
    ]
