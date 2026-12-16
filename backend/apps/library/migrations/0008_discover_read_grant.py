"""Additive only; never infer grants for existing saves."""
from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("library", "0007_marked_unread_fence")]

    operations = [
        migrations.AddField(
            model_name="libraryitem",
            name="discover_read_grant",
            field=models.JSONField(editable=False, null=True),
        ),
    ]
