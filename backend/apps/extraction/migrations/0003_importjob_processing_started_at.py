from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("extraction", "0002_alter_importjob_provider_used"),
    ]

    operations = [
        migrations.AddField(
            model_name="importjob",
            name="processing_started_at",
            field=models.DateTimeField(blank=True, null=True),
        ),
    ]
