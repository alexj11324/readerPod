#!/usr/bin/env python3
"""One scheduled tick: only the existing owner CLI can dispatch a protected release."""
import argparse
import json
import os
import select
import sys
import termios
import time
import tty
from datetime import UTC, datetime
from pathlib import Path
from secrets import token_hex

import readerpod_release_coordinator as flow
import readerpod_release_custody as custody

MAX_FRAME = 32 * 1024
MAX_AGE = 45
ACCOUNT = "d8f6630c7869111a5139bc5ed4d24ace"
WORKER = "readerpod-edge-gateway"
APP = WORKER + "-djangobackendcontainer"
APP_ID = "a03c8db2-aa89-47ab-939a-b02854a3196d"
APP_PATH = "/containers/applications/" + APP_ID
BODY_PATH = "/v1/library/items/{item_id}/content"
HEX = custody.SHA


def require(ok, reason):
    if not ok:
        raise flow.Hold(reason)


def read_frame(fd, deadline, clock=time.monotonic):
    data = bytearray()
    while len(data) <= MAX_FRAME:
        remaining = deadline - clock()
        require(remaining > 0 and select.select([fd], [], [], remaining)[0],
                "provider_reply_timeout")
        chunk = os.read(fd, min(4096, MAX_FRAME + 1 - len(data)))
        require(bool(chunk), "provider_reply_eof")
        data += chunk
        if b"\n" in data:
            require(data[-1:] == b"\n" and data.count(b"\n") == 1 and len(data) <= MAX_FRAME,
                    "invalid_provider_frame")
            try:
                return custody.unique_json(data.decode("ascii"))
            except (UnicodeError, ValueError, RuntimeError):
                raise flow.Hold("invalid_provider_frame") from None
    raise flow.Hold("oversize_provider_frame")


class Connector:
    """Transient machine protocol; no credential, file mailbox, or user prompt."""

    def __init__(self, fd):
        self.fd = fd

    def ask(self, phase, **expected):
        nonce = token_hex(16)
        started = datetime.now(UTC)
        deadline = time.monotonic() + MAX_AGE
        print(json.dumps({"protocol": 1, "phase": phase, "nonce": nonce, **expected}), flush=True)
        reply = read_frame(self.fd, deadline)
        require(isinstance(reply, dict)
                and set(reply) == {"protocol", "phase", "nonce", "observed_at", "facts"}
                and type(reply["protocol"]) is int and reply["protocol"] == 1
                and reply["phase"] == phase and reply["nonce"] == nonce,
                "misbound_provider_reply")
        sample = custody.instant(reply["observed_at"])
        require(started <= sample <= datetime.now(UTC)
                and (datetime.now(UTC) - sample).total_seconds() <= MAX_AGE,
                "stale_provider_reply")
        return reply["facts"], sample


class Provider:
    """Adapt an exact projected scope to the same protected custody verifier."""

    def __init__(self, facts):
        require(isinstance(facts, dict) and set(facts) == {
            "account", "worker_name", "app_id", "applications", "app", "deployment",
            "version", "rollouts", "instances",
        } and (facts["account"], facts["worker_name"], facts["app_id"]) == (ACCOUNT, WORKER, APP_ID),
                "unverified_provider_scope")
        self.gate = custody.load_gate()
        self.gate.cf = self.get
        self.facts = facts

    def get(self, method, path):
        require(method == "GET", "provider_mutation_forbidden")
        row = self.facts
        exact = {
            "/containers/applications": "applications",
            APP_PATH: "app",
            f"/workers/scripts/{WORKER}/deployments": "deployment",
            APP_PATH + "/rollouts": "rollouts",
            APP_PATH + "/instances-v2": "instances",
        }
        if path == f"/workers/scripts/{WORKER}/versions/{row['version'].get('id')}":
            require(flow.valid(flow.UUID, row["version"].get("id")), "unverified_provider_version")
            return row["version"]
        # A rolled-back pair requires operator reconciliation, not automatic re-arming.
        require(path in exact, "automatic_release_needs_current_protected_pair")
        value = row[exact[path]]
        return {"deployments": [value]} if path.endswith("/deployments") else value

    def authority(self):
        return self.gate.authority(self.get)

    def running(self):
        path, app, deployment = self.authority()
        require(path == APP_PATH, "unverified_provider_application")
        worker = deployment["versions"][0]["version_id"]
        live = custody.serving_authority(
            app, deployment, self.get("GET", f"/workers/scripts/{WORKER}/versions/{worker}"),
            self.get("GET", APP_PATH + "/rollouts"), self.gate.IMAGE_PREFIX,
        )
        fleet = self.gate.gate.normalize(ACCOUNT, WORKER, deployment, app, self.get(
            "GET", APP_PATH + "/instances-v2",
        ))["container"]
        require(fleet["rollout_complete"] and fleet["active_image_digests"] == [live.image]
                and fleet["running_instance_count"] >= 1 and live.rollback_run is None,
                "exact_active_pair_not_proven")
        return live


def read_github(github):
    def read(route, *, raw=False):
        return github.api(route, raw=True)
    return read


def read_serving(bridge, github):
    facts, sample = bridge.ask("serving")
    state = Provider(facts)
    witness = custody.resolve(state.gate, read_github(github), datetime.now(UTC))
    require((datetime.now(UTC) - sample).total_seconds() <= MAX_AGE, "stale_provider_reply")
    live = witness.live
    return flow.Serving(live.source, live.worker, live.deployment, live.rollout, live.revision,
                        live.image, witness.manifest["migration_leaf_digest"])


def ordinary_read(proof, live, sample, deploy_ended_at):
    """Accept metadata only from a real, authorized ordinary R2 body response."""
    require(isinstance(proof, dict) and set(proof) == {
        "observed_at", "path", "status", "format", "content_sha256", "body_bytes",
        "http_receipt", "worker", "rollout", "storage",
    }, "normal_r2_read_missing")
    stamp = custody.instant(proof["observed_at"])
    require(deploy_ended_at <= stamp <= sample
            and (sample - stamp).total_seconds() <= MAX_AGE
            and proof["path"] == BODY_PATH and proof["status"] == 200
            and proof["storage"] == "r2" and proof["format"] == "markdown_v1"
            and type(proof["body_bytes"]) is int and proof["body_bytes"] > 0
            and flow.valid(HEX, proof["content_sha256"])
            and flow.valid(HEX, proof["http_receipt"])
            and (proof["worker"], proof["rollout"]) == (live.worker, live.rollout),
            "normal_r2_read_not_proven")


def verify_forward(bridge, github, source, run_id, artifact):
    facts, sample = bridge.ask("forward", source=source, deploy_run=run_id)
    require(isinstance(facts, dict) and set(facts) == {"provider", "normal_read"},
            "normal_r2_read_missing")
    live = Provider(facts["provider"]).running()
    require((live.source, live.artifact) == (source, artifact), "forward_pair_mismatch")
    run = github.run(run_id, source, flow.DEPLOY)
    read = read_github(github)
    job = custody.workflow_job(read, run, "paired")
    step = custody.paired_step(run, job, source)
    raw = read(f"actions/jobs/{job['id']}/steps/{step['number']}/logs", raw=True)
    custody.signed_receipt(raw.decode(), step, live, datetime.now(UTC), require_retired=False)
    ordinary_read(facts["normal_read"], live, sample, custody.instant(step["completed_at"]))
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--controls-ref", required=True)
    parser.add_argument("--python-base", required=True)
    parser.add_argument("--checkout", required=True, type=Path)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    checkout = args.checkout.resolve(strict=True)
    require(checkout / "scripts" / "readerpod-protected-auto-tick.py" == Path(__file__).resolve()
            and flow.held_command(["git", "rev-parse", "HEAD"], cwd=checkout).decode().strip() == args.controls_ref
            and not flow.held_command(["git", "status", "--porcelain", "--", *flow.CONTROL_PATHS], cwd=checkout),
            "protected_checkout_not_pinned")
    fd = sys.stdin.fileno()
    require(os.isatty(fd), "provider_machine_channel_missing")
    github = flow.GitHub(checkout, args.controls_ref)
    old = termios.tcgetattr(fd)
    tty.setraw(fd, termios.TCSANOW)
    try:
        bridge = Connector(fd)
        try:
            result = flow.poll(
                github, github.journal(),
                lambda: read_serving(bridge, github),
                lambda *target: verify_forward(bridge, github, *target),
                args.python_base, apply=args.apply,
            )
        except (OSError, RuntimeError, ValueError, KeyError, TypeError, flow.subprocess.SubprocessError) as error:
            # No provider/API response, URL, stderr, or account content belongs in the wake output.
            result = {"state": "held", "reason": str(error) if type(error) is flow.Hold else
                      "protected_evidence_unavailable"}
        print(json.dumps({"result": result}), flush=True)
    finally:
        termios.tcsetattr(fd, termios.TCSANOW, old)


if __name__ == "__main__":
    main()
