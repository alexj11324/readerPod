"""Exercise only fake Apple/Swift tools, on Linux or macOS. Never boots a simulator."""
import importlib.util
import io
import json
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("feedback", Path(__file__).resolve().parents[1] / "ios-focused.py")
feedback = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(feedback)
PHONE = "AAAAAAAA-1234-4000-8000-123456789ABC"
OTHER = "BBBBBBBB-1234-4000-8000-123456789ABC"
APP = ["--app", "FeedReaderReliabilityTests"]
OWNED = ["--owned-simulator", PHONE]


class FocusedRunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.commands = []
        self.busy = None
        self.fail_at = None
        self.count = 1
        self.no_match = False
        self.race = False
        self.timeout_at = None
        self.stop_during_boot = None
        self.error = io.StringIO()

    def tool(self, argv, **kwargs):
        cmd = [str(v) for v in argv]
        self.commands.append(cmd)
        action = cmd[2] if cmd[0] == "xcrun" else cmd[1]
        if action in ("build-for-testing", "test"):
            self.assertEqual(kwargs["timeout"], 600)
        if action == self.timeout_at:
            raise subprocess.TimeoutExpired(cmd, kwargs["timeout"])
        if action == self.fail_at:
            raise subprocess.CalledProcessError(1, cmd)
        out = ""
        if action == "list":
            out = json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
                {"udid": d, "isAvailable": True, "state": "Booted" if d == self.busy else "Shutdown"}
                for d in (PHONE, OTHER)
            ]}})
        elif action == "boot":
            self.busy = cmd[-1]
            if self.stop_during_boot:
                self.assertIs(signal.getsignal(self.stop_during_boot), feedback.interrupted)
                signal.raise_signal(self.stop_during_boot)
        elif action == "bootstatus":
            self.assertEqual(kwargs["timeout"], 120)
        elif action == "shutdown":
            self.assertEqual(cmd[-1], PHONE)
            self.busy = None
        elif action == "build-for-testing" and self.race:
            self.busy = PHONE
        elif action == "get":
            out = json.dumps({"result": "Passed", "passedTests": self.count, "totalTestCount": self.count})
        elif action == "test":
            out = "No matching test cases were run" if self.no_match else "Test run with 3 tests in 1 suite passed"
        return subprocess.CompletedProcess(cmd, 0, stdout=out)

    def invoke(self, *args):
        handlers = {sig: signal.getsignal(sig) for sig in feedback.STOP_SIGNALS}
        try:
            with patch.object(feedback, "CACHE", Path(self.tmp.name)), \
                    patch.object(feedback.tempfile, "gettempdir", return_value=self.tmp.name), \
                    patch.object(sys, "argv", ["ios-focused.py", *args]), \
                    patch.object(feedback.subprocess, "run", side_effect=self.tool), \
                    patch.object(sys, "stdout", io.StringIO()), patch.object(sys, "stderr", self.error):
                feedback.main()
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)

    def test_scoped_package_and_no_simulator(self):
        self.invoke("--core", "FeedAndBodyReliabilityTests")
        self.assertEqual(len(self.commands), 1)
        cmd = self.commands[0]
        self.assertEqual(cmd[:2], ["swift", "test"])
        self.assertEqual(cmd[cmd.index("--jobs") + 1], "1")
        self.assertIn("--no-parallel", cmd)
        self.assertNotIn("--sanitize=thread", cmd)
        self.assertIn("FeedAndBodyReliabilityTests", cmd[cmd.index("--filter") + 1])

    def test_zero_matching_core_tests_stops_before_build(self):
        self.no_match = True
        with self.assertRaises(RuntimeError):
            self.invoke("--core", "Typo", *APP, *OWNED)
        self.assertEqual(len(self.commands), 1)

    def test_unscoped_or_excessive_request_fails_closed(self):
        for args in ([], OWNED, ["--core", ".*"], [*APP, "--jobs", "3"], ["--ui", "ReaderPodPerformanceUITests"]):
            with self.assertRaises(SystemExit):
                self.invoke(*args)
        self.assertFalse(self.commands)

    def test_app_without_explicit_device_only_compiles_fastcore(self):
        self.invoke(*APP)
        self.assertEqual(self.commands[-1][:2], ["xcodebuild", "build-for-testing"])
        self.assertIn("FastCore", self.commands[-1])
        self.assertIn("generic/platform=iOS Simulator", self.commands[-1])
        self.assertFalse(any("boot" in c for c in self.commands))

    def test_app_and_ui_share_one_runtime_build_and_one_boot(self):
        self.invoke(*APP, "--ui", "ReaderPodLayoutStabilityUITests/testQueueTopBarAndFloatingSegmentLayoutStability", *OWNED)
        builds = [c for c in self.commands if "build-for-testing" in c]
        tests = [c for c in self.commands if "test-without-building" in c]
        boot = ["xcrun", "simctl", "boot", PHONE]
        self.assertEqual(len(builds), 1)
        self.assertEqual(len(tests), 2)
        self.assertEqual(self.commands.count(boot), 1)
        self.assertLess(self.commands.index(builds[0]), self.commands.index(boot))
        self.assertLess(self.commands.index(boot), self.commands.index(tests[0]))
        self.assertIn("-only-testing:ReaderPodAppTests/FeedReaderReliabilityTests", tests[0])
        self.assertIn("-only-testing:ReaderPodUITests/ReaderPodLayoutStabilityUITests/testQueueTopBarAndFloatingSegmentLayoutStability", tests[1])
        for cmd in builds + tests:
            self.assertIn("RuntimeAPI", cmd)
            self.assertEqual(cmd[cmd.index("-jobs") + 1], "1")
            self.assertEqual(cmd[cmd.index("-derivedDataPath") + 1], builds[0][builds[0].index("-derivedDataPath") + 1])
        for cmd in tests:
            self.assertEqual(cmd[cmd.index("-parallel-testing-enabled") + 1], "NO")
        self.assertEqual(self.commands[-1], ["xcrun", "simctl", "shutdown", PHONE])

    def test_no_takeover_before_or_during_build(self):
        for busy, race in ((OTHER, False), (PHONE, False), (None, True)):
            self.busy, self.race = busy, race
            with self.assertRaises(RuntimeError):
                self.invoke(*APP, *OWNED)
        self.assertFalse(any("boot" in c or "shutdown" in c for c in self.commands))

    def test_no_shutdown_if_build_or_boot_fails(self):
        for failure in ("build-for-testing", "boot"):
            self.fail_at = failure
            with self.assertRaises(subprocess.CalledProcessError):
                self.invoke(*APP, *OWNED)
        self.assertFalse(any("shutdown" in c for c in self.commands))

    def test_shutdown_on_failed_bootstatus_test_or_results(self):
        for failure in ("bootstatus", "test-without-building", "get"):
            self.fail_at = failure
            with self.assertRaises(subprocess.CalledProcessError):
                self.invoke(*APP, *OWNED)
            self.assertEqual(self.commands[-1], ["xcrun", "simctl", "shutdown", PHONE])

    def test_pending_stop_at_boot_acknowledgement_releases_only_owned_device(self):
        for sig in feedback.STOP_SIGNALS:
            self.stop_during_boot = sig
            with self.assertRaises(KeyboardInterrupt):
                self.invoke(*APP, *OWNED)
            self.assertIsNone(self.busy)
            self.assertEqual(self.commands[-1], ["xcrun", "simctl", "shutdown", PHONE])
        self.assertFalse(any("bootstatus" in c or "test-without-building" in c for c in self.commands))
        leases = list(Path(self.tmp.name).glob("results-*/simulator-lease.json"))
        self.assertEqual(len(leases), len(feedback.STOP_SIGNALS))
        for lease in leases:
            self.assertEqual(json.loads(lease.read_text())["state"], "released")

    def test_unconfirmed_boot_names_exact_device_but_does_not_take_over(self):
        self.timeout_at = "boot"
        with self.assertRaises(subprocess.TimeoutExpired):
            self.invoke(*APP, *OWNED)
        self.assertIn(PHONE, self.error.getvalue())
        self.assertIn("manual cleanup", self.error.getvalue())
        self.assertFalse(any("shutdown" in c for c in self.commands))

    def test_bounded_cold_build_and_package_never_boot_on_timeout(self):
        for action in ("build-for-testing", "test"):
            self.timeout_at = action
            with self.assertRaises(subprocess.TimeoutExpired):
                self.invoke("--core", "FeedAndBodyReliabilityTests", *APP, *OWNED)
        self.assertFalse(any("boot" in c for c in self.commands))

    def test_unconfirmed_shutdown_fails_and_names_device(self):
        self.timeout_at = "shutdown"
        with self.assertRaises(subprocess.TimeoutExpired):
            self.invoke(*APP, *OWNED)
        self.assertIn(PHONE, self.error.getvalue())
        self.assertIn("Cleanup unconfirmed", self.error.getvalue())

    def test_zero_selected_app_tests_is_failure(self):
        self.count = 0
        with self.assertRaises(RuntimeError):
            self.invoke(*APP, *OWNED)
        self.assertIsNone(self.busy)


if __name__ == "__main__":
    unittest.main()
