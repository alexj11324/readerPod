"""Exact release-custody guards under isolated synthetic transports only."""

import json
from copy import deepcopy
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import readerpod_current_capability as c


def denied(call):
    try:
        call()
    except (RuntimeError, ValueError):
        return
    raise AssertionError("unsafe current-capability evidence was accepted")


config = c.unique_json((Path(__file__).parent.parent / "infra/wrangler.jsonc").read_bytes())
stock = deepcopy(config)
stock["triggers"]["crons"] = [c.QUARTER_HOUR]
render = deepcopy(config)
c.check_config(stock, render)
assert render == stock
denied(lambda: c.check_config(stock, {**config, "compatibility_flags": []}))
denied(lambda: c.check_config(stock, {**config, "triggers": {"crons": []}}))
denied(lambda: c.unique_json('{"cron":false,"cron":true}'))

workflow = ".github/workflows/deploy-readerpod-paired-protected.yml"
repo = {"full_name": c.REPOSITORY}
run = {"id": c.W_RUN, "workflow_id": 454588242, "run_attempt": 1, "event": "workflow_dispatch", "head_branch": "main",
           "head_sha": c.WORKER_SOURCE, "path": workflow, "status": "completed", "conclusion": "success",
           "repository": repo, "head_repository": repo}


def verify_run(data):
    c.check_run(data, run=c.W_RUN, source=c.WORKER_SOURCE, workflow=454588242, path=workflow)


verify_run(run)
for change in ({"id": 49692092013, "conclusion": "failure"}, {"run_attempt": 2},
               {"head_repository": {"full_name": "unreviewed/fork"}}, {"head_sha": "c" * 40}):
    denied(lambda change=change: verify_run({**run, **change}))
receipt = {"worker": c.WORKER, "source": c.DJANGO_SOURCE, "container_digest": c.DJANGO_IMAGE, "db": "postgresql"}
step = {"name": c.RUN_STEP, "number": c.RUN_STEP_NUMBER, "status": "completed", "conclusion": "success",
        "started_at": "2026-12-16T03:54:08Z", "completed_at": "2026-12-16T03:56:15Z"}
line = c.SIGNED_AT + " " + json.dumps(receipt)
c.check_receipt("2026-12-16T01:37:02.001Z \x1b[36;1mstep annotation\x1b[0m\n" + line + "\n", step)
c.check_receipt(line + "\r\n", step)
denied(lambda: c.check_receipt(c.SIGNED_AT + " " + json.dumps({**receipt, "db": "sqlite"}), step))
denied(lambda: c.check_receipt("\n".join([line]*2), step))
denied(lambda: c.check_receipt(c.SIGNED_AT + ' {"worker":"a","worker":"b"}', step))
denied(lambda: c.check_receipt("paired\t" + c.RUN_STEP + "\t" + line, step))
denied(lambda: c.check_receipt(line.replace(c.SIGNED_AT, "2026-12-16T03:56:14.7622582Z"), step))
for override in ({"number": 7}, {"name": c.CHECK_STEP}, {"conclusion": "failure"},
                 {"completed_at": "2026-12-16T03:56:14Z"},
                 {"started_at": "2026-12-16T03:56:16Z"}, {"started_at": "2026-12-16T01:37:02"}):
    denied(lambda override=override: c.check_receipt(line, {**step, **override}))

previous = {"source": c.DJANGO_SOURCE, "change_id": c.PREVIOUS_CHANGE, "artifact_id": c.DJANGO_ARTIFACT,
                "from_digest": c.DJANGO_PRIOR_IMAGE, "to_digest": c.DJANGO_IMAGE, "migration_leaf_digest": c.LEAF,
                "app_path": c.APP_PATH, "account_id": "synthetic", "worker_name": "synthetic"}
candidate = {"account_id": "synthetic", "app_path": c.APP_PATH, "worker_name": "synthetic",
                 "w0_source": c.WORKER_SOURCE, "original_worker": c.WORKER, "from_digest": c.DJANGO_IMAGE,
                 "migration_leaf_digest": c.LEAF}


def verify_zip(data, target, extra=False):
    buffer = BytesIO()
    with ZipFile(buffer, "w") as archive:
        archive.writestr("manifest.json", json.dumps(data))
        if extra:
            archive.writestr("unreviewed.txt", "fixture")
    raw = buffer.getvalue()
    with patch.object(c, "ARCHIVE_SHA", sha256(raw).hexdigest()):
        c.check_prior_manifest(raw, target)


verify_zip(previous,candidate)
denied(lambda: verify_zip(previous, {**candidate, "from_digest": c.DJANGO_PRIOR_IMAGE}))
denied(lambda: verify_zip(previous, {key: value for key, value in candidate.items() if key != "original_worker"}))
denied(lambda: verify_zip(previous, {**candidate, "original_worker": "11111111-1111-4111-8111-111111111111"}))
denied(lambda: verify_zip({**previous, "migration_leaf_digest": "fixture"}, candidate))
denied(lambda: verify_zip(previous,candidate,extra=True))
denied(lambda: c.check_prior_manifest(b"not the exact archive", candidate))

application = {"version": c.DJANGO_APP_REVISION, "configuration": {"image": "fixture@" + c.DJANGO_IMAGE}}
receipt = {"id": c.ROLLOUT, "target_version": c.DJANGO_APP_REVISION, "status": "completed",
    "description": "ReaderPod protected django-first " + c.PREVIOUS_CHANGE,
    "current_configuration": {"image": "fixture@" + c.DJANGO_PRIOR_IMAGE},
    "target_configuration": {"image": "fixture@" + c.DJANGO_IMAGE}}
running = {"configuration": {"image": "fixture@" + c.DJANGO_IMAGE}, "rollout_complete": True,
               "active_image_digests": [c.DJANGO_IMAGE], "running_instance_count": 1}
reads = []


def cf(method, path):
    assert method == "GET", "current-capability scope cannot write provider triggers"
    reads.append(path)
    if path.endswith("/schedules"):
        return [{"cron": c.QUARTER_HOUR}]
    if path.endswith("/instances-v2"):
        return []
    assert path == f"{c.APP_PATH}/rollouts/{c.ROLLOUT}"
    return receipt


def fleet(_account, _worker, _deployed, _app, _instances):
    return {"traffic": [{"version_id": c.WORKER, "percentage": 100}], "container": running}


gate = SimpleNamespace(cf=cf, A="fixture", WORKER="fixture-worker", IMAGE_PREFIX="fixture@",
    authority=lambda _get: (c.APP_PATH, application, {"versions": [{"version_id": c.WORKER, "percentage": 100}]}),
    gate=SimpleNamespace(normalize=fleet, VERSION=c.re.compile(r"[a-f0-9-]{36}")))
assert c.actual_incumbent(gate) == c.DJANGO_APP_REVISION
assert reads == [f"{c.APP_PATH}/rollouts/{c.ROLLOUT}", f"{c.APP_PATH}/instances-v2",
                 "/workers/scripts/fixture-worker/schedules"]
for key, invalid in (("rollout_complete", False), ("running_instance_count", 0), ("active_image_digests", [])):
    with patch.dict(running,{key:invalid}):
        denied(lambda: c.actual_incumbent(gate))
with patch.dict(receipt, {"target_version": c.DJANGO_APP_REVISION + 1}):
    denied(lambda: c.actual_incumbent(gate))
with patch.dict(application, {"version": c.DJANGO_APP_REVISION + 1}):
    denied(lambda: c.actual_incumbent(gate))
with patch.dict(application, {"active_rollout_id": "11111111-1111-4111-8111-111111111111"}):
    denied(lambda: c.actual_incumbent(gate))
with patch.dict(receipt, {"status": "running"}):
    denied(lambda: c.actual_incumbent(gate))
with patch.object(gate, "cf", return_value=[{"cron": c.QUARTER_HOUR}, {"cron": "0 5 * * *"}]):
    denied(lambda: c.schedules_unchanged(gate))
with patch.object(gate, "cf", return_value=[{"cron": c.QUARTER_HOUR}, {"cron": c.QUARTER_HOUR}]):
    denied(lambda: c.schedules_unchanged(gate))

version = "11111111-1111-4111-8111-111111111111"
metadata = {"id": version,"resources": {"bindings": [
    {"name": "D", "type": "durable_object_namespace", "class_name": "DjangoBackendContainer", "namespace_id": "fixture"},
    {"name": "SECRET", "type": "secret_text", "text": "do not include in evidence"},
]}}
with patch.object(gate, "gate", SimpleNamespace(VERSION=c.re.compile(r"[a-f0-9-]{36}"))), \
     patch.object(gate, "cf", return_value=metadata) as get:
    assert c.binding_inventory(gate,version) == {
        "D": ("durable_object_namespace", {"class_name": "DjangoBackendContainer", "namespace_id": "fixture"}),
        "SECRET": ("secret_text", {}),
    }
    get.assert_called_once_with("GET", f"/workers/scripts/fixture-worker/versions/{version}")
    with patch.dict(metadata["resources"]["bindings"][0], {"namespace_id": ""}):
        denied(lambda: c.binding_inventory(gate,version))

print("current-capability replay passed: exact prior custody, cron/binding shape and denied drift; no writes")
