"""Read-only admission for the held native ReaderPod main release."""
import json
import os
import re
import subprocess
from pathlib import Path

REPO = "alexj11324/readerpod"
REPOSITORY_ID = 1486452289
MERGIFY_ACTOR = 37929162
MAIN = "refs/heads/main"
WORKFLOW = ".github/workflows/readerpod-main-release.yml"
WORKFLOW_NAME = WORKFLOW.rsplit("/", 1)[-1]
ROUTINE = frozenset({
    "backend/apps/discovery/editorial_subtopics.json",
    "backend/apps/discovery/editorial_taxonomy.py",
    "backend/apps/discovery/slugs.py",
    "infra/workers/dom-parser-shim.ts",
})
SHA = re.compile(r"[0-9a-f]{40}")
DIFF_ENTRY = re.compile(rb":([0-7]{6}) ([0-7]{6}) [0-9a-f]+ [0-9a-f]+ ([A-Z])")


class Hold(RuntimeError):
    """No production side effect is permitted on an unproven release."""


def require(condition, reason):
    if not condition:
        raise Hold(reason)


def sha(value):
    return isinstance(value, str) and SHA.fullmatch(value) is not None and value != "0" * 40


def numeric(value):
    return type(value) is int and value > 0


def exact_repository(row):
    return (isinstance(row, dict) and row.get("id") == REPOSITORY_ID
            and str(row.get("full_name", "")).lower() == REPO)


def exact_actor(row):
    return isinstance(row, dict) and row.get("id") == MERGIFY_ACTOR and row.get("type") == "Bot"


def event_source(event, env, checkout):
    source, before = event.get("after"), event.get("before")
    require(
        env.get("GITHUB_EVENT_NAME") == "push" and env.get("GITHUB_REF") == MAIN
        and str(env.get("GITHUB_REPOSITORY", "")).lower() == REPO
        and env.get("GITHUB_REPOSITORY_ID") == str(REPOSITORY_ID)
        and str(env.get("GITHUB_WORKFLOW_REF", "")).lower() == f"{REPO}/{WORKFLOW}@{MAIN}"
        and env.get("GITHUB_RUN_ATTEMPT") == "1" and env.get("GITHUB_ACTOR_ID") == str(MERGIFY_ACTOR)
        and exact_repository(event.get("repository"))
        and exact_actor(event.get("sender")) and event.get("ref") == MAIN
        and all(event.get(k) is False for k in ("forced", "created", "deleted"))
        and sha(source) and sha(before) and before != source
        and env.get("GITHUB_WORKFLOW_SHA") == env.get("GITHUB_SHA") == checkout == source,
        "untrusted_main_push",
    )
    return before, source


def current_main(ref, source):
    obj = ref.get("object", {})
    return ref.get("ref") == MAIN and obj.get("type") == "commit" and obj.get("sha") == source


def valid_run(row, source, workflow_id, run_id, *, status):
    return (
        numeric(workflow_id) and numeric(run_id)
        and row.get("id") == run_id and row.get("workflow_id") == workflow_id
        and row.get("path") == WORKFLOW and row.get("head_branch") == "main"
        and row.get("event") == "push" and row.get("run_attempt") == 1
        and row.get("head_sha") == source and row.get("status") == status
        and exact_repository(row.get("repository")) and exact_repository(row.get("head_repository"))
        and exact_actor(row.get("actor")) and exact_actor(row.get("triggering_actor"))
    )


def unique_attempt(index, source, workflow_id, run_id):
    rows = index.get("workflow_runs")
    return (isinstance(rows, list) and index.get("total_count") == len(rows) == 1
            and valid_run(rows[0], source, workflow_id, run_id, status="in_progress"))


def linked_merged_pull(pulls, source, pull):
    matches = [row for row in pulls if row.get("merged_at") and row.get("merge_commit_sha") == source
               and row.get("base", {}).get("ref") == "main"
               and exact_repository(row.get("base", {}).get("repo"))]
    return (
        len(matches) == 1 and numeric(matches[0].get("number"))
        and pull.get("number") == matches[0]["number"] and pull.get("merged") is True
        and pull.get("merge_commit_sha") == source and pull.get("merged_at") == matches[0]["merged_at"]
        and exact_actor(pull.get("merged_by")) and pull.get("base", {}).get("ref") == "main"
        and exact_repository(pull.get("base", {}).get("repo"))
    )


def classify_diff(raw):
    """Classify bytes from a prevalidated cumulative Git diff, never a hosted path glob."""
    if not raw:
        return "unchanged"
    parts = raw.split(b"\0")
    require(parts[-1] == b"" and len(parts) % 2 == 1, "unverified_git_diff")
    routine = False
    for meta, path_data in zip(parts[0:-1:2], parts[1:-1:2]):
        entry = DIFF_ENTRY.fullmatch(meta)
        path = path_data.decode("utf-8")
        require(entry and all(p not in ("", ".", "..") for p in path.split("/")), "unverified_git_diff")
        if path in ROUTINE and entry.groups() == (b"100644", b"100644", b"M"):
            routine = True
        elif path in ROUTINE:
            return "manual_scope"
        elif path.startswith(("ios/", "docs/", "specs/", ".github/ISSUE_TEMPLATE/")) or path == "README.md":
            continue
        else:
            return "manual_scope"
    return "routine" if routine else "unchanged"


RELEASE_CONTROLS = (
    ".github", ".mergify.yml", ".dockerignore", "scripts",
    "infra/containers", "infra/wrangler.jsonc", "infra/package.json", "infra/package-lock.json",
    "backend/pyproject.toml", "backend/uv.lock",
)


def cumulative_scope(git, served, source, approved_controls):
    """Plan only after the original provider/receipt resolver supplied the exact serving SHA.

    A merge tip or passed CI job is not a serving proof. Release control changes
    are checked against the separately approved control tree, not the change
    under evaluation. Only the proven code path may call this at activation.
    """
    require(sha(served) and sha(source) and sha(approved_controls), "verified_serving_or_controls_missing")
    git(["merge-base", "--is-ancestor", served, source])
    git(["merge-base", "--is-ancestor", approved_controls, source])
    if git(["diff", "--name-only", "-z", approved_controls, source, "--", *RELEASE_CONTROLS]):
        return "manual_controls"
    # Only cumulative runtime leaves, not this push's diff, can publish.
    raw = git(["diff", "--raw", "--no-renames", "-z", served, source, "--", "backend", "infra"])
    return classify_diff(raw)


def inspect(event, env, git, api):
    """Prove GitHub event identity. The push delta is diagnostic, not serving custody."""
    before, source = event_source(event, env, git(["rev-parse", "HEAD"]).decode().strip())
    require(current_main(api("git/ref/heads/main"), source), "superseded")
    metadata = api(f"actions/workflows/{WORKFLOW_NAME}")
    run_id = env.get("GITHUB_RUN_ID", "")
    require(re.fullmatch(r"[1-9][0-9]{0,19}", run_id) is not None
            and metadata.get("path") == WORKFLOW and numeric(metadata.get("id"))
            and metadata.get("state") == "active", "unverified_workflow_identity")
    run_id = int(run_id)
    workflow_id = metadata["id"]
    require(valid_run(api(f"actions/runs/{run_id}"), source, workflow_id, run_id, status="in_progress"),
            "unverified_run_identity")
    require(unique_attempt(api(f"actions/workflows/{workflow_id}/runs?head_sha={source}&per_page=100"),
                           source, workflow_id, run_id), "duplicate_or_unknown_attempt")
    git(["merge-base", "--is-ancestor", before, source])
    commits = git(["rev-list", "--first-parent", f"{before}..{source}"]).decode().splitlines()
    require(bool(commits) and commits[0] == source and all(sha(commit) for commit in commits),
            "unverified_push_range")
    for commit in commits:
        pulls = api(f"commits/{commit}/pulls?per_page=100")
        require(isinstance(pulls, list) and len(pulls) < 100, "ambiguous_pull_metadata")
        candidates = [row for row in pulls if row.get("merged_at") and row.get("merge_commit_sha") == commit]
        require(len(candidates) == 1 and numeric(candidates[0].get("number")), "unverified_protected_merge")
        require(linked_merged_pull(pulls, commit, api(f"pulls/{candidates[0]['number']}")),
                "unverified_protected_merge")
    delta = git(["diff", "--raw", "--no-renames", "-z", before, source])
    require(current_main(api("git/ref/heads/main"), source), "superseded")
    return {"status": "shadow", "source": source, "push_scope": classify_diff(delta),
            "reason": "live_custody_and_release_authority_required", "release_writes": False}


def command(argv):
    result = subprocess.run(argv, check=False, stdin=subprocess.DEVNULL, capture_output=True, timeout=25,
                            env={**os.environ, "GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0"})
    require(result.returncode == 0 and len(result.stdout) <= 2 * 1024 * 1024, "read_unavailable")
    return result.stdout


def main():
    try:
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes())
        result = inspect(
            event, os.environ, lambda args: command(["git", *args]),
            lambda path: json.loads(command(["gh", "api", f"repos/{REPO}/{path}"])),
        )
    except Hold as exc:
        result = {"status": "held", "reason": str(exc), "release_writes": False}
    except (OSError, ValueError, KeyError, AttributeError, subprocess.TimeoutExpired):
        result = {"status": "held", "reason": "read_unavailable", "release_writes": False}
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
