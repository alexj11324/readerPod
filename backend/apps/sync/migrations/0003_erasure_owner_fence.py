from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("sync", "0002_verified_reading_history")]

    operations = [
        migrations.AddField(
            model_name="erasurerequest",
            name="frozen_subject_sha256",
            field=models.CharField(editable=False, max_length=64, null=True, unique=True),
        ),
    ]
