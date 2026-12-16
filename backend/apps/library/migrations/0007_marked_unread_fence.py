from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("library", "0006_extended_library_choices")]

    operations = [
        migrations.AddField(
            model_name="libraryitem",
            name="marked_unread_at",
            field=models.DateTimeField(blank=True, null=True),
        ),
        migrations.AddField(
            model_name="libraryitem",
            name="marked_unread_revision",
            field=models.PositiveBigIntegerField(blank=True, null=True),
        ),
    ]
