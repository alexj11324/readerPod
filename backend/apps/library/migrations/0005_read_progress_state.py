from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("library", "0004_alter_canonicalarticle_access_state")]

    # Additive, no historical rewrite. A NULL completion means exact legacy
    # semantics; a NULL revision is read as zero. Activate new writers together.
    operations = [
        migrations.AddField(
            model_name="libraryitem",
            name="read_completed",
            field=models.BooleanField(null=True, blank=True),
        ),
        migrations.AddField(
            model_name="libraryitem",
            name="read_revision",
            field=models.PositiveBigIntegerField(null=True, blank=True),
        ),
        migrations.AddField(
            model_name="libraryitem",
            name="progress_observed_at",
            field=models.DateTimeField(null=True, blank=True),
        ),
    ]
