# Generated for ordered Discover feedback replication.

from django.db import migrations, models
from django.db.models.functions import Now


class Migration(migrations.Migration):

    dependencies = [
        ("discovery", "0009_catalog_tin_bm25"),
    ]

    operations = [
        migrations.AddField(
            model_name="userdiscoveryfeedback",
            name="event_at",
            field=models.DateTimeField(blank=True, null=True),
        ),
        migrations.AddField(
            model_name="userdiscoveryfeedback",
            name="updated_at",
            field=models.DateTimeField(auto_now=True, db_default=Now()),
        ),
    ]
