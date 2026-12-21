"""Exercise the release decision and its actual query without production credentials."""

import json
import os
import re
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path

GATE = Path(__file__).resolve().parents[1] / "release-crash-gate.sh"


class ReleaseCrashGateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        # Only the API response and transport are simulated. Save the query for
        # evaluation against a local time series below.
        curl = self.work / "curl"
        curl.write_text(
            '#!/bin/sh\nset -eu\nwhile [ "$1" != "-d" ]; do shift; done\n'
            'printf %s "$2" > query.json\nprintf %s "$RESPONSE"\n'
        )
        curl.chmod(0o700)

    def gate(self, *args, response=None):
        env = {"PATH": f"{self.work}{os.pathsep}{os.environ['PATH']}"}
        if response is not None:
            env.update(POSTHOG_PROJECT_ID="fixture", POSTHOG_PERSONAL_API_KEY="unused", RESPONSE=response)
        return subprocess.run(
            ["bash", GATE, *args],
            check=False,
            cwd=self.work,
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )

    def test_missing_or_broken_telemetry_never_certifies_a_release(self):
        for row in (
            [], [500, 0], [0, 0, 0], [0, 3, 0], [None, 0, 0], [75, None, 0],
            [-1, 0, 0], [70, -1, 0], [3.5, 0, 0], [True, 0, 0], [500, 0, None],
            [500, 0, -1], [500, 0, True], [500, 0, 1],
        ):
            with self.subTest(row=row):
                result = self.gate("--allow-unconfigured", response=json.dumps({"results": [row]}))
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("PASS", result.stdout)
        for bad in ("", "{}", "invalid", '{"results":[]}', '{"results":[[500,0,0]],"error":"timeout"}'):
            with self.subTest(response=bad):
                self.assertNotEqual(self.gate(response=bad).returncode, 0)

    def test_approval_boundary_uses_unrounded_values(self):
        # Exactly one crash in 500 starts meets the project floor. One
        # extra report in ten million starts must fail, even if rounded to 99.8%.
        for factor in (1, 2, 11, 20000):
            for difference in (-1, 0, 1):
                with self.subTest(scale=factor, difference=difference):
                    payload = {"results": [[500 * factor, factor + difference, 0]]}
                    result = self.gate(response=json.dumps(payload))
                    self.assertEqual(result.returncode, int(difference > 0), result.stderr)

    def test_supplied_rates_and_thresholds_are_finite_percentages(self):
        for rate, status in (("99.8", 0), ("99.7999999999999999", 1), ("100", 0), ("99.1", 1)):
            self.assertEqual(self.gate("--crash-free-rate", rate).returncode, status, rate)
        for invalid in ("nan", "inf", "-0.01", "100.01", "unknown"):
            with self.subTest(value=invalid):
                self.assertEqual(self.gate("--crash-free-rate", invalid).returncode, 2)
                self.assertEqual(self.gate("--crash-free-rate", "100", "--min-rate", invalid).returncode, 2)

    def test_unconfigured_build_check_cannot_claim_a_measured_rate(self):
        self.assertNotEqual(self.gate().returncode, 0)
        result = self.gate("--allow-unconfigured")
        self.assertEqual(result.returncode, 0)
        self.assertIn("NOT_MEASURED", result.stdout)
        self.assertNotIn("PASS", result.stdout)

    def test_invalid_lookback_is_rejected_before_querying(self):
        for hours in ("0", "-3", "unknown"):
            result = self.gate("--lookback-hours", hours, response='{"results":[[500,0,0]]}')
            self.assertEqual(result.returncode, 2, hours)
            self.assertFalse((self.work / "query.json").exists())

    def test_actual_workflow_distinguishes_an_unsigned_branch_from_a_release_tag(self):
        # Use the same YAML reader as ci-governance-guard.sh and exercise the
        # workflow's own branch logic. No secrets or network are available here.
        workflow = GATE.parents[1] / ".github/workflows/ios-release.yml"
        step = subprocess.check_output(
            [
                "ruby",
                "-ryaml",
                "-e",
                (
                    'jobs = YAML.safe_load(File.read(ARGV[0])).fetch("jobs"); '
                    'steps = jobs.fetch("release-preflight-guard").fetch("steps"); '
                    'puts steps.find { |s| s.dig("env", "CRASH_FREE_RATE_OVERRIDE") }.fetch("run")'
                ),
                workflow,
            ],
            text=True,
        )
        (self.work / "scripts").mkdir()
        (self.work / "scripts" / GATE.name).symlink_to(GATE)
        summary = self.work / "summary"
        for event, ref, override, counts, allowed in (
            ("workflow_dispatch", "heads/main", "", None, True),
            ("workflow_dispatch", "tags/v1.0.1", "", None, False),
            ("push", "tags/v1.0.1", "", None, False),
            ("push", "tags/v1.0.1", "", [0, 0, 0], False),
            ("push", "tags/v1.0.1", "", [500, 2, 0], False),
            ("push", "tags/v1.0.1", "", [500, 1, 0], True),
            ("push", "tags/v1.0.1", "", [500, 0, 1], False),
            ("workflow_dispatch", "heads/main", "", [500, 2, 0], False),
            ("workflow_dispatch", "heads/main", "99.7", None, False),
            ("workflow_dispatch", "heads/main", "99.8", None, True),
        ):
            with self.subTest(event=event, ref=ref, rate=override, counts=counts):
                summary.write_text("")
                env = {
                    "PATH": f"{self.work}{os.pathsep}{os.environ['PATH']}",
                    "GITHUB_EVENT_NAME": event,
                    "GITHUB_REF": "refs/" + ref,
                    "GITHUB_STEP_SUMMARY": str(summary),
                    "CRASH_FREE_RATE_OVERRIDE": override,
                }
                if counts:
                    env.update(
                        POSTHOG_PROJECT_ID="fixture",
                        POSTHOG_PERSONAL_API_KEY="unused",
                        RESPONSE=json.dumps({"results": [counts]}),
                    )
                result = subprocess.run(
                    ["bash", "-c", step],
                    check=False,
                    cwd=self.work,
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(result.returncode == 0, allowed, result.stderr)
                if allowed and not override and not counts:
                    self.assertIn("NOT_MEASURED", result.stdout)
                    self.assertTrue(summary.read_text().strip())

    def release_query(self, hours=24):
        result = self.gate("--lookback-hours", str(hours), response='{"results":[[500,0,0]]}')
        self.assertEqual(result.returncode, 0, result.stderr)
        query = json.loads((self.work / "query.json").read_text())["query"]["query"]
        # Bind PostHog syntax to the equivalent local columns and aggregates.
        query = re.sub(r"INTERVAL\s+(\d+)\s+HOUR", r"\1", query, flags=re.IGNORECASE)
        query = re.sub(r"\bcountIf\s*\(", "sum(", query, flags=re.IGNORECASE)
        return query.replace("properties.$", "").replace("properties.", "")

    def telemetry(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.create_function("now", 0, lambda: 100)
        db.create_function("toString", 1, lambda value: value if value is None else str(value))
        db.execute(
            "CREATE TABLE events(timestamp, event, diagnostic_kind, sample_count, "
            "app_namespace DEFAULT 'app.readerpod.ios', is_emulator DEFAULT 'false')"
        )
        return db

    def test_current_and_legacy_diagnostics_in_the_requested_window(self):
        db = self.telemetry()
        rows = [
            (99, "Application Opened", None, None),
            (98, "$session_start", None, None),
            (97, "ios_metrickit_diagnostic", "crash", 2),
            (97, "ios_metrickit_diagnostic", "crash", 2),
            (97, "ios_metrickit_diagnostic", "hang", 5),
            (97, "ios_metrickit_diagnostic", "scroll_hitch_regression", 1),
            (97, "ios_metrickit_diagnostic", "cpu_exception", 2),
            (97, "ios_metrickit_diagnostic", "disk_write_exception", 1),
            (90, "metrickit_crash_diagnostic", None, None),
            (88, "$exception", None, None),
            (10, "ios_metrickit_diagnostic", "crash", 1),
            (103, "ios_metrickit_diagnostic", "crash", 1),
        ]
        db.executemany("INSERT INTO events(timestamp, event, diagnostic_kind, sample_count) VALUES (?, ?, ?, ?)", rows)
        for hours, expected in ((1, (1, 0, 0)), (3, (2, 2, 0)), (10, (2, 3, 0)), (24, (2, 4, 0))):
            with self.subTest(hours=hours):
                self.assertEqual(db.execute(self.release_query(hours)).fetchone(), expected)

    def test_simulator_traffic_cannot_turn_a_failing_release_green(self):
        query = self.release_query()
        for starts in (0, 30, 499, 500):
            db = self.telemetry()
            db.executemany("INSERT INTO events(timestamp, event) VALUES (99, 'Application Opened')", [()] * starts)
            db.execute("INSERT INTO events(timestamp, event, diagnostic_kind) VALUES (98, 'ios_metrickit_diagnostic', 'crash')")
            for extra in (0, 1, 500, 6000):
                with self.subTest(starts=starts, extra=extra):
                    db.executemany(
                        "INSERT INTO events(timestamp, event, is_emulator) VALUES (97, '$session_start', 'true')",
                        [()] * extra,
                    )
                    counts = db.execute(query).fetchone()
                    self.assertEqual(counts, (starts, 1, 0))
                    result = self.gate(response=json.dumps({"results": [counts]}))
                    self.assertEqual(result.returncode, 2 if starts == 0 else int(starts < 500), result.stderr)
                    db.execute("DELETE FROM events WHERE is_emulator = 'true'")

    def test_unidentified_launches_cannot_supply_evidence_or_hide_unclassified_crashes(self):
        query = self.release_query()
        app = "app.readerpod.ios"
        insert = "INSERT INTO events(timestamp, event, app_namespace, is_emulator) VALUES (99, ?, ?, ?)"
        for namespace, simulated, unknown in (
            (app, "true", 0), (app + ".dev", "false", 0), (None, "true", 0),
            (app, None, 1), (app, "", 1), (app, "unknown", 1), (None, "false", 1), ("", "false", 1),
        ):
            with self.subTest(app=namespace, simulated=simulated):
                db = self.telemetry()
                db.execute(insert, ("Application Opened", app, "false"))
                db.execute(insert, ("Application Opened", namespace, simulated))
                self.assertEqual(db.execute(query).fetchone(), (1, 0, 0))
                db.execute(insert, ("$exception", namespace, simulated))
                counts = db.execute(query).fetchone()
                self.assertEqual(counts, (1, 0, unknown))
                result = self.gate(response=json.dumps({"results": [counts]}))
                if unknown:
                    self.assertIn("NOT_MEASURED", result.stderr)
                self.assertEqual(result.returncode, 2 * unknown, result.stderr)


if __name__ == "__main__":
    unittest.main()
