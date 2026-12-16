#!/usr/bin/env python3
"""Exercise real machine framing and protected acceptance, without any network or POST."""
import contextlib
import importlib.util
import io
import json
import os
import pty
import threading
import time
import tty
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "tick", Path(__file__).with_name("readerpod-protected-auto-tick.py"),
)
tick = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tick)
custody = tick.custody


def rejected(call, reason):
    try:
        call()
    except RuntimeError as error:
        assert reason in str(error), (reason, str(error))
    else:
        raise AssertionError("unexpected success: " + reason)


def exchange(changes=None):
    master, slave = pty.openpty()
    try:
        tty.setraw(slave)
        out = io.StringIO()
        fixture = {"many": ["x" * 1000 for _ in range(9)]}

        def respond():
            # The published challenge is the machine rendezvous, not a sleep contract.
            end = time.monotonic() + 2
            while not out.getvalue() and time.monotonic() < end:
                time.sleep(0.001)
            challenge = json.loads(out.getvalue())
            reply = {**challenge, "facts": fixture, "observed_at": datetime.now(UTC).isoformat()}
            raw = json.dumps({**reply, **(changes or {})}).encode() + b"\n"
            while raw:
                raw = raw[os.write(master, raw):]

        with contextlib.redirect_stdout(out):
            child = threading.Thread(target=respond, daemon=True)
            child.start()
            value, _ = tick.Connector(slave).ask("serving")
            child.join(timeout=3)
        assert value == fixture and not child.is_alive()
    finally:
        os.close(master)
        os.close(slave)


def pipe_error(data, text, *, timeout=False):
    reader, writer = os.pipe()
    try:
        if data is not None:
            os.write(writer, data)
            os.close(writer)
            writer = None
        rejected(lambda: tick.read_frame(reader, time.monotonic() + (0.02 if timeout else 1)), text)
    finally:
        os.close(reader)
        if writer is not None:
            os.close(writer)


def fixture():
    worker = "a" * 8 + "-aaaa-aaaa-aaaa-" + "a" * 12
    rollout = "b" * 8 + "-bbbb-bbbb-bbbb-" + "b" * 12
    deployment = "c" * 8 + "-cccc-cccc-cccc-" + "c" * 12
    prefix = f"registry.cloudflare.com/{tick.ACCOUNT}/{tick.APP}@"
    image = prefix + "sha256:" + "1" * 64
    old = prefix + "sha256:" + "2" * 64
    clock = datetime.now(UTC).replace(microsecond=0)
    env = {
        "RELEASE_PAIR_MODE": "artifact-v1", "RELEASE_VERIFY_PHASE": "W-D",
        "RELEASE_VERIFY_DJANGO_SOURCE": "3" * 40, "RELEASE_EXPECTED_DJANGO_ARTIFACT": "4" * 64,
        "RELEASE_VERIFY_EXPIRES_AT": str(int(clock.timestamp()) + 120),
    }
    facts = {
        "account": tick.ACCOUNT, "worker_name": tick.WORKER, "app_id": tick.APP_ID,
        "applications": [{"id": tick.APP_ID, "name": tick.APP}],
        "app": {"id": tick.APP_ID, "name": tick.APP, "scheduling_policy": "default",
                "version": 3, "active_rollout_id": None, "configuration": {"image": image}},
        "deployment": {"id": deployment, "created_on": clock.isoformat().replace("+00:00", "Z"),
                       "versions": [{"version_id": worker, "percentage": 100}]},
        "version": {"id": worker, "resources": {"bindings": [
            {"name": key, "type": "plain_text", "text": value} for key, value in env.items()
        ]}},
        "rollouts": [{"id": rollout, "target_version": 3, "status": "completed",
                     "description": "ReaderPod protected django-first xxxxxx00",
                     "target_configuration": {"image": image}, "current_configuration": {"image": old}}],
        "instances": {"instances": [{"status": {"state": "running"}, "image": image}]},
    }
    proof = {
        "observed_at": (clock + timedelta(seconds=6)).isoformat(), "path": tick.BODY_PATH, "status": 200,
        "format": "markdown_v1", "content_sha256": "5" * 64, "body_bytes": 1600, "http_receipt": "6" * 64,
        "worker": worker, "rollout": rollout, "storage": "r2",
    }
    return facts, clock, proof, old


def acceptance():
    facts, clock, proof, old = fixture()
    live = tick.Provider(facts).running()
    signed = json.dumps({"source": live.source, "worker": live.worker,
                        "container_digest": live.image, "db": "postgresql"})
    end = clock + timedelta(seconds=5)
    step = {"started_at": clock.isoformat(), "completed_at": end.isoformat()}
    now = clock + timedelta(seconds=12)
    custody.signed_receipt(f"{end.isoformat()} {signed}", step, live, now, require_retired=False)
    rejected(lambda: custody.signed_receipt(f"{end.isoformat()} {signed}", step, live, now),
             "previous signed issuer may still be active")
    rejected(lambda: custody.signed_receipt(f"{now.isoformat()} {signed}", step, live, now,
                                           require_retired=False), "signed outcome outside")
    tick.ordinary_read(proof, live, now, end)
    rejected(lambda: tick.ordinary_read({**proof, "storage": "app-cache"}, live, now, end),
             "normal_r2_read_not_proven")
    rejected(lambda: tick.ordinary_read(None, live, now, end), "normal_r2_read_missing")
    facts["instances"]["instances"][0]["image"] = old
    rejected(lambda: tick.Provider(facts).running(), "exact_active_pair_not_proven")
    rejected(lambda: tick.Provider({**facts, "app_id": "elsewhere"}), "unverified_provider_scope")


def main():
    exchange()
    rejected(lambda: exchange({"phase": "forward"}), "misbound_provider_reply")
    rejected(lambda: exchange({"nonce": "0" * 32}), "misbound_provider_reply")
    rejected(lambda: exchange({"observed_at": "2020-01-01T00:00:00Z"}), "stale_provider_reply")
    pipe_error(None, "provider_reply_timeout", timeout=True)
    pipe_error(b"", "provider_reply_eof")
    pipe_error(b'{"nonce":1,"nonce":2}\n', "invalid_provider_frame")
    pipe_error(b'{}\n{}\n', "invalid_provider_frame")
    acceptance()
    print("PASS: 9KiB real PTY, wrong phase/nonce, stale/timeout/EOF, frame duplicates, signed/R2 and running exact pair")


if __name__ == "__main__":
    main()
