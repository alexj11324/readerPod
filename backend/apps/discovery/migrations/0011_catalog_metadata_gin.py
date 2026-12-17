from django.db import migrations


def _index_state(schema_editor, index_name: str) -> tuple[bool, bool] | None:
    with schema_editor.connection.cursor() as cursor:
        cursor.execute(
            "SELECT idx.indisvalid, idx.indisready "
            "FROM pg_class cls "
            "JOIN pg_namespace ns ON ns.oid = cls.relnamespace "
            "JOIN pg_index idx ON idx.indexrelid = cls.oid "
            "WHERE ns.nspname = 'public' AND cls.relname = %s",
            [index_name],
        )
        row = cursor.fetchone()
    return (bool(row[0]), bool(row[1])) if row else None


def _index_is_usable(state: tuple[bool, bool] | None) -> bool:
    return bool(state and state[0] and state[1])


def _ensure_json_gin_index(schema_editor, index_name: str, column_name: str) -> None:
    state = _index_state(schema_editor, index_name)
    if state is not None and not _index_is_usable(state):
        schema_editor.execute(f"DROP INDEX CONCURRENTLY IF EXISTS {index_name};")
        state = None
    if _index_is_usable(state):
        return
    schema_editor.execute(
        f"CREATE INDEX CONCURRENTLY IF NOT EXISTS {index_name} "
        f"ON discovery_catalog_item USING gin ({column_name} jsonb_path_ops);"
    )


def apply_metadata_gin(apps, schema_editor) -> None:
    """Index exact topic/author JSON containment recall without a full-catalog Python scan."""
    if schema_editor.connection.vendor != "postgresql":
        return

    _ensure_json_gin_index(schema_editor, "discovery_catalog_topics_gin", "topics")
    _ensure_json_gin_index(schema_editor, "discovery_catalog_authors_gin", "authors")


def reverse_metadata_gin(apps, schema_editor) -> None:
    if schema_editor.connection.vendor != "postgresql":
        return

    schema_editor.execute("DROP INDEX CONCURRENTLY IF EXISTS discovery_catalog_topics_gin;")
    schema_editor.execute("DROP INDEX CONCURRENTLY IF EXISTS discovery_catalog_authors_gin;")


class Migration(migrations.Migration):
    atomic = False

    dependencies = [
        ("discovery", "0010_feedback_event_ordering"),
    ]

    operations = [
        migrations.RunPython(apply_metadata_gin, reverse_code=reverse_metadata_gin),
    ]
