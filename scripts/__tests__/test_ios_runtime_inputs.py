"""Run the build and consumer shell steps in fresh directories, without Xcode."""

import itertools
import json
import os
import random
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import ClassVar, TypedDict

ROOT = Path(__file__).resolve().parents[2]
PRODUCT = "ReaderPod-RuntimeAPI.xctestproducts"
CONSUMERS = ("ios-app-unit-tests", "ios-ui-tests")


def run(*args, root=ROOT, sha="", check=True):
    return subprocess.run(
        args, cwd=root, text=True, env={**os.environ, "GITHUB_SHA": sha}, check=check, capture_output=True
    )


def workflow_jobs(name):
    return json.loads(
        run(
            "ruby",
            "-ryaml",
            "-rjson",
            "-e",
            'puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true)["jobs"])',
            f".github/workflows/{name}.yml",
        ).stdout
    )


class WorkflowStep(TypedDict, total=False):
    id: str
    name: str
    run: str


class WorkflowJob(TypedDict):
    steps: list[WorkflowStep]


class DiagnosticSelectionTests(unittest.TestCase):
    ci: ClassVar[dict[str, WorkflowJob]]
    nightly: ClassVar[dict[str, WorkflowJob]]

    @classmethod
    def setUpClass(cls):
        cls.ci = workflow_jobs("ios-ci")
        cls.nightly = workflow_jobs("ios-diagnostics-nightly")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.output = self.root / "outputs"

    def shell(self, script, **env):
        self.output.write_text("")
        return subprocess.run(
            ["bash", "--noprofile", "--norc", "-c", script], cwd=self.root, text=True,
            env={"PATH": os.environ["PATH"], "GITHUB_OUTPUT": str(self.output),
                 "GITHUB_WORKSPACE": str(self.root), "TMPDIR": str(self.root), **env},
            capture_output=True, timeout=10,
        )

    def test_nightly_matrix_resolves_only_requested_diagnostics(self):
        steps = self.nightly["validate-apple-gate-registry"]["steps"]
        script = next(step["run"] for step in steps if step.get("id") == "resolve_plans")
        single = {"runtime-api": "RuntimeAPI", "asan": "ASan", "tsan": "TSan", "ubsan": "UBSan"}
        dispatches = [("workflow_dispatch", s) for s in (*single, "all", "core-sanitizers")]
        for event, selection in [("schedule", ""), *dispatches]:
            with self.subTest(event=event, selection=selection):
                result = self.shell(script, EVENT_NAME=event, SELECTED_PLANS=selection)
                self.assertEqual(result.returncode, 0, result.stderr)
                outputs = dict(line.split("=", 1) for line in self.output.read_text().splitlines())
                plans = json.loads(outputs["plans_json"])
                self.assertIsInstance(plans, list)
                self.assertEqual(outputs["run_simulator"], "false" if selection == "core-sanitizers" else "true")
                if selection != "core-sanitizers":
                    self.assertCountEqual(plans, [single[selection]] if selection in single else single.values())

    def test_only_an_available_ios_phone_can_be_selected_and_booted(self):
        tools = """
            xcrun() {
                case "$*" in
                    "simctl list devices available -j") echo "$DEVICES" ;;
                    *) echo "$*" >> calls ;;
                esac
            }
        """
        phone = {"name": "iPhone 16 Pro", "isAvailable": True, "udid": "16-pro"}
        ignored = [dict(phone, isAvailable=False, udid="offline"), dict(phone, name="iPad", udid="tablet")]
        fallback = dict(phone, name="iPhone SE", udid="fallback")
        for job in (*CONSUMERS, "ios-simulator-diagnostics"):
            jobs = self.ci if job in CONSUMERS else self.nightly
            script = next(step["run"] for step in jobs[job]["steps"] if step.get("id") == "sim")
            cases = [([], None), ([fallback], "fallback"), ([phone, fallback], "16-pro"), ([fallback, phone], "16-pro")]
            for pro, standard, winner in (
                (True, True, "17-pro"), (True, False, "17-pro"), (False, True, "17"), (False, False, "16-pro"),
            ):
                phones = (
                    phone,
                    dict(phone, name="iPhone 17 Pro", udid="17-pro", isAvailable=pro),
                    dict(phone, name="iPhone 17", udid="17", isAvailable=standard),
                )
                preferred = winner if job in CONSUMERS else "16-pro"
                cases.extend((list(order), preferred) for order in itertools.permutations(phones))
            for candidates, expected in cases:
                with self.subTest(job=job, candidates=candidates):
                    calls = self.root / "calls"
                    calls.write_text("")
                    devices = {"watchOS": [dict(phone, udid="watch")], "iOS-26": [*ignored, *candidates]}
                    result = self.shell(tools + script, DEVICES=json.dumps({"devices": devices}))
                    self.assertEqual(result.returncode == 0, expected is not None, result.stderr)
                    self.assertEqual(self.output.read_text().splitlines(), [f"udid={expected}"] if expected else [])
                    boots = [f"simctl boot {expected}"] if expected and job in CONSUMERS else []
                    self.assertEqual(calls.read_text().splitlines(), boots)

    def test_markdown_benchmark_requires_one_executed_release_test(self):
        steps = self.ci["swift-package-tests"]["steps"]
        script = next(s["run"] for s in steps if s.get("name", "").startswith("Measure Markdown latency"))
        tools = r"""
            swift() {
                printf '%s\n' "$@" > args
                while (( $# > 1 )); do
                    if [[ "$1" == --xunit-output ]]; then
                        printf '%s' "$REPORT" > "$2"
                        return "$STATUS"
                    fi
                    shift
                done
                return 64
            }
            # Evaluate the workflow's XPath even on runners without xmllint.
            xmllint() {
                [[ "$1" == --xpath && $# == 3 ]] || return 64
                ruby -rrexml/document -e '
                    report = REXML::Document.new(File.read(ARGV[1]))
                    puts REXML::XPath.first(report, ARGV[0])
                ' "$2" "$3"
            }
        """
        selector = "MarkdownBlockProjectorTests/coldAndWarmParseLatencyMeetsLongFormAndNewsletterBudgets"
        for executed, skipped, status in itertools.product(range(3), range(2), (0, 1)):
            with self.subTest(executed=executed, skipped=skipped, status=status):
                cases = "<testcase/>" * executed + "<testcase><skipped/></testcase>" * skipped
                result = self.shell(
                    tools + script, RUNNER_TEMP=str(self.root), STATUS=str(status),
                    REPORT=f"<testsuite>{cases}</testsuite>",
                )
                self.assertEqual(result.returncode == 0, status == 0 and executed == 1, result.stderr)
                args = (self.root / "args").read_text().splitlines()
                self.assertEqual(args[0], "test")
                self.assertEqual(args[args.index("-c") + 1], "release")
                self.assertEqual(args[args.index("--filter") + 1], selector)
                self.assertIn("--disable-xctest", args)
                self.assertFalse(any(arg.startswith("--sanitize") for arg in args))

    def test_effective_settings_require_a_valid_share_target_invocation(self):
        # A standalone Xcode target rejects -derivedDataPath.
        tool = """
            xcodebuild() {
                case " $* " in
                    *" -scheme ReaderPodApp "*) echo "$APP" ;;
                    *" -target ShareExtension "*)
                        [[ " $* " != *" -derivedDataPath "* ]] || return 64
                        echo "$EXTENSION" ;;
                    *) return 64 ;;
                esac
            }
        """
        app = ["SWIFT_VERSION = 6.0", "SWIFT_STRICT_CONCURRENCY = complete", "SWIFT_TREAT_WARNINGS_AS_ERRORS = YES"]
        for jobs, job in ((self.ci, "ios-app-build"), (self.nightly, "ios-simulator-diagnostics")):
            script = next(s["run"] for s in jobs[job]["steps"] if s.get("name", "").startswith("Verify Effective Swift"))
            for omitted, safe in itertools.product([None, *app], (True, False)):
                with self.subTest(job=job, omitted=omitted, extension_safe=safe):
                    result = self.shell(tool + script, APP="\n".join(s for s in app if s != omitted),
                                        EXTENSION="APPLICATION_EXTENSION_API_ONLY = " + ("YES" if safe else "NO"))
                    self.assertEqual(result.returncode == 0, omitted is None and safe, result.stderr)

    def test_swiftpm_cache_keys_track_package_tree_and_isolate_main_saves(self):
        steps = self.ci["swift-package-tests"]["steps"]
        script = next(s["run"] for s in steps if s.get("id") == "spm-meta")
        pkg = self.root / "ios" / "Packages" / "ReaderPodCore"
        pkg.mkdir(parents=True)
        (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        (pkg / "Package.resolved").write_text("{}\n")
        tools = """
            swift() { echo "Apple Swift version 6.4.4 (test)"; }
            git() {
                [[ "$*" == "rev-parse HEAD:ios/Packages/ReaderPodCore" ]] || return 64
                echo "0123456789abcdef0123456789abcdef01234567"
            }
        """
        for ref, expected_suffix in (("refs/heads/main", "tree-0123456789abcdef"), ("refs/pull/42/merge", "deps-base")):
            with self.subTest(ref=ref):
                result = self.shell(tools + script, RUNNER_OS_NAME="macOS", GIT_REF=ref)
                self.assertEqual(result.returncode, 0, result.stderr)
                outputs = dict(line.split("=", 1) for line in self.output.read_text().splitlines())
                self.assertTrue(outputs["core_prefix"].startswith("macOS-spm-core-v2-"))
                self.assertEqual(outputs["core_key"], outputs["core_prefix"] + "tree-0123456789abcdef")
                self.assertEqual(outputs["core_save_key"], outputs["core_prefix"] + expected_suffix)


class RuntimeInputTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jobs = workflow_jobs("ios-ci")
        build_steps = jobs["ios-app-build"]["steps"]
        cls.build_step = next(s for s in build_steps if s.get("name", "").startswith("Build ReaderPodApp"))
        package = next(s for s in build_steps if s.get("id") == "package-inputs")
        cls.upload = next(s for s in build_steps if "actions/upload-artifact@" in s.get("uses", ""))["with"]
        cls.steps = {job: jobs[job]["steps"] for job in CONSUMERS}
        cls.shards = jobs["ios-ui-tests"]["strategy"]["matrix"]["include"]
        cls.sha = run("git", "rev-parse", "HEAD").stdout.strip()
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.files = Path(tmp.name)
        (cls.files / "build").mkdir()
        # Read the same commit as CI, writing only to our temporary build folder.
        git_dir = run("git", "rev-parse", "--absolute-git-dir").stdout.strip()
        (cls.files / PRODUCT).mkdir()
        fixture = cls.files / PRODUCT / "fixture"
        fixture.write_bytes(b"\0compiled\xff")
        fixture.chmod(0o755)
        (cls.files / PRODUCT / "link").symlink_to("fixture")
        # A linked framework can appear in multiple bundles. The copies must
        # ship together without paying for the same binary three times.
        cls.framework = random.Random(810).randbytes(4 * 1024 * 1024)
        cls.bundles = ("App", "Extension", "TestRunner")
        for name in cls.bundles:
            bundle = cls.files / PRODUCT / name
            bundle.mkdir()
            (bundle / "Shared").write_bytes(cls.framework)
        run("tar", "-cf", f"build/{PRODUCT}.tar", PRODUCT, root=cls.files)
        run("env", f"GIT_DIR={git_dir}", "bash", "-c", package["run"], root=cls.files, sha=cls.sha)

    def extract(
        self, job, *, sha=None, missing=None, truncated=None, help_text="-testPlan",
        boot_status=0, help_status=0, overlap=False,
    ):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        steps = self.steps[job]
        self.assertFalse(any("actions/checkout@" in s.get("uses", "") for s in steps))
        download = next(s for s in steps if "actions/download-artifact@" in s.get("uses", ""))["with"]
        self.assertEqual(self.upload["name"], download["name"])
        for path in self.upload["path"].splitlines():
            if Path(path).name != missing:
                dest = root / download["path"] / Path(path).name
                dest.parent.mkdir(exist_ok=True)
                shutil.copy(self.files / path, dest)
                if dest.name == truncated:
                    with dest.open("r+b") as stream:
                        stream.truncate(dest.stat().st_size - 1)
        extract = next(s for s in steps if s.get("id") == "extract-inputs")
        self.install_tools(root, overlap)
        (root / "help.txt").write_text(help_text)
        result = run(
            "env", f"PATH={root / 'bin'}:{os.environ['PATH']}", "SIM_UDID=simulator",
            f"BOOT_STATUS={boot_status}", f"HELP_STATUS={help_status}", f"GITHUB_ENV={root / 'job.env'}",
            "bash", "-c", extract["run"], root=root, sha=sha or self.sha, check=False,
        )
        return root, result

    def test_repeated_frameworks_cost_less_than_two_full_copies(self):
        product_files = [self.files / path for path in self.upload["path"].splitlines() if PRODUCT in path]
        self.assertTrue(product_files)
        self.assertLess(sum(p.stat().st_size for p in product_files), 2 * len(self.framework))

    def test_fresh_simulator_gets_products_sources_and_diagnostics(self):
        tracked = set(run("git", "ls-tree", "-r", "--name-only", "HEAD", "--", "ios").stdout.splitlines())
        fonts = {
            path
            for path in tracked
            if path.startswith("ios/Apps/ReaderPodApp/Resources/Fonts/") and path.endswith((".ttf", ".otf"))
        }
        for job in CONSUMERS:
            with self.subTest(job=job):
                root, result = self.extract(job)
                self.assertEqual(result.returncode, 0, result.stderr)
                product = root / "build" / PRODUCT
                self.assertEqual((product / "link").readlink(), Path("fixture"))
                self.assertEqual((product / "link").read_bytes(), (self.files / PRODUCT / "fixture").read_bytes())
                self.assertTrue(os.access(product / "fixture", os.X_OK))
                for bundle in self.bundles:
                    self.assertEqual((product / bundle / "Shared").read_bytes(), self.framework)
                files = {str(p.relative_to(root)) for p in (root / "ios").rglob("*") if p.is_file()}
                self.assertEqual(files, tracked - fonts)
                check = run(
                    "bash",
                    "scripts/verify-apple-gates.sh",
                    "--validate-only",
                    "--json-report",
                    "report.json",
                    root=root,
                    sha=self.sha,
                    check=False,
                )
                self.assertEqual(check.returncode, 0, check.stderr)
                self.assertEqual(json.loads((root / "report.json").read_text())["commit_sha"], self.sha)

    def test_rejects_wrong_revision_or_incomplete_download_before_testing(self):
        variants = [{"sha": "wrong-revision"}]
        for path in self.upload["path"].splitlines():
            variants.extend([{"missing": Path(path).name}, {"truncated": Path(path).name}])
        for job in CONSUMERS:
            for params in variants:
                with self.subTest(job=job, params=params):
                    root, result = self.extract(job, **params)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse((root / "build" / PRODUCT).exists())

    @staticmethod
    def install_tools(root, overlap):
        # A serial implementation cannot pass this rendezvous, even on a fast machine.
        # The deadline only bounds a broken test. No elapsed duration is asserted.
        barrier = """
            touch "${0##*/}.started"
            for _ in {1..200}; do
                if [[ -e xcodebuild.started && -e xcrun.started && -e zstd.started ]]; then break; fi
                sleep 0.02
            done
            [[ -e xcodebuild.started && -e xcrun.started && -e zstd.started ]] || exit 71
        """ if overlap else ""
        tools = root / "bin"
        tools.mkdir()
        for name, script in {
            "zstd": f'exec "{shutil.which("zstd")}" "$@"',
            "xcodebuild": """
                echo "$*" >> invocations
                if [[ "$1" == -help ]]; then cat help.txt >&2; exit "${HELP_STATUS:-0}"; fi
                mkdir -p build/ReaderPodAppTests-RuntimeAPI.xcresult/Data
                cat console.log
            """,
            "xcrun": """
                if [[ "$*" == "simctl bootstatus simulator -b" ]]; then exit "${BOOT_STATUS:-0}"; fi
                [[ "$*" == "xcresulttool get test-results tests --path build/ReaderPodAppTests-RuntimeAPI.xcresult" ]] || exit 1
                cat results.json
            """,
        }.items():
            tool = tools / name
            tool.write_text("#!/usr/bin/env bash\nset -eu\n" + barrier + script)
            tool.chmod(0o755)

    def test_preparation_overlaps_and_requires_both_simulator_and_inputs(self):
        for job in CONSUMERS:
            with self.subTest(job=job, overlap=True):
                root, result = self.extract(job, overlap=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue((root / "build" / PRODUCT / "fixture").exists())
                self.assertEqual((root / "invocations").read_text().splitlines(), ["-help"])
            for params in (
                {"boot_status": 1}, {"help_text": ""}, {"help_text": "unavailable", "help_status": 1},
                {"boot_status": 1, "truncated": PRODUCT + ".tar.zst"},
            ):
                with self.subTest(job=job, params=params):
                    root, result = self.extract(job, **params)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse((root / "job.env").exists())

    def app_simulator(self, **kwargs):
        root, result = self.extract("ios-app-unit-tests", **kwargs)
        self.assertEqual(result.returncode, 0, result.stderr)
        return root

    def simulator_step(self, root, name, *env, job="ios-app-unit-tests"):
        step = next(s for s in self.steps[job] if s["name"].startswith(name))
        return run(
            "env", f"PATH={root / 'bin'}:{os.environ['PATH']}", "SIM_UDID=simulator",
            "FOCUSED=OneTests/testOpen TwoTests/testOpen", f"GITHUB_ENV={root / 'job.env'}",
            *env, "bash", "-c", step["run"], root=root, sha=self.sha, check=False
        )

    def test_focused_and_full_runs_share_one_probe_and_keep_supported_diagnostics(self):
        for supported, focused in itertools.product((False, True), repeat=2):
            with self.subTest(supported=supported, focused=focused):
                help_text = "-testPlan" + (" -enableThreadPerformanceChecker" if supported else "")
                root = self.app_simulator(help_text=help_text)
                (root / "console.log").write_text(
                    "Test Suite 'ReaderPodAppTests.xctest' passed.\n\t Executed 228 tests, with 0 failures\n"
                )
                (root / "results.json").write_text(json.dumps({"testNodes": [
                    self.app_case("OneTests"), self.app_case("TwoTests"), self.app_case("OtherTests")
                ]}))
                flags = (root / "job.env").read_text().splitlines()
                focused_env = "FOCUSED=OneTests/testOpen TwoTests/testOpen" if focused else "FOCUSED="
                for step in ("Run ReaderPodAppTests", "Verify Fail-Closed"):
                    result = self.simulator_step(root, step, *flags, focused_env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                calls = (root / "invocations").read_text().splitlines()
                self.assertEqual(calls.count("-help"), 1)
                # Single-pass app unit execution: 1 -help probe + 1 test-without-building run, never 2.
                self.assertEqual(len(calls), 2)
                test_call = calls[1]
                self.assertEqual("-enableThreadPerformanceChecker YES" in test_call, supported)
                self.assertIn("-testPlan RuntimeAPI", test_call)
                self.assertIn("-only-testing:ReaderPodAppTests", test_call)
                self.assertNotIn("-retry-tests-on-failure", test_call)

    def test_ui_shards_keep_supported_diagnostics_and_their_own_selection(self):
        expected_modes = {"acceptance", "layout-stability", "accessibility-fuzz", "remaining"}
        self.assertCountEqual((shard["ui_mode"] for shard in self.shards), expected_modes)
        # Collect every real XCTest class and method in ios/UITests/ so stale shard selectors fail fast.
        real_classes = {}
        for swift_file in (ROOT / "ios" / "UITests").glob("*.swift"):
            text = swift_file.read_text(encoding="utf-8")
            class_match = re.search(r"\bclass\s+(ReaderPod\w+UITests)\b", text)
            if class_match:
                cls_name = class_match.group(1)
                real_classes[cls_name] = set(re.findall(r"\bfunc\s+(test\w+)\s*\(", text))
        for supported in (False, True):
            help_text = "-testPlan" + (" -enableThreadPerformanceChecker" if supported else "")
            # Xcode can print usage to stderr and exit with EX_USAGE.
            root, result = self.extract("ios-ui-tests", help_text=help_text, help_status=64)
            self.assertEqual(result.returncode, 0, result.stderr)
            flags = (root / "job.env").read_text().splitlines()
            (root / "console.log").write_text("Testing complete")
            explicit_only = []
            remaining_skips = set()
            for shard in self.shards:
                mode = shard["ui_mode"]
                with self.subTest(supported=supported, mode=mode):
                    (root / "invocations").write_text("")
                    result = self.simulator_step(
                        root, "Run Functional", *flags, f"UI_MODE={mode}", f"SHARD_NAME={shard['shard']}", job="ios-ui-tests"
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    (call,) = (root / "invocations").read_text().splitlines()
                    tokens = shlex.split(call)
                    only_sel = [t.removeprefix("-only-testing:") for t in tokens if t.startswith("-only-testing:")]
                    skip_sel = [t.removeprefix("-skip-testing:") for t in tokens if t.startswith("-skip-testing:")]
                    self.assertEqual("-enableThreadPerformanceChecker YES" in call, supported)
                    self.assertIn("-test-iterations 2", call)
                    self.assertNotIn("ReaderPodPerformanceUITests", call)
                    if mode == "remaining":
                        self.assertEqual(only_sel, [])
                        self.assertIn("ReaderPodAppTests", skip_sel)
                        remaining_skips = {s for s in skip_sel if s.startswith("ReaderPodUITests/")}
                    else:
                        self.assertTrue(only_sel, f"Shard {mode} must declare explicit -only-testing selectors")
                        for sel in only_sel:
                            parts = sel.split("/")
                            self.assertEqual(parts[0], "ReaderPodUITests")
                            self.assertIn(parts[1], real_classes, f"Unknown UI test class in shard {mode}: {sel}")
                            if len(parts) == 3:
                                self.assertIn(parts[2], real_classes[parts[1]], f"Unknown UI test method in shard {mode}: {sel}")
                        explicit_only.extend(only_sel)
            # Fail-closed partition invariant: zero exact or class-vs-method overlap between
            # explicit shards, and `remaining` skips the exact union of explicit selectors
            # (never silently dropping tests).
            self.assertEqual(len(explicit_only), len(set(explicit_only)), "Duplicate UI test selector across shards")
            explicit_classes = {sel for sel in explicit_only if len(sel.split("/")) == 2}
            for sel in explicit_only:
                parts = sel.split("/")
                if len(parts) == 3:
                    parent = f"{parts[0]}/{parts[1]}"
                    self.assertNotIn(
                        parent,
                        explicit_classes,
                        f"Class-vs-method overlap across UI shards: {parent} and {sel}",
                    )
            self.assertEqual(set(explicit_only), remaining_skips)

    def test_xctestproducts_tar_excludes_only_compile_intermediates_and_keeps_symbols_and_fonts(self):
        # Extract the exact `tar -cf ...` line block from the build step and run it on a synthetic bundle.
        script = self.build_step["run"]
        match = re.search(r"tar -cf \.\./build/ReaderPod-RuntimeAPI\.xctestproducts\.tar.*?-C \.\./build ReaderPod-RuntimeAPI\.xctestproducts", script, re.DOTALL)
        self.assertIsNotNone(match, "Expected tar packaging command in ios-app-build")
        tar_cmd = match.group(0)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ios_dir = root / "ios"
            ios_dir.mkdir()
            prod = root / "build" / PRODUCT / "Binaries" / "0" / "Debug-iphonesimulator"
            must_keep = [
                prod / "ReaderPod.app" / "ReaderPod",
                prod / "ReaderPod.app" / "NotoSerifSC-Regular.ttf",
                prod / "ReaderPod.app" / "PlugIns" / "ReaderPodAppTests.xctest" / "ReaderPodAppTests",
                prod / "ReaderPod.app.dSYM" / "Contents" / "Info.plist",
                prod / "ReaderPod.app.dSYM" / "Contents" / "Resources" / "DWARF" / "ReaderPod.debug.dylib",
                root / "build" / PRODUCT / "Info.plist",
                root / "build" / PRODUCT / "Tests" / "0" / "RuntimeAPI.xctestrun",
            ]
            must_drop = [
                prod / "RevenueCat.o",
                prod / "RevenueCat.swiftmodule" / "arm64-apple-ios-simulator.swiftmodule",
                prod / "RevenueCat.swiftmodule" / "arm64-apple-ios-simulator.swiftdoc",
                prod / "RevenueCat.swiftmodule" / "arm64-apple-ios-simulator.abi.json",
                prod / "RevenueCat.swiftmodule" / "Project" / "arm64-apple-ios-simulator.swiftsourceinfo",
                prod / "ReaderPod.app.dSYM" / "Contents" / "Resources" / "Relocations" / "aarch64" / "ReaderPod.yml",
            ]
            for path in (*must_keep, *must_drop):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"fixture")
            run("bash", "-euo", "pipefail", "-c", tar_cmd, root=ios_dir)
            archived = set(run("tar", "-tf", str(root / "build" / f"{PRODUCT}.tar"), root=root).stdout.splitlines())
            for path in must_keep:
                rel = str(path.relative_to(root / "build"))
                self.assertIn(rel, archived, f"Required runtime/symbol file was unexpectedly excluded: {rel}")
            for path in must_drop:
                rel = str(path.relative_to(root / "build"))
                self.assertNotIn(rel, archived, f"Build-time intermediate should be excluded: {rel}")

    @staticmethod
    def app_case(suite, name="testOpen", outcome="Passed", target="ReaderPodAppTests"):
        return {
            "nodeType": "Test Case", "name": name + "()", "result": outcome,
            "nodeIdentifier": f"{suite}/{name}()",
            "nodeIdentifierURL": f"test://com.apple.xcode/ReaderPod/{target}/{suite}/{name}",
        }

    def test_focused_results_survive_interleaved_logs_but_require_each_exact_pass(self):
        root = self.app_simulator()
        case = self.app_case
        # Reproduce the split XCTest summary in #816. A runtime message arrived
        # between two parts of the method name after all three tests passed.

        def verify(results, console, succeeds):
            (root / "console.log").write_text(console + "\n\t Executed 228 tests, with 0 failures\n")
            payload = {"testNodes": [{"nodeType": "Test Plan", "children": [
                {"nodeType": "Unit test bundle", "name": "ReaderPodAppTests", "children": results}
            ]}]}
            (root / "results.json").write_text(json.dumps(payload) if results is not None else "{")
            run_step = self.simulator_step(root, "Run ReaderPodAppTests", "RUNTIME_XCODE_TPC=no")
            self.assertEqual(run_step.returncode, 0, run_step.stderr)
            check = self.simulator_step(root, "Verify Fail-Closed", "RUNTIME_XCODE_TPC=no")
            self.assertEqual(check.returncode == 0, succeeds, (console, results, check.stderr))

        first, second, extra = case("OneTests"), case("TwoTests"), case("UnrelatedTests")
        for offset in range(1, len("testOpen")):
            broken = "testOpen"[:offset] + " [another app message]\n" + "testOpen"[offset:]
            verify([extra, second, first], f"Test Case '-[ReaderPodAppTests.OneTests {broken}]' passed (0.2 seconds).", True)
        # Even a complete, plausible console line cannot supply a missing result.
        passed = "Test Case '-[ReaderPodAppTests.TwoTests testOpen]' passed (0.2 seconds)."
        attempts = [{"nodeType": "Repetition", "result": value} for value in ("Failed", "Passed")]
        for invalid in (
            [first, dict(second, children=attempts)], [first, dict(second, nodeIdentifierURL="")],
            [], None, [first], [first, first], [first, case("TwoTests", "testOpenLater")],
            [first, case("TwoTests", target="ReaderPodUITests")], [first, second, second],
            *([first, case("TwoTests", outcome=status)] for status in ("Skipped", "Failed", "Unknown")),
            [first, case("TwoTests", outcome="Failed"), second],
        ):
            with self.subTest(invalid=invalid):
                verify(invalid, passed, False)
        verify([first, second], passed + "\nMain Thread Checker: issue", False)

    def test_ui_retries_in_the_archived_verifier(self):
        root, result = self.extract("ios-ui-tests")
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = root / "summary.md"

        def verify(lines, *, retries, succeeds, other_log=None):
            summary.write_text("")
            (root / "attempts.log").write_text("\n".join(lines) + "\n")
            extra = []
            if other_log:
                (root / "other.log").write_text(other_log + "\n")
                extra = ["--require-clean-runtime-log", "other.log"]
            result = run(
                "env", f"GITHUB_STEP_SUMMARY={summary}", "bash", "scripts/verify-apple-gates.sh",
                "--ci-mode", "--require-clean-runtime-log", "attempts.log", "--json-report", "report.json",
                *extra, root=root, sha=self.sha, check=False,
            )
            self.assertEqual(result.returncode, 0 if succeeds else 1, result.stderr)
            report = json.loads((root / "report.json").read_text())
            self.assertCountEqual(report["ui_tests_passed_on_retry"], retries)
            bullets = [line for line in summary.read_text().splitlines() if line.startswith("- ")]
            self.assertCountEqual(bullets, [f"- `{test}`" for test in retries])
            warnings = [line for line in result.stdout.splitlines() if line.startswith("::warning::")]
            self.assertEqual(len(warnings), len(retries))
            for test in retries:
                self.assertTrue(any(test in line for line in warnings))
            return result.stderr

        def event(suite, outcome):
            return f"Test Case '-[ReaderPodUITests.{suite} testOpen]' {outcome} (1.023 seconds)."

        failure, success = event("One", "failed"), event("One", "passed")
        verify([f"Log text: {failure}", success], retries=[], succeeds=True)
        verify([failure, success, success], retries=["One/testOpen"], succeeds=True)
        verify([failure, success, failure], retries=[], succeeds=False, other_log=success)

        # Two suites share a method name. Every combination must classify each independently.
        for a, b, c, d in itertools.product(("failed", "passed"), repeat=4):
            with self.subTest(first=(a, b), last=(c, d)):
                lines = [event("One", a), event("Two", b), event("One", c), event("Two", d)]
                recovered = [
                    f"{suite}/testOpen" for suite, first, last in (("One", a, c), ("Two", b, d))
                    if first == "failed" and last == "passed"
                ]
                verify(lines, retries=recovered, succeeds=c == d == "passed")

        for fault in (
            "SIGABRT", "EXC_BAD_ACCESS", "Main Thread Checker: issue", "Thread Performance Checker: issue",
            "ERROR: AddressSanitizer: issue", "WARNING: ThreadSanitizer: issue", "UndefinedBehaviorSanitizer",
        ):
            with self.subTest(fault=fault):
                errors = verify([failure, fault, success], retries=["One/testOpen"], succeeds=False)
                self.assertIn("[ci_runtime_fault:", errors)


if __name__ == "__main__":
    unittest.main()
