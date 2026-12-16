"""Offline fixtures for the owner-only release coordinator (no provider network)."""

import json
import subprocess
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path

from readerpod_release_coordinator import (
    BASE, BUILD, DEPLOY, DIGEST, GATES, OWNER, REPO, GitHub, Hold, Journal, Serving, Target,
    green_exact, held_command, poll,
)

W0 = Serving("a" * 40, "00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002",
             "00000000-0000-0000-0000-000000000003", 7, "sha256:" + "d" * 64, "sha256:" + "0" * 64)
MAIN = "b" * 40
PYTHON = "docker.io/library/python@sha256:" + "c" * 64
NEXT = "sha256:" + "1" * 64


class Fixture:
    def __init__(self):
        self.current = MAIN
        self.paths = ("backend/apps/discovery/editorial_taxonomy.py", "backend/apps/discovery/tests/test_editorial_taxonomy.py")
        self.valid = True
        self.permitted = True
        self.control_unchanged = True
        self.lane_clear = True
        self.no_previous_attempt = True
        self.ack_fail = False
        self.manifest_bad = False
        self.ack_run = {}
        self.sent = []
        self.checked = []
        self.next_id = 1000

    def owner(self):
        return self.permitted

    def clear(self):
        return self.lane_clear

    def untouched(self, source, workflow):
        return self.no_previous_attempt

    def main(self):
        return self.current

    def sync(self, source):
        if source != self.current:
            raise Hold("canonical_main_changed_during_fetch")

    def target(self, _live, source):
        return Target(source, "1" * 40, "2" * 40, self.paths)

    def gates(self, source):
        self.checked.append(source)
        return self.valid and source == self.current

    def controls(self, source):
        return self.control_unchanged and source == self.current

    def run(self, run, source, workflow):
        return {"id": run, **self.ack_run[run]}

    def dispatch(self, workflow, inputs):
        self.sent.append((workflow, inputs))
        if self.ack_fail:
            raise TimeoutError("synthetic ambiguous acknowledgement")
        self.next_id += 1
        self.ack_run[self.next_id] = {"status": "in_progress"}
        return self.next_id

    def manifest(self, source, run, change):
        built = self.sent[0][1]
        return {"source": source, "change_id": change, "artifact_id": built["artifact_id"],
                "original_worker": W0.worker, "w0_source": W0.source,
                "from_digest": NEXT if self.manifest_bad else W0.digest, "to_digest": NEXT,
                "migration_leaf_digest": W0.schema}

    def complete(self, run, conclusion):
        self.ack_run[run] = {"status": "completed", "conclusion": conclusion}


class CoordinatorTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.path = Path(temporary.name) / "readerpod-release"
        self.github = Fixture()
        self.serving = lambda: W0
        self.verified = False

    def wake(self, *, apply=True):
        # Reopen durable state on every wake, not an in-memory cache.
        return poll(self.github, Journal(self.path), self.serving, lambda *_: self.verified, PYTHON, apply=apply)

    def test_once_per_phase_and_verified_only_after_live_evidence(self):
        build = self.wake()
        self.assertEqual(build["state"], "build_dispatched")
        self.assertEqual(self.wake()["state"], "build_running")
        self.github.complete(build["run_id"], "success")
        deploy = self.wake()
        self.assertEqual(deploy["state"], "deploy_dispatched")
        self.assertEqual(self.github.sent[1][1]["build_run_id"], str(build["run_id"]))
        self.assertEqual(self.wake()["state"], "deploy_running")
        self.github.complete(deploy["run_id"], "success")
        self.assertEqual(self.wake()["state"], "awaiting_forward_proof")
        self.verified = True
        self.assertEqual(self.wake()["state"], "verified")
        self.assertEqual(self.wake()["reason"], "previous_attempt")
        self.assertEqual([w for w, _ in self.github.sent], [BUILD, DEPLOY])

    def test_preview_does_not_create_an_attempt_or_post(self):
        self.assertEqual(self.wake(apply=False)["state"], "ready_to_build")
        self.assertFalse((self.path / "releases.json").exists())
        self.assertEqual(self.github.sent, [])

    def test_owner_unavailable_holds_before_baseline(self):
        self.github.permitted = False
        self.serving = lambda: self.fail("must not resolve serving authority")
        self.assertEqual(self.wake()["reason"], "owner_cli_unavailable")
        self.assertEqual(self.github.sent, [])

    def test_non_runtime_and_sensitive_outcomes(self):
        self.github.paths = ()
        self.assertEqual(self.wake()["reason"], "scope_noop")
        self.github.paths = ("backend/apps/accounts/api.py", "backend/apps/discovery/editorial_taxonomy.py")
        self.assertEqual(self.wake()["reason"], "scope_review")
        for sensitive in ("infra/wrangler.jsonc", "infra/workers/index.ts", "infra/workers/discover-owner-paywall.ts",
                          "infra/workers/discover-source-registry.ts", "backend/apps/discovery/api.py"):
            self.github.paths = (sensitive, "backend/apps/discovery/editorial_taxonomy.py")
            self.assertEqual(self.wake()["reason"], "scope_review", sensitive)
        self.assertEqual(self.github.sent, [])

    def test_real_migration_digest_shape_matches_custody(self):
        self.assertTrue(DIGEST.fullmatch(W0.schema))
        self.serving = lambda: replace(W0, schema="0" * 64)
        with self.assertRaisesRegex(Hold, "serving_custody_missing"):
            self.wake()
        self.assertEqual(self.github.sent, [])

    def test_exact_ci_and_current_controls_required(self):
        self.github.control_unchanged = False
        self.assertEqual(self.wake()["reason"], "protected_controls_changed")
        self.github.control_unchanged = True
        self.github.valid = False
        self.assertEqual(self.wake()["reason"], "exact_main_gates_not_green")
        self.assertEqual(self.github.checked, [MAIN])
        self.assertEqual(self.github.sent, [])

    def test_active_manual_lane_or_previous_external_attempt_holds(self):
        self.github.lane_clear = False
        self.assertEqual(self.wake()["reason"], "protected_lane_busy")
        self.github.lane_clear = True
        self.github.no_previous_attempt = False
        with self.assertRaisesRegex(Hold, "existing_external_attempt"):
            self.wake()
        self.assertEqual(self.github.sent, [])

    def test_external_completed_deploy_cannot_be_replayed_after_our_build(self):
        build = self.wake()
        self.github.complete(build["run_id"], "success")
        self.github.no_previous_attempt = False
        with self.assertRaisesRegex(Hold, "existing_external_deploy"):
            self.wake()
        self.assertEqual([w for w, _ in self.github.sent], [BUILD])

    def test_ambiguous_build_ack_blocks_later_wakes_and_new_source(self):
        self.github.ack_fail = True
        with self.assertRaises(TimeoutError):
            self.wake()
        self.github.current = "e" * 40
        self.github.ack_fail = False
        self.assertEqual(self.wake()["reason"], "dispatch_ack_unknown")
        self.assertEqual(len(self.github.sent), 1)

    def test_ambiguous_deploy_ack_never_resends(self):
        build = self.wake()
        self.github.complete(build["run_id"], "success")
        self.github.ack_fail = True
        with self.assertRaises(TimeoutError):
            self.wake()
        self.assertEqual(self.wake()["reason"], "dispatch_ack_unknown")
        self.assertEqual([w for w, _ in self.github.sent], [BUILD, DEPLOY])

    def test_failed_runtime_cannot_be_replayed_as_docs_successor(self):
        build = self.wake()
        self.github.complete(build["run_id"], "success")
        deploy = self.wake()
        self.github.complete(deploy["run_id"], "failure")
        self.assertEqual(self.wake()["state"], "failed")
        self.github.current = "e" * 40
        self.assertEqual(self.wake()["reason"], "failed_runtime_not_replayed")
        self.assertEqual([w for w, _ in self.github.sent], [BUILD, DEPLOY])

    def test_changed_main_supersedes_build_not_reusing_stale_artifact(self):
        build = self.wake()
        self.github.current = "e" * 40
        self.assertEqual(self.wake()["run_id"], build["run_id"])
        self.github.complete(build["run_id"], "success")
        self.assertEqual(self.wake()["state"], "build_dispatched")
        self.assertEqual([w for w, _ in self.github.sent], [BUILD, BUILD])
        self.assertEqual(self.github.checked[-1], self.github.current)

    def test_mismatched_manifest_or_provider_incarnation_prevents_deploy(self):
        build = self.wake()
        self.github.complete(build["run_id"], "success")
        self.github.manifest_bad = True
        with self.assertRaisesRegex(Hold, "artifact_custody_mismatch"):
            self.wake()
        self.github.manifest_bad = False
        self.serving = lambda: replace(W0, revision=W0.revision + 1)
        with self.assertRaisesRegex(Hold, "protected_baseline_changed"):
            self.wake()
        self.assertEqual([w for w, _ in self.github.sent], [BUILD])

    def test_authority_rechecked_before_dispatch(self):
        snapshots = iter((W0, replace(W0, revision=9)))
        self.serving = lambda: next(snapshots)
        with self.assertRaisesRegex(Hold, "release_authority_changed"):
            self.wake()
        self.assertEqual(self.github.sent, [])

    def test_lock_covers_separate_read_reconcile_and_post(self):
        with Journal(self.path).locked():
            with self.assertRaises(BlockingIOError):
                self.wake()
        self.assertEqual(self.github.sent, [])
        self.assertEqual(self.wake()["state"], "build_dispatched")


class AdapterTests(unittest.TestCase):
    def test_actual_git_docs_successor_does_not_lose_unserved_runtime(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)

            def git(*args):
                return subprocess.check_output(["git", "-C", work, *args], stderr=subprocess.DEVNULL).decode().strip()

            def commit(text):
                git("add", "--all")
                git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", text)
                return git("rev-parse", "HEAD")

            git("init", "-q")
            for name in ("backend", "infra", "docs"):
                (root / name).mkdir()
                (root / name / "base.txt").write_text("fixture baseline")
            base = commit("serving")
            runtime_path = root / "backend/apps/discovery/slugs.py"
            runtime_path.parent.mkdir(parents=True)
            runtime_path.write_text("version = 2\n")
            runtime = commit("runtime A")
            (root / "docs" / "page.md").write_text("# B")
            docs = commit("docs B")
            git_cli = GitHub(root, base)
            self.assertTrue(git_cli.controls(docs))
            self.assertEqual(git_cli.target(base, docs).scope(), "runtime")
            self.assertEqual(git_cli.target(base, docs).runtime, git_cli.target(base, runtime).runtime)
            self.assertEqual(git_cli.target(runtime, docs).scope(), "noop")

    def test_sync_fetches_new_canonical_object_without_switching_worktree(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            origin, producer, runner = (str(root / name) for name in ("origin", "producer", "runner"))

            def git(directory, *args):
                return subprocess.check_output(["git", "-C", directory, *args],
                                               stderr=subprocess.DEVNULL).decode().strip()

            def commit(name):
                git(producer, "add", "--all")
                git(producer, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "commit", "-qm", name)
                return git(producer, "rev-parse", "HEAD")

            git(work, "init", "--bare", "--initial-branch=main", origin)
            git(work, "clone", "-q", origin, producer)
            for name in ("backend", "infra"):
                directory = Path(producer) / name
                directory.mkdir()
                (directory / "base.txt").write_text("fixture")
            first = commit("first live state")
            git(producer, "push", "origin", "HEAD:main")
            git(work, "clone", "-q", "--no-local", origin, runner)
            runtime_path = Path(producer) / "backend/apps/discovery/slugs.py"
            runtime_path.parent.mkdir(parents=True)
            runtime_path.write_text("version = 2\n")
            successor = commit("just merged")
            git(producer, "push", "origin", "HEAD:main")
            with self.assertRaises(subprocess.CalledProcessError):
                git(runner, "cat-file", "-e", f"{successor}^{{commit}}")

            def command(argv, **kwargs):
                if argv == ["git", "remote", "get-url", "origin"]:
                    # The authoritative URL check remains active; only the transport is local.
                    return f"https://github.com/{REPO}.git\n".encode()
                return held_command(argv, **kwargs)

            cli = GitHub(runner, first, command)
            cli.sync(successor)
            self.assertEqual(git(runner, "rev-parse", "HEAD"), first)
            self.assertEqual(cli.target(first, successor).scope(), "runtime")
            with self.assertRaisesRegex(Hold, "canonical_main_changed_during_fetch"):
                cli.sync(first)

    def test_exact_push_gate_does_not_accept_other_sha_branch_or_event(self):
        wf, path = GATES[0]
        evidence = {"workflow_id": wf, "path": path, "head_branch": "main", "head_sha": MAIN,
                    "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
                    "id": 127, "run_attempt": 1, "event": "push", "status": "completed", "conclusion": "success"}
        self.assertTrue(green_exact(evidence, MAIN, GATES[0]))
        for changes in ({"head_sha": "f" * 40}, {"event": "workflow_dispatch"}, {"head_branch": "dev"},
                        {"head_repository": {"full_name": "fork/readerpod"}}, {"conclusion": "skipped"}):
            self.assertFalse(green_exact({**evidence, **changes}, MAIN, GATES[0]))

    def test_github_dispatch_uses_official_id_and_fixed_repo(self):
        seen = []

        def command(argv, *, stdin):
            seen.append((argv, json.loads(stdin)))
            return b'{"workflow_run_id":123}'

        cli = GitHub(".", MAIN, command)
        self.assertEqual(cli.dispatch(BUILD, {"change_id": "fixture"}), 123)
        self.assertEqual(seen[0][1], {"ref": "main", "inputs": {"change_id": "fixture"}})
        self.assertEqual(seen[0][0][-1], f"repos/{REPO}/actions/workflows/{BUILD[0]}/dispatches")
        self.assertIn("X-GitHub-Api-Version: 2026-03-10", seen[0][0])
        self.assertIn("POST", seen[0][0])

    def test_owner_cli_uses_exact_authority(self):
        def command(argv, *, stdin):
            self.assertIsNone(stdin)
            if argv[-1] == "user":
                return json.dumps({"id": OWNER, "login": REPO.split("/")[0]}).encode()
            return json.dumps({"full_name": REPO, "default_branch": "main", "owner": {"id": OWNER}}).encode()

        self.assertTrue(GitHub(".", MAIN, command).owner())
        self.assertTrue(BASE.fullmatch(PYTHON))


if __name__ == "__main__":
    unittest.main()
