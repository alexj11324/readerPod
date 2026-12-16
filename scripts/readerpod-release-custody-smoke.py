"""Two successive protected custody resolutions using synthetic provider envelopes only."""

import json
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from hashlib import sha256
from io import BytesIO
from types import SimpleNamespace as Namespace
from uuid import UUID
from zipfile import ZipFile

import readerpod_release_custody as c

NOW = datetime(2026, 12, 16, tzinfo=UTC)
PREFIX = "registry.fixture.invalid/service@"
APP = "/fixture-app"
LEAF = "sha256:" + "a" * 64


def digest(n):
    return "sha256:" + f"{n:064x}"


def oid(n):
    return f"{n:040x}"


def payload(name, rows):
    return {"total_count": len(rows), name: rows}


def pack(body):
    out = BytesIO()
    with ZipFile(out, "w") as z:
        z.writestr("manifest.json", json.dumps(body))
    return out.getvalue()


def scenario(n, age=33, fault=None, restored=False, native=False):
    issue = NOW - timedelta(days=age)
    start, receipt, end = (issue + timedelta(seconds=s) for s in (0, 90, 100))
    worker = str(UUID(int=n))
    image, previous = digest(n), digest(n - 1)
    source, artifact = oid(n), f"{n:064x}"
    change = f"synthetic-cut-{n}"
    backend, infra = oid(n + 300), oid(n + 400)
    target = f"{source}:{backend}:{infra}"
    if native:
        from readerpod_release_event import MERGIFY_ACTOR, REPOSITORY_ID, WORKFLOW, WORKFLOW_NAME

        _, change, artifact, native_name = c.native_identity(target)
    app = {"version": n, "active_rollout_id": None, "scheduling_policy": "default",
           "configuration": {"image": PREFIX + image}}
    deploy = {"versions": [{"version_id": worker, "percentage": 100}],
              "id": str(UUID(int=100+n)), "created_on": (start + timedelta(seconds=40)).isoformat()}
    owned = {"target_version": n, "status": "completed", "id": str(UUID(int=200+n)),
             "created_at": (start + timedelta(seconds=10)).isoformat(),
             "description": f"ReaderPod protected django-first {change}",
             "current_configuration": {"image": PREFIX + previous},
             "target_configuration": {"image": PREFIX + image}}
    expiry = int((issue + timedelta(minutes=20)).timestamp())
    if fault == "active_signer":
        expiry = int((NOW + timedelta(minutes=20)).timestamp())
    vals = {"RELEASE_PAIR_MODE": "artifact-v1", "RELEASE_VERIFY_PHASE": "W-D",
            "RELEASE_VERIFY_DJANGO_SOURCE": source, "RELEASE_EXPECTED_DJANGO_ARTIFACT": artifact,
            "RELEASE_VERIFY_EXPIRES_AT": str(expiry)}
    bindings = [{"name": k, "type": "plain_text", "text": v} for k, v in vals.items()]
    version = {"id": worker, "resources": {"bindings": bindings}}

    def cf(method, path):
        assert method == "GET"
        if path.endswith("/versions/" + worker):
            return version
        if path == APP + "/rollouts":
            return rollouts
        if path == APP + "/rollouts/" + owned["id"]:
            return owned
        if path == APP + "/instances-v2":
            return []
        raise AssertionError(path)

    def normalize(*_):
        return {"container": {"rollout_complete": fault != "fleet_incomplete",
                              "active_image_digests": [image, previous] if fault == "fleet_mixed" else [image],
                              "running_instance_count": 0 if fault == "fleet_empty" else 1}}

    gate = Namespace(A="fixture-account", WORKER="fixture-worker", IMAGE_PREFIX=PREFIX,
                     authority=lambda _: (APP, app, deploy), cf=cf, gate=Namespace(normalize=normalize))

    def run(index, workflow, path):
        repo = {"full_name": c.REPOSITORY, "id": 11, "owner": {"id": 21}}
        return {"id": index, "workflow_id": workflow, "run_attempt": 1, "event": "workflow_dispatch",
                "head_branch": "main", "head_sha": source, "path": path, "status": "completed",
                "conclusion": "success", "repository": repo, "head_repository": repo,
                "actor": {"id": 21}, "triggering_actor": {"id": 21},
                "run_started_at": start.isoformat(), "updated_at": end.isoformat()}

    def step(name, number, conclusion="success"):
        return {"name": name, "number": number, "status": "completed", "conclusion": conclusion,
                "started_at": start.isoformat(), "completed_at": end.isoformat()}

    def job(run, name, steps):
        return {"run_id": run, "head_sha": source, "id": run + 100, "name": name,
                "status": "completed", "conclusion": "success", "steps": steps,
                "started_at": start.isoformat(), "completed_at": end.isoformat()}

    manifest = {"source": source, "artifact_id": artifact, "change_id": change,
                "from_digest": previous, "to_digest": image, "app_path": APP,
                "account_id": gate.A, "worker_name": gate.WORKER, "migration_leaf_digest": LEAF}
    packaged = pack(manifest)
    metadata = {
        "id": n + 900, "name": "readerpod-paired-release-manifest", "expired": fault == "expired",
        "digest": "sha256:" + sha256(packaged).hexdigest(),
        "workflow_run": {"id": n + 10, "head_branch": "main", "head_sha": source},
    }
    base = {"source": source, "worker": worker, "container_digest": image, "db": "postgresql"}
    typed = receipt.isoformat() + " " + json.dumps(base) + "\n"
    rollouts = [owned]
    query = f"?head_sha={source}&per_page=100"
    routes = {
        f"actions/runs/{n+10}": run(n + 10, 454588240, c.BUILD_PATH),
        "actions/workflows/454588242/runs" + query:
            payload("workflow_runs", [run(n, 454588242, c.PAIRED_PATH)]),
        "actions/workflows/454588240/runs" + query:
            payload("workflow_runs", [run(n + 10, 454588240, c.BUILD_PATH)]),
        f"actions/runs/{n}/attempts/1/jobs?per_page=100":
            payload("jobs", [job(n, "paired", [step(c.CHECK, 6), step(c.BRIDGE, 7, "skipped"), step(c.DIRECT, 8)])]),
        f"actions/jobs/{n+100}/steps/8/logs": (typed * (2 if fault == "duplicate" else 1)).encode(),
        f"actions/runs/{n+10}/attempts/1/jobs?per_page=100": payload("jobs", [job(n + 10, "build", [step(c.PRODUCER, 5)])]),
        f"actions/runs/{n+10}/artifacts": payload("artifacts", [metadata]),
        f"actions/artifacts/{n+900}": metadata,
        f"actions/artifacts/{n+900}/zip": packaged if fault != "tampered" else packaged + b"tampered",
    }
    if fault == "current_replaced":
        owned["status"] = "replaced"
    if fault == "mixed":
        deploy["versions"][0]["percentage"] = 50
    if fault == "revision":
        app["version"] += 1
    if fault == "receipt_mismatch":
        routes[f"actions/jobs/{n+100}/steps/8/logs"] = typed.replace(image, digest(17)).encode()
    if fault == "reordered_duplicate":
        reversed_order = dict(reversed(list(base.items())))
        routes[f"actions/jobs/{n+100}/steps/8/logs"] = (typed + receipt.isoformat() + " "
                                                        + json.dumps(reversed_order) + "\n").encode()
    if fault == "not_owner":
        routes["actions/workflows/454588242/runs" + query]["workflow_runs"][0]["triggering_actor"]["id"] = 12
    if fault == "unreadable_old_log":
        del routes[f"actions/jobs/{n+100}/steps/8/logs"]

    if restored:
        rollback_change = f"readerpod-main-{oid(n + 1)}" if native else f"rollback-case-{n}"
        restore_id, restore_run = str(UUID(int=600 + n)), n + 1000
        current_deployment = str(UUID(int=500 + n))
        app["version"] = n + 2
        restore_time = NOW - timedelta(hours=1)
        deploy["id"] = current_deployment
        deploy["created_on"] = restore_time.isoformat()
        reverse = {**owned, "id": restore_id, "target_version": n + 2,
                   "description": f"ReaderPod protected rollback-django {rollback_change} run:{restore_run}",
                   "current_configuration": {"image": PREFIX + digest(n + 1)}}
        owned["status"] = "replaced"
        rollouts.append(reverse)
        downstream = run(restore_run, 454588242, c.PAIRED_PATH)
        downstream.update(head_sha=oid(n + 1), conclusion="failure",
                          run_started_at=(restore_time - timedelta(minutes=3)).isoformat(),
                          updated_at=(restore_time + timedelta(minutes=2)).isoformat())
        failed = step(c.DIRECT, 8, "failure")
        failed.update(started_at=downstream["run_started_at"], completed_at=downstream["updated_at"])
        job_restore = job(restore_run, "paired", [step(c.CHECK, 6), step(c.BRIDGE, 7, "skipped"), failed])
        job_restore.update(head_sha=downstream["head_sha"], conclusion="failure")
        marked = {"event": "readerpod_verified_rollback_v1", "run": restore_run,
                  "restored": {"worker": worker, "deployment": current_deployment, "rollout": restore_id,
                               "revision": n + 2, "source": source, "artifact": artifact, "image": image,
                               "app_path": APP, "change": rollback_change},
                  "origin": {"run": n, "deployed_at": (start + timedelta(seconds=40)).isoformat(),
                             "rollout": owned["id"]}}
        logs = f"actions/jobs/{restore_run+100}/steps/8/logs"
        if fault == "same_image_new_worker_deployment":
            deploy["id"] = str(UUID(int=9911))
        if fault == "same_image_foreign_revision":
            app["version"] += 1
        if fault == "rollback_wrong_origin":
            marked["origin"]["run"] = 481
        if fault == "rollback_wrong_actor":
            downstream["actor"]["id"] = 24
        if fault == "rollback_wrong_descriptor":
            reverse["description"] = reverse["description"].split(" run:")[0]
        raw_line = (restore_time.isoformat() + " " + json.dumps(marked) + "\n").encode()
        routes[f"actions/runs/{restore_run}"] = downstream
        routes[f"actions/runs/{restore_run}/attempts/1/jobs?per_page=100"] = payload("jobs", [job_restore])
        routes[logs] = raw_line * (2 if fault == "rollback_duplicate_receipt" else 1)
        if fault == "rollback_absent_receipt":
            routes[logs] = b"unrelated result\n"

    if native:
        workflow_id = 5501
        repo = {"id": REPOSITORY_ID, "full_name": c.REPOSITORY}
        bot = {"id": MERGIFY_ACTOR, "type": "Bot"}

        def main_run(identity, canonical, at, until, outcome):
            return {"id": identity, "workflow_id": workflow_id, "run_attempt": 1, "event": "push",
                    "head_branch": "main", "head_sha": canonical, "path": WORKFLOW, "status": "completed",
                    "conclusion": outcome, "repository": repo, "head_repository": repo,
                    "actor": bot, "triggering_actor": bot, "run_started_at": at, "updated_at": until}

        def main_job(selected, cut):
            t = c.instant(cut["started_at"])
            before = lambda seconds: (t - timedelta(seconds=seconds)).isoformat()
            first = {**step(c.PRODUCER, 5), "started_at": before(10), "completed_at": before(6)}
            save = {**step(c.NATIVE_UPLOAD, 6), "started_at": before(5), "completed_at": before(1)}
            return {**job(selected["id"], c.NATIVE_JOB, [first, save, cut]),
                    "head_sha": selected["head_sha"], "conclusion": selected["conclusion"]}

        chosen = main_run(n, source, start.isoformat(), end.isoformat(), "success")
        if fault == "native_foreign_actor":
            chosen["actor"] = {"id": 2, "type": "User"}
        cut = {**step(c.DIRECT, 8), "started_at": (start + timedelta(seconds=20)).isoformat()}
        actual_job = main_job(chosen, cut)
        archive = pack({**manifest, "reviewed_target": target})
        name = native_name
        exact_upload_time = (start + timedelta(seconds=17)).isoformat()
        archived = {**metadata, "name": name, "size_in_bytes": len(archive),
                    "created_at": exact_upload_time,
                    "digest": "sha256:" + sha256(archive).hexdigest(),
                    "workflow_run": {"id": n, "head_branch": "main", "head_sha": source, "repository_id": REPOSITORY_ID,
                                     "head_repository_id": REPOSITORY_ID}}
        repo_tree = oid(n + 2000)
        routes.update({
            f"git/commits/{source}": {"sha": source, "tree": {"sha": repo_tree}},
            f"git/trees/{repo_tree}": {"sha": repo_tree, "truncated": fault == "native_tree_truncated",
                                     "tree": [{"path": "backend", "type": "tree", "sha": backend},
                                              {"path": "infra", "type": "tree", "sha": infra}]},
            f"actions/workflows/{WORKFLOW_NAME}": {"id": workflow_id, "path": WORKFLOW, "state": "active"},
            f"actions/workflows/{workflow_id}/runs{query}": payload("workflow_runs", [chosen]),
            f"actions/runs/{n}": chosen,
            f"actions/runs/{n}/attempts/1/jobs?per_page=100": payload("jobs", [actual_job]),
            f"actions/jobs/{n+100}/steps/6/logs": (f"{exact_upload_time} Artifact {name} has been successfully "
                                                 f"uploaded! Final size is {len(archive)} bytes. "
                                                 f"Artifact ID is {n+900}\n").encode(),
            f"actions/artifacts/{n+900}": archived,
            f"actions/artifacts/{n+900}/zip": archive,
        })
        if restored:
            owner_receipt = main_run(restore_run, oid(n + 1), downstream["run_started_at"],
                                     downstream["updated_at"], "failure")
            if fault == "native_rollback_wrong_actor":
                owner_receipt["actor"] = {"id": 4, "type": "User"}
            if fault == "native_rollback_wrong_status":
                owner_receipt["conclusion"] = "success"
            routes[f"actions/runs/{restore_run}"] = owner_receipt
            routes[f"actions/runs/{restore_run}/attempts/1/jobs?per_page=100"] = payload(
                "jobs", [main_job(owner_receipt, failed)]
            )

    def read(path, *, raw=False):
        if path not in routes:
            raise RuntimeError("protected evidence unavailable")
        return routes[path] if raw else json.dumps(routes[path]).encode()

    return gate, read


def candidate(w, n):
    return {"original_worker": w.live.worker, "w0_source": w.live.source, "from_digest": w.live.image,
            "app_path": APP, "account_id": "fixture-account", "worker_name": "fixture-worker",
            "migration_leaf_digest": LEAF, "to_digest": digest(n), "source": oid(n)}


def test():
    a = c.resolve(*scenario(137, age=61), NOW)
    c.require_candidate(candidate(a, 138), a)
    b = c.resolve(*scenario(138, age=1), NOW)
    c.require_candidate(candidate(b, 139), b)
    _, read = scenario(138)
    assert c.read_candidate_manifest(read, oid(138), "148", "synthetic-cut-138") == b.manifest
    assert b.live.previous_image == a.live.image and b.live.revision == a.live.revision + 1
    for fault in ("active_signer", "expired", "tampered", "mixed", "current_replaced", "revision", "receipt_mismatch",
                  "duplicate", "reordered_duplicate", "not_owner", "unreadable_old_log",
                  "fleet_incomplete", "fleet_mixed", "fleet_empty"):
        try:
            c.resolve(*scenario(138, age=91 if fault in ("expired", "unreadable_old_log") else 10, fault=fault), NOW)
        except RuntimeError:
            continue
        raise AssertionError(f"accepted {fault}")
    for val in ({"original_worker": a.live.worker}, {"migration_leaf_digest": digest(99)},
                {"from_digest": a.live.image}, {"app_path": "/wrong"}):
        try:
            c.require_candidate({**candidate(b, 139), **val}, b)
        except RuntimeError:
            continue
        raise AssertionError(f"accepted {val}")
    recovered = c.resolve(*scenario(138, age=61, restored=True), NOW)
    c.require_candidate(candidate(recovered, 140), recovered)
    assert recovered.live.image == recovered.anchor.image == b.live.image
    assert recovered.live.deployment != b.live.deployment and recovered.anchor.deployed_at < recovered.live.deployed_at
    assert recovered.live.revision == 140 and recovered.deployment_run == b.deployment_run
    for fault in ("same_image_new_worker_deployment", "same_image_foreign_revision", "rollback_wrong_origin",
                  "rollback_wrong_actor", "rollback_wrong_descriptor", "rollback_duplicate_receipt",
                  "rollback_absent_receipt", "expired"):
        try:
            c.resolve(*scenario(138, age=61, fault=fault, restored=True), NOW)
        except RuntimeError:
            continue
        raise AssertionError(f"accepted {fault}")
    print("A→B→C and A→B→failed C→restored B→D: archived 61-day signed proof, 26 fail-closed cases")


def native_attempt(witness, fault=None, *, terminal=False):
    from readerpod_release_event import MERGIFY_ACTOR, REPOSITORY_ID, WORKFLOW, WORKFLOW_NAME

    target = ":".join((oid(139), oid(880), oid(881)))
    source, change, artifact, name = c.native_identity(target)
    assert c.native_identity(":".join((oid(140), oid(880), oid(881))))[3] == name
    assert c.native_identity(":".join((oid(140), oid(880), oid(881))))[2] != artifact
    repo = {"id": REPOSITORY_ID, "full_name": c.REPOSITORY}
    actor = {"id": MERGIFY_ACTOR, "type": "Bot"}
    run_id, workflow_id, archive_id = 2_200, 3_100, 4_500
    run = {"id": run_id, "workflow_id": workflow_id, "run_attempt": 1, "event": "push",
           "path": WORKFLOW, "head_branch": "main", "head_sha": source, "status": "in_progress",
           "repository": repo, "head_repository": repo, "actor": actor, "triggering_actor": actor}
    job = {"id": 321, "run_id": run_id, "name": c.NATIVE_JOB, "status": "in_progress",
           "head_sha": source}
    at = lambda n: (NOW + timedelta(seconds=n)).isoformat()
    producer = {"name": c.PRODUCER, "number": 5, "status": "completed", "conclusion": "success",
                "started_at": at(-15), "completed_at": at(-10)}
    upload = {"name": c.NATIVE_UPLOAD, "number": 6, "status": "completed", "conclusion": "success",
              "started_at": at(-9), "completed_at": at(-7)}
    job["steps"] = [producer, upload]
    manifest = {**candidate(witness, 139), "change_id": change, "artifact_id": artifact, "reviewed_target": target}
    if fault == "wrong_predecessor":
        manifest["from_digest"] = digest(9)
    if fault == "wrong_trees":
        manifest["reviewed_target"] = ":".join((source, oid(889), oid(881)))
    blob = pack(manifest)
    output_sha = sha256(blob).hexdigest()
    row = {"id": archive_id, "name": name, "digest": "sha256:" + output_sha}
    meta = {**row, "created_at": at(-8), "expired": False,
            "workflow_run": {"id": run_id, "head_branch": "main", "head_sha": source,
                             "repository_id": REPOSITORY_ID, "head_repository_id": REPOSITORY_ID}}
    attempts = payload("workflow_runs", [run])
    archives = payload("artifacts", [row])
    reference = {"ref": "refs/heads/main", "object": {"type": "commit", "sha": source}}
    global_index = payload("artifacts", [meta])
    manual_attempts = payload("workflow_runs", [])
    values = {f"actions/workflows/{WORKFLOW_NAME}": {"path": WORKFLOW, "id": workflow_id, "state": "active"},
              f"actions/runs/{run_id}": run,
              f"actions/workflows/{workflow_id}/runs?head_sha={source}&per_page=100": attempts,
              f"actions/runs/{run_id}/attempts/1/jobs?per_page=100": payload("jobs", [job]),
              f"actions/runs/{run_id}/artifacts?name={name}&per_page=100": archives,
              f"actions/artifacts/{archive_id}": meta,
              f"actions/artifacts/{archive_id}/zip": blob,
              f"actions/artifacts?name={name}&per_page=100": global_index,
              f"actions/workflows/454588242/runs?head_sha={source}&per_page=100": manual_attempts}
    if fault in ("previous_superseded", "previous_failed", "previous_running", "previous_unknown",
                 "previous_changed_authority", "previous_published"):
        earlier_id, previous_source = run_id - 1, oid(137)
        earlier = {**run, "id": earlier_id, "head_sha": previous_source, "status": "completed"}
        if fault == "previous_running":
            earlier["status"] = "in_progress"
        if fault == "previous_changed_authority":
            earlier["actor"] = {"id": 4, "type": "User"}
        prior_cut = {**upload, "name": c.DIRECT,
                     "conclusion": {"previous_failed": "failure", "previous_published": "success",
                                    "previous_unknown": None}.get(fault, "skipped")}
        earlier_job = {**job, "run_id": earlier_id, "head_sha": previous_source, "status": "completed",
                       "steps": [producer, upload, prior_cut]}
        global_index["artifacts"].append({**meta, "id": archive_id + 3, "workflow_run": {
            **meta["workflow_run"], "id": earlier_id, "head_sha": previous_source,
        }})
        global_index["total_count"] += 1
        values[f"actions/runs/{earlier_id}"] = earlier
        values[f"actions/runs/{earlier_id}/attempts/1/jobs?per_page=100"] = payload("jobs", [earlier_job])
    if fault == "legacy_attempt":
        manual_attempts["workflow_runs"].append({"id": 8})
        manual_attempts["total_count"] += 1
    if fault == "incomplete_global_index":
        global_index["total_count"] += 1
    if fault == "wrong_job":
        job["name"] = "Shared CI Job"
    if fault == "replayed":
        run["run_attempt"] = 2
    if fault == "terminal":
        run["status"] = "completed"
    if fault == "wrong_job_head":
        job["head_sha"] = oid(140)
    if fault == "wrong_producer":
        producer["conclusion"] = "failure"
    if fault == "upload_before_producer":
        upload["number"] = 4
    if fault == "archive_uploaded_by_ci":
        meta["created_at"] = at(-16)
    if fault == "archive_wrong_run":
        meta["workflow_run"]["id"] = run_id + 1
    if fault == "archive_wrong_repo":
        meta["workflow_run"]["head_repository_id"] = REPOSITORY_ID + 1
    if fault == "wrong_archive_id":
        row["id"] = archive_id + 1
    if fault == "wrong_archive_sha":
        output_sha = "e" * 64
    if fault == "stale_main":
        reference["object"]["sha"] = oid(140)
    if fault == "expired":
        meta["expired"] = True
    if fault == "tampered":
        values[f"actions/artifacts/{archive_id}/zip"] += b"tampered"
    if fault == "duplicate_job_run":
        attempts["workflow_runs"].append({**run, "id": run_id + 1})
        attempts["total_count"] += 1
    if fault == "duplicate_archive":
        archives["artifacts"].append({**row, "id": archive_id + 1})
        archives["total_count"] += 1
    refs = [reference, reference]
    if fault == "main_changed_after_upload":
        refs[1] = {**reference, "object": {"type": "commit", "sha": oid(140)}}

    def read(path, *, raw=False):
        if path == "git/ref/heads/main":
            return json.dumps(refs.pop(0)).encode()
        return values[path] if raw else json.dumps(values[path]).encode()

    if terminal:
        outcome = "failure" if fault == "native_cut_failed" else "success"
        run.update(status="completed", conclusion=outcome)
        job.update(status="completed", conclusion=outcome)
        direct = {"name": c.DIRECT, "number": 7, "status": "completed", "conclusion": outcome,
                  "started_at": at(-6), "completed_at": at(-3)}
        job["steps"].append(direct)
        meta["size_in_bytes"] = len(blob)
        live = replace(witness.live, source=source, artifact=artifact, change=change, image=digest(139),
                       previous_image=witness.live.image, deployed_at=NOW-timedelta(seconds=5),
                       signer_expiry=int((NOW+timedelta(seconds=10)).timestamp()))
        typed = {"source": source, "worker": live.worker, "container_digest": live.image, "db": "postgresql"}
        logs = f"actions/jobs/{job['id']}/steps"
        typed_line = (at(-4) + " " + json.dumps(typed) + "\n").encode()
        upload_line = (at(-8) + f" Artifact {name} has been successfully uploaded! Final size is "
                       f"{len(blob)} bytes. Artifact ID is {archive_id}\n").encode()
        values[f"{logs}/{direct['number']}/logs"] = typed_line
        values[f"{logs}/{upload['number']}/logs"] = upload_line
        check_at = NOW + timedelta(seconds=60)
        if fault == "native_cut_failed":
            assert c.native_terminal_step(read, source, run_id, check_at, outcome="failure")[-1] == direct
        if fault == "native_duplicate_proof":
            values[f"{logs}/{direct['number']}/logs"] += typed_line
        if fault == "native_missing_upload_claim":
            values[f"{logs}/{upload['number']}/logs"] = b"unrelated output\n"
        if fault == "native_duplicate_upload_claim":
            values[f"{logs}/{upload['number']}/logs"] += upload_line
        if fault == "native_late_upload_claim":
            values[f"{logs}/{upload['number']}/logs"] = upload_line.replace(at(-8).encode(), at(-2).encode())
        if fault == "native_archive_size_mismatch":
            meta["size_in_bytes"] += 1
        if fault == "native_wrong_live_image":
            live = replace(live, image=digest(133))
        if fault == "native_active_signer":
            check_at = NOW
        if fault == "native_no_signed_proof":
            values[f"{logs}/{direct['number']}/logs"] = b"unverified result\n"
        if fault == "native_early_direct":
            direct["started_at"] = at(-11)
        if fault == "native_wrong_actor":
            run["actor"] = {"id": 12, "type": "User"}
        return c.verify_native_incumbent_manifest(read, target, run_id, live, APP, "fixture-account",
                                                  "fixture-worker", check_at)[1]

    actual_image = digest(1 if fault == "wrong_producer_image" else 139)
    return c.read_native_manifest(read, target, run_id, archive_id, output_sha, actual_image,
                                  None if fault == "unverified_incumbent" else witness, NOW)


def test_native():
    witness = c.resolve(*scenario(138, age=61, restored=True), NOW)
    assert native_attempt(witness)["source"] == oid(139)
    assert native_attempt(witness, "previous_superseded")["source"] == oid(139)
    for fault in ("wrong_job", "replayed", "terminal", "wrong_job_head", "wrong_producer",
                  "upload_before_producer", "archive_uploaded_by_ci", "archive_wrong_run", "archive_wrong_repo",
                  "wrong_archive_id", "wrong_archive_sha", "stale_main", "main_changed_after_upload", "expired",
                  "tampered", "duplicate_job_run", "duplicate_archive", "wrong_predecessor", "wrong_trees",
                  "unverified_incumbent", "previous_failed", "previous_running", "previous_unknown",
                  "previous_changed_authority", "previous_published", "legacy_attempt", "incomplete_global_index",
                  "wrong_producer_image"):
        try:
            native_attempt(witness, fault)
        except RuntimeError:
            continue
        raise AssertionError(f"accepted native fault: {fault}")
    print("Same-run native immutable artifact: accepted exact upload; 28 fail-closed cases; superseded bytes never count as a deployment")
    assert native_attempt(witness, terminal=True)["source"] == oid(139)
    for fault in ("replayed", "wrong_job", "wrong_job_head", "tampered", "native_cut_failed",
                  "native_duplicate_proof", "native_missing_upload_claim", "native_duplicate_upload_claim",
                  "native_late_upload_claim", "native_archive_size_mismatch", "native_wrong_live_image",
                  "native_active_signer", "native_no_signed_proof", "native_early_direct", "native_wrong_actor"):
        try:
            native_attempt(witness, fault, terminal=True)
        except RuntimeError:
            continue
        raise AssertionError(f"accepted terminal native fault: {fault}")
    print("Native terminal history: legacy signed format retained, exact prior archive, 15 fail-closed cases")

    a = c.resolve(*scenario(137, age=61), NOW)
    b = c.resolve(*scenario(138, age=1, native=True), NOW)
    c.require_candidate(candidate(a, 138), a)
    c.require_candidate(candidate(b, 139), b)
    assert b.build_run == b.deployment_run == 138 and b.archive == 1038
    recovered = c.resolve(*scenario(138, age=61, native=True, restored=True), NOW)
    assert recovered.anchor.source == b.live.source and recovered.live.revision == 140
    assert recovered.deployment_run == recovered.build_run == 138 and recovered.archive == 1038
    c.require_candidate(candidate(recovered, 140), recovered)
    for fault in ("native_foreign_actor", "native_tree_truncated", "rollback_absent_receipt",
                  "native_rollback_wrong_actor", "native_rollback_wrong_status"):
        try:
            c.resolve(*scenario(138, age=61, fault=fault, native=True, restored=True), NOW)
        except RuntimeError:
            continue
        raise AssertionError(f"accepted historical native fault: {fault}")
    print("Historical Legacy→Native→failed Native→exact restore: accepted actual custody path; 5 fail-closed cases")


if __name__ == "__main__":
    test()
    test_native()
