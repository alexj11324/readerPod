"""Unit tests for scripts/telemetry-governance-guard.py.

Proves all 4 Big-Tech Mandatory Telemetry Governance rules catch violations across
iOS (Swift), Edge Workers (TypeScript), and Django Backend (Python), while accepting
compliant registries, wired emitters, and privacy-safe aggregate properties.
"""

from __future__ import annotations

import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
GUARD_PATH = REPO_ROOT / "scripts" / "telemetry-governance-guard.py"

_SPEC = importlib.util.spec_from_file_location("telemetry_governance_guard", GUARD_PATH)
assert _SPEC and _SPEC.loader
guard = importlib.util.module_from_spec(_SPEC)
sys.modules["telemetry_governance_guard"] = guard
_SPEC.loader.exec_module(guard)


def _base_registry(events: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    return {
        "schema_version": "1.0.0",
        "owner": "telemetry-governance",
        "description": "Synthetic test telemetry registry.",
        "forbidden_pii_keys": sorted(guard.MANDATORY_FORBIDDEN_PII_KEYS),
        "events": events if events is not None else [
            {
                "event_name": "edge_ok_event",
                "surface": "edge",
                "status": "active",
                "category": "reliability",
                "owner_domain": "D6_contracts",
                "description": "Edge Worker test reliability event.",
                "required_properties": ["domain_host", "error_code"],
                "allowed_properties": ["domain_host", "error_code", "duration_ms"],
                "slo_threshold": {
                    "metric": "edge_ok_rate_pct",
                    "min_rate_pct": 99.0,
                    "window": "6h",
                    "severity": "high",
                },
            },
            {
                "event_name": "django_ok_event",
                "surface": "django",
                "status": "active",
                "category": "reliability",
                "owner_domain": "D6_contracts",
                "description": "Django backend test reliability event.",
                "required_properties": ["error_code"],
                "allowed_properties": ["error_code", "duration_ms"],
                "slo_threshold": {
                    "metric": "django_ok_rate_pct",
                    "min_rate_pct": 99.0,
                    "window": "6h",
                    "severity": "high",
                },
            },
            {
                "event_name": "reader_open",
                "surface": "ios",
                "status": "active",
                "category": "reliability",
                "owner_domain": "D1_runtime",
                "description": "iOS reader open reliability event.",
                "required_properties": ["source_type"],
                "allowed_properties": ["source_type", "network_state"],
                "slo_threshold": {
                    "metric": "reader_open_rate_pct",
                    "min_rate_pct": 98.0,
                    "window": "6h",
                    "severity": "critical",
                },
            },
            {
                "event_name": "ios_planned_event",
                "surface": "ios",
                "status": "planned",
                "category": "product",
                "owner_domain": "D2_ui",
                "description": "Planned iOS product event not yet emitted.",
                "required_properties": ["trigger"],
                "allowed_properties": ["trigger"],
                "slo_threshold": None,
            },
        ],
    }


def _write_file(root: Path, rel: str, content: str) -> Path:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


def _make_clean_repo(root: Path, registry: dict[str, Any] | None = None) -> Path:
    reg = registry if registry is not None else _base_registry()
    reg_path = _write_file(root, "shared/telemetry-registry.json", json.dumps(reg, indent=2))
    _write_file(
        root,
        "infra/workers/sample.ts",
        """
export function runSample(env: any, ctx: any) {
  // capturePostHogEvent(env, "commented_out_wild_event", { email: "nope@example.com" }, ctx);
  capturePostHogEvent(env, "edge_ok_event", { domain_host: "example.com", error_code: "none" }, ctx);
}
""",
    )
    _write_file(
        root,
        "backend/apps/core/sample.py",
        """
import posthog

def emit_sample(uid: str) -> None:
    posthog.capture(uid, "django_ok_event", {"error_code": "none", "duration_ms": 12})
""",
    )
    _write_file(
        root,
        "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReliabilityTelemetry.swift",
        """
public enum ReliabilityTelemetryEventName: String {
    case readerOpen = "reader_open"
}

public final class ReliabilityTelemetryEmitter {
    public func recordReaderOpen(sourceType: String) -> Bool {
        capture(.readerOpen, properties: ["source_type": sourceType])
    }
}
""",
    )
    _write_file(
        root,
        "ios/Apps/ReaderPodApp/Features/Reader/ReaderView.swift",
        """
func onAppear(emitter: ReliabilityTelemetryEmitter) {
    _ = emitter.recordReaderOpen(sourceType: "web")
}
""",
    )
    return reg_path


class TelemetryGovernanceGuardTests(unittest.TestCase):
    def test_real_repository_passes_all_four_rules(self) -> None:
        registry_path = REPO_ROOT / "shared" / "telemetry-registry.json"
        report = guard.run_governance_check(REPO_ROOT, registry_path)
        self.assertTrue(report["ok"], f"Unexpected violations: {report['violations']}")
        self.assertEqual(report["summary"]["violations_total"], 0)
        self.assertGreaterEqual(report["summary"]["active_events_total"], 50)
        self.assertGreaterEqual(report["summary"]["reliability_emitter_methods_total"], 11)
        self.assertEqual(
            report["summary"]["reliability_emitter_methods_wired"],
            report["summary"]["reliability_emitter_methods_total"],
        )

    def test_cli_flags_check_summary_and_json(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = guard.main(["--check", "--json", "--repo-root", str(REPO_ROOT)])
        self.assertEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        self.assertTrue(payload["ok"])
        self.assertIn("summary", payload)

        buf2 = io.StringIO()
        with redirect_stdout(buf2):
            rc2 = guard.main(["--check", "--summary", "--repo-root", str(REPO_ROOT)])
        self.assertEqual(rc2, 0)
        self.assertIn("PASS: All 4 mandatory telemetry governance rules satisfied", buf2.getvalue())

    def test_clean_synthetic_repo_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            report = guard.run_governance_check(root, reg_path)
            self.assertTrue(report["ok"], report["violations"])

    # --- Rule 1: unregistered_telemetry_event ---

    def test_rule1_catches_wild_events_across_edge_django_and_ios(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)

            # Wild Edge Worker events (direct + ternary)
            _write_file(
                root,
                "infra/workers/wild.ts",
                """
export function badEdge(env: any, ok: boolean, ctx: any) {
  capturePostHogEvent(env, "wild_edge_event", { domain_host: "a.com" }, ctx);
  capturePostHogEvent(env, ok ? "edge_ok_event" : "wild_ternary_edge_event", { error_code: "timeout" }, ctx);
}
""",
            )
            # Wild Django event
            _write_file(
                root,
                "backend/apps/sync/wild.py",
                """
import posthog

def bad_django(uid: str) -> None:
    posthog.capture(uid, "wild_django_event", {"error_code": "boom"})
""",
            )
            # Wild iOS events across PostHogSDK, enqueuePostHogCapture, LiveServicesManager.track, and emit(event:)
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Features/WildView.swift",
                """
func badIOS() {
    PostHogSDK.shared.capture("wild_ios_sdk_event", properties: ["domain_host": "x.com"])
    enqueuePostHogCapture(event: "wild_enqueued_event", properties: [:])
    LiveServicesManager.track("wild_tracked_event", properties: ["error_code": "500"])
    emit(event: "wild_emitted_event", properties: [:])
}
""",
            )

            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            wild_events = {
                v["event_name"]
                for v in report["violations"]
                if v["rule"] == "unregistered_telemetry_event"
            }
            self.assertEqual(
                wild_events,
                {
                    "wild_edge_event",
                    "wild_ternary_edge_event",
                    "wild_django_event",
                    "wild_ios_sdk_event",
                    "wild_enqueued_event",
                    "wild_tracked_event",
                    "wild_emitted_event",
                },
            )

            # Verify CLI exits 1
            err_buf = io.StringIO()
            with redirect_stderr(err_buf):
                rc = guard.main(["--check", "--repo-root", str(root)])
            self.assertEqual(rc, 1)

    def test_rule1_catches_surface_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            # Emit iOS-registered event from Edge Worker
            _write_file(
                root,
                "infra/workers/wrong_surface.ts",
                'capturePostHogEvent(env, "reader_open", { domain_host: "x.com" }, ctx);\n',
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            self.assertTrue(
                any(
                    v["rule"] == "unregistered_telemetry_event" and v["event_name"] == "reader_open"
                    for v in report["violations"]
                )
            )

    # --- Rule 2: unused_active_telemetry_event & unused_telemetry_emitter_method ---

    def test_rule2_catches_unused_active_event(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg = _base_registry()
            reg["events"].append(
                {
                    "event_name": "dead_active_event",
                    "surface": "edge",
                    "status": "active",
                    "category": "product",
                    "owner_domain": "D2_ui",
                    "description": "Declared active but never emitted in code.",
                    "required_properties": [],
                    "allowed_properties": [],
                    "slo_threshold": None,
                }
            )
            reg_path = _make_clean_repo(root, registry=reg)
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            self.assertTrue(
                any(
                    v["rule"] == "unused_active_telemetry_event"
                    and v["event_name"] == "dead_active_event"
                    for v in report["violations"]
                )
            )

    def test_rule2_catches_dead_reliability_emitter_method_even_if_called_in_tests_or_comments(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg = _base_registry()
            reg["events"].append(
                {
                    "event_name": "ghost_reliability_event",
                    "surface": "ios",
                    "status": "active",
                    "category": "reliability",
                    "owner_domain": "D1_runtime",
                    "description": "Active reliability event whose emitter method has 0 production callers.",
                    "required_properties": ["source_type"],
                    "allowed_properties": ["source_type"],
                    "slo_threshold": {
                        "metric": "ghost_rate_pct",
                        "min_rate_pct": 99.0,
                        "window": "6h",
                        "severity": "high",
                    },
                }
            )
            reg_path = _make_clean_repo(root, registry=reg)
            _write_file(
                root,
                "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReliabilityTelemetry.swift",
                """
public enum ReliabilityTelemetryEventName: String {
    case readerOpen = "reader_open"
    case ghostReliability = "ghost_reliability_event"
}

public final class ReliabilityTelemetryEmitter {
    public func recordReaderOpen(sourceType: String) -> Bool {
        capture(.readerOpen, properties: ["source_type": sourceType])
    }

    public func recordGhostMetric(sourceType: String) -> Bool {
        capture(.ghostReliability, properties: ["source_type": sourceType])
    }
}
""",
            )
            # Only called in Tests/ and inside a comment in production — MUST STILL FAIL!
            _write_file(
                root,
                "ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/GhostTests.swift",
                """
func testGhost(emitter: ReliabilityTelemetryEmitter) {
    _ = emitter.recordGhostMetric(sourceType: "rss")
}
""",
            )
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Features/Reader/CommentOnly.swift",
                """
func notReallyCalling(emitter: ReliabilityTelemetryEmitter) {
    // emitter.recordGhostMetric(sourceType: "rss")
}
""",
            )

            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            rules = {v["rule"] for v in report["violations"]}
            self.assertIn("unused_telemetry_emitter_method", rules)
            self.assertIn("unused_active_telemetry_event", rules)

    # --- Rule 3: telemetry_pii_key_violation ---

    def test_rule3_catches_pii_keys_across_all_surfaces_while_allowing_safe_keys(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)

            # Edge Worker: direct key, shorthand key, nested key, plus safe keys
            _write_file(
                root,
                "infra/workers/pii.ts",
                """
export function leakyEdge(env: any, email: string, ctx: any) {
  capturePostHogEvent(
    env,
    "edge_ok_event",
    {
      domain_host: "example.com",
      error_code: "timeout",
      article_url: "https://private.example/secret?tok=1",
      email,
      nested: { raw_url: "https://x.com/private" },
    },
    ctx
  );
}
""",
            )
            # Django: direct dict + local dict variable subscript
            _write_file(
                root,
                "backend/apps/library/pii.py",
                """
import posthog

def leaky_django(uid: str) -> None:
    props = {"error_code": "ok", "clerk_user_id": uid}
    props["markdown"] = "# private note"
    posthog.capture(uid, "django_ok_event", properties=props)
    posthog.capture(uid, "django_ok_event", {"body": "raw body", "ip_address": "1.2.3.4"})
""",
            )
            # iOS: direct dictionary + local variable dict + ReliabilityTelemetryEmitter body
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Features/Reader/PiiView.swift",
                """
func leakyIOS() {
    var payload: [String: Any] = ["domain_host": "safe.com"]
    payload["feed_url"] = "https://private.feed/token=123"
    LiveServicesManager.track("reader_open", properties: payload)
    PostHogSDK.shared.capture("reader_open", properties: ["authorization": "Bearer xyz", "error_code": "401"])
}
""",
            )

            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            pii_keys_caught = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(
                pii_keys_caught,
                {
                    "article_url",
                    "email",
                    "raw_url",
                    "clerk_user_id",
                    "markdown",
                    "body",
                    "ip_address",
                    "feed_url",
                    "authorization",
                },
            )
            self.assertNotIn("domain_host", pii_keys_caught)
            self.assertNotIn("error_code", pii_keys_caught)

    # --- Rule 4: telemetry_registry_schema_invalid ---

    def test_rule4_catches_invalid_registry_schema(self) -> None:
        bad_registry = {
            "schema_version": "bad-version",
            "forbidden_pii_keys": ["email"],  # missing mandatory PII keys
            "events": [
                {
                    "event_name": "NotSnakeCase",
                    "surface": "android",
                    "status": "unknown",
                    "owner_domain": "invalid_domain",
                    "description": "short",
                    "required_properties": ["foo"],
                    "allowed_properties": [],
                    "slo_threshold": None,
                },
                {
                    "event_name": "dup_failure_failed",
                    "surface": "edge",
                    "status": "planned",
                    "category": "failure",
                    "owner_domain": "D1_runtime",
                    "description": "Failure event missing slo_threshold object.",
                    "required_properties": ["email"],
                    "allowed_properties": ["email"],
                    "slo_threshold": None,
                },
                {
                    "event_name": "dup_failure_failed",
                    "surface": "edge",
                    "status": "planned",
                    "category": "failure",
                    "owner_domain": "D1_runtime",
                    "description": "Duplicate event name with empty slo_threshold.",
                    "required_properties": [],
                    "allowed_properties": [],
                    "slo_threshold": {"metric": "", "window": "", "severity": "nope"},
                },
            ],
        }
        violations, _, _ = guard.validate_registry_schema(bad_registry, "shared/telemetry-registry.json")
        self.assertTrue(all(v.rule == "telemetry_registry_schema_invalid" for v in violations))
        messages = "\n".join(v.message for v in violations)
        self.assertIn("schema_version", messages)
        self.assertIn("missing mandatory PII/content keys", messages)
        self.assertIn("NotSnakeCase", messages)
        self.assertIn("Duplicate `event_name`", messages)
        self.assertIn("MUST declare a non-null `slo_threshold` object", messages)
        self.assertIn("declares forbidden PII key(s) in schema", messages)
        self.assertIn("at least one numeric threshold bound", messages)


if __name__ == "__main__":
    unittest.main()
