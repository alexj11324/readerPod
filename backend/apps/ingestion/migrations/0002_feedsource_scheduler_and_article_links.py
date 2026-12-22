# Change ID: CHG-2026-12-22-PG-FEED-SCHEDULER-01
# Spec 011 Phase 1B (T011) — Lock-Safe Expand Migration (Ingestion)
#
# Exact Forward SQL (PostgreSQL 16 — metadata-only constant-default columns, zero table rewrite):
#   ALTER TABLE ingestion_feed_source
#     ADD COLUMN IF NOT EXISTS route_kind VARCHAR(16) NOT NULL DEFAULT 'direct',
#     ADD COLUMN IF NOT EXISTS effective_tier VARCHAR(16) NOT NULL DEFAULT 'free',
#     ADD COLUMN IF NOT EXISTS direct_fallback_url TEXT NOT NULL DEFAULT '';
#
#   CREATE TABLE IF NOT EXISTS ingestion_feed_source_article (
#     id BIGSERIAL PRIMARY KEY,
#     feed_id UUID NOT NULL REFERENCES ingestion_feed_source(id) ON DELETE CASCADE,
#     article_id UUID NOT NULL REFERENCES library_canonical_article(id) ON DELETE CASCADE,
#     published_at TIMESTAMPTZ NULL,
#     discovered_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
#     CONSTRAINT uniq_feed_source_article UNIQUE (feed_id, article_id)
#   );
#
# Exact Rollback SQL (execute only after application code stops reading/writing these objects
# and after dropping concurrent indexes in ingestion/0003):
#   DROP TABLE IF EXISTS ingestion_feed_source_article;
#   ALTER TABLE ingestion_feed_source
#     DROP COLUMN IF EXISTS route_kind,
#     DROP COLUMN IF EXISTS effective_tier,
#     DROP COLUMN IF EXISTS direct_fallback_url;

import django.db.models.deletion
from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("ingestion", "0001_initial"),
        ("library", "0005_read_progress_state"),
    ]

    operations = [
        migrations.AddField(
            model_name="feedsource",
            name="direct_fallback_url",
            field=models.TextField(blank=True, db_default="", default=""),
        ),
        migrations.AddField(
            model_name="feedsource",
            name="effective_tier",
            field=models.CharField(
                choices=[("free", "Free"), ("pro", "Pro")],
                db_default="free",
                default="free",
                max_length=16,
            ),
        ),
        migrations.AddField(
            model_name="feedsource",
            name="route_kind",
            field=models.CharField(
                choices=[("direct", "Direct"), ("rsshub", "RSSHub")],
                db_default="direct",
                default="direct",
                max_length=16,
            ),
        ),
        migrations.CreateModel(
            name="FeedSourceArticle",
            fields=[
                ("id", models.BigAutoField(primary_key=True, serialize=False)),
                ("published_at", models.DateTimeField(blank=True, null=True)),
                ("discovered_at", models.DateTimeField(auto_now_add=True)),
                (
                    "article",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="feed_source_links",
                        to="library.canonicalarticle",
                    ),
                ),
                (
                    "feed",
                    models.ForeignKey(
                        db_index=False,
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="feed_articles",
                        to="ingestion.feedsource",
                    ),
                ),
            ],
            options={
                "db_table": "ingestion_feed_source_article",
                "constraints": [
                    models.UniqueConstraint(
                        fields=("feed", "article"), name="uniq_feed_source_article"
                    )
                ],
            },
        ),
    ]
