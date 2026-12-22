# Change ID: CHG-2026-12-22-PG-FEED-SCHEDULER-01
# Spec 011 Phase 1B (T011) — Lock-Safe Concurrent Indexes (atomic = False)
#
# Exact Forward SQL (PostgreSQL 16 — non-blocking concurrent index builds with invalid-index cleanup):
#   CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_feed_source_due_tier_poll
#     ON ingestion_feed_source (effective_tier, next_poll_at ASC, created_at ASC);
#
#   CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_feed_source_article_recent
#     ON ingestion_feed_source_article (feed_id, published_at DESC NULLS LAST, discovered_at DESC);
#
# Exact Rollback SQL (PostgreSQL 16 — non-blocking concurrent index drops):
#   DROP INDEX CONCURRENTLY IF EXISTS idx_feed_source_due_tier_poll;
#   DROP INDEX CONCURRENTLY IF EXISTS idx_feed_source_article_recent;

from django.db import migrations

_INDEX_SPECS: tuple[tuple[str, str, str, str], ...] = (
    (
        "idx_feed_source_due_tier_poll",
        "ingestion_feed_source",
        "effective_tier, next_poll_at ASC, created_at ASC",
        "effective_tier, next_poll_at ASC, created_at ASC",
    ),
    (
        "idx_feed_source_article_recent",
        "ingestion_feed_source_article",
        "feed_id, published_at DESC NULLS LAST, discovered_at DESC",
        # SQLite does not accept NULLS LAST in CREATE INDEX, and DESC sorts NULLs last natively.
        "feed_id, published_at DESC, discovered_at DESC",
    ),
)


def _pg_index_state(schema_editor, index_name: str) -> tuple[bool, bool] | None:
    with schema_editor.connection.cursor() as cursor:
        cursor.execute(
            "SELECT idx.indisvalid, idx.indisready "
            "FROM pg_class cls "
            "JOIN pg_namespace ns ON ns.oid = cls.relnamespace "
            "JOIN pg_index idx ON idx.indexrelid = cls.oid "
            "WHERE ns.nspname = current_schema() AND cls.relname = %s",
            [index_name],
        )
        row = cursor.fetchone()
    return (bool(row[0]), bool(row[1])) if row else None


def _index_is_usable(state: tuple[bool, bool] | None) -> bool:
    return bool(state and state[0] and state[1])


def _ensure_pg_concurrent_index(
    schema_editor,
    index_name: str,
    table_name: str,
    columns_sql: str,
) -> None:
    state = _pg_index_state(schema_editor, index_name)
    if state is not None and not _index_is_usable(state):
        schema_editor.execute(f"DROP INDEX CONCURRENTLY IF EXISTS {index_name};")
        state = None
    if _index_is_usable(state):
        return
    schema_editor.execute(
        f"CREATE INDEX CONCURRENTLY IF NOT EXISTS {index_name} "
        f"ON {table_name} ({columns_sql});"
    )


def apply_scheduler_concurrent_indexes(apps, schema_editor) -> None:
    """Build scheduler & warm-backfill composite indexes without table locks."""
    vendor = schema_editor.connection.vendor
    if vendor == "postgresql":
        for index_name, table_name, pg_columns_sql, _sqlite_columns_sql in _INDEX_SPECS:
            _ensure_pg_concurrent_index(schema_editor, index_name, table_name, pg_columns_sql)
        return

    if vendor == "sqlite":
        for index_name, table_name, _pg_columns_sql, sqlite_columns_sql in _INDEX_SPECS:
            schema_editor.execute(
                f"CREATE INDEX IF NOT EXISTS {index_name} ON {table_name} ({sqlite_columns_sql});"
            )


def reverse_scheduler_concurrent_indexes(apps, schema_editor) -> None:
    vendor = schema_editor.connection.vendor
    if vendor == "postgresql":
        for index_name, _table_name, _pg_columns_sql, _sqlite_columns_sql in _INDEX_SPECS:
            schema_editor.execute(f"DROP INDEX CONCURRENTLY IF EXISTS {index_name};")
        return

    if vendor == "sqlite":
        for index_name, _table_name, _pg_columns_sql, _sqlite_columns_sql in _INDEX_SPECS:
            schema_editor.execute(f"DROP INDEX IF EXISTS {index_name};")


class Migration(migrations.Migration):
    atomic = False

    dependencies = [
        ("ingestion", "0002_feedsource_scheduler_and_article_links"),
    ]

    operations = [
        migrations.RunPython(
            apply_scheduler_concurrent_indexes,
            reverse_code=reverse_scheduler_concurrent_indexes,
        ),
    ]
