from django.db import migrations


def _tin_available(schema_editor) -> bool:
    with schema_editor.connection.cursor() as cursor:
        cursor.execute("SELECT 1 FROM pg_available_extensions WHERE name = 'tin'")
        return cursor.fetchone() is not None


def apply_tin_bm25(apps, schema_editor) -> None:
    """Enable PlanetScale TIN BM25 catalog indexes when the managed extension is available."""
    if schema_editor.connection.vendor != "postgresql" or not _tin_available(schema_editor):
        return

    schema_editor.execute("CREATE EXTENSION IF NOT EXISTS tin;")
    schema_editor.execute(
        "CREATE INDEX CONCURRENTLY IF NOT EXISTS discovery_catalog_title_tin "
        "ON discovery_catalog_item USING tin (title);"
    )
    schema_editor.execute(
        "CREATE INDEX CONCURRENTLY IF NOT EXISTS discovery_catalog_summary_tin "
        "ON discovery_catalog_item USING tin (summary);"
    )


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
