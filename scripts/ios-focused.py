#!/usr/bin/env python3
"""Local feedback, not release acceptance. No simulator starts without an explicit UDID."""
import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import platform
import re
import signal
import subprocess
import sys
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "ios"
CACHE = ROOT / ".build" / "ios-feedback"
COLD_BUILD_SECONDS = 600
STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def selector(value):
    if not re.fullmatch(r"[A-Za-z_]\w*(/[A-Za-z_]\w*)?", value, flags=re.ASCII):
        raise argparse.ArgumentTypeError("select one Suite or Suite/testMethod, not a pattern or target")
    return value


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core", type=selector, help="ReaderPodCoreTests suite or suite/test")
    parser.add_argument("--app", type=selector, help="ReaderPodAppTests class or class/test")
    parser.add_argument("--ui", type=selector, help="functional ReaderPodUITests class or class/test")
    parser.add_argument("--jobs", type=int, choices=(1, 2), default=1)
    parser.add_argument("--owned-simulator", type=uuid.UUID, metavar="UDID",
                        help="also run on this approved, task-owned, powered-off simulator")
    parser.add_argument("--api-port", type=int, help="optional local fixture on 127.0.0.1")
    args = parser.parse_args()
    if not (args.core or args.app or args.ui):
        parser.error("name at least one relevant suite; no implicit full run")
    if (args.owned_simulator or args.api_port is not None) and not (args.app or args.ui):
        parser.error("simulator options require --app or --ui")
    if args.api_port is not None and not 1024 <= args.api_port <= 65535:
        parser.error("fixture port must be in 1024...65535")
    if args.ui and args.ui.split("/")[0] == "ReaderPodPerformanceUITests":
        parser.error("use the existing ReleasePerformance gate on hardware")
    return args


def run(*cmd, timeout=None, capture=False):
    return subprocess.run(cmd, cwd=IOS, check=True, timeout=timeout, text=True,
                          stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.STDOUT if capture else None).stdout


def core_tests(args):
    # SwiftPM returns success even for a misspelled --filter. Require an actual test.
    suite = re.escape(args.core)
    output = run("swift", "test", "--package-path", "Packages/ReaderPodCore",
                 "--scratch-path", CACHE / "core", "--jobs", str(args.jobs),
                 "--no-parallel", "--filter", rf"^ReaderPodCoreTests[./]{suite}([./(]|$)",
                 capture=True, timeout=COLD_BUILD_SECONDS)
    print(output, end="")
    if not re.search(r"(?:Test run with [1-9]\d* tests?.*passed|Executed [1-9]\d* tests?,)", output):
        raise RuntimeError("No executed test confirmed; check --core and the SwiftPM output.")


def check_devices(udid, *, started=False):
    devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "--json", capture=True, timeout=20))
    ios = set()
    busy = set()
    for runtime, entries in devices["devices"].items():
        for device in entries:
            identifier = device["udid"].upper()
            if ".iOS-" in runtime and device.get("isAvailable", False):
                ios.add(identifier)
            if device["state"] != "Shutdown":
                busy.add((identifier, device["state"]))
    if udid and udid not in ios:
        raise RuntimeError("The supplied UDID is not an available iOS simulator.")
    expected = {(udid, "Booted")} if started else set()
    if busy != expected:
        raise RuntimeError("Simulator state changed or another device is busy. No takeover or automatic retry.")


@contextmanager
def defer_stop():
    # A stop requested while simctl is acknowledging a boot must not land between its
    # side effect and our ownership receipt. Unmask inside the outer cleanup scope.
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
    try:
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)


@contextmanager
def simulator_lease(udid, results):
    check_devices(udid)  # recheck while holding the runner lock, after the cold build
    lease = results / "simulator-lease.json"

    def receipt(state):
        lease.write_text(json.dumps({"udid": udid, "ownerPID": os.getpid(), "state": state}) + "\n")

    owned = False
    try:
        with defer_stop():
            receipt("pending")
            try:
                run("xcrun", "simctl", "boot", udid, timeout=45)
            except BaseException:
                # A competing process may have won the boot race. Never infer ownership.
                print(f"Boot receipt missing for {udid}. Verify its state and ownership; "
                      "manual cleanup may be needed. No shutdown attempted.", file=sys.stderr)
                raise
            owned = True
            receipt("owned")
        run("xcrun", "simctl", "bootstatus", udid, timeout=120)
        yield
    finally:
        if owned:
            with defer_stop():
                try:
                    run("xcrun", "simctl", "shutdown", udid, timeout=60)
                    receipt("released")
                except BaseException:
                    print(f"Cleanup unconfirmed for {udid}. Verify its state before retrying.", file=sys.stderr)
                    raise


def app_tests(args):
    udid = str(args.owned_simulator).upper() if args.owned_simulator else None
    check_devices(udid)
    plan = "RuntimeAPI" if args.ui else "FastCore"
    common = [
        "-project", "ReaderPod.xcodeproj", "-scheme", "ReaderPodApp", "-testPlan", plan,
        "-configuration", "Debug", "-derivedDataPath", CACHE / plan,
        "-clonedSourcePackagesDirPath", CACHE / "SourcePackages", "-jobs", str(args.jobs),
        "CODE_SIGNING_ALLOWED=NO", "ARCHS=" + platform.machine(),
        "API_BASE_URL=http://127.0.0.1:" + str(args.api_port or 1),
        "CLERK_PUBLISHABLE_KEY=", "REVENUECAT_PUBLIC_API_KEY=", "POSTHOG_PROJECT_TOKEN=",
    ]
    # Use the repo's XcodeGen source of truth, not a stale checked-in project.
    run("xcodegen", "generate", timeout=60)
    run("xcodebuild", "build-for-testing", *common, "-destination", "generic/platform=iOS Simulator",
        timeout=COLD_BUILD_SECONDS)
    if not udid:
        print("Compiled only: no simulator was booted and no app or UI tests were run.")
        return

    results = Path(tempfile.mkdtemp(prefix="results-", dir=CACHE))
    print(f"Focused results: {results}", flush=True)
    with simulator_lease(udid, results):
        for target, selected in (("ReaderPodAppTests", args.app), ("ReaderPodUITests", args.ui)):
            if not selected:
                continue
            check_devices(udid, started=True)
            bundle = results / f"{target}.xcresult"
            run("xcodebuild", "test-without-building", *common,
                "-destination", f"platform=iOS Simulator,id={udid}",
                "-parallel-testing-enabled", "NO", f"-only-testing:{target}/{selected}",
                "-resultBundlePath", bundle, timeout=900)
            summary = json.loads(run("xcrun", "xcresulttool", "get", "test-results", "summary",
                                     "--path", bundle, capture=True, timeout=30))
            if (summary["result"] != "Passed" or summary["passedTests"] < 1
                    or summary["passedTests"] != summary["totalTestCount"]):
                raise RuntimeError(f"Selection failed, skipped, or empty: {target}/{selected}")


def interrupted(*_):
    raise KeyboardInterrupt


def main():
    args = parse_args()
    for stop in STOP_SIGNALS:
        signal.signal(stop, interrupted)
    CACHE.mkdir(parents=True, exist_ok=True)
    # One local runner across worktrees. Kernel releases the lock even after abrupt exit.
    lock = Path(tempfile.gettempdir()) / f"readerpod-ios-feedback-{os.getuid()}.lock"
    with os.fdopen(os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Another ReaderPod local feedback run is active.") from None
        if args.core:
            core_tests(args)
        if args.app or args.ui:
            app_tests(args)
    print("Local feedback only. PR, full device coverage and release gates are still required.")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit("Stopped. Inspect the simulator lease if a boot or shutdown was unconfirmed.")
    except subprocess.CalledProcessError as failure:
        if failure.stdout:
            print(failure.stdout, file=sys.stderr)
        sys.exit(f"Command failed: {failure.cmd[0]} ({failure.returncode})")
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as failure:
        sys.exit(str(failure))
