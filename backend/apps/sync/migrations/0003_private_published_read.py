"""No inference/backfill from mutable editions or legacy history."""
from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("sync", "0002_verified_reading_history")]

    operations = [
        migrations.AddField(
            model_name="readinghistoryevent",
            name="published_read_proof_sha256",
            field=models.CharField(editable=False, max_length=64, null=True),
        ),
        migrations.AddField(
            model_name="readinghistoryevent",
            name="published_content_version",
            field=models.PositiveIntegerField(editable=False, null=True),
        ),
    ]
