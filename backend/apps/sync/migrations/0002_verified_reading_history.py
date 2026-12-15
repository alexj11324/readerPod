from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("sync", "0001_initial")]

    operations = [
        migrations.AlterField(
            model_name="readinghistoryevent", name="library_item",
            field=models.ForeignKey(
                blank=True, null=True, on_delete=models.CASCADE,
                related_name="reading_history", to="library.libraryitem",
            ),
        ),
        migrations.AddField(
            model_name="readinghistoryevent", name="verified_article",
            field=models.ForeignKey(
                blank=True, null=True, on_delete=models.CASCADE,
                related_name="+", to="library.canonicalarticle",
            ),
        ),
    ]
