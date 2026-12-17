"""Operator CLI for hot-updating, rolling back, and auditing Discover operating policy."""

from __future__ import annotations

import json
from uuid import UUID, uuid4

from django.core.management.base import BaseCommand, CommandError

from apps.discovery.operating_policy import (
    OperatingPolicyConflictError,
    OperatingPolicyUnavailable,
    OperatingPolicyValidationError,
    apply_discover_source_update,
    apply_operating_policy_update,
    list_operating_policy_audit,
    list_operating_policy_revisions,
    read_operating_policy,
    rollback_operating_policy,
)


def _parse_csv_domains(raw: str | None) -> list[str] | None:
    if raw is None:
        return None
    stripped = raw.strip()
    if not stripped:
        return []
    return [part.strip() for part in stripped.split(",") if part.strip()]


def _parse_bool_flag(raw: str | None) -> bool | None:
    if raw is None:
        return None
    lowered = raw.strip().lower()
    if lowered == "true":
        return True
    if lowered == "false":
        return False
    raise CommandError(f"Expected 'true' or 'false', got {raw!r}.")


class Command(BaseCommand):
    help = "Inspect, hot-update, roll back, or audit Discover operating policy (sources, publisher tiers, caps)."

    def add_arguments(self, parser) -> None:
        subparsers = parser.add_subparsers(dest="subcommand", required=True)

        subparsers.add_parser("show", help="Print the current authoritative operating policy.")

        update_parser = subparsers.add_parser("update", help="Apply a new operating policy revision.")
        update_parser.add_argument("--expected-revision", required=True, type=int)
        update_parser.add_argument("--actor", required=True)
        update_parser.add_argument("--reason", required=True)
        update_parser.add_argument("--command-id", default=None)
        update_parser.add_argument("--top-publishers", default=None, help="Comma-separated canonical domains")
        update_parser.add_argument(
            "--ordinary-publishers", default=None, help="Comma-separated canonical domains"
        )
        update_parser.add_argument("--top-ceiling-pct", type=int, default=None)
        update_parser.add_argument("--normal-ceiling-pct", type=int, default=None)
        update_parser.add_argument("--independent-daily-cap", type=int, default=None)
        update_parser.add_argument("--source-overrides-json", default=None)

        source_parser = subparsers.add_parser(
            "update-source", help="Enable/pause a DiscoverySource or override its feed endpoint."
        )
        source_parser.add_argument("--expected-revision", required=True, type=int)
        source_parser.add_argument("--actor", required=True)
        source_parser.add_argument("--reason", required=True)
        source_parser.add_argument("--command-id", default=None)
        source_parser.add_argument("--source-id", default=None)
        source_parser.add_argument("--target-feed-url", default=None)
        source_parser.add_argument("--active", default=None, choices=("true", "false"))
        source_parser.add_argument("--feed-url", default=None)

        rollback_parser = subparsers.add_parser("rollback", help="Roll back to a prior revision.")
        rollback_parser.add_argument("--target-revision", required=True, type=int)
        rollback_parser.add_argument("--expected-revision", required=True, type=int)
        rollback_parser.add_argument("--actor", required=True)
        rollback_parser.add_argument("--reason", required=True)
        rollback_parser.add_argument("--command-id", default=None)

        revisions_parser = subparsers.add_parser("revisions", help="List historical revisions.")
        revisions_parser.add_argument("--limit", type=int, default=20)

        audit_parser = subparsers.add_parser("audit", help="List durable accepted & rejected audit records.")
        audit_parser.add_argument("--limit", type=int, default=50)
        audit_parser.add_argument("--outcome", choices=("accepted", "rejected"), default=None)
        audit_parser.add_argument("--action", default=None)

    def _resolve_command_id(self, raw: str | None) -> UUID:
        if not raw:
            return uuid4()
        try:
            return UUID(raw)
        except ValueError:
            raise CommandError("invalid_command_id") from None

    def handle(self, *args, **options) -> None:
        subcommand = options["subcommand"]
        try:
            if subcommand == "show":
                policy = read_operating_policy()
                self.stdout.write(json.dumps(policy.to_dict(), indent=2, sort_keys=True))
                return

            if subcommand == "revisions":
                revisions = list_operating_policy_revisions(limit=options["limit"])
                self.stdout.write(json.dumps({"revisions": revisions}, indent=2, sort_keys=True))
                return

            if subcommand == "audit":
                entries = list_operating_policy_audit(
                    limit=options["limit"],
                    outcome=options["outcome"],
                    action=options["action"],
                )
                self.stdout.write(json.dumps({"entries": entries}, indent=2, sort_keys=True))
                return

            command_id = self._resolve_command_id(options.get("command_id"))

            if subcommand == "update":
                current = read_operating_policy()
                tiers_patch = None
                if options["top_publishers"] is not None or options["ordinary_publishers"] is not None:
                    tiers_patch = {
                        "top_publishers": (
                            _parse_csv_domains(options["top_publishers"])
                            if options["top_publishers"] is not None
                            else list(current.publisher_tiers.top_publishers)
                        ),
                        "ordinary_publishers": (
                            _parse_csv_domains(options["ordinary_publishers"])
                            if options["ordinary_publishers"] is not None
                            else list(current.publisher_tiers.ordinary_publishers)
                        ),
                    }
                limits_patch = None
                if (
                    options["top_ceiling_pct"] is not None
                    or options["normal_ceiling_pct"] is not None
                    or options["independent_daily_cap"] is not None
                ):
                    limits_patch = {
                        "top_publisher_ceiling_pct": (
                            options["top_ceiling_pct"]
                            if options["top_ceiling_pct"] is not None
                            else current.concentration_limits.top_publisher_ceiling_pct
                        ),
                        "normal_publisher_ceiling_pct": (
                            options["normal_ceiling_pct"]
                            if options["normal_ceiling_pct"] is not None
                            else current.concentration_limits.normal_publisher_ceiling_pct
                        ),
                        "independent_daily_cap": (
                            options["independent_daily_cap"]
                            if options["independent_daily_cap"] is not None
                            else current.concentration_limits.independent_daily_cap
                        ),
                    }
                overrides_patch = None
                if options["source_overrides_json"] is not None:
                    try:
                        overrides_patch = json.loads(options["source_overrides_json"])
                    except json.JSONDecodeError:
                        raise CommandError("invalid_source_overrides_json") from None
                policy, audit_entry = apply_operating_policy_update(
                    expected_revision=options["expected_revision"],
                    command_id=command_id,
                    actor=options["actor"],
                    reason=options["reason"],
                    publisher_tiers=tiers_patch,
                    concentration_limits=limits_patch,
                    source_overrides=overrides_patch,
                )
                self.stdout.write(
                    json.dumps({"policy": policy.to_dict(), "audit": audit_entry}, indent=2, sort_keys=True)
                )
                return

            if subcommand == "update-source":
                source_uuid = None
                if options["source_id"]:
                    try:
                        source_uuid = UUID(options["source_id"])
                    except ValueError:
                        raise CommandError("invalid_source_id") from None
                policy, source_snap, audit_entry = apply_discover_source_update(
                    expected_revision=options["expected_revision"],
                    command_id=command_id,
                    actor=options["actor"],
                    reason=options["reason"],
                    source_id=source_uuid,
                    target_feed_url=options["target_feed_url"],
                    is_active=_parse_bool_flag(options["active"]),
                    feed_url=options["feed_url"],
                )
                self.stdout.write(
                    json.dumps(
                        {"policy": policy.to_dict(), "source": source_snap, "audit": audit_entry},
                        indent=2,
                        sort_keys=True,
                    )
                )
                return

            if subcommand == "rollback":
                policy, audit_entry = rollback_operating_policy(
                    target_revision=options["target_revision"],
                    expected_revision=options["expected_revision"],
                    command_id=command_id,
                    actor=options["actor"],
                    reason=options["reason"],
                )
                self.stdout.write(
                    json.dumps({"policy": policy.to_dict(), "audit": audit_entry}, indent=2, sort_keys=True)
                )
                return
        except (OperatingPolicyValidationError, OperatingPolicyConflictError) as exc:
            raise CommandError(f"{exc.code}: {exc.message}") from None
        except OperatingPolicyUnavailable as exc:
            raise CommandError(f"discover_operating_policy_unavailable: {exc}") from None
