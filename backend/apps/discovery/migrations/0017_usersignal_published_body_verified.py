from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("discovery", "0016_pause_restricted_discovery")]

    operations = [
        migrations.AddField(
            model_name="usersignal",
            name="published_body_verified",
            field=models.BooleanField(null=True, editable=False),
        ),
    ]
