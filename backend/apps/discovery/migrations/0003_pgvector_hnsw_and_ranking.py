from django.db import migrations, models


def apply_pgvector_hnsw(apps, schema_editor) -> None:
    """Enable pgvector and create 768-dim HNSW cosine index on PostgreSQL only."""
    if schema_editor.connection.vendor != "postgresql":
        return

    schema_editor.execute("CREATE EXTENSION IF NOT EXISTS vector;")
    schema_editor.execute(
        "ALTER TABLE discovery_catalog_item "
        "ADD COLUMN IF NOT EXISTS embedding_vec vector(768);"
    )
    schema_editor.execute(
        "CREATE INDEX IF NOT EXISTS discovery_catalog_embedding_hnsw_idx "
        "ON discovery_catalog_item USING hnsw (embedding_vec vector_cosine_ops);"
    )


def reverse_pgvector_hnsw(apps, schema_editor) -> None:
    """Drop HNSW index and embedding_vec column on PostgreSQL only."""
    if schema_editor.connection.vendor != "postgresql":
        return

    schema_editor.execute("DROP INDEX IF EXISTS discovery_catalog_embedding_hnsw_idx;")
    schema_editor.execute(
        "ALTER TABLE discovery_catalog_item DROP COLUMN IF EXISTS embedding_vec;"
    )


class Migration(migrations.Migration):

    dependencies = [
        ("discovery", "0002_author_and_publisher_profiles"),
    ]

    operations = [
        migrations.AddField(
            model_name="catalogitem",
            name="embedding_model",
            field=models.CharField(blank=True, default="", max_length=128),
        ),
        migrations.AddField(
            model_name="catalogitem",
            name="embedding_updated_at",
            field=models.DateTimeField(blank=True, db_index=True, null=True),
        ),
        migrations.AddField(
            model_name="catalogitem",
            name="ranking_features",
            field=models.JSONField(blank=True, default=dict),
        ),
        migrations.RunPython(
            apply_pgvector_hnsw,
            reverse_code=reverse_pgvector_hnsw,
        ),
    ]
