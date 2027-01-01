#!/usr/bin/env python3
"""Synthetic authority receipts only, no real credentials/API/build/release calls."""
import datetime as dt
import copy
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("hosted_gate", ROOT / "scripts/ios-hosted-release-gate.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
SHA = "a" * 40
NOW = dt.datetime(2027, 1, 1, 12, tzinfo=dt.timezone.utc)


class GateTests(unittest.TestCase):
    def setUp(self):
        self.env = {
            "GITHUB_REPOSITORY": gate.REPOSITORY, "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REF": "refs/heads/main", "GITHUB_ACTOR": "synthetic-owner",
            "GITHUB_TRIGGERING_ACTOR": "synthetic-owner", "GITHUB_RUN_ATTEMPT": "1",
            "RELEASE_ACTOR_ID": "12", "RELEASE_OWNER_ID": "12", "RELEASE_SHA": SHA,
            "GITHUB_SHA": SHA, "IOS_CI_RUN_ID": "42", "SIGNING_ASSETS_APPROVED": "true",
            "RELEASE_MARKETING_VERSION": "1.0.3", "RELEASE_BUILD_NUMBER": "1",
            "CRASH_FREE_RATE": "99.89", "CRASH_CHECKED_AT_UTC": "2027-01-01T11:50:00Z",
            "CRASH_EVIDENCE_CONFIRMED": "true",
        }
        self.env_path = "environments/ios-app-store-release"
        self.branch_path = self.env_path + "/deployment-branch-policies?per_page=100"
        self.receipts = {
            "git/ref/heads/main": {"object": {"sha": SHA}},
            self.env_path: {"name": "ios-app-store-release", "can_admins_bypass": False,
                "deployment_branch_policy": {"custom_branch_policies": True, "protected_branches": False},
                "protection_rules": [{"type": "required_reviewers", "prevent_self_review": False,
                    "reviewers": [{"type": "User", "reviewer": {"id": 12}}]}, {"type": "branch_policy"}]},
            self.branch_path: {"total_count": 1, "branch_policies": [{"name": "main", "type": "branch"}]},
        }
        for workflow in (gate.IOS, "sdd-governance-check.yml", "security-ci.yml"):
            self.receipts[self.path(workflow)] = {"workflow_runs": [{
                "id": 42, "run_attempt": 1, "head_sha": SHA,
                "path": ".github/workflows/" + workflow, "head_branch": "main",
                "event": "push", "status": "completed", "conclusion": "success",
            }]}
        for workflow in ("backend-ci.yml", "web-ci.yml"):
            self.receipts[self.path(workflow)] = {"workflow_runs": []}
        self.jobs_path = "actions/runs/42/attempts/1/jobs?per_page=100"
        self.receipts[self.jobs_path] = {"jobs": [{"name": name, "status": "completed", "conclusion": "success"}
                                                 for name in sorted(gate.REQUIRED_IOS_JOBS)]}
        self.calls = []

    def path(self, workflow):
        return f"actions/workflows/{workflow}/runs?head_sha={SHA}&event=push&per_page=100"

    def fetch(self, path):
        self.calls.append(path)
        return self.receipts[path]

    def evaluate(self, checkout=SHA):
        return gate.authority(self.fetch, self.env, checkout, NOW)

    def test_exact_success(self):
        self.assertEqual(self.evaluate(), (SHA, 42, "99.89", "2027-01-01T11:50:00Z"))
        self.assertEqual(len(self.calls), 9)

    def test_non_owner_nonmain_wrong_repo_or_replay_without_network(self):
        for key, value in (
            ("GITHUB_REPOSITORY", "fork/readerPod"), ("GITHUB_REF", "refs/heads/feature"),
            ("GITHUB_REF", "refs/tags/v1.0.0"), ("GITHUB_EVENT_NAME", "pull_request"),
            ("RELEASE_ACTOR_ID", "13"), ("GITHUB_TRIGGERING_ACTOR", "other"),
            ("GITHUB_RUN_ATTEMPT", "2"), ("RELEASE_SHA", "b" * 40),
            ("SIGNING_ASSETS_APPROVED", "false"), ("IOS_CI_RUN_ID", "0"),
        ):
            with self.subTest(key=key, value=value):
                previous = self.env[key]
                self.env[key] = value
                with self.assertRaises(gate.Hold):
                    self.evaluate()
                self.env[key] = previous
        self.assertEqual(self.calls, [])

    def test_wrong_checkout_or_current_main(self):
        with self.assertRaises(gate.Hold):
            self.evaluate("b" * 40)
        self.receipts["git/ref/heads/main"]["object"]["sha"] = "b" * 40
        with self.assertRaises(gate.Hold):
            self.evaluate()

    def test_stale_future_missing_or_below_crash_evidence(self):
        for key, value in (
            ("CRASH_CHECKED_AT_UTC", "2027-01-01T09:59:59Z"),
            ("CRASH_CHECKED_AT_UTC", "2027-01-01T12:00:01Z"), ("CRASH_CHECKED_AT_UTC", ""),
            ("CRASH_FREE_RATE", "99.799999"), ("CRASH_FREE_RATE", "NaN"),
            ("CRASH_FREE_RATE", "101"), ("CRASH_FREE_RATE", ""),
            ("CRASH_EVIDENCE_CONFIRMED", "false"),
        ):
            with self.subTest(key=key, value=value):
                previous = self.env[key]
                self.env[key] = value
                with self.assertRaises(gate.Hold):
                    self.evaluate()
                self.env[key] = previous
        self.env["CRASH_FREE_RATE"] = "99.8"
        self.assertEqual(self.evaluate()[2], "99.8")

    def test_explicit_marketing_version_build_required_before_network(self):
        self.assertEqual(gate.requested_release(self.env), ("1.0.3", "1"))
        for key, value in (("RELEASE_MARKETING_VERSION", ""), ("RELEASE_MARKETING_VERSION", "1.0"),
                           ("RELEASE_MARKETING_VERSION", "1.0.03"), ("RELEASE_MARKETING_VERSION", "1.0.3-beta"),
                           ("RELEASE_BUILD_NUMBER", ""), ("RELEASE_BUILD_NUMBER", "01"),
                           ("RELEASE_BUILD_NUMBER", "0"), ("RELEASE_BUILD_NUMBER", "-1")):
            with self.subTest(key=key, value=value):
                previous = self.env[key]
                self.env[key] = value
                with self.assertRaises(gate.Hold):
                    self.evaluate()
                self.env[key] = previous
        self.assertEqual(self.calls, [])

    def test_environment_protection_drift_fails_even_with_ready_marker(self):
        self.env["HOSTED_RELEASE_ENV_READY"] = "true"
        baseline = copy.deepcopy(self.receipts)
        def rules():
            return self.receipts[self.env_path]["protection_rules"][0]
        mutations = [
            lambda: self.receipts[self.env_path].pop("can_admins_bypass"),
            lambda: self.receipts[self.env_path].update(can_admins_bypass=True),
            lambda: self.receipts[self.env_path].update(name="other"),
            lambda: self.receipts[self.env_path]["deployment_branch_policy"].update(custom_branch_policies=False),
            lambda: self.receipts[self.env_path]["protection_rules"].pop(),
            lambda: rules().update(prevent_self_review=True),
            lambda: rules()["reviewers"].clear(),
            lambda: rules()["reviewers"][0]["reviewer"].update(id=13),
            lambda: rules()["reviewers"].append({"type": "User", "reviewer": {"id": 13}}),
            lambda: self.receipts[self.branch_path].update(total_count=2),
            lambda: self.receipts[self.branch_path]["branch_policies"][0].update(type="tag"),
            lambda: self.receipts[self.branch_path]["branch_policies"][0].update(name="release/*"),
        ]
        for index, mutate in enumerate(mutations):
            with self.subTest(mutation=index):
                self.receipts = copy.deepcopy(baseline)
                mutate()
                with self.assertRaises(gate.Hold):
                    self.evaluate()
        self.receipts = baseline
        self.assertEqual(self.evaluate()[0], SHA)

    def test_summary_must_match_exact_version_and_build_and_sha(self):
        summary = f"[audit] PASS: All 14 Release Archive Safety Audit checks passed.\nReaderPod TestFlight Release Summary\nCommit SHA : {SHA}\nVersion (Build) : 1.0.3 (1)\nApp Store Connect ID : 6844244508\nASC Build ID : 00000000-0000-0000-0000-000000000000\nProcessing State : VALID\nInternal Build State : IN_BETA_TESTING\n"
        self.assertEqual(gate.validated_summary(summary, SHA, "1.0.3", "1")[0], "6844244508")
        for old, new in (("1.0.3 (1)", "1.0.2 (1)"), ("1.0.3 (1)", "1.0.3 (2)"), (SHA, "b" * 40),
                         ("Processing State : VALID", "Processing State : PROCESSING"), ("IN_BETA_TESTING", "READY_FOR_BETA_TESTING")):
            with self.subTest(old=old), self.assertRaises(gate.Hold):
                gate.validated_summary(summary.replace(old, new), SHA, "1.0.3", "1")

    def test_missing_required_workflow(self):
        for name in (gate.IOS, "sdd-governance-check.yml", "security-ci.yml"):
            with self.subTest(name=name):
                path = self.path(name)
                previous = self.receipts[path]
                self.receipts[path] = {"workflow_runs": []}
                with self.assertRaises(gate.Hold):
                    self.evaluate()
                self.receipts[path] = previous

    def test_present_scope_filtered_backend_web_runs_must_succeed(self):
        for workflow in ("backend-ci.yml", "web-ci.yml"):
            path = self.path(workflow)
            original = {"id": 99, "run_attempt": 1, "head_sha": SHA, "path": ".github/workflows/" + workflow,
                        "head_branch": "main", "event": "push", "status": "completed", "conclusion": "success"}
            for change in ({"status": "queued", "conclusion": None}, {"conclusion": "failure"}, {"head_sha": "b" * 40}):
                with self.subTest(workflow=workflow, change=change):
                    self.receipts[path] = {"workflow_runs": [dict(original, **change), original]}
                    with self.assertRaises(gate.Hold):
                        self.evaluate()
            self.receipts[path] = {"workflow_runs": [original]}
            self.assertEqual(self.evaluate()[0], SHA)

    def test_wrong_run_provenance_or_latest_failed(self):
        runs = self.receipts[self.path(gate.IOS)]["workflow_runs"]
        original = runs[0]
        for key, value in (("path", ".github/workflows/other.yml"), ("head_sha", "b" * 40),
                           ("head_branch", "merge-queue"), ("event", "pull_request"),
                           ("conclusion", "cancelled"), ("status", "in_progress"), ("id", 43)):
            with self.subTest(key=key, value=value):
                runs[:] = [dict(original, **{key: value}), original]
                with self.assertRaises(gate.Hold):
                    self.evaluate()
        runs[:] = [original]

    def test_actual_required_native_jobs_not_skipped_or_missing(self):
        jobs = self.receipts[self.jobs_path]["jobs"]
        for index in range(len(jobs)):
            with self.subTest(job=jobs[index]["name"]):
                job = jobs[index]
                jobs[index] = dict(job, conclusion="skipped")
                with self.assertRaises(gate.Hold):
                    self.evaluate()
                jobs[index] = job
        jobs.pop()
        with self.assertRaises(gate.Hold):
            self.evaluate()

    def test_missing_or_partial_signing_and_client_config_denied(self):
        # A deliberately NON-cryptographic marker for shape testing only. Actual
        # runtime openssl verifies the real private file; fixtures contain no key.
        env = {"ASC_KEY_ID": "ZZZZZZZZZZ", "ASC_ISSUER_ID": "00000000-0000-0000-0000-000000000000",
               "ASC_TEAM_PRIVATE_KEY_P8": "-----BEGIN PRIVATE KEY-----\nNOT-A-KEY\n-----END PRIVATE KEY-----",
               "READERPOD_PROD_CLERK_PUBLISHABLE_KEY": "pk_live_TEST_MARKER",
               "READERPOD_PROD_POSTHOG_PROJECT_TOKEN": "phc_TEST_MARKER",
               "READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY": "appl_TEST_MARKER"}
        self.assertTrue(gate.credential_input(env).endswith("\n"))
        for key in env:
            with self.subTest(key=key), self.assertRaises(gate.Hold):
                gate.credential_input({k: v for k, v in env.items() if k != key})
        for value in ("pk_test_fake", "pk_live_ci_placeholder", "pk_live_", "pk_live_bad value"):
            with self.subTest(value=value), self.assertRaises(gate.Hold):
                gate.credential_input(dict(env, READERPOD_PROD_CLERK_PUBLISHABLE_KEY=value))

    def test_existing_release_owner_hosted_missing_auth_and_no_wait_fail_closed(self):
        actual_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        # Only PATH/HOME and the exact test SHA; no real stored ASC environment
        # values. The script must stop before asc, XcodeGen or Xcode is called.
        env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "RELEASE_SHA": actual_head,
               "RELEASE_MARKETING_VERSION": "1.0.3", "RELEASE_BUILD_NUMBER": "1"}
        base = ["bash", str(ROOT / "scripts/ios-testflight-upload.sh"),
                "--hosted-signing", "--no-fetch", "--ref", actual_head, "--version", "1.0.3", "--build-number", "1"]
        for args, expected in (([], "Hosted ASC team signing configuration missing or invalid"),
                               (["--skip-wait"], "Hosted signing requires the exact trusted-main full release"),
                               (["--dry-run"], "Hosted signing requires the exact trusted-main full release"),
                               (["--version", "1.0.2"], "Hosted signing requires the exact trusted-main full release"),
                               (["--build-number", "2"], "Hosted signing requires the exact trusted-main full release")):
            result = subprocess.run(base + args, cwd=ROOT, env=env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected, result.stderr)
            self.assertNotIn("Archiving ReaderPod", result.stdout + result.stderr)

    def test_real_shell_fd_is_closed_and_token_scoped_to_gate_not_asc_or_xcode(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            fixture = folder / "fixture"
            (fixture / "scripts").mkdir(parents=True)
            (fixture / "ios/Config").mkdir(parents=True)
            for name in ("ios-testflight-upload.sh", "ios-hosted-release-gate.py", "release-crash-gate.sh"):
                shutil.copyfile(ROOT / "scripts" / name, fixture / "scripts" / name)
            (fixture / ".gitignore").write_text("ios/Config/Local.Release.xcconfig\n")
            (fixture / "ios/project.yml").write_text('name: ReaderPod\nMARKETING_VERSION: "1.0.2"\nCURRENT_PROJECT_VERSION: "6"\n')
            (fixture / "ios/Config/Release.xcconfig").write_text('READERPOD_ENVIRONMENT = production\n')
            for cmd in (["init", "-q", "-b", "main"], ["config", "user.name", "Synthetic Test"],
                        ["config", "user.email", "test@readerpod.invalid"], ["add", "."], ["commit", "-qm", "synthetic fixture"]):
                subprocess.run(["git", *cmd], cwd=fixture, check=True, capture_output=True)
            actual_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=fixture, text=True).strip()
            trace = folder / "events"
            key = folder / "AuthKey.fixture"
            key.write_text("NOT A KEY - synthetic no-network owner entry fixture")
            key.chmod(0o600)
            mock_bin = folder / "bin"
            mock_bin.mkdir()
            receipts = json.loads(json.dumps(self.receipts).replace(SHA, actual_head))
            receipt_file = folder / "receipts.json"
            receipt_file.write_text(json.dumps(receipts))
            marker = folder / "mock_asc_called"
            gh = mock_bin / "gh"
            gh.write_text(r"""#!/usr/bin/env python3
import json, os, sys
assert os.environ.get('GH_TOKEN') == 'synthetic-read-only-token'
assert 'GITHUB_TOKEN' not in os.environ and 'HOSTED_AUTHORITY_TOKEN' not in os.environ
assert all(name not in os.environ for name in ('ASC_PRIVATE_KEY_PATH', 'ASC_KEY_ID', 'ASC_ISSUER_ID', 'READERPOD_PROD_CLERK_PUBLISHABLE_KEY', 'READERPOD_PROD_POSTHOG_PROJECT_TOKEN', 'READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY'))
assert all('synthetic-read-only-token' not in arg for arg in sys.argv)
try:
    os.fstat(3)
except OSError:
    pass
else:
    raise AssertionError('private FD leaked into gh')
assert sys.argv[1] == 'api'
path = sys.argv[2].split('repos/alexj11324/readerPod/', 1)[1]
with open(os.environ['MOCK_TRACE'], 'a') as f:
    f.write('gh:' + path + '\n')
with open(os.environ['MOCK_RECEIPTS']) as f:
    value = json.load(f)[path]
if path == 'git/ref/heads/main' and os.environ.get('MOCK_DRIFT') == '1':
    with open(os.environ['MOCK_TRACE']) as f:
        if 'archive\n' in f.read():
            value['object']['sha'] = 'b' * 40
print(json.dumps(value))
""")
            gh.chmod(0o700)
            asc = mock_bin / "asc"
            asc.write_text(r"""#!/usr/bin/env python3
import os, sys
assert 'GH_TOKEN' not in os.environ and 'GITHUB_TOKEN' not in os.environ
assert 'HOSTED_AUTHORITY_TOKEN' not in os.environ
try:
    os.fstat(3)
except OSError:
    pass
else:
    raise AssertionError('private FD leaked into asc')
import json
with open(os.environ['MOCK_TRACE'], 'a') as f:
    f.write('asc:' + ' '.join(sys.argv[1:3]) + '\n')
if sys.argv[1:3] == ['builds', 'next-build-number']:
    assert sys.argv[sys.argv.index('--version')+1] == '1.0.3'
    with open(os.environ['MOCK_ASC_MARKER'], 'w') as f:
        f.write('only synthetic next-build-number observed; no token or FD')
    print(json.dumps({'nextBuildNumber': int(os.environ.get('MOCK_NEXT', '2'))}))
elif sys.argv[1:4] == ['testflight', 'groups', 'list']:
    print(json.dumps({'data': [{'id': 'synthetic-group', 'attributes': {'name': 'Synthetic', 'isInternalGroup': True, 'hasAccessToAllBuilds': True}}]}))
elif sys.argv[1:3] == ['builds', 'wait']:
    assert sys.argv[sys.argv.index('--version')+1] == '1.0.3' and sys.argv[sys.argv.index('--build-number')+1] == '1'
    print(json.dumps({'buildId': '00000000-0000-0000-0000-000000000000', 'processingState': 'VALID'}))
elif sys.argv[1:4] == ['builds', 'build-beta-detail', 'view']:
    print(json.dumps({'internalBuildState': 'IN_BETA_TESTING'}))
else:
    raise AssertionError('unexpected mock ASC command')
""")
            asc.chmod(0o700)
            xcodegen = mock_bin / "xcodegen"
            xcodegen.write_text("#!/usr/bin/env python3\nfrom pathlib import Path\nPath('ReaderPod.xcodeproj').mkdir()\n")
            xcodegen.chmod(0o700)
            xcode = mock_bin / "xcodebuild"
            xcode.write_text(r"""#!/usr/bin/env python3
import os, plistlib, sys
from pathlib import Path
assert all(name not in os.environ for name in ('GH_TOKEN', 'GITHUB_TOKEN', 'HOSTED_AUTHORITY_TOKEN'))
try:
    os.fstat(3)
except OSError:
    pass
else:
    raise AssertionError('private FD leaked into xcodebuild')
assert sys.argv[sys.argv.index('-authenticationKeyPath')+1] == os.environ['ASC_PRIVATE_KEY_PATH']
assert sys.argv[sys.argv.index('-authenticationKeyID')+1] == os.environ['ASC_KEY_ID']
assert sys.argv[sys.argv.index('-authenticationKeyIssuerID')+1] == os.environ['ASC_ISSUER_ID']
if 'archive' in sys.argv:
    assert 'MARKETING_VERSION=1.0.3' in sys.argv and 'CURRENT_PROJECT_VERSION=1' in sys.argv
    archive = Path(sys.argv[sys.argv.index('-archivePath')+1])
    app = archive / 'Products/Applications/ReaderPod.app'
    share = app / 'PlugIns/ShareExtension.appex'
    share.mkdir(parents=True)
    for locale in ('en','es','fr','ja','ko','zh-Hans','zh-Hant'):
        (app/(locale+'.lproj')).mkdir()
    common = dict(CFBundleShortVersionString='1.0.3', CFBundleVersion='1')
    attrs = dict(common, CFBundleIdentifier='app.readerpod.ios', API_BASE_URL='https://getreaderpod.app/v1',
                 READERPOD_ENVIRONMENT='production', CLERK_PUBLISHABLE_KEY='pk_live_SYNTHETIC',
                 REVENUECAT_PUBLIC_API_KEY='appl_SYNTHETIC', POSTHOG_PROJECT_TOKEN='phc_SYNTHETIC',
                 ITSAppUsesNonExemptEncryption=False)
    (app/'Info.plist').write_bytes(plistlib.dumps(attrs))
    (share/'Info.plist').write_bytes(plistlib.dumps(dict(common, CFBundleIdentifier='app.readerpod.ios.share')))
    (archive/'dSYMs/ReaderPod.app.dSYM').mkdir(parents=True)
    event = 'archive'
elif '-exportArchive' in sys.argv:
    export = plistlib.loads(Path(sys.argv[sys.argv.index('-exportOptionsPlist')+1]).read_bytes())
    assert export['destination'] == 'upload' and export['manageAppVersionAndBuildNumber'] is False
    event = 'export'
else:
    raise AssertionError('unexpected mock Xcode invocation')
with open(os.environ['MOCK_TRACE'], 'a') as f:
    f.write(event + '\n')
""")
            xcode.chmod(0o700)
            env = dict(self.env, PATH=str(mock_bin)+os.pathsep+os.environ["PATH"], HOME=tmp,
                       GITHUB_SHA=actual_head, RELEASE_SHA=actual_head, ASC_KEY_TYPE="team",
                       ASC_KEY_ID="ZZZZZZZZZZ", ASC_ISSUER_ID="00000000-0000-0000-0000-000000000000",
                       ASC_PRIVATE_KEY_PATH=str(key), MOCK_RECEIPTS=str(receipt_file), MOCK_ASC_MARKER=str(marker),
                       MOCK_TRACE=str(trace), READERPOD_PROD_CLERK_PUBLISHABLE_KEY="pk_live_SYNTHETIC",
                       READERPOD_PROD_POSTHOG_PROJECT_TOKEN="phc_SYNTHETIC", READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY="appl_SYNTHETIC",
                       CRASH_CHECKED_AT_UTC=dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
            args = ["bash", str(fixture / "scripts/ios-testflight-upload.sh"), "--hosted-signing", "--no-fetch",
                    "--ref", actual_head, "--version", "1.0.3", "--build-number", "1", "--archive-path", str(folder/"fixture.xcarchive")]
            result = subprocess.run(args, cwd=fixture, env=env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Hosted GitHub authority token unavailable", result.stderr)
            self.assertFalse(marker.exists())
            for supplied, expected, called in (("invalid-synthetic-token", "required evidence unavailable", False),
                                               ("synthetic-read-only-token", "not the available next build number", True)):
                with self.subTest(token_is_valid=(called)):
                    result = subprocess.run(["bash", "-c", 'unset GH_TOKEN GITHUB_TOKEN; token="$MOCK_TOKEN"; unset MOCK_TOKEN; "$@" 3<<<"$token"', "bash", *args],
                                            cwd=fixture, env=dict(env, MOCK_TOKEN=supplied), capture_output=True, text=True, timeout=10)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(expected, result.stderr)
                    self.assertNotIn(supplied, result.stdout + result.stderr)
                    self.assertEqual(marker.exists(), called)
            # True synthetic archive, 14-point audit, second authority check and export.
            for drift in (True, False):
                with self.subTest(pre_export_main_drift=drift):
                    trace.write_text("")
                    archive = folder/"fixture.xcarchive"
                    if archive.exists():
                        shutil.rmtree(archive)
                    result = subprocess.run(["bash", "-c", 'unset GH_TOKEN GITHUB_TOKEN; token="$MOCK_TOKEN"; unset MOCK_TOKEN; "$@" 3<<<"$token"', "bash", *args],
                                            cwd=fixture, env=dict(env, MOCK_TOKEN="synthetic-read-only-token", MOCK_NEXT="1", MOCK_DRIFT="1" if drift else "0"),
                                            capture_output=True, text=True, timeout=25)
                    events = trace.read_text().splitlines()
                    self.assertIn("archive", events)
                    self.assertIn("[audit] PASS: All 14 Release Archive Safety Audit checks passed.", result.stdout)
                    after = events[events.index("archive")+1:]
                    self.assertIn("gh:git/ref/heads/main", after)
                    if drift:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("current main SHA mismatch", result.stderr)
                        self.assertNotIn("export", events)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn("export", after)
                        self.assertLess(after.index("gh:git/ref/heads/main"), after.index("export"))
                        self.assertEqual(events.count("asc:builds next-build-number"), 2)
                        self.assertEqual(gate.validated_summary(result.stdout, actual_head, "1.0.3", "1")[0], "6844244508")
                    self.assertNotIn("synthetic-read-only-token", result.stdout + result.stderr)

    def test_workflow_keeps_secret_attested_manual_owner_only(self):
        workflow = (ROOT / ".github/workflows/ios-hosted-testflight.yml").read_text()
        preflight, signed = workflow.split("\n  signed-testflight:\n", 1)
        self.assertNotIn("${{ secrets.", preflight)
        self.assertIn("environment: ios-app-store-release", signed)
        self.assertIn("github.actor_id == github.repository_owner_id", signed)
        self.assertIn("github.ref == 'refs/heads/main'", signed)
        self.assertIn("github.run_attempt == 1", signed)
        self.assertIn("inputs.signing_assets_approved", signed)
        self.assertIn("cancel-in-progress: false", preflight)
        for unsafe in ("pull_request:", "push:", "upload-artifact", "--allow-unconfigured", "--skip-wait"):
            self.assertNotIn(unsafe, workflow)
        self.assertIn("bash scripts/ios-hosted-testflight.sh", signed)
        self.assertIn("HOSTED_RELEASE_ENV_READY: ${{ vars.HOSTED_RELEASE_ENV_READY }}", signed)
        wrapper = (ROOT / "scripts/ios-hosted-testflight.sh").read_text()
        self.assertIn('"${HOSTED_RELEASE_ENV_READY:-}" == true', wrapper)
        self.assertIn("unset ASC_TEAM_PRIVATE_KEY_P8", wrapper)
        self.assertIn("0o600", wrapper)
        self.assertIn("ASC_STRICT_AUTH=true", wrapper)
        self.assertIn('ASC_CONFIG_PATH="$private_dir/asc-unused-config.json"', wrapper)
        self.assertNotIn("--skip-wait", wrapper)
        owner = (ROOT / "scripts/ios-testflight-upload.sh").read_text()
        self.assertIn('xcodebuild_with_release_auth archive', owner)
        self.assertIn('xcodebuild_with_release_auth -exportArchive', owner)
        self.assertIn('-authenticationKeyPath "$ASC_PRIVATE_KEY_PATH"', owner)
        audit = owner.index('audit_release_archive "$archive_path" "$version" "$build_number"')
        export = owner.index('xcodebuild_with_release_auth -exportArchive')
        self.assertIn('hosted_authority_check', owner[audit:export])
        self.assertIn('unset HOSTED_AUTHORITY_TOKEN', owner[audit:export])
        self.assertIn('unset GH_TOKEN GITHUB_TOKEN', wrapper)
        self.assertIn('--version "$RELEASE_MARKETING_VERSION" --build-number "$RELEASE_BUILD_NUMBER"', wrapper)


if __name__ == "__main__":
    unittest.main(verbosity=2)
