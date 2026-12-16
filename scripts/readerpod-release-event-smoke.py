"""Offline shadow release tests. No network, account state, or production writes."""
import copy
import unittest

from readerpod_release_event import (
    MAIN, MERGIFY_ACTOR, REPO, REPOSITORY_ID, ROUTINE, WORKFLOW, WORKFLOW_NAME,
    RELEASE_CONTROLS, Hold, classify_diff, cumulative_scope, inspect,
)

A, B, C = "1" * 40, "2" * 40, "3" * 40
REPOSITORY = {"id": REPOSITORY_ID, "full_name": REPO}
BOT = {"id": MERGIFY_ACTOR, "type": "Bot"}
REF = {"ref": MAIN, "object": {"type": "commit", "sha": B}}
RUN = {"id": 83, "workflow_id": 97, "path": WORKFLOW, "head_branch": "main", "event": "push",
       "run_attempt": 1, "head_sha": B, "status": "in_progress", "repository": REPOSITORY,
       "head_repository": REPOSITORY, "actor": BOT, "triggering_actor": BOT}
PULL = {"number": 51, "merged_at": "2026-01-01T00:00:00Z", "merged": True, "merge_commit_sha": B,
        "merged_by": BOT, "base": {"repo": REPOSITORY, "ref": "main"}}
ENV = {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": MAIN, "GITHUB_REPOSITORY": REPO,
       "GITHUB_REPOSITORY_ID": str(REPOSITORY_ID), "GITHUB_WORKFLOW_REF": f"{REPO}/{WORKFLOW}@{MAIN}",
       "GITHUB_RUN_ATTEMPT": "1", "GITHUB_ACTOR_ID": str(MERGIFY_ACTOR),
       "GITHUB_WORKFLOW_SHA": B, "GITHUB_SHA": B, "GITHUB_RUN_ID": "83"}
EVENT = {"repository": REPOSITORY, "sender": BOT, "ref": MAIN, "after": B, "before": A,
         "forced": False, "created": False, "deleted": False}


def changed(path, *, old="100644", new="100644", status="M"):
    return f":{old} {new} abcdef0 bcdef01 {status}\0{path}\0".encode()


class Shadow(unittest.TestCase):
    def setUp(self):
        self.event = copy.deepcopy(EVENT)
        self.env = dict(ENV)
        self.checkout = B
        self.range = [B]
        self.refs = iter([REF, REF])
        self.read = copy.deepcopy({
            f"actions/workflows/{WORKFLOW_NAME}": {"path": WORKFLOW, "id": 97, "state": "active"},
            "actions/runs/83": RUN,
            f"actions/workflows/97/runs?head_sha={B}&per_page=100": {"total_count": 1, "workflow_runs": [RUN]},
            f"commits/{B}/pulls?per_page=100": [PULL],
            "pulls/51": PULL,
        })

    def api(self, path):
        return next(self.refs) if path == "git/ref/heads/main" else self.read[path]

    def git(self, argv):
        if argv == ["rev-parse", "HEAD"]:
            return (self.checkout + "\n").encode()
        if argv == ["merge-base", "--is-ancestor", A, B]:
            return b""
        if argv == ["rev-list", "--first-parent", f"{A}..{B}"]:
            return ("\n".join(self.range) + "\n").encode()
        if argv == ["diff", "--raw", "--no-renames", "-z", A, B]:
            return changed(sorted(ROUTINE)[0])
        self.fail(f"Unexpected git argv: {argv}")

    def inspect(self):
        return inspect(self.event, self.env, self.git, self.api)

    def test_actual_kind_of_event_remains_shadow(self):
        self.assertEqual(self.inspect(), {"status": "shadow", "source": B, "push_scope": "routine",
                                          "reason": "live_custody_and_release_authority_required",
                                          "release_writes": False})

    def test_reject_force_ref_source_repo_actor_and_repeat(self):
        for key, value in (("forced", True), ("ref", "refs/heads/topic"), ("after", C),
                           ("repository", {"id": 3, "full_name": REPO}), ("sender", {"id": 3}),
                           ("created", True), ("deleted", True)):
            with self.subTest(key=key):
                self.event[key] = value
                with self.assertRaisesRegex(Hold, "untrusted_main_push"):
                    self.inspect()
                self.event = copy.deepcopy(EVENT)
        self.env["GITHUB_RUN_ATTEMPT"] = "2"
        with self.assertRaisesRegex(Hold, "untrusted_main_push"):
            self.inspect()

    def test_workflow_code_must_be_the_admitted_commit(self):
        self.env["GITHUB_WORKFLOW_SHA"] = C
        with self.assertRaisesRegex(Hold, "untrusted_main_push"):
            self.inspect()

    def test_paths_cannot_substitute_a_dispatch_workflow_or_wrong_actor(self):
        for key, value in (("path", ".github/workflows/fake.yml"), ("event", "workflow_dispatch"),
                           ("workflow_id", 98), ("run_attempt", 2), ("triggering_actor", {"id": 3}),
                           ("head_repository", {"id": 3, "full_name": REPO})):
            with self.subTest(key=key):
                self.refs = iter([REF, REF])
                self.read["actions/runs/83"] = {**RUN, key: value}
                with self.assertRaisesRegex(Hold, "unverified_run_identity"):
                    self.inspect()

    def test_duplicate_or_incomplete_index_fails_closed(self):
        index = self.read[f"actions/workflows/97/runs?head_sha={B}&per_page=100"]
        index["total_count"] = 2
        with self.assertRaisesRegex(Hold, "duplicate_or_unknown_attempt"):
            self.inspect()

    def test_only_exact_pr_verified_may_define_source(self):
        for key, value in (("merged_by", {"id": 3}), ("merge_commit_sha", C), ("merged", False),
                           ("base", {"repo": {"id": 3, "full_name": REPO}, "ref": "main"})):
            with self.subTest(key=key):
                self.refs = iter([REF, REF])
                self.read["pulls/51"] = {**PULL, key: value}
                with self.assertRaisesRegex(Hold, "unverified_protected_merge"):
                    self.inspect()

    def test_each_commit_in_batched_push_needs_merge_proof(self):
        self.range.append(C)
        pull = {**PULL, "number": 52, "merge_commit_sha": C}
        self.read[f"commits/{C}/pulls?per_page=100"] = [pull]
        self.read["pulls/52"] = {**pull, "merged_by": {"id": 3}}
        with self.assertRaisesRegex(Hold, "unverified_protected_merge"):
            self.inspect()
        self.refs = iter([REF, REF])
        self.read["pulls/52"] = pull
        self.assertEqual(self.inspect()["status"], "shadow")

    def test_main_advance_does_not_fall_back_to_old_sha(self):
        moved = {"ref": MAIN, "object": {"sha": C, "type": "commit"}}
        for refs in ([moved], [REF, moved]):
            self.refs = iter(refs)
            with self.assertRaisesRegex(Hold, "superseded"):
                self.inspect()

    def test_cumulative_pending_runtime_and_noop(self):
        leaf = sorted(ROUTINE)[0]
        doc = changed("docs/README.md")
        self.assertEqual(classify_diff(doc), "unchanged")
        self.assertEqual(classify_diff(doc + changed(leaf)), "routine")
        self.assertEqual(classify_diff(doc + changed(leaf) + changed("infra/wrangler.jsonc")), "manual_scope")
        self.assertEqual(classify_diff(changed(leaf, new="120000")), "manual_scope")
        self.assertEqual(classify_diff(changed(leaf, new="000000", status="D")), "manual_scope")
        self.assertEqual(classify_diff(changed(".github/workflows/readerpod-main-release.yml")), "manual_scope")
        with self.assertRaisesRegex(Hold, "unverified_git_diff"):
            classify_diff(changed(leaf)[:-1])

    def test_cumulative_a_then_docs_b_runs_exact_serving_to_b_check(self):
        control = "4" * 40
        app = sorted(ROUTINE)[0]
        visited = []

        def compare(argv):
            visited.append(argv)
            if argv == ["merge-base", "--is-ancestor", A, C]:
                return b""
            if argv == ["merge-base", "--is-ancestor", control, C]:
                return b""
            if argv == ["diff", "--name-only", "-z", control, C, "--", *RELEASE_CONTROLS]:
                return b""
            if argv == ["diff", "--raw", "--no-renames", "-z", A, C, "--", "backend", "infra"]:
                # C is a docs-only merge. The cumulative serving A -> C still
                # includes the eligible earlier B change.
                return changed(app)
            self.fail(f"Queried an unsupported frontier: {argv}")

        self.assertEqual(cumulative_scope(compare, A, C, control), "routine")
        self.assertFalse(any(B in argv for argv in visited))
        self.assertEqual(len(visited), 4)

    def test_cumulative_hold_missing_custody_control_drift_and_test_payload(self):
        with self.assertRaisesRegex(Hold, "verified_serving_or_controls_missing"):
            cumulative_scope(lambda _: self.fail("read on missing custody"), "", C, A)
        with self.assertRaisesRegex(Hold, "verified_serving_or_controls_missing"):
            cumulative_scope(lambda _: self.fail("read on missing controls"), B, C, "")
        self.assertEqual(cumulative_scope(lambda argv: b"x\0" if argv[0] == "diff" else b"", A, C, B),
                         "manual_controls")
        self.assertEqual(classify_diff(changed("backend/apps/discovery/tests/side_effect.py")), "manual_scope")
        self.assertEqual(classify_diff(changed("infra/workers/__tests__/runtime.py")), "manual_scope")


if __name__ == "__main__":
    unittest.main(verbosity=2)
