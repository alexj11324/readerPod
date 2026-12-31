"""Shared provider and configuration fences for protected ReaderPod cuts."""

import subprocess

from readerpod_release_custody import require

QUARTER_HOUR = "*/15 * * * *"
MARKETING_ASSETS = {
    "directory": "./marketing/dist", "binding": "MARKETING_ASSETS",
    "run_worker_first": True, "html_handling": "none", "not_found_handling": "none",
}


def check_config(previous, target):
    require(previous.get("triggers", {}).get("crons") == [QUARTER_HOUR], "unexpected stock schedule")
    require(target == previous, "out-of-scope Worker configuration change")
    if "assets" in previous:
        require(previous["assets"] == MARKETING_ASSETS
                and type(previous["assets"]["run_worker_first"]) is bool,
                "unexpected marketing asset declaration")


def command(argv, maximum=1_000_000):
    result = subprocess.run(argv, capture_output=True, check=False, timeout=30)
    require(result.returncode == 0 and len(result.stdout) <= maximum, "protected evidence read failed")
    return result.stdout


def schedules_unchanged(gate):
    payload = gate.cf("GET", f"/workers/scripts/{gate.WORKER}/schedules")
    rows = payload if isinstance(payload, list) else payload.get("schedules", [])
    require(isinstance(rows, list) and sorted(row.get("cron", "") for row in rows) == [QUARTER_HOUR],
            "live schedules are not the unchanged current-capability baseline")


def binding_inventory(gate, version, *, assets_declared=False):
    require(bool(gate.gate.VERSION.fullmatch(version)), "unverified Worker version identity")
    state = gate.cf("GET", f"/workers/scripts/{gate.WORKER}/versions/{version}")
    rows = state.get("resources", {}).get("bindings")
    require(state.get("id") == version and isinstance(rows, list) and rows,
            "missing exact rendered Worker binding inventory")
    kinds = {
        "ai": (), "plain_text": (), "secret_text": (), "version_metadata": (), "assets": (),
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
        if kind == "assets" or name == "MARKETING_ASSETS":
            require(assets_declared and name == "MARKETING_ASSETS" and kind == "assets"
                    and set(row) == {"name", "type"}, "unverified marketing asset binding")
        # Secret and plaintext values never enter the comparison or output.
        result[name] = (kind, {key: row[key] for key in kinds[kind] if key in row})
    require(("MARKETING_ASSETS" in result) == assets_declared, "marketing asset binding declaration drift")
    return result


class RolloutOwnershipError(RuntimeError):
    """The existing production app/Worker no longer witnesses our exact operation."""


def owned_completed_rollout(gate, app_path, rollout_id, worker, from_digest, to_digest, change, *,
                            expected_revision=None, description=None):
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
        and receipt.get("description") == (description or f"ReaderPod protected django-first {change}")
        and receipt.get("current_configuration", {}).get("image") == gate.IMAGE_PREFIX + from_digest
        and receipt.get("target_configuration", {}).get("image") == gate.IMAGE_PREFIX + to_digest
        and app["configuration"]["image"] == gate.IMAGE_PREFIX + to_digest
    ):
        raise RolloutOwnershipError("exact completed Django rollout is not owned")
    return revision, app, deployment
