import django.db.models.deletion
from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [("discovery", "0017_usersignal_published_body_verified")]

    operations = [
        migrations.CreateModel(
            name="DiscoverViewportScope",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")),
                ("scope_digest", models.CharField(max_length=64)),
                ("is_active", models.BooleanField(default=True)),
                ("reader", models.ForeignKey(on_delete=django.db.models.deletion.CASCADE, to="accounts.userprofile")),
            ],
            options={"constraints": [
                models.UniqueConstraint(fields=("reader", "scope_digest"), name="discover_view_scope_unique"),
            ]},
        ),
        migrations.CreateModel(
            name="DiscoverViewportFact",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")),
                ("work_key", models.CharField(max_length=32)),
                ("first_shown_at", models.DateTimeField(auto_now_add=True)),
                ("scope", models.ForeignKey(on_delete=django.db.models.deletion.CASCADE, to="discovery.discoverviewportscope")),
            ],
            options={"constraints": [
                models.UniqueConstraint(fields=("scope", "work_key"), name="discover_view_fact_unique"),
            ]},
        ),
    ]
