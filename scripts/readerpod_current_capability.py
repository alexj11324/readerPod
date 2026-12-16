"""Exact predecessor and read-only guards for the GH-296/314 direct cut."""

import json
import re
import subprocess
import time
from copy import deepcopy
from datetime import datetime
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from zipfile import ZipFile

REPOSITORY = "alexj11324/readerpod"
WORKER = "2c0ea623-e931-4a86-b94f-f65a711f8d4f"
WORKER_SOURCE = "2f2681b7eb31eec81b2e1e23719e8c866e458699"
WORKER_INFRA = "a108d09ac239c9c5626c97c5a79e7be4639bd072"
DJANGO_SOURCE = "eab04f4c70e094b358ff047d99da47357fbd566c"
DJANGO_TREE = "c02545ba94c5f8c02a029ff11051c32b3a5a1bbb"
DJANGO_ARTIFACT = "29f0f4f779d94536da20790a01bf99e09ca54545416dd981cef0b4c5a795bfdd"
DJANGO_IMAGE = "sha256:07b1ccddace5782fba79246e8cf212f9f3abacbb40a6c3c3ae2a8a9c84087e25"
DJANGO_PRIOR_IMAGE = "sha256:bb4410c428935f7a75a78c0405f53c471f452cf78a4a34c3b1e0aefe6d8258e7"
LEAF = "sha256:283997a6e389345ea533405af4a1acc7daf131d959ff9cee8d507062fcf90e66"
APP_PATH = "/containers/applications/a03c8db2-aa89-47ab-939a-b02854a3196d"
ROLLOUT = "f7222426-2177-422f-826f-f4e965264499"
DJANGO_APP_REVISION = 137
TARGET_REVIEW = "ef1ebae2b66f2db4299b24c43ab325e1961c0e3d"
TARGET_BACKEND = "d5a9d7f0a3d39d4080069a86897486211fc81bfd"
TARGET_INFRA = "f13e1ce9a78045dc70fb119cf3380195348fe67f"
ARCHIVE_SHA = "1c0c46317fbd3bfd5930bc3d74a96e02293c658653e07c97be598bc49e7d762d"
PRIOR_ARTIFACT = 16950941559
W_RUN = 49694213087
W_JOB = 153075276022
D_RUN = 49691759413
RUN_STEP = "Activate the exact signed FT Worker without a Container or schema mutation"
CHECK_STEP = "Verify exact already-converged FT build, protected job, source and CI"
RUN_STEP_NUMBER = 7
SIGNED_AT = "2026-12-16T01:37:46.7622582Z"
PRIOR_NOT_BEFORE = datetime.fromisoformat(SIGNED_AT).timestamp() + 1920
QUARTER_HOUR = "*/15 * * * *"
LEGACY = "0 5 * * *"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def unique_json(raw):
    def pairs(items):
        result = dict(items)
        require(len(result) == len(items), "duplicate JSON property")
        return result

    return json.loads(raw, object_pairs_hook=pairs)


def check_config(previous, target):
    require(previous.get("triggers", {}).get("crons") == [QUARTER_HOUR, LEGACY],
            "unexpected stock schedules")
    reviewed = deepcopy(previous)
    reviewed["triggers"]["crons"] = [QUARTER_HOUR]
    require(target == reviewed, "out-of-scope Worker configuration change")
    target["triggers"]["crons"] = [QUARTER_HOUR, LEGACY]


def command(argv, maximum=1_000_000):
    result = subprocess.run(argv, capture_output=True, check=False, timeout=30)
    require(result.returncode == 0 and len(result.stdout) <= maximum, "protected evidence read failed")
    return result.stdout


def check_git(source):
    require(bool(re.fullmatch(r"[a-f0-9]{40}", source)), "invalid reviewed target commit")
    command(["git", "merge-base", "--is-ancestor", TARGET_REVIEW, source])
    command(["git", "diff", "--quiet", WORKER_SOURCE, source, "--", ":(glob)backend/**/migrations/**"])
    for pin, tree, expected in (
        (WORKER_SOURCE, "infra", WORKER_INFRA), (WORKER_SOURCE, "backend", DJANGO_TREE),
        (DJANGO_SOURCE, "backend", DJANGO_TREE),
        (source, "backend", TARGET_BACKEND), (source, "infra", TARGET_INFRA),
    ):
        require(command(["git", "rev-parse", f"{pin}:{tree}"]).decode().strip() == expected,
                "reviewed runtime tree mismatch")
    old = unique_json(command(["git", "show", f"{WORKER_SOURCE}:infra/wrangler.jsonc"]))
    new = unique_json(command(["git", "show", f"{source}:infra/wrangler.jsonc"]))
    check_config(old, new)


def check_run(row, *, run, source, workflow, path):
    require(row.get("id") == run and row.get("workflow_id") == workflow and row.get("run_attempt") == 1
            and row.get("event") == "workflow_dispatch" and row.get("head_branch") == "main"
            and row.get("head_sha") == source and row.get("path") == path
            and row.get("status") == "completed" and row.get("conclusion") == "success"
            and all(row.get(key, {}).get("full_name", "").lower() == REPOSITORY
                    for key in ("repository", "head_repository")), "protected run identity mismatch")


def check_receipt(log, step):
    # The raw step log keeps the provider timestamp but has no CLI-added job or
    # step columns. The API has already scoped the input to this exact job/step.
    require(step.get("name") == RUN_STEP and type(step.get("number")) is int
            and step["number"] == RUN_STEP_NUMBER and step.get("status") == "completed"
            and step.get("conclusion") == "success", "protected activation step identity mismatch")
    # GitHub's step envelope stores whole seconds, unlike individual log lines.
    start = datetime.fromisoformat(step["started_at"])
    end = datetime.fromisoformat(step["completed_at"])
    signed_second = datetime.fromisoformat(SIGNED_AT).replace(microsecond=0)
    require(start.tzinfo is not None and end.tzinfo is not None and start <= signed_second <= end,
            "protected receipt outside activation step window")
    expected = {"source": DJANGO_SOURCE, "worker": WORKER, "container_digest": DJANGO_IMAGE, "db": "postgresql"}
    matches = []
    for line in log.split("\n"):
        stamp, sep, payload = line.removesuffix("\r").partition(" ")
        if sep and stamp == SIGNED_AT:
            matches.append(unique_json(payload))
    require(matches == [expected], "missing or ambiguous protected Worker receipt")


def check_prior_manifest(raw, candidate):
    require(sha256(raw).hexdigest() == ARCHIVE_SHA, "protected prior archive digest mismatch")
    with ZipFile(BytesIO(raw)) as archive:
        require(archive.namelist() == ["manifest.json"] and archive.getinfo("manifest.json").file_size <= 4096,
                "unexpected protected prior archive contents")
        previous = unique_json(archive.read("manifest.json"))
    require(previous.get("source") == DJANGO_SOURCE and previous.get("artifact_id") == DJANGO_ARTIFACT
            and previous.get("change_id") == "readerpod-ft-302-20261216"
            and previous.get("from_digest") == DJANGO_PRIOR_IMAGE and previous.get("to_digest") == DJANGO_IMAGE
            and previous.get("migration_leaf_digest") == LEAF
            and previous.get("app_path") == APP_PATH, "prior Django manifest did not bind the current image")
    if candidate is not None:
        require(all(candidate.get(key) == previous.get(key) for key in ("account_id", "app_path", "worker_name"))
                and candidate.get("w0_source") == WORKER_SOURCE and candidate.get("original_worker") == WORKER
                and candidate.get("from_digest") == DJANGO_IMAGE and candidate.get("migration_leaf_digest") == LEAF,
                "candidate manifest does not match protected incumbent")


def github_proof(repository, candidate):
    require(repository.lower() == REPOSITORY, "unexpected GitHub repository")
    root = f"repos/{repository}/actions"

    def read(path):
        return unique_json(command(["gh", "api", f"{root}/{path}"]))

    check_run(read(f"runs/{W_RUN}"), run=W_RUN, source=WORKER_SOURCE, workflow=454612785,
              path=".github/workflows/resume-readerpod-worker.yml")
    jobs = read(f"runs/{W_RUN}/attempts/1/jobs")
    require(jobs.get("total_count") == len(jobs.get("jobs", [])), "incomplete predecessor job list")
    selected = [job for job in jobs["jobs"] if job.get("id") == W_JOB]
    require(len(selected) == 1, "exact protected Worker job missing")
    job = selected[0]
    steps = job.get("steps", [])
    activation = [step for step in steps if step.get("name") == RUN_STEP]
    require(job.get("run_id") == W_RUN and job.get("head_sha") == WORKER_SOURCE
            and job.get("name") == "ft-owned-forward" and job.get("status") == "completed"
            and job.get("conclusion") == "success" and len(activation) == 1
            and sum(step.get("name") == CHECK_STEP and step.get("status") == "completed"
                    and step.get("conclusion") == "success" for step in steps) == 1
            and activation[0].get("number") == RUN_STEP_NUMBER,
            "protected activation step identity mismatch")
    # Capture (never display) the official step plaintext; GitHub group markers
    # elsewhere in that stream contain terminal escapes. Do not parse gh run
    # view's version-dependent presentation, or fall back to another artifact.
    output = command([
        "gh", "api", "--allow-escape-sequences", "-H", "X-GitHub-Api-Version: 2026-03-10",
        f"{root}/jobs/{W_JOB}/steps/{RUN_STEP_NUMBER}/logs",
    ], 32_768)
    check_receipt(output.decode(), activation[0])
    check_run(read(f"runs/{D_RUN}"), run=D_RUN, source=DJANGO_SOURCE, workflow=454588240,
              path=".github/workflows/build-readerpod-release.yml")
    artifact = read(f"artifacts/{PRIOR_ARTIFACT}")
    require(artifact.get("id") == PRIOR_ARTIFACT and artifact.get("expired") is False
            and artifact.get("name") == "readerpod-paired-release-manifest"
            and artifact.get("digest") == "sha256:" + ARCHIVE_SHA
            and artifact.get("workflow_run", {}).get("id") == D_RUN
            and artifact.get("workflow_run", {}).get("head_sha") == DJANGO_SOURCE,
            "unverified prior Django artifact identity")
    check_prior_manifest(command(["gh", "api", f"{root}/artifacts/{PRIOR_ARTIFACT}/zip"], 8192), candidate)
    require(time.time() >= PRIOR_NOT_BEFORE, "prior isolated signer may still be active")


def schedules_unchanged(gate):
    payload = gate.cf("GET", f"/workers/scripts/{gate.WORKER}/schedules")
    rows = payload if isinstance(payload, list) else payload.get("schedules", [])
    require(isinstance(rows, list) and sorted(row.get("cron", "") for row in rows) == [QUARTER_HOUR, LEGACY],
            "live schedules are not the unchanged current-capability baseline")


def binding_inventory(gate, version):
    require(bool(gate.gate.VERSION.fullmatch(version)), "unverified Worker version identity")
    state = gate.cf("GET", f"/workers/scripts/{gate.WORKER}/versions/{version}")
    rows = state.get("resources", {}).get("bindings")
    require(state.get("id") == version and isinstance(rows, list) and rows,
            "missing exact rendered Worker binding inventory")
    kinds = {
        "ai": (), "plain_text": (), "secret_text": (), "version_metadata": (),
        "durable_object_namespace": ("class_name", "namespace_id", "script_name", "environment"),
        "queue": ("queue_name",), "r2_bucket": ("bucket_name", "jurisdiction"),
        "workflow": ("workflow_name", "class_name", "script_name"),
        "send_email": ("destination_address", "allowed_destination_addresses", "allowed_sender_addresses"),
    }
    minimum_target = {
        "durable_object_namespace": ("class_name", "namespace_id"), "queue": ("queue_name",),
        "r2_bucket": ("bucket_name",), "workflow": ("class_name",),
    }
    result = {}
    for row in rows:
        name, kind = row.get("name"), row.get("type")
        require(isinstance(name, str) and name and name not in result and kind in kinds
                and all(isinstance(row.get(key), str) and row[key] for key in minimum_target.get(kind, ())),
                "unverified rendered Worker binding")
        # Secret and plaintext values never enter the comparison or output.
        result[name] = (kind, {key: row[key] for key in kinds[kind] if key in row})
    return result


class RolloutOwnershipError(RuntimeError):
    """The existing production app/Worker no longer witnesses our exact operation."""


def owned_completed_rollout(gate, app_path, rollout_id, worker, from_digest, to_digest, change, *,
                            expected_revision=None):
    # Read this immutable receipt first. The last read before a write must still
    # observe the exact current app revision and selected Worker, not just the OCI.
    if not gate.gate.VERSION.fullmatch(rollout_id):
        raise RolloutOwnershipError("invalid owned rollout identity")
    receipt = gate.cf("GET", f"{app_path}/rollouts/{rollout_id}")
    path, app, deployment = gate.authority(gate.cf)
    revision = app.get("version")
    if not (
        path == app_path and type(revision) is int and revision > 0
        and type(receipt.get("target_version")) is int and revision == receipt["target_version"]
        and (expected_revision is None or revision == expected_revision)
        and app.get("active_rollout_id") is None
        and deployment["versions"] == [{"version_id": worker, "percentage": 100}]
        and receipt.get("id") == rollout_id and receipt.get("status") == "completed"
        and receipt.get("description") == f"ReaderPod protected django-first {change}"
        and receipt.get("current_configuration", {}).get("image") == gate.IMAGE_PREFIX + from_digest
        and receipt.get("target_configuration", {}).get("image") == gate.IMAGE_PREFIX + to_digest
        and app["configuration"]["image"] == gate.IMAGE_PREFIX + to_digest
    ):
        raise RolloutOwnershipError("exact completed Django rollout is not owned")
    return revision, app, deployment


def actual_incumbent(gate):
    revision, app, deployment = owned_completed_rollout(
        gate, APP_PATH, ROLLOUT, WORKER, DJANGO_PRIOR_IMAGE, DJANGO_IMAGE, "readerpod-ft-302-20261216",
        expected_revision=DJANGO_APP_REVISION,
    )
    fleet = gate.gate.normalize(gate.A, gate.WORKER, deployment, app, gate.cf("GET", f"{APP_PATH}/instances-v2"))
    container = fleet["container"]
    require(container["rollout_complete"] and container["active_image_digests"] == [DJANGO_IMAGE]
            and container["running_instance_count"] >= 1, "current Worker/Django ownership is not proven")
    schedules_unchanged(gate)
    return revision


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("--repository", required=True)
    parser.add_argument("--source", required=True)
    parser.add_argument("--manifest", type=Path)
    args = parser.parse_args()
    check_git(args.source)
    github_proof(args.repository, unique_json(args.manifest.read_bytes()) if args.manifest else None)
