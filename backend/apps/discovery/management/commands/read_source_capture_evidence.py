"""Read one publisher's settled daily intake from the existing audit ledger."""

import json
import re
from datetime import UTC, date

from django.core.management.base import BaseCommand, CommandError
from django.utils.dateparse import parse_datetime
from pydantic import ValidationError

from apps.discovery.models import DiscoverDailyRunLedger
from apps.discovery.registry import is_valid_publisher_domain, normalize_domain
from apps.discovery.source_capture_review import (
    capture_settlement_digest,
    current_source_review_evidence,
)


class Command(BaseCommand):
    help = "Read redacted, settled Discover intake evidence for one exact UTC day and publisher."

    def add_arguments(self, parser):
        parser.add_argument("--day", required=True)
        parser.add_argument("--publisher", required=True)

    def handle(self, *, day, publisher, **options):
        try:
            valid_day = date.fromisoformat(day).isoformat() == day
        except ValueError:
            valid_day = False
        if not valid_day or not is_valid_publisher_domain(publisher) or normalize_domain(publisher) != publisher:
            raise CommandError("Require an exact ISO UTC day and canonical publisher.")
        # Scope is for inspection only, never a priority designation or owner
        # claim. No acquisition, writes, or reviewer privileges are granted.
        result = {
            "day": day,
            "publisher": publisher,
            "status": "completed_partition_missing",
            "durable_captured_distinct": None,
        }
        ledger = DiscoverDailyRunLedger.objects.filter(run_date=day, status="completed").first()
        if ledger is not None:
            result["status"] = "settled_intake_evidence_missing"
            metrics = ledger.per_source_metrics
            snapshot = metrics.get("edge_snapshot") if isinstance(metrics, dict) else metrics
            marker = snapshot.get("source_capture") if isinstance(snapshot, dict) else snapshot
            evidence = None
            if isinstance(marker, dict):
                try:
                    evidence = current_source_review_evidence(ledger, publisher)
                except ValidationError:
                    result["status"] = "settled_intake_evidence_invalid"
            elif marker is not None:
                result["status"] = "settled_intake_evidence_invalid"
            if evidence is not None:
                digest = snapshot.get("source_capture_digest")
                raw_time = snapshot.get("generated_at")
                item_count = snapshot.get("item_count")
                try:
                    completed = parse_datetime(raw_time) if isinstance(raw_time, str) else None
                except ValueError:
                    completed = None
                if (not isinstance(digest, str) or not re.fullmatch(r"[a-f0-9]{64}", digest)
                        or digest != capture_settlement_digest(day, marker)
                        or not isinstance(item_count, int) or isinstance(item_count, bool) or item_count < 0
                        or (marker["completion"] == "verified_empty") != (item_count == 0)
                        or completed is None or completed.utcoffset() is None or completed != ledger.completed_at
                        or completed.astimezone(UTC).date().isoformat() != day):
                    result["status"] = "settled_intake_evidence_unbound"
                    self.stdout.write(json.dumps(result, sort_keys=True, separators=(",", ":")))
                    return
                status = evidence["status"]
                result.update(
                    status=status,
                    evidence_digest=evidence["digest"],
                    outbox_fingerprint=evidence["outbox"],
                    settlement_digest=digest,
                    completed_at=completed.astimezone(UTC).isoformat().replace("+00:00", "Z"),
                    durable_captured_distinct=(
                        evidence["durable_captured_distinct"] if status in {"zero_captured", "captured"} else None
                    ),
                    dispositions=evidence.get("dispositions", {}),
                )
                if "not_attempted_reasons" in evidence:
                    result["not_attempted_reasons"] = evidence["not_attempted_reasons"]
        self.stdout.write(json.dumps(result, sort_keys=True, separators=(",", ":")))
