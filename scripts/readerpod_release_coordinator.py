"""Held ReaderPod release coordinator; no workflow or timer invokes it by default."""

import fcntl
import hashlib
import json
import os
import re
import subprocess
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from pathlib import Path

from readerpod_release_custody import read_candidate_manifest

REPO = "alexj11324/readerpod"
OWNER = 183887963
API_VERSION = "2026-03-10"
BUILD = (454588240, ".github/workflows/build-readerpod-release.yml")
DEPLOY = (454588242, ".github/workflows/deploy-readerpod-paired-protected.yml")
GATES = ((444355026, ".github/workflows/backend-ci.yml"), (447091636, ".github/workflows/security-ci.yml"))
GROUP = "deploy-cloudflare-production"
CONTROL_PATHS = (
    ".github/workflows/backend-ci.yml", ".github/workflows/security-ci.yml",
    BUILD[1], DEPLOY[1], "scripts/readerpod-exact-main-ci.jq", "scripts/readerpod_release_custody.py",
    "scripts/readerpod_current_capability.py", "scripts/readerpod-ordered-cloudflare-rollout.py",
    "scripts/readerpod-paired-release.py", "scripts/readerpod_release_signer.py",
    "scripts/readerpod-paired-rollout-gate.py", "scripts/readerpod-resume-worker.py",
    "infra/workers/release-readiness.ts", "infra/workers/release-ticket.ts", "infra/workers/release-native-ticket.ts",
    "scripts/readerpod_release_coordinator.py", "scripts/readerpod-protected-auto-tick.py",
    "scripts/readerpod-release-provider-projection.mjs",
)
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
BASE = re.compile(r"docker\.io/library/python@sha256:[0-9a-f]{64}")
# Start with reviewed, non-authority business leaves. Route/security/shared files
# and every unclassified runtime path remain manual.
ROUTINE_PATHS = frozenset({
    "backend/apps/discovery/editorial_subtopics.json",
    "backend/apps/discovery/editorial_taxonomy.py",
    "backend/apps/discovery/slugs.py",
    "infra/workers/dom-parser-shim.ts",
})


class Hold(RuntimeError):
    """A read, authority, or claim is inconclusive; do not dispatch."""


def require(condition, reason):
    if not condition:
        raise Hold(reason)


def valid(pattern, value):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def identity(value):
    return type(value) is int and value > 0


@dataclass(frozen=True)
class Serving:
    """Fresh signed/custody proof resolved by the existing trusted watcher."""

    source: str
    worker: str
    deployment: str
    rollout: str
    revision: int
    digest: str
    schema: str

    def check(self):
        require(
            valid(SHA, self.source) and all(valid(UUID, x) for x in (self.worker, self.deployment, self.rollout))
            and identity(self.revision) and valid(DIGEST, self.digest)
            and valid(DIGEST, self.schema),
            "serving_custody_missing",
        )


@dataclass(frozen=True)
class Target:
    source: str
    backend: str
    infra: str
    changed_paths: tuple

    @property
    def tuple(self):
        values = (self.source, self.backend, self.infra)
        require(all(valid(SHA, value) for value in values), "invalid_git_target")
        return ":".join(values)

    @property
    def runtime(self):
        return f"{self.backend}:{self.infra}"

    def scope(self):
        sensitive = False
        runtime = False
        for path in self.changed_paths:
            require(path and not any(p in ("", ".", "..") for p in path.split("/")), "unverified_diff")
            if path.startswith(("ios/", "docs/", "specs/", ".github/ISSUE_TEMPLATE/")) or path == "README.md":
                continue
            if (path.startswith(("backend/", "infra/workers/"))
                    and any(part in ("tests", "__tests__") for part in path.split("/")[:-1])):
                continue
            if path in ROUTINE_PATHS:
                runtime = True
            else:
                sensitive = True
        return "review" if sensitive else "runtime" if runtime else "noop"


def run_identity(run, source, workflow):
    workflow_id, path = workflow
    return (
        run.get("workflow_id") == workflow_id and run.get("path") == path
        and run.get("head_branch") == "main" and run.get("head_sha") == source
        and run.get("repository", {}).get("full_name", "").lower() == REPO
        and run.get("head_repository", {}).get("full_name", "").lower() == REPO
        and identity(run.get("id")) and identity(run.get("run_attempt"))
    )


def green_exact(run, source, workflow):
    return (
        run_identity(run, source, workflow) and run.get("event") == "push"
        and run.get("status") == "completed" and run.get("conclusion") == "success"
    )


def held_command(argv, *, cwd=None, stdin=None):
    result = subprocess.run(
        argv, cwd=cwd, input=stdin if stdin is not None else b"", capture_output=True, check=False, timeout=30,
        env={**os.environ, "GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0"},
    )
    require(result.returncode == 0 and len(result.stdout) <= 4 * 1024 * 1024, "command_unavailable")
    return result.stdout


class GitHub:
    """Existing owner GH CLI; never login, prompt, change credentials or retry a POST."""

    def __init__(self, checkout, controls_ref, command=held_command):
        require(valid(SHA, controls_ref), "approved_controls_ref_missing")
        self.checkout = checkout
        self.controls_ref = controls_ref
        self.command = command

    def api(self, route, *, payload=None, raw=False):
        argv = ["gh", "api", "--hostname", "github.com", "-H", f"X-GitHub-Api-Version: {API_VERSION}",
                "-H", "Accept: application/vnd.github+json"]
        if payload is not None:
            require(route in tuple(f"actions/workflows/{i}/dispatches" for i, _ in (BUILD, DEPLOY)),
                    "unsupported_dispatch_route")
            argv += ["--method", "POST", "--input", "-"]
        if raw:
            argv += ["--allow-escape-sequences"]
        path = "user" if route == "user" else f"repos/{REPO}" + (f"/{route}" if route else "")
        data = self.command(argv + [path], stdin=None if payload is None else json.dumps(payload).encode())
        return data if raw else json.loads(data)

    def journal(self):
        common = self.command(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                              cwd=self.checkout).decode().strip()
        require(Path(common).is_absolute(), "stable_git_common_directory_unavailable")
        return Journal(Path(common) / "readerpod-release")

    def owner(self):
        try:
            repo, actor = self.api(""), self.api("user")
        except (Hold, OSError, subprocess.TimeoutExpired, ValueError):
            return False
        return (
            repo["full_name"].lower() == REPO and repo["default_branch"] == "main"
            and repo["owner"]["id"] == actor["id"] == OWNER and actor["login"].lower() == REPO.split("/")[0]
        )

    def main(self):
        ref = self.api("git/ref/heads/main")
        require(ref["ref"] == "refs/heads/main" and ref["object"]["type"] == "commit"
                and valid(SHA, ref["object"]["sha"]), "canonical_main_unverified")
        return ref["object"]["sha"]

    def sync(self, source):
        def git(*args):
            return self.command(["git", *args], cwd=self.checkout).decode().strip()

        remote = git("remote", "get-url", "origin").lower().removesuffix(".git")
        require(remote in (f"https://github.com/{REPO}", f"git@github.com:{REPO}",
                           f"ssh://git@github.com/{REPO}"), "unexpected_release_origin")
        git("fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head",
            "origin", "refs/heads/main:refs/remotes/origin/main")
        require(git("rev-parse", "refs/remotes/origin/main") == source, "canonical_main_changed_during_fetch")
        git("merge-base", "--is-ancestor", self.controls_ref, source)

    def target(self, live, source):
        def git(*args):
            return self.command(["git", *args], cwd=self.checkout).decode("utf-8")

        git("merge-base", "--is-ancestor", live, source)
        # --no-renames observes both sides of a rename and cannot hide removed runtime files.
        paths = tuple(filter(None, git("diff", "--name-only", "--no-renames", "-z", live, source,
                                       "--", "backend", "infra").split("\x00")))
        return Target(source, git("rev-parse", f"{source}:backend").strip(),
                      git("rev-parse", f"{source}:infra").strip(), paths)

    def controls(self, source):
        return not self.command(["git", "diff", "--name-only", self.controls_ref, source, "--", *CONTROL_PATHS],
                                cwd=self.checkout)

    def gates(self, source):
        for g in GATES:
            runs = self.api(f"actions/workflows/{g[0]}/runs?head_sha={source}&branch=main&event=push&per_page=2")
            if runs["total_count"] != 1 or len(runs["workflow_runs"]) != 1 or not green_exact(
                runs["workflow_runs"][0], source, g,
            ):
                return False
        return True

    def clear(self):
        groups = self.api("actions/concurrency_groups?per_page=100")
        values = groups["concurrency_groups"]
        require(groups["total_count"] == len(values), "partial_concurrency_inventory")
        return not any(row["group_name"] == GROUP for row in values)

    def untouched(self, source, workflow):
        return self.api(f"actions/workflows/{workflow[0]}/runs?head_sha={source}&branch=main&per_page=1")["total_count"] == 0

    def run(self, run_id, source, workflow):
        row = self.api(f"actions/runs/{run_id}")
        require(
            run_identity(row, source, workflow) and row["id"] == run_id and row["run_attempt"] == 1
            and row["event"] == "workflow_dispatch"
            and row["actor"]["id"] == row["triggering_actor"]["id"] == OWNER,
            "unverified_protected_run",
        )
        return row

    def manifest(self, source, run_id, change):
        def read(route, *, raw=False):
            return self.api(route, raw=True)

        return read_candidate_manifest(read, source, str(run_id), change)

    def dispatch(self, workflow, inputs):
        details = self.api(f"actions/workflows/{workflow[0]}/dispatches", payload={"ref": "main", "inputs": inputs})
        run_id = details.get("workflow_run_id")
        require(identity(run_id), "dispatch_ack_unknown")
        return run_id


class Journal:
    """One private, persistent Git common directory shared by every worktree."""

    def __init__(self, directory):
        self.path = Path(directory)

    @contextmanager
    def locked(self):
        self.path.mkdir(mode=0o700, exist_ok=True)
        owner = self.path.stat()
        require(not self.path.is_symlink() and owner.st_uid == os.getuid() and not (owner.st_mode & 0o077),
                "release_journal_not_private")
        with (self.path / "lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            file = self.path / "releases.json"
            rows = json.loads(file.read_text()) if file.exists() else {}
            require(isinstance(rows, dict), "release_journal_invalid")
            yield rows

    def save(self, rows):
        temporary = self.path / "releases.next"
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as output:
            json.dump(rows, output)
            output.flush()
            os.fsync(output.fileno())
        temporary.replace(self.path / "releases.json")
        fd = os.open(self.path, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def poll(github, journal, read_serving, verify_forward, python_base, *, apply=False):
    """Read latest authority, reconcile one existing operation or dispatch one phase.

    The watcher supplies two trusted reads, not user input or arbitrary JSON.
    read_serving must resolve actual provider/GitHub signed custody or raise Hold.
    verify_forward must verify exact live signed pair and the changed user path.
    A preview never POSTs or creates an attempt. No timer or self-activation here.
    """

    with journal.locked() as rows:
        def outcome(state, **values):
            return {"state": state, **values}

        if not github.owner():
            return outcome("held", reason="owner_cli_unavailable")
        if any(row["phase"] in ("build_intent", "deploy_intent") for row in rows.values()):
            return outcome("held", reason="dispatch_ack_unknown")
        source = github.main()
        for candidate, row in rows.items():
            phase = row["phase"]
            if phase not in ("build", "deploy"):
                continue
            run = github.run(row[f"{phase}_run"], candidate, BUILD if phase == "build" else DEPLOY)
            run_id = run["id"]
            if run["status"] != "completed":
                return outcome(f"{phase}_running", source=candidate, run_id=run_id)
            if run["conclusion"] != "success":
                row["phase"] = "failed"
                journal.save(rows)
                return outcome("failed", source=candidate, run_id=run_id)
            if phase == "deploy":
                if verify_forward(candidate, run_id, row["artifact_id"]) is not True:
                    return outcome("awaiting_forward_proof", source=candidate, run_id=run_id)
                row["phase"] = "verified"
                journal.save(rows)
                return outcome("verified", source=candidate, run_id=run_id)
            if candidate != source:
                row["phase"] = "superseded"
                journal.save(rows)
                continue
            break

        github.sync(source)
        live = read_serving()
        live.check()
        target = github.target(live.source, source)
        target_tuple = target.tuple
        scope = target.scope()
        if scope != "runtime":
            return outcome("skipped" if scope == "noop" else "held", reason=f"scope_{scope}", source=source)
        row = rows.get(source)
        if row and row["phase"] != "build":
            return outcome("held", reason="previous_attempt", source=source)
        if any(other["phase"] == "failed" and other["runtime"] == target.runtime for other in rows.values()):
            return outcome("held", reason="failed_runtime_not_replayed", source=source)
        if not github.controls(source):
            return outcome("held", reason="protected_controls_changed", source=source)
        if not github.gates(source):
            return outcome("held", reason="exact_main_gates_not_green", source=source)
        if not valid(BASE, python_base):
            return outcome("held", reason="approved_base_missing")

        baseline = asdict(live)
        if row is not None:
            require(row["baseline"] == baseline and row["target"] == target_tuple, "protected_baseline_changed")
            manifest = github.manifest(source, row["build_run"], row["change_id"])
            expected = {
                "source": source, "change_id": row["change_id"], "artifact_id": row["artifact_id"],
                "original_worker": live.worker, "w0_source": live.source, "from_digest": live.digest,
                "migration_leaf_digest": live.schema,
            }
            require(all(manifest.get(k) == v for k, v in expected.items())
                    and valid(DIGEST, manifest.get("to_digest")) and manifest["to_digest"] != live.digest,
                    "artifact_custody_mismatch")
            require(github.untouched(source, DEPLOY), "existing_external_deploy")
            phase, workflow = "deploy", DEPLOY
            inputs = {"reviewed_target": target_tuple, "prelaunch_direct": True,
                      "build_run_id": str(row["build_run"]), "change_id": row["change_id"]}
        else:
            require(all(github.untouched(source, unit) for unit in (BUILD, DEPLOY)), "existing_external_attempt")
            phase, workflow = "build", BUILD
            change = f"readerpod-auto-{source}"
            artifact = hashlib.sha256(json.dumps([target_tuple, baseline, python_base], sort_keys=True).encode()).hexdigest()
            row = {"target": target_tuple, "runtime": target.runtime, "baseline": baseline,
                   "change_id": change, "artifact_id": artifact}
            inputs = {"reviewed_target": target_tuple, "change_id": change, "artifact_id": artifact,
                      "python_base": python_base}
        # The paired jobs independently recheck main, full protected custody and schema.
        require(asdict(read_serving()) == baseline and github.main() == source and github.owner(),
                "release_authority_changed")
        if not github.clear():
            return outcome("held", reason="protected_lane_busy", source=source)
        if not apply:
            return outcome(f"ready_to_{phase}", source=source)
        row["phase"] = f"{phase}_intent"
        rows[source] = row
        journal.save(rows)
        # The single POST is deliberately outside retry/exception recovery.
        # A crash, timeout, or unexpected reply leaves a durable ambiguous intent.
        run_id = github.dispatch(workflow, inputs)
        require(identity(run_id), "dispatch_ack_unknown")
        row.update(phase=phase, **{f"{phase}_run": run_id})
        journal.save(rows)
        return outcome(f"{phase}_dispatched", source=source, run_id=run_id)
