# Change ID: CHG-2026-12-22-PG-FEED-SCHEDULER-01
# Spec 011 Phase 1B (T011) — Lock-Safe Expand Migration (Accounts)
#
# Exact Forward SQL (PostgreSQL 16 — metadata-only nullable column add, zero table rewrite):
#   ALTER TABLE accounts_user
#     ADD COLUMN IF NOT EXISTS trial_expires_at TIMESTAMPTZ NULL;
#
# Exact Rollback SQL (execute only after application code stops reading/writing trial_expires_at):
#   ALTER TABLE accounts_user
#     DROP COLUMN IF EXISTS trial_expires_at;

from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("accounts", "0002_userprofile_onboarding_pending"),
    ]

    operations = [
        migrations.AddField(
            model_name="userprofile",
            name="trial_expires_at",
            field=models.DateTimeField(blank=True, null=True),
        ),
    ]
