from django.db import migrations


def _tin_available(schema_editor) -> bool:
    with schema_editor.connection.cursor() as cursor:
        cursor.execute("SELECT 1 FROM pg_available_extensions WHERE name = 'tin'")
        return cursor.fetchone() is not None


def _tin_index_state(schema_editor, index_name: str) -> tuple[bool, bool] | None:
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


def _tin_index_is_usable(state: tuple[bool, bool] | None) -> bool:
    return bool(state and state[0] and state[1])


def _ensure_tin_index(schema_editor, index_name: str, column_name: str) -> None:
    state = _tin_index_state(schema_editor, index_name)
    if state is not None and not _tin_index_is_usable(state):
        schema_editor.execute(f"DROP INDEX CONCURRENTLY IF EXISTS {index_name};")
        state = None
    if _tin_index_is_usable(state):
        return
    schema_editor.execute(
        f"CREATE INDEX CONCURRENTLY IF NOT EXISTS {index_name} "
        f"ON discovery_catalog_item USING tin ({column_name});"
    )


def apply_tin_bm25(apps, schema_editor) -> None:
    """Enable PlanetScale TIN BM25 catalog indexes when the managed extension is available."""
    if schema_editor.connection.vendor != "postgresql" or not _tin_available(schema_editor):
        return

    schema_editor.execute("CREATE EXTENSION IF NOT EXISTS tin;")
    _ensure_tin_index(schema_editor, "discovery_catalog_title_tin", "title")
    _ensure_tin_index(schema_editor, "discovery_catalog_summary_tin", "summary")


def reverse_tin_bm25(apps, schema_editor) -> None:
    if schema_editor.connection.vendor != "postgresql":
        return

    schema_editor.execute("DROP INDEX CONCURRENTLY IF EXISTS discovery_catalog_title_tin;")
    schema_editor.execute("DROP INDEX CONCURRENTLY IF EXISTS discovery_catalog_summary_tin;")


class Migration(migrations.Migration):
    atomic = False

    dependencies = [
        ("discovery", "0008_remove_discover_source_license_gate"),
    ]

    operations = [
        migrations.RunPython(apply_tin_bm25, reverse_code=reverse_tin_bm25),
    ]
