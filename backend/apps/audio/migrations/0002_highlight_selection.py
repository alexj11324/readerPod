from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("audio", "0001_initial")]
    operations = [
        migrations.AddField(
            model_name="highlight",
            name="selection",
            field=models.JSONField(blank=True, null=True),
        )
    ]
