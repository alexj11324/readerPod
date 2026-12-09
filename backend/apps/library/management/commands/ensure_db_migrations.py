"""Single-flight, advisory-locked Django migration parity checker and runner.

Supports:
  --check   Read-only check; exits 0 when zero migrations are pending, raises CommandError otherwise.
  --apply   Acquires a PostgreSQL session advisory lock, re-checks pending migrations,
            applies `migrate --noinput`, verifies zero pending migrations remain, and releases lock.
"""

from __future__ import annotations

import json
from typing import Any

from django.core.management import call_command
from django.core.management.base import BaseCommand, CommandError
from django.db import connection
from django.db.migrations.executor import MigrationExecutor

# Deterministic 64-bit signed advisory lock key dedicated to ReaderPod schema migrations.
READERPOD_MIGRATION_ADVISORY_LOCK_KEY = 847291046123


def list_pending_migrations() -> list[str]:
    """Return sorted app.migration_name entries not yet applied to the default database."""
    executor = MigrationExecutor(connection)
    targets = executor.loader.graph.leaf_nodes()
    plan = executor.migration_plan(targets)
    return [f"{migration.app_label}.{migration.name}" for migration, _ in plan]


class Command(BaseCommand):
    help = "Verify Django migration parity or apply migrations safely under a PostgreSQL advisory lock."

    def add_arguments(self, parser: Any) -> None:
        mode = parser.add_mutually_exclusive_group(required=True)
        mode.add_argument(
            "--check",
            action="store_true",
            help="Fail non-zero if any unapplied migrations exist.",
        )
        mode.add_argument(
            "--apply",
            action="store_true",
            help="Acquire PostgreSQL advisory lock and apply any pending migrations idempotently.",
        )
        parser.add_argument(
            "--lock-timeout-seconds",
            type=int,
            default=30,
            help="PostgreSQL lock_timeout in seconds when acquiring the advisory lock (default: 30).",
        )

    def handle(self, *args: Any, **options: Any) -> None:
        vendor = str(getattr(connection, "vendor", "unknown"))
        if options["check"]:
            pending = list_pending_migrations()
            payload = {
                "mode": "check",
                "db_vendor": vendor,
                "pending_migrations_count": len(pending),
                "pending_migrations": pending,
                "status": "ok" if not pending else "drifted",
            }
            self.stdout.write(json.dumps(payload, indent=2))
            if pending:
                raise CommandError(
                    f"Database schema drift detected: {len(pending)} pending migration(s): "
                    + ", ".join(pending)
                )
            return

        lock_timeout_s = max(1, int(options.get("lock_timeout_seconds") or 30))
        pending_before = list_pending_migrations()
        if not pending_before:
            self.stdout.write(
                json.dumps(
                    {
                        "mode": "apply",
                        "db_vendor": vendor,
                        "applied_count": 0,
                        "pending_before": [],
                        "pending_after": [],
                        "status": "already_up_to_date",
                    },
                    indent=2,
                )
            )
            return

        locked = False
        try:
            if vendor == "postgresql":
                with connection.cursor() as cursor:
                    cursor.execute(f"SET lock_timeout = '{lock_timeout_s}s'")
                    cursor.execute(
                        "SELECT pg_advisory_lock(%s)",
                        [READERPOD_MIGRATION_ADVISORY_LOCK_KEY],
                    )
                locked = True

            # Double-check inside advisory lock so concurrent replicas become safe no-ops.
            pending_locked = list_pending_migrations()
            if pending_locked:
                call_command("migrate", interactive=False, verbosity=1, stdout=self.stderr)

            pending_after = list_pending_migrations()
            payload = {
                "mode": "apply",
                "db_vendor": vendor,
                "applied_count": len(pending_locked),
                "pending_before": pending_locked,
                "pending_after": pending_after,
                "status": "ok" if not pending_after else "incomplete",
            }
            self.stdout.write(json.dumps(payload, indent=2))
            if pending_after:
                raise CommandError(
                    f"Migrations remained pending after apply: {', '.join(pending_after)}"
                )
        finally:
            if locked and vendor == "postgresql":
                try:
                    with connection.cursor() as cursor:
                        cursor.execute(
                            "SELECT pg_advisory_unlock(%s)",
                            [READERPOD_MIGRATION_ADVISORY_LOCK_KEY],
                        )
                except Exception:
                    pass
