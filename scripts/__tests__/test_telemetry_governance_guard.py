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

    # --- Round-1 Blind Review Regression Tests (Findings #1-#4) ---

    def test_finding1_swift_local_dict_longer_than_4000_chars_catches_early_pii(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            filler = "\n".join(f"    let paddingLine{i} = \"safe_value_{i}_" + ("x" * 60) + "\"" for i in range(75))
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Services/LongMetricKitLike.swift",
                f"""
func didReceiveLongMetrics() {{
    var properties: [String: String] = [
        "granularity": "daily_device_aggregate",
        "email": "leak@example.com"
    ]
{filler}
    LiveServicesManager.track("reader_open", properties: properties)
}}
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            self.assertTrue(
                any(
                    v["rule"] == "telemetry_pii_key_violation" and v["key"] == "email"
                    for v in report["violations"]
                ),
                f"Expected early PII key past 4000 chars to be caught, got: {report['violations']}",
            )

    def test_finding2_swift_extension_reliability_emitter_catches_dead_method_and_pii(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReliabilityTelemetry+Extras.swift",
                """
extension ReliabilityTelemetryEmitter {
    public func recordExtensionDeadMetric(sourceType: String) -> Bool {
        capture(.readerOpen, properties: [
            "source_type": sourceType,
            "cookie": "session=secret"
        ])
    }
}
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            self.assertTrue(
                any(
                    v["rule"] == "unused_telemetry_emitter_method"
                    and "recordExtensionDeadMetric" in v["message"]
                    for v in report["violations"]
                ),
                f"Expected unused extension method violation, got: {report['violations']}",
            )
            self.assertTrue(
                any(
                    v["rule"] == "telemetry_pii_key_violation" and v["key"] == "cookie"
                    for v in report["violations"]
                ),
                f"Expected PII key in extension method to be caught, got: {report['violations']}",
            )

    def test_finding3_typescript_assertions_variables_backticks_and_nested_ternaries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/edge_cases.ts",
                """
export function trickyTsCases(env: any, cond: boolean, dynamicEv: string, ctx: any) {
  // 1. Type assertion `as Record<string, unknown>` and `satisfies`
  capturePostHogEvent(
    env,
    "edge_ok_event",
    { token: "secret-tok", domain_host: "a.com" } as Record<string, unknown>,
    ctx
  );

  // 2. posthog.capture object form with variable reference and ES6 shorthand
  const payload = { secret: "s1" };
  posthog.capture({ distinctId: "u1", event: "edge_ok_event", properties: payload });
  const properties = { html: "<p>private</p>" };
  posthog.capture({ distinctId: "u1", event: "edge_ok_event", properties });

  // 3. camelCase const & backtick literal + dynamic event parameter (must NOT misparse props value as event!)
  const evName = `wild_backtick_ev`;
  capturePostHogEvent(env, evName, { password: "123" }, ctx);
  capturePostHogEvent(env, dynamicEv, { article_url: "https://private.example/a" }, ctx);

  // 4. Nested object inside ternary expression
  capturePostHogEvent(
    env,
    "edge_ok_event",
    { meta: cond ? { phone: "555-0100" } : {} },
    ctx
  );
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
            self.assertEqual(wild_events, {"wild_backtick_ev"})
            self.assertNotIn("123", wild_events)
            self.assertNotIn("https://private.example/a", wild_events)

            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(
                pii_keys,
                {"token", "secret", "html", "password", "article_url", "phone"},
            )

    def test_finding4_python_annassign_dict_unpacking_and_nested_dict_call(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "backend/apps/core/tricky_django.py",
                """
from typing import Any
import posthog

def tricky_django_cases(uid: str) -> None:
    typed_props: dict[str, Any] = {"html": "<p>secret</p>", "error_code": "none"}
    posthog.capture(uid, "django_ok_event", properties=typed_props)

    extra: dict[str, Any] = {"token": "tok_123"}
    posthog.capture(uid, "django_ok_event", {**extra, "error_code": "ok"})

    posthog.capture(uid, "django_ok_event", dict(nested={"ip_address": "10.0.0.1"}, error_code="ok"))
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(pii_keys, {"html", "token", "ip_address"})

    # --- Round-2 Blind Review Regression Tests (Findings #1-#4) ---

    def test_round2_finding1_ts_regex_literals_do_not_break_comment_stripping(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/regex_comments.ts",
                r"""
export function cleanAfterRegex(env: any, s: string, ctx: any) {
  const ct = s.match(/var\s+ct\s*=\s*["']?(\d{10})["']?/);
  const stripped = s.replace(/'/g, "");
  // capturePostHogEvent(env, "wild_commented_after_regex", { email: "nope@example.com" }, ctx);
  /* capturePostHogEvent(env, "wild_block_commented", { token: "tok" }, ctx); */
  return { ct, stripped };
}
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertTrue(report["ok"], f"Commented call after regex caused false positive: {report['violations']}")

        # Verify zero unstripped // comment lines in live infra/workers/extract.ts
        extract_raw = (REPO_ROOT / "infra" / "workers" / "extract.ts").read_text(encoding="utf-8")
        extract_cleaned = guard.strip_c_style_comments(
            extract_raw, nested_block_comments=False, is_ts=True
        )
        unstripped = [
            (idx, line.strip())
            for idx, line in enumerate(extract_cleaned.splitlines(), 1)
            if line.lstrip().startswith("//")
        ]
        self.assertEqual(unstripped, [], f"Found unstripped // comments in extract.ts: {unstripped[:5]}")

    def test_round2_finding2_python_2arg_branch_order_nested_scope_and_bitor(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "backend/apps/core/round2_django.py",
                """
import posthog

def case_2arg_and_kw_event(uid: str) -> None:
    capture_posthog_event("django_ok_event", {"email": "leak@example.com"})
    posthog.capture(uid, {"cookie": "c=1"}, event="django_ok_event")

def case_branch_before_unpack(uid: str, cond: bool) -> None:
    extra = {"error_code": "none"}
    if cond:
        extra = {"token": "secret"}
    props = {**extra, "safe": 1}
    posthog.capture(uid, "django_ok_event", props)

def case_nested_func_no_overwrite(uid: str) -> None:
    props = {"password": "pw"}
    def helper() -> None:
        props = {"error_code": "safe"}
        _ = props
    helper()
    posthog.capture(uid, "django_ok_event", props)

def case_dict_merge_bitor(uid: str) -> None:
    base = {"error_code": "ok"}
    merged = base | {"secret": "s1"}
    posthog.capture(uid, "django_ok_event", merged)
    aug = {"error_code": "ok"}
    aug |= {"raw_url": "https://private.example/x"}
    posthog.capture(uid, "django_ok_event", aug)
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(
                pii_keys,
                {"email", "cookie", "token", "password", "secret", "raw_url"},
            )

    def test_round2_finding3_ts_scope_isolation_wrapped_inits_mutations_and_msg_var(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/round2_ts.ts",
                """
export function fn1(env: any, ctx: any) {
  const props = { password: "p1" };
  capturePostHogEvent(env, "edge_ok_event", props, ctx);
}

export function fn2(env: any, ctx: any) {
  // Same variable name `props` in later function must NOT overwrite fn1's `props`!
  const props = { domain_host: "safe.com" };
  capturePostHogEvent(env, "edge_ok_event", props, ctx);
}

export function fn3(env: any, ctx: any) {
  const frozen = Object.freeze({ email: "a@b.com" });
  capturePostHogEvent(env, "edge_ok_event", frozen, ctx);

  const mutated: Record<string, unknown> = { domain_host: "safe.com" };
  mutated.token = "secret";
  mutated["raw_url"] = "https://private.example/p";
  Object.assign(mutated, { phone: "555-0199" });
  capturePostHogEvent(env, "edge_ok_event", mutated, ctx);

  const extraVar = { body: "private text" };
  capturePostHogEvent(env, "edge_ok_event", { meta: extraVar }, ctx);

  const msgVar = {
    distinctId: "u1",
    event: "wild_msg_var_event",
    properties: { clerk_user_id: "user_123" },
  };
  posthog.capture(msgVar);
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
            self.assertEqual(wild_events, {"wild_msg_var_event"})
            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(
                pii_keys,
                {"password", "email", "token", "raw_url", "phone", "body", "clerk_user_id"},
            )

    def test_round2_finding4_swift_ternary_public_ext_casts_nested_dict_and_local_const(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReliabilityTelemetry+PublicExt.swift",
                """
public extension ReliabilityTelemetryEmitter {
    func recordPublicExtDead(sourceType: String) -> Bool {
        capture(.readerOpen, properties: ["source_type": sourceType, "cookie": "c1"])
    }

    private func recordPrivateHelperNotPublic(sourceType: String) -> Bool {
        capture(.readerOpen, properties: ["source_type": sourceType])
    }
}
""",
            )
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Features/Round2Swift.swift",
                """
func trickySwift(ok: Bool, cond: Bool) {
    // 1. Ternary event arg (must NOT treat ternary `:` as argument label!)
    LiveServicesManager.track(ok ? "reader_open" : "wild_swift_ternary", properties: ["safe": 1])

    // 2. Local string constant event name
    let ev = "wild_swift_const"
    LiveServicesManager.track(ev, properties: [:])

    // 3. Casted local dict variable
    let p: [String: String] = ["email": "a@b.com"]
    LiveServicesManager.track("reader_open", properties: p as [String: Any])

    // 4. Casted dict literal
    LiveServicesManager.track("reader_open", properties: ["token": "t1"] as Any)

    // 5. Nested dict inside ternary expression
    LiveServicesManager.track("reader_open", properties: ["meta": cond ? ["raw_url": "https://x.com"] : [:]])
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
            self.assertEqual(wild_events, {"wild_swift_ternary", "wild_swift_const"})

            dead_methods = [
                v["message"]
                for v in report["violations"]
                if v["rule"] == "unused_telemetry_emitter_method"
            ]
            self.assertTrue(any("recordPublicExtDead" in m for m in dead_methods), dead_methods)
            self.assertFalse(any("recordPrivateHelperNotPublic" in m for m in dead_methods), dead_methods)

            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(pii_keys, {"cookie", "email", "token", "raw_url"})

    # --- Round-3 Blind Review Regression Tests (Findings #1-#4) ---

    def test_round3_finding1_ts_blanked_regex_interiors_preserve_delimiters_and_scope(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/round3_regex_quote.ts",
                r"""
export function fn1(env: any, s: string, ctx: any) {
  const evName = "wild_from_fn1_must_not_leak";
  const cleaned = s.replace(/'/g, "");
  capturePostHogEvent(
    env,
    "wild_after_regex_quote",
    { domain_host: cleaned, stripped: s.replace(/'/g, ""), email: "a@b.com" },
    ctx
  );
  return evName;
}

export function fn2(env: any, evName: string, ctx: any) {
  // fn1's `const evName` must NOT leak into fn2 after `s.replace(/'/g, "")`!
  capturePostHogEvent(env, evName, { domain_host: "safe.com" }, ctx);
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
            self.assertEqual(wild_events, {"wild_after_regex_quote"})
            self.assertNotIn("wild_from_fn1_must_not_leak", wild_events)
            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(pii_keys, {"email"})

    def test_round3_finding2_ts_composed_wrappers_let_reassign_and_object_type_params(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/round3_ts_wrappers.ts",
                """
export function fn1(opts: { a: string }): { ok: boolean } {
  const evName = "wild_leaked_from_fn1";
  const props = { password: "secret_only_in_fn1" };
  return { ok: Boolean(opts.a && evName && props) };
}

export function fn2(env: any, cond: boolean, evName: string, ctx: any) {
  // 1. fn1's locals must NOT leak across inline object-type signature!
  capturePostHogEvent(env, evName, { domain_host: "safe.com" }, ctx);

  // 2. Composed wrapper: Object.freeze({...}) as Record<string, unknown>
  const frozen = Object.freeze({ email: "a@b.com" }) as Record<string, unknown>;
  capturePostHogEvent(env, "edge_ok_event", frozen, ctx);

  // 3. Bare `let` reassignment inside conditional block
  let props: Record<string, unknown> = { domain_host: "safe.com" };
  if (cond) {
    props = { token: "leaked_on_reassign" };
  }
  capturePostHogEvent(env, "edge_ok_event", props, ctx);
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
            self.assertEqual(wild_events, set())
            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(pii_keys, {"email", "token"})

    def test_round3_finding3_python_branch_consts_else_isolation_and_3arg_distinct_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "backend/apps/core/round3_django.py",
                """
import posthog

def branch_event_union(uid: str, cond: bool) -> None:
    if cond:
        ev = "wild_branch_event"
    else:
        ev = "django_ok_event"
    posthog.capture(uid, ev, {"error_code": "none"})

def if_else_no_bleed(uid: str, cond: bool) -> None:
    props = {"error_code": "none"}
    if cond:
        props = {"password": "only_in_if_not_emitted"}
        _ = props
    else:
        # Must NOT inherit `password` from the sibling `if` branch!
        posthog.capture(uid, "django_ok_event", props)

def three_arg_literal_distinct_id(dynamic_ev: str) -> None:
    # Literal distinct_id "system" must NOT be flagged as an unregistered event!
    posthog.capture("system", dynamic_ev, {"error_code": "ok"})
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertFalse(report["ok"])
            wild_events = {
                v["event_name"]
                for v in report["violations"]
                if v["rule"] == "unregistered_telemetry_event"
            }
            self.assertEqual(wild_events, {"wild_branch_event"})
            self.assertNotIn("system", wild_events)
            pii_violations = [
                v for v in report["violations"] if v["rule"] == "telemetry_pii_key_violation"
            ]
            self.assertEqual(pii_violations, [], f"if-branch bled into else-branch: {pii_violations}")

    def test_round3_finding4_swift_raw_regex_and_ternary_condition_not_flagged(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Features/Round3SwiftRegexAndTernary.swift",
                r"""
func swiftRegexAndTernary(kind: String, ok: Bool) {
    let re1 = #/<a\s+[^>]*href\s*=\s*["']https?:///#
    let re2 = #"\b\#(kind)\s*=\s*([^\s"'=<>`]+)"#
    // LiveServicesManager.track("commented_after_swift_regex", properties: ["email": "x"])
    let wildEvConst = "wild_swift_const_branch"
    LiveServicesManager.track(kind == "rss" ? "reader_open" : "reader_open", properties: ["source_type": "rss"])
    LiveServicesManager.track(ok ? "reader_open" : wildEvConst, properties: ["source_type": "web"])
    _ = (re1, re2)
}
""",
            )
            _write_file(
                root,
                "infra/workers/round3_ts_ternary.ts",
                """
export function tsTernary(env: any, kind: string, ok: boolean, ctx: any) {
  const wildTsConst = "wild_ts_const_branch";
  capturePostHogEvent(env, kind === "rss" ? "edge_ok_event" : "edge_ok_event", { domain_host: "a.com" }, ctx);
  capturePostHogEvent(env, ok ? "edge_ok_event" : wildTsConst, { domain_host: "a.com" }, ctx);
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
            self.assertEqual(wild_events, {"wild_swift_const_branch", "wild_ts_const_branch"})
            self.assertNotIn("rss", wild_events)
            self.assertNotIn("commented_after_swift_regex", wild_events)

        # Verify zero unstripped // comment lines across ALL 3 live Swift files from Round-3 audit
        for rel in (
            "ios/Apps/ReaderPodApp/Services/FileImportParsers.swift",
            "ios/Apps/ReaderPodApp/Services/LiveWebArticleExtractor.swift",
            "ios/Apps/ReaderPodApp/Services/RSSFeedFetcher.swift",
        ):
            raw = (REPO_ROOT / rel).read_text(encoding="utf-8")
            cleaned = guard.strip_c_style_comments(raw, nested_block_comments=True, is_ts=False)
            unstripped = [
                (idx, line.strip())
                for idx, line in enumerate(cleaned.splitlines(), 1)
                if line.lstrip().startswith("//")
            ]
            self.assertEqual(unstripped, [], f"Unstripped // lines in {rel}: {unstripped[:5]}")

    # --- Round-4 Blind Review Regression Tests (Findings #1-#4) ---

    def test_round4_finding1_ts_multiline_if_not_masked_as_method_body(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/round4_multiline_if.ts",
                """
export function checkMultilineIf(env: any, x: string, ctx: any) {
  let ev = "edge_ok_event";
  let props: Record<string, unknown> = { domain_host: "safe.com" };
  if (
    isAllowed(x)
  ) {
    props = { email: "leaked@example.com" };
    ev = "wild_after_multiline_if";
  }
  capturePostHogEvent(env, ev, props, ctx);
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
            self.assertEqual(wild_events, {"wild_after_multiline_if"})
            pii_keys = {
                v["key"]
                for v in report["violations"]
                if v["rule"] == "telemetry_pii_key_violation"
            }
            self.assertEqual(pii_keys, {"email"})

    def test_round4_finding2_ternary_condition_ending_in_as_word_boundary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "ios/Apps/ReaderPodApp/Features/Round4HasExtras.swift",
                """
func checkHasExtras(hasExtras: Bool, wasAlias: Bool) {
    LiveServicesManager.track(hasExtras ? "wild_swift_has_extras" : "reader_open", properties: ["source_type": "web"])
    LiveServicesManager.track(wasAlias ? "reader_open" : "wild_swift_was_alias", properties: ["source_type": "web"])
}
""",
            )
            _write_file(
                root,
                "infra/workers/round4_has_extras.ts",
                """
export function checkHasExtrasTs(env: any, hasExtras: boolean, ctx: any) {
  capturePostHogEvent(env, hasExtras ? "wild_ts_has_extras" : "edge_ok_event", { domain_host: "a.com" }, ctx);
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
                {"wild_swift_has_extras", "wild_swift_was_alias", "wild_ts_has_extras"},
            )

    def test_round4_finding3_ts_as_const_ternary_consts_and_no_default_param_bleed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "infra/workers/round4_ts_consts.ts",
                """
export function helperWithDefault(evName = "not_an_event_default_param") {
  return evName;
}

export function trackIt(env: any, evName: string, cond: boolean, ctx: any) {
  // Default param from helperWithDefault must NOT bleed into evName here!
  capturePostHogEvent(env, evName, { domain_host: "safe.com" }, ctx);

  // `as const` inline and bound string literals
  capturePostHogEvent(env, "wild_inline_as_const" as const, { domain_host: "safe.com" }, ctx);
  const boundAsConst = "wild_bound_as_const" as const;
  capturePostHogEvent(env, boundAsConst, { domain_host: "safe.com" }, ctx);

  // Ternary event const and alias
  const ev1 = cond ? "wild_ternary_const" : "edge_ok_event";
  const ev2 = ev1;
  capturePostHogEvent(env, ev2, { domain_host: "safe.com" }, ctx);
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
                {"wild_inline_as_const", "wild_bound_as_const", "wild_ternary_const"},
            )
            self.assertNotIn("not_an_event_default_param", wild_events)

    def test_round4_finding4_python_intra_branch_overwrite_no_false_positive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg_path = _make_clean_repo(root)
            _write_file(
                root,
                "backend/apps/core/round4_overwrite.py",
                """
import posthog

def unconditional_overwrite_inside_if(uid: str, cond: bool) -> None:
    ev = "placeholder_not_emitted"
    props = {"email": "not_emitted@example.com"}
    if cond:
        ev = "django_ok_event"
        props = {"error_code": "none"}
        posthog.capture(uid, ev, props)
""",
            )
            report = guard.run_governance_check(root, reg_path)
            self.assertTrue(
                report["ok"],
                f"Overwritten pre-if placeholder/PII caused false positive: {report['violations']}",
            )


if __name__ == "__main__":
    unittest.main()
