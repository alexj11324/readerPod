"""Read-only witness matching for successive protected ReaderPod releases."""

import json
import re
from dataclasses import dataclass, replace
from datetime import UTC, datetime
from hashlib import sha256
from importlib.util import module_from_spec, spec_from_file_location
from io import BytesIO
from pathlib import Path
from zipfile import ZipFile


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def unique_json(raw):
    def pairs(items):
        row = dict(items)
        require(len(row) == len(items), "duplicate JSON property")
        return row

    return json.loads(raw, object_pairs_hook=pairs)

UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
SOURCE = re.compile(r"[0-9a-f]{40}")
SHA = re.compile(r"[0-9a-f]{64}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
CHANGE = re.compile(r"[A-Za-z0-9._-]{8,56}")
DIRECT = "Direct prelaunch replacement, no bridge and no migration authority"
BRIDGE = "Activate Worker bridge, roll Django, and activate exact paired Worker"
CHECK = "Validate predecessor custody and install locked isolated dependencies"
PRODUCER = "Build once, privately push and bind actual immutable manifest digest"
PAIRED_PATH = ".github/workflows/deploy-readerpod-paired-protected.yml"
BUILD_PATH = ".github/workflows/build-readerpod-release.yml"
REPOSITORY = "alexj11324/readerpod"


def exact(pattern, value):
    return isinstance(value, str) and bool(pattern.fullmatch(value))


def instant(value):
    require(isinstance(value, str), "missing provider timestamp")
    stamp = datetime.fromisoformat(value)
    require(stamp.tzinfo is not None, "unsupported timezone-less provider timestamp")
    return stamp


def one(rows, reason):
    require(len(rows) == 1, reason)
    return rows[0]


@dataclass(frozen=True)
class Serving:
    worker: str
    deployment: str
    deployed_at: datetime
    source: str
    artifact: str
    signer_expiry: int
    image: str
    previous_image: str
    revision: int
    rollout: str
    change: str
    rollback_run: int | None = None


def serving_authority(app, deployment, version, rollouts, image_prefix):
    traffic = one(deployment["versions"], "mixed current Worker")
    worker = traffic.get("version_id")
    require(exact(UUID, worker) and traffic.get("percentage") == 100
            and exact(UUID, deployment.get("id")) and version.get("id") == worker,
            "current Worker identity mismatch")
    names = (
        "RELEASE_PAIR_MODE", "RELEASE_VERIFY_PHASE", "RELEASE_VERIFY_DJANGO_SOURCE",
        "RELEASE_EXPECTED_DJANGO_ARTIFACT", "RELEASE_VERIFY_EXPIRES_AT",
    )
    values = {
        name: one([row for row in version.get("resources", {}).get("bindings", []) if row.get("name") == name],
                  "missing or ambiguous protected Worker binding")
        for name in names
    }
    require(all(row.get("type") == "plain_text" for row in values.values()),
            "unexpected Worker witness binding type")
    mode, phase, source, artifact, expiry = [values[name].get("text") for name in names]
    require(mode == "artifact-v1" and phase == "W-D" and exact(SOURCE, source) and exact(SHA, artifact)
            and isinstance(expiry, str) and bool(re.fullmatch(r"[1-9][0-9]{9}", expiry)),
            "Worker does not carry a paired release witness")
    revision = app.get("version")
    image = app.get("configuration", {}).get("image")
    require(type(revision) is int and revision > 0 and app.get("active_rollout_id") is None
            and app.get("scheduling_policy") == "default"
            and isinstance(image, str) and image.startswith(image_prefix)
            and exact(DIGEST, image.removeprefix(image_prefix)),
            "incomplete current Django scheduler position")
    rollout = one([row for row in rollouts if row.get("target_version") == revision],
                  "missing or ambiguous current scheduler receipt")
    description = rollout.get("description", "")
    change, rollback_run, prior = rollout_operation(rollout, image, image_prefix)
    require(bool(description), "missing protected rollout descriptor")
    return Serving(worker, deployment["id"], instant(deployment.get("created_on")), source, artifact, int(expiry),
                   image.removeprefix(image_prefix), prior, revision, rollout["id"], change, rollback_run)


def rollout_operation(rollout, image, image_prefix, *, historical=False):
    description = rollout.get("description")
    shape = re.fullmatch(r"ReaderPod protected (django-first|rollback-django) ([A-Za-z0-9._-]{8,56})"
                         r"(?: run:([1-9][0-9]{0,19}))?", description or "")
    old_image = rollout.get("current_configuration", {}).get("image")
    statuses = {"completed", "replaced"} if historical else {"completed"}
    require(rollout.get("status") in statuses and exact(UUID, rollout.get("id")) and shape is not None
            and (shape[1] == "rollback-django") == (shape[3] is not None)
            and type(rollout.get("target_version")) is int
            and rollout.get("target_configuration", {}).get("image") == image
            and isinstance(old_image, str) and old_image.startswith(image_prefix)
            and exact(DIGEST, old_image.removeprefix(image_prefix)) and old_image != image,
            "current Django operation is not a completed protected transition")
    return shape[2], int(shape[3]) if shape[3] is not None else None, old_image.removeprefix(image_prefix)


def operation_description(live):
    if live.rollback_run is not None:
        return f"ReaderPod protected rollback-django {live.change} run:{live.rollback_run}"
    return f"ReaderPod protected django-first {live.change}"


def run_matches(run, source, workflow, path, *, outcome="success"):
    repo = run.get("repository", {})
    head = run.get("head_repository", {})
    owner = repo.get("owner", {}).get("id")
    return (
        type(run.get("id")) is int and run["id"] > 0 and run.get("workflow_id") == workflow
        and run.get("run_attempt") == 1 and run.get("event") == "workflow_dispatch"
        and run.get("head_branch") == "main" and run.get("head_sha") == source and run.get("path") == path
        and run.get("status") == "completed" and run.get("conclusion") == outcome
        and repo.get("full_name", "").lower() == head.get("full_name", "").lower() == REPOSITORY
        and type(repo.get("id")) is int and repo["id"] > 0 and repo["id"] == head.get("id")
        and type(owner) is int and owner > 0 and owner == run.get("actor", {}).get("id")
        == run.get("triggering_actor", {}).get("id")
    )


def successful_step(job, name, *, outcome="success"):
    step = one([row for row in job.get("steps", []) if row.get("name") == name],
               "missing or ambiguous protected step")
    require(step.get("status") == "completed" and step.get("conclusion") == outcome
            and type(step.get("number")) is int and step["number"] > 0, "unverified protected step")
    return step


def paired_step(run, job, source, *, outcome="success"):
    require(run_matches(run, source, 454588242, PAIRED_PATH, outcome=outcome)
            and job.get("run_id") == run["id"] and job.get("head_sha") == source
            and job.get("name") == "paired" and job.get("status") == "completed"
            and job.get("conclusion") == outcome, "unverified previous paired release job")
    require(one([s for s in job.get("steps", []) if s.get("name") == BRIDGE],
                "unverified previous direct release").get("conclusion") == "skipped",
            "previous release was not a direct current-capability cut")
    successful_step(job, CHECK)
    return successful_step(job, DIRECT, outcome=outcome)


def signed_receipt(raw, step, live, now):
    start = instant(step.get("started_at"))
    end = instant(step.get("completed_at"))
    require(start <= live.deployed_at.replace(microsecond=0) <= end <= now
            and live.signer_expiry + 30 <= now.timestamp(),
            "previous signed issuer may still be active")
    expected = {"source": live.source, "worker": live.worker, "container_digest": live.image, "db": "postgresql"}
    typed = []
    for line in raw.split("\n"):
        stamp, sep, value = line.removesuffix("\r").partition(" ")
        if not sep or not value.startswith("{"):
            continue
        row = unique_json(value)
        if not isinstance(row, dict) or set(row) != set(expected):
            continue
        issued_at = instant(stamp)
        require(start <= issued_at.replace(microsecond=0) <= end
                and issued_at.timestamp() <= live.signer_expiry,
                "signed outcome outside issued step and signer window")
        typed.append(row)
    require(typed == [expected], "missing, mixed or ambiguous prior signed serving receipt")


def decode_archive(raw, meta, run, source, *, name="readerpod-paired-release-manifest"):
    workflow = meta.get("workflow_run", {})
    require(meta.get("name") == name and meta.get("expired") is False
            and workflow.get("id") == run["id"] and workflow.get("head_branch") == "main"
            and workflow.get("head_sha") == source and len(raw) <= 16_384
            and meta.get("digest") == "sha256:" + sha256(raw).hexdigest(), "missing or altered producer archive")
    with ZipFile(BytesIO(raw)) as archive:
        require(archive.namelist() == ["manifest.json"]
                and archive.getinfo("manifest.json").file_size <= 4096, "invalid immutable producer archive")
        manifest = unique_json(archive.read("manifest.json"))
    require(isinstance(manifest, dict), "invalid producer manifest")
    return manifest


def verify_producer_job(run, job, source):
    require(run_matches(run, source, 454588240, BUILD_PATH)
            and job.get("run_id") == run["id"] and job.get("name") == "build"
            and job.get("head_sha") == source and job.get("status") == "completed"
            and job.get("conclusion") == "success", "unverified image producer")
    successful_step(job, PRODUCER)


def producer_artifacts(read, run):
    return [row for row in complete_list(unique_json(read(f"actions/runs/{run['id']}/artifacts")), "artifacts")
            if row.get("name") == "readerpod-paired-release-manifest"]


def read_producer_archive(read, row, run, source):
    require(type(row.get("id")) is int and row["id"] > 0, "invalid producer archive identity")
    metadata = unique_json(read(f"actions/artifacts/{row['id']}"))
    require(metadata.get("id") == row["id"] and metadata.get("name") == row["name"]
            and metadata.get("digest") == row.get("digest") and metadata.get("expired") is False,
            "producer archive index or retention drift")
    raw = read(f"actions/artifacts/{row['id']}/zip", raw=True)
    return decode_archive(raw, metadata, run, source)


def read_candidate_manifest(read, source, run_id, change):
    require(exact(SOURCE, source) and exact(CHANGE, change)
            and isinstance(run_id, str) and bool(re.fullmatch(r"[1-9][0-9]{0,19}", run_id)),
            "invalid protected candidate reference")
    run = unique_json(read(f"actions/runs/{run_id}"))
    require(run.get("id") == int(run_id) and run_matches(run, source, 454588240, BUILD_PATH),
            "unverified candidate build identity")
    verify_producer_job(run, workflow_job(read, run, "build"), source)
    artifact = one(producer_artifacts(read, run), "missing or ambiguous candidate producer manifest")
    manifest = read_producer_archive(read, artifact, run, source)
    require(manifest.get("source") == source and manifest.get("change_id") == change
            and exact(SHA, manifest.get("artifact_id")), "unauthorized candidate artifact")
    return manifest


NATIVE_JOB = "Release protected main"
NATIVE_UPLOAD = "Save immutable native release manifest"


def native_identity(target):
    require(isinstance(target, str), "invalid native target")
    fields = target.split(":")
    require(len(fields) == 3 and all(exact(SOURCE, value) for value in fields), "invalid native target")
    source, backend, infra = fields
    runtime_key = sha256(f"{backend}:{infra}".encode()).hexdigest()
    artifact = sha256(f"readerpod-main-release-v1:{source}".encode()).hexdigest()
    return source, f"readerpod-main-{source}", artifact, f"readerpod-main-manifest-{runtime_key}"


def native_job(read, source, run_id, status):
    from readerpod_release_event import WORKFLOW, WORKFLOW_NAME, valid_run

    workflow = unique_json(read(f"actions/workflows/{WORKFLOW_NAME}"))
    run = unique_json(read(f"actions/runs/{run_id}"))
    workflow_id = workflow.get("id")
    require(workflow.get("path") == WORKFLOW and (status == "completed" or workflow.get("state") == "active")
            and valid_run(run, source, workflow_id, run_id, status=status), "unverified native workflow")
    job = workflow_job(read, run, NATIVE_JOB)
    require(job.get("head_sha") == source and job.get("run_id") == run_id and job.get("status") == status,
            "unverified native release job")
    return workflow_id, run, job


def native_upload_steps(job, now):
    build, uploaded = (successful_step(job, step) for step in (PRODUCER, NATIVE_UPLOAD))
    start, end = instant(uploaded.get("started_at")), instant(uploaded.get("completed_at"))
    require(build["number"] < uploaded["number"]
            and instant(build.get("completed_at")) <= start <= end <= now, "native upload was not after its producer")
    return uploaded, start, end


def require_retained_native_intents_clear(read, source, name, workflow_id, run_id, archive_id=None):
    """Veto prior retained intents; an empty index is not proof of historical emptiness.

    The future single publisher must also reconcile retained official run records
    and preserve the manual/automatic exclusivity before any mutation.
    """
    from readerpod_release_event import REPOSITORY_ID, valid_run

    prior = complete_list(unique_json(read(f"actions/artifacts?name={name}&per_page=100")), "artifacts")
    own = []
    for row in prior:
        origin = row.get("workflow_run", {})
        prior_source, prior_id = origin.get("head_sha"), origin.get("id")
        require(row.get("name") == name and row.get("expired") is False
                and origin.get("repository_id") == origin.get("head_repository_id") == REPOSITORY_ID
                and origin.get("head_branch") == "main" and exact(SOURCE, prior_source)
                and type(prior_id) is int and prior_id > 0 and type(row.get("id")) is int and row["id"] > 0,
                "unverified native release intent index")
        if prior_id == run_id:
            require(prior_source == source, "native intent does not bind current source")
            own.append(row["id"])
            continue
        earlier = unique_json(read(f"actions/runs/{prior_id}"))
        require(valid_run(earlier, prior_source, workflow_id, prior_id, status="completed"),
                "another same-runtime release is active or unknown")
        previous_job = workflow_job(read, earlier, NATIVE_JOB)
        require(previous_job.get("head_sha") == prior_source and previous_job.get("run_id") == prior_id
                and previous_job.get("status") == "completed", "unverified previous native release job")
        successful_step(previous_job, DIRECT, outcome="skipped")
    require(own == ([] if archive_id is None else [archive_id]), "duplicate or missing current native intent")
    existing_manual = unique_json(read(f"actions/workflows/454588242/runs?head_sha={source}&per_page=100"))
    require(not complete_list(existing_manual, "workflow_runs"), "separate protected deploy attempt already exists")


def read_native_manifest(read, target, run_id, archive_id, upload_sha, producer_image, witness, now):
    """Verify a trusted upload-action output in the current held native job.

    This does not obtain incumbent custody, authorize a workflow or perform a
    deployment. A future protected caller must resolve the real incumbent first.
    """
    from readerpod_release_event import REPOSITORY_ID, unique_attempt

    source, change, artifact, name = native_identity(target)
    require(isinstance(witness, Custody) and witness.live.source != source
            and type(run_id) is int and run_id > 0 and type(archive_id) is int and archive_id > 0
            and exact(SHA, upload_sha) and exact(DIGEST, producer_image),
            "missing native producer or incumbent authority")
    require_current_main(read, source)
    workflow_id, run, job = native_job(read, source, run_id, "in_progress")
    index = unique_json(read(f"actions/workflows/{workflow_id}/runs?head_sha={source}&per_page=100"))
    require(unique_attempt(index, source, workflow_id, run_id), "duplicate or ambiguous native release run")
    _, start, end = native_upload_steps(job, now)
    listed = unique_json(read(f"actions/runs/{run_id}/artifacts?name={name}&per_page=100"))
    row = one(complete_list(listed, "artifacts"), "missing or ambiguous native archive")
    meta = unique_json(read(f"actions/artifacts/{archive_id}"))
    ownership = meta.get("workflow_run", {})
    require(row.get("id") == meta.get("id") == archive_id and row.get("name") == name
            and row.get("digest") == meta.get("digest") == "sha256:" + upload_sha
            and start <= instant(meta.get("created_at")) <= end
            and ownership.get("repository_id") == ownership.get("head_repository_id") == REPOSITORY_ID,
            "native archive does not bind the immutable producer upload")
    manifest = decode_archive(read(f"actions/artifacts/{archive_id}/zip", raw=True), meta, run, source, name=name)
    require(manifest.get("source") == source and manifest.get("change_id") == change
            and manifest.get("artifact_id") == artifact and manifest.get("reviewed_target") == target
            and manifest.get("to_digest") == producer_image,
            "native manifest source or runtime does not match the reviewed target")
    require_candidate(manifest, witness)
    require_retained_native_intents_clear(read, source, name, workflow_id, run_id, archive_id)
    require_current_main(read, source)
    return manifest


def native_terminal_step(read, source, run_id, now, *, outcome="success"):
    """Authenticate the same-run direct step without changing receipt semantics."""
    require(exact(SOURCE, source) and type(run_id) is int and run_id > 0
            and outcome in ("success", "failure"), "invalid native terminal target")
    _, run, job = native_job(read, source, run_id, "completed")
    require(run.get("conclusion") == job.get("conclusion") == outcome, "native release outcome mismatch")
    uploaded, _, upload_end = native_upload_steps(job, now)
    direct = successful_step(job, DIRECT, outcome=outcome)
    require(uploaded["number"] < direct["number"]
            and upload_end <= instant(direct.get("started_at")) <= instant(direct.get("completed_at")) <= now,
            "native protected cut was not preceded by immutable upload")
    return run, job, uploaded, direct


def verify_native_incumbent_manifest(read, target, run_id, live, app_path, account, worker_name, now):
    """Validate future native history with the existing signed pair claim.

    The current resolver is not rewired by this held seam. This does not prove
    a successful ordinary user read or make a new rollback receipt.
    """
    from readerpod_release_event import REPOSITORY_ID

    source, change, artifact, name = native_identity(target)
    require(live.source == source and live.change == change and live.artifact == artifact,
            "live pair is not the exact native target")
    run, job, uploaded, direct = native_terminal_step(read, source, run_id, now)
    logs = f"actions/jobs/{job['id']}/steps"
    signed_receipt(read(f"{logs}/{direct['number']}/logs", raw=True).decode(), direct, live, now)

    # actions/upload-artifact@v6 logs the assigned artifact ID inside the
    # authoritative producer upload step; no cross-job/current-name fallback.
    upload_log = re.compile(rf"Artifact {re.escape(name)} has been successfully uploaded! "
                            r"Final size is ([1-9][0-9]*) bytes\. Artifact ID is ([1-9][0-9]*)")
    ids = []
    for line in read(f"{logs}/{uploaded['number']}/logs", raw=True).decode().splitlines():
        stamp, sep, message = line.partition(" ")
        match = upload_log.fullmatch(message) if sep else None
        if match:
            size, artifact_id = (int(value) for value in match.groups())
            require(instant(uploaded["started_at"]) <= instant(stamp).replace(microsecond=0)
                    <= instant(uploaded["completed_at"]) and size <= 16_384,
                    "native artifact claim outside its producer upload")
            ids.append((artifact_id, size))
    archive_id, expected_size = one(ids, "missing or ambiguous native artifact ID from producer step")
    meta = unique_json(read(f"actions/artifacts/{archive_id}"))
    ownership = meta.get("workflow_run", {})
    require(meta.get("id") == archive_id and meta.get("size_in_bytes") == expected_size
            and ownership.get("repository_id") == ownership.get("head_repository_id") == REPOSITORY_ID
            and instant(uploaded["started_at"]) <= instant(meta.get("created_at")) <= instant(uploaded["completed_at"]),
            "native artifact archive does not bind producer job")
    raw = read(f"actions/artifacts/{archive_id}/zip", raw=True)
    manifest = decode_archive(raw, meta, run, source, name=name)
    require(len(raw) == expected_size and manifest.get("reviewed_target") == target,
            "native artifact does not match committed trees")
    check_producer_pair(manifest, live, app_path, account, worker_name)
    return archive_id, manifest


def check_producer_pair(manifest, live, app_path, account, worker_name):
    expected = {"source": live.source, "artifact_id": live.artifact, "change_id": live.change,
                "from_digest": live.previous_image, "to_digest": live.image,
                "app_path": app_path, "account_id": account, "worker_name": worker_name}
    require(all(manifest.get(key) == value for key, value in expected.items())
            and exact(DIGEST, manifest.get("migration_leaf_digest")), "prior artifact does not bind live pair")
    return manifest


def producer_manifest(manifest, run, job, live, app_path, account, worker_name):
    verify_producer_job(run, job, live.source)
    return check_producer_pair(manifest, live, app_path, account, worker_name)


@dataclass(frozen=True)
class Custody:
    live: Serving
    anchor: Serving
    build_run: int
    deployment_run: int
    archive: int
    manifest: dict


def complete_list(payload, name):
    rows = payload.get(name, [])
    require(isinstance(rows, list) and payload.get("total_count") == len(rows) <= 100,
            "unverified or incomplete protected evidence listing")
    return rows


def workflow_job(read, run, name):
    seq = complete_list(unique_json(read(f"actions/runs/{run['id']}/attempts/1/jobs?per_page=100")), "jobs")
    job = one([job for job in seq if job.get("name") == name], "missing or ambiguous protected job")
    require(type(job.get("id")) is int and job["id"] > 0, "invalid protected job identity")
    return job


def rollback_state(live, app_path):
    return {"worker": live.worker, "deployment": live.deployment, "rollout": live.rollout,
            "revision": live.revision, "source": live.source, "artifact": live.artifact,
            "image": live.image, "app_path": app_path, "change": live.change}


def rollback_receipt(anchor, restored, app_path, run):
    return {"event": "readerpod_verified_rollback_v1", "run": int(run),
            "restored": rollback_state(restored, app_path),
            "origin": {"run": anchor.deployment_run, "deployed_at": anchor.anchor.deployed_at.isoformat(),
                       "rollout": anchor.anchor.rollout}}


def read_rollback_anchor(read, gate, live, app_path, now):
    run = unique_json(read(f"actions/runs/{live.rollback_run}"))
    source = run.get("head_sha")
    require(run.get("id") == live.rollback_run and exact(SOURCE, source) and source != live.source,
            "unverified rollback run identity")
    if live.change == f"readerpod-main-{source}":
        _, job, _, step = native_terminal_step(read, source, run["id"], now, outcome="failure")
    else:
        job = workflow_job(read, run, "paired")
        step = paired_step(run, job, source, outcome="failure")
    start, end = instant(step["started_at"]), instant(step["completed_at"])
    require(start <= end <= now, "invalid rollback step times")
    rows = []
    for line in read(f"actions/jobs/{job['id']}/steps/{step['number']}/logs", raw=True).decode().splitlines():
        ts, sep, value = line.partition(" ")
        if not sep or not value.startswith("{"):
            continue
        entry = unique_json(value)
        if isinstance(entry, dict) and entry.get("event") == "readerpod_verified_rollback_v1":
            require(start <= instant(ts).replace(microsecond=0) <= end, "rollback output outside its exact step")
            rows.append(entry)
    row = one(rows, "missing or ambiguous restored-pair receipt")
    require(row.get("run") == live.rollback_run and row.get("restored") == rollback_state(live, app_path),
            "rollback receipt does not bind the currently serving incarnation")
    origin = row.get("origin", {})
    original_time = instant(origin.get("deployed_at"))
    require(type(origin.get("run")) is int and origin["run"] > 0 and origin["run"] != live.rollback_run
            and exact(UUID, origin.get("rollout")) and origin["rollout"] != live.rollout
            and original_time < start, "unverified original publication anchor")
    r = gate.cf("GET", f"{app_path}/rollouts/{origin['rollout']}")
    require(r.get("id") == origin["rollout"] and 0 < r.get("target_version", 0) < live.revision
            and instant(r.get("created_at")) <= original_time, "original protected rollout not retained")
    # Cloudflare marks a previous completed rollout "replaced" after the next
    # revision. It identifies history only; the original signed serving
    # receipt is still required. Current placement never accepts replaced.
    change, rollback_run, prior = rollout_operation(r, gate.IMAGE_PREFIX + live.image, gate.IMAGE_PREFIX,
                                                    historical=True)
    require(rollback_run is None, "rollback must anchor an original signed deployment")
    return replace(live, deployed_at=original_time, previous_image=prior, change=change,
                   rollout=origin["rollout"], rollback_run=None), origin["run"]


def attest_rollback(gate, witness, receipt, change, run, d1, capability):
    """Emit exact restore witness only after the caller proves deep readiness."""
    require(isinstance(run, str) and bool(re.fullmatch(r"[1-9][0-9]{0,19}", run)), "invalid rollback run")
    live, prior = witness.live, witness.manifest
    descriptor = f"ReaderPod protected rollback-django {change} run:{run}"
    revision, app, deployment = capability.owned_completed_rollout(
        gate, prior["app_path"], receipt, live.worker, d1, live.image, change, description=descriptor,
    )
    fleet = gate.gate.normalize(gate.A, gate.WORKER, deployment, app,
                                gate.cf("GET", f"{prior['app_path']}/instances-v2"))["container"]
    require(revision > live.revision and fleet["rollout_complete"] and fleet["active_image_digests"] == [live.image]
            and fleet["running_instance_count"] >= 1 and exact(UUID, deployment.get("id")),
            "restored runtime was not proven")
    restored = replace(live, deployment=deployment["id"], rollout=receipt, revision=revision, change=change)
    return rollback_receipt(witness, restored, prior["app_path"], run)


def native_git_target(read, source):
    commit = unique_json(read(f"git/commits/{source}"))
    tree_id = commit.get("tree", {}).get("sha")
    require(commit.get("sha") == source and exact(SOURCE, tree_id), "unverified historical native commit tree")
    tree = unique_json(read(f"git/trees/{tree_id}"))
    require(tree.get("sha") == tree_id and tree.get("truncated") is False
            and isinstance(tree.get("tree"), list), "unverified historical native git tree")
    dirs = []
    for directory in ("backend", "infra"):
        row = one([row for row in tree["tree"] if row.get("path") == directory], "missing exact native runtime tree")
        require(row.get("type") == "tree" and exact(SOURCE, row.get("sha")), "invalid native runtime tree")
        dirs.append(row["sha"])
    return ":".join((source, *dirs))


def resolve_native_history(read, gate, app_path, live, anchor, origin_run, now):
    from readerpod_release_event import WORKFLOW, WORKFLOW_NAME, valid_run

    target = native_git_target(read, anchor.source)
    workflow = unique_json(read(f"actions/workflows/{WORKFLOW_NAME}"))
    workflow_id = workflow.get("id")
    require(workflow.get("path") == WORKFLOW and type(workflow_id) is int and workflow_id > 0,
            "unverified native history workflow")
    query = f"actions/workflows/{workflow_id}/runs?head_sha={anchor.source}&per_page=100"
    runs = []
    for row in complete_list(unique_json(read(query)), "workflow_runs"):
        if not valid_run(row, anchor.source, workflow_id, row.get("id"), status="completed"):
            continue
        if row.get("conclusion") != "success" or (origin_run is not None and row["id"] != origin_run):
            continue
        if instant(row.get("run_started_at")) <= anchor.deployed_at <= instant(row.get("updated_at")):
            runs.append(row["id"])
    run_id = one(runs, "missing or ambiguous native protected publication")
    archive, manifest = verify_native_incumbent_manifest(
        read, target, run_id, anchor, app_path, gate.A, gate.WORKER, now,
    )
    return Custody(live, anchor, run_id, run_id, archive, manifest)


def resolve(gate, read, now):
    """Resolve one prior actually serving pair using only scoped provider/GitHub reads."""
    app_path, app, deployment = gate.authority(gate.cf)
    traffic = one(deployment["versions"], "mixed current Worker")
    worker = traffic.get("version_id")
    require(exact(UUID, worker), "invalid current Worker identity")
    version = gate.cf("GET", f"/workers/scripts/{gate.WORKER}/versions/{worker}")
    historical = gate.cf("GET", f"{app_path}/rollouts")
    require(isinstance(historical, list), "unsupported scheduler receipt inventory")
    live = serving_authority(app, deployment, version, historical, gate.IMAGE_PREFIX)
    fleet = gate.gate.normalize(gate.A, gate.WORKER, deployment, app, gate.cf("GET", f"{app_path}/instances-v2"))
    container = fleet["container"]
    require(container["rollout_complete"] and container["active_image_digests"] == [live.image]
            and container["running_instance_count"] >= 1, "running incumbent image not proven")
    anchor, origin_run = (read_rollback_anchor(read, gate, live, app_path, now)
                          if live.rollback_run is not None else (live, None))
    if anchor.change == f"readerpod-main-{anchor.source}":
        return resolve_native_history(read, gate, app_path, live, anchor, origin_run, now)
    query = f"?head_sha={live.source}&per_page=100"

    def runs(path, workflow):
        return [row for row in complete_list(unique_json(read(f"actions/workflows/{workflow}/runs{query}")),
                                             "workflow_runs")
                if run_matches(row, live.source, workflow, path)]

    deploy = []
    for run in runs(PAIRED_PATH, 454588242):
        if origin_run is not None and run["id"] != origin_run:
            continue
        if not instant(run["run_started_at"]).timestamp() <= anchor.deployed_at.timestamp() <= instant(
            run["updated_at"]
        ).timestamp():
            continue
        job = workflow_job(read, run, "paired")
        start = instant(job.get("started_at"))
        end = instant(job.get("completed_at"))
        if start <= anchor.deployed_at.replace(microsecond=0) <= end:
            deploy.append((run, job))
    run, job = one(deploy, "no unique protected deployment owned the active Worker position")
    step = paired_step(run, job, anchor.source)
    raw = read(f"actions/jobs/{job['id']}/steps/{step['number']}/logs", raw=True)
    signed_receipt(raw.decode(), step, anchor, now)

    matched = []
    for build in runs(BUILD_PATH, 454588240):
        for a in producer_artifacts(read, build):
            if a.get("expired") is not False:
                continue
            candidate = read_producer_archive(read, a, build, live.source)
            if candidate.get("artifact_id") != live.artifact:
                continue
            manifest = producer_manifest(candidate, build, workflow_job(read, build, "build"), anchor,
                                         app_path, gate.A, gate.WORKER)
            matched.append(Custody(live, anchor, build["id"], run["id"], a["id"], manifest))
    return one(matched, "missing, expired or ambiguous manifest for the active protected pair")


def github_reader(repository, command):
    require(repository.lower() == REPOSITORY, "unexpected GitHub repository")

    def read(path, *, raw=False):
        flags = ["--allow-escape-sequences", "-H", "X-GitHub-Api-Version: 2026-03-10"] if raw else []
        return command(["gh", "api", *flags, f"repos/{repository}/{path}"], 32768 if raw else 1_000_000)

    return read


def require_current_main(read, source):
    ref = unique_json(read("git/ref/heads/main"))
    require(ref.get("ref") == "refs/heads/main" and ref.get("object", {}).get("type") == "commit"
            and ref.get("object", {}).get("sha") == source, "canonical main changed after candidate review")


def require_target(command, source, reviewed_target, live, check_config):
    require(exact(SOURCE, source), "invalid reviewed source")
    require(source != live.source, "reviewed candidate is already the live source")
    fields = reviewed_target.split(":")
    require(len(fields) == 3 and all(exact(SOURCE, value) for value in fields)
            and fields[0] == source, "reviewed candidate tuple is malformed")
    command(["git", "merge-base", "--is-ancestor", live.source, source])
    command(["git", "diff", "--quiet", live.source, source, "--", ":(glob)backend/**/migrations/**"])
    require([command(["git", "rev-parse", f"{source}:{tree}"]).decode().strip()
             for tree in ("backend", "infra")] == fields[1:], "reviewed candidate tree mismatch")
    configs = [unique_json(command(["git", "show", f"{sha}:infra/wrangler.jsonc"]))
               for sha in (live.source, source)]
    check_config(*configs)
    return configs


def require_candidate(plan, witness):
    live, previous = witness.live, witness.manifest
    expected = {"original_worker": live.worker, "w0_source": live.source, "from_digest": live.image,
                **{name: previous[name] for name in ("app_path", "account_id", "worker_name",
                                                      "migration_leaf_digest")}}
    require(all(plan.get(name) == value for name, value in expected.items())
            and exact(DIGEST, plan.get("to_digest")) and plan["to_digest"] != live.image,
            "candidate artifact does not bind the actually serving rollback pair")


def check_live(gate, witness, capability):
    """Fresh cheap provider fence, retaining previously verified official custody."""
    live, prior = witness.live, witness.manifest
    capability.schedules_unchanged(gate)
    revision, app, deployment = capability.owned_completed_rollout(
        gate, prior["app_path"], live.rollout, live.worker, live.previous_image, live.image,
        live.change, expected_revision=live.revision, description=operation_description(live),
    )
    require(deployment.get("id") == live.deployment, "Worker deployment position changed")
    fleet = gate.gate.normalize(gate.A, gate.WORKER, deployment, app,
                                gate.cf("GET", f"{prior['app_path']}/instances-v2"))
    container = fleet["container"]
    require(container["rollout_complete"] and container["active_image_digests"] == [live.image]
            and container["running_instance_count"] >= 1, "verified incumbent instance not running")
    return revision


def load_gate():
    spec = spec_from_file_location("ordered", Path(__file__).with_name("readerpod-ordered-cloudflare-rollout.py"))
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    import argparse
    import os

    import readerpod_current_capability as capability

    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--reviewed-target")
    mode.add_argument("--candidate-build")
    parser.add_argument("--change")
    args = parser.parse_args()
    require(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_REF") == "refs/heads/main",
            "protected incumbent resolver is limited to canonical workflow")
    read = github_reader(os.environ["GITHUB_REPOSITORY"], capability.command)
    if args.candidate_build:
        print(json.dumps(read_candidate_manifest(read, os.environ["GITHUB_SHA"], args.candidate_build, args.change)))
        return
    gate = load_gate()
    witness = resolve(gate, read, datetime.now(UTC))
    require_target(capability.command, os.environ["GITHUB_SHA"], args.reviewed_target, witness.live,
                   capability.check_config)
    check_live(gate, witness, capability)
    print(json.dumps({
        "worker_version": witness.live.worker, "source": witness.live.source,
        "base_image": witness.live.image, "app_path": witness.manifest["app_path"],
        "migration_leaf_digest": witness.manifest["migration_leaf_digest"],
    }))


if __name__ == "__main__":
    main()
