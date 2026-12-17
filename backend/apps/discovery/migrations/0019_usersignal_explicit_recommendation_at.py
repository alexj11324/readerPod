from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("discovery", "0018_discover_viewport_history")]

    operations = [
        migrations.AddField(
            model_name="usersignal",
            name="explicit_recommendation_at",
            field=models.DateTimeField(editable=False, null=True),
        ),
    ]
