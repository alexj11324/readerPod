"""Resume an already completed Django rollout without changing Django, settings, or schema."""
from pathlib import Path
import argparse
import importlib.util
import json
import os
import re
import time
import urllib.error
import urllib.request

from readerpod_release_signer import ReleaseSigner, OPERATOR_USER_AGENT


def load_pair():
    path = Path(__file__).with_name("readerpod-paired-release.py")
    spec = importlib.util.spec_from_file_location("pair_runtime", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def require_running(gate, plan, worker):
    app_path, application, deploy = gate.authority(gate.cf)
    fleet = gate.gate.normalize(
        gate.A, gate.WORKER, deploy, application, gate.cf("GET", app_path + "/instances-v2"),
    )
    app = fleet["container"]
    if not (app_path == plan["app_path"] and fleet["traffic"] == [{"version_id": worker, "percentage": 100}]
            and app["rollout_complete"] and app["configuration"]["image"] == gate.IMAGE_PREFIX + plan["to_digest"]
            and app["active_image_digests"] == [plan["to_digest"]] and app["running_instance_count"] >= 1):
        raise RuntimeError("stock Worker and running Django image are not the expected completed pair")


def public_deep(gate):
    # Only the normal unauthenticated service readiness route, not a user feed.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), gate.NoRedirect())
    url = "https://" + gate.OPERATOR_HOST + "/v1/health/deep"
    try:
        request = urllib.request.Request(url, headers={"User-Agent": OPERATOR_USER_AGENT, "Accept": "application/json"})
        with opener.open(request, timeout=45) as response:
            data = response.read(4097)
            return (response.status == 200 and len(data) <= 4096 and isinstance(body := json.loads(data), dict)
                    and body.get("status") == "ok")
    except urllib.error.HTTPError as exc:
        print(f"Public deep probe returned HTTP {exc.code}", flush=True)
        return False
    except (OSError, ValueError):
        print("Public deep probe had a transport or JSON error", flush=True)
        return False


def await_public_deep(gate):
    # A healthy on-demand instance can go idle before this reviewed resume.
    for attempt in range(5):
        if public_deep(gate):
            return True
        if attempt < 4:
            time.sleep(8)
    return False


def reason(exc):
    # Surface safe reason enums only; no response bodies, headers, or nonces.
    message = str(exc)
    http = re.fullmatch(r"private release receipt not ready: HTTP ([1-5][0-9]{2})", message)
    if http:
        return "readiness_http_" + http.group(1)
    known = {
        "private receipt missing": "missing_private_receipt",
        "oversize private receipt": "oversize_private_receipt",
        "unexpected Worker carries traffic": "worker_mismatch",
        "unexpected configured Container digest": "container_mismatch",
        "container fleet not yet converged or no running digest proof": "not_yet_running",
        "nonce/protocol/actual Django build/schema mismatch": "typed_receipt_mismatch",
        "pair shifted during proof": "state_shifted",
    }
    return known.get(message, "transport_held")


def prove(gate, pair, plan, signer, phase, worker, *, for_seconds=210):
    deadline = time.monotonic() + for_seconds
    expected = {**plan, "worker_version": worker, "container_digest": plan["to_digest"]}
    attempts = 0
    while time.monotonic() < deadline:
        attempts += 1
        try:
            receipt = gate.verify(expected, probe=lambda nonce: pair.signed_proof(signer, phase, worker, nonce, gate))
            print(f"{phase}: typed running OCI + Django source + schema verified (attempt {attempts})", flush=True)
            return receipt
        except (RuntimeError, ValueError, OSError) as exc:
            category = reason(exc)
            print(f"{phase}: wait {attempts}, {category}", flush=True)
            if category in ("worker_mismatch", "container_mismatch", "state_shifted"):
                raise RuntimeError("release scope changed before Worker activation") from None
            time.sleep(8)
    raise RuntimeError(phase + " did not return a verified serving pair within the readiness budget")


def run(plan, current, w0_infra, w1_infra):
    pair = load_pair()
    gate = pair.load_gate()
    stable = plan["to_digest"]
    pair.need(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_REF") == "refs/heads/main" and
              os.environ.get("READERPOD_PROTECTED_RELEASE") == "production-approved" and
              gate.gate.VERSION.fullmatch(current) and gate.gate.DIGEST.fullmatch(stable),
              "not the approved main resume")
    # Observed on the exact immutable current Worker 210444c3... via Cloudflare versions API.
    # Do not activate a second key while that deployed public capability could still accept a ticket.
    pair.need(current == "210444c3-d9f3-4a89-8223-6a1ee0e975c7" and time.time() >= 1797357154,
              "reviewed predecessor ticket capability has not expired")
    # Check the immutable control plane first. Public readiness may wake a cold slot.
    pair.check_position(gate, plan, current, stable)
    pair.need(await_public_deep(gate), "existing W0/D public deep health did not prove ready")
    require_running(gate, plan, current)
    print("Current stock Worker plus already-running exact Django verified", flush=True)

    base = json.loads((w0_infra / "wrangler.jsonc").read_text())["vars"]
    pair.need(base["CLERK_ISSUER"].endswith(".clerk.accounts.dev"), "resume must preserve the existing issuer")
    with ReleaseSigner(gate.OPERATOR_HOST, plan["source"], plan["artifact_id"], timeout_seconds=1200) as signer:
        w0 = pair.upload(w0_infra, pair.rendered(w0_infra, base, "W0-D", signer, stable, gate), gate)
        w1 = pair.upload(w1_infra, pair.rendered(w1_infra, base, "W-D", signer, stable, gate), gate)
        require_running(gate, plan, current)
        try:
            pair.activate(w0_infra, w0)
            pair.check_position(gate, plan, w0, stable)
            prove(gate, pair, plan, signer, "W0-D", w0)
            require_running(gate, plan, w0)
            pair.activate(w1_infra, w1)
            return prove(gate, pair, plan, signer, "W-D", w1)
        except Exception:
            state = gate.snapshot(gate.cf)
            if (state["app_path"] == plan["app_path"] and state["active_rollout_id"] is None and
                    state["container_image"] == gate.IMAGE_PREFIX + stable and state["worker_version"] == w1):
                pair.activate(w0_infra, w0)
                pair.check_position(gate, plan, w0, stable)
                pair.need(await_public_deep(gate), "stock Worker restore did not prove deep readiness")
                print("Restored only the compatible stock Worker; Django was not changed", flush=True)
            raise RuntimeError("worker-only resume held; no Django or database mutation was attempted") from None


FT_SOURCE = "eab04f4c70e094b358ff047d99da47357fbd566c"
FT_ARTIFACT = "29f0f4f779d94536da20790a01bf99e09ca54545416dd981cef0b4c5a795bfdd"
FT_TARGET = "sha256:07b1ccddace5782fba79246e8cf212f9f3abacbb40a6c3c3ae2a8a9c84087e25"
FT_ROLLOUT = "f7222426-2177-422f-826f-f4e965264499"
FT_CHANGE = "readerpod-ft-302-20261216"


def ft_owned_rollout(gate, plan):
    application = gate.cf("GET", plan["app_path"])
    receipt = gate.cf("GET", plan["app_path"] + "/rollouts/" + FT_ROLLOUT)
    pair_matches = (
        application.get("version") == receipt.get("target_version") == 137
        and application.get("active_rollout_id") is None
        and receipt.get("id") == FT_ROLLOUT and receipt.get("status") == "completed"
        and receipt.get("description") == "ReaderPod protected django-first " + FT_CHANGE
        and receipt.get("current_configuration", {}).get("image") == gate.IMAGE_PREFIX + plan["from_digest"]
        and receipt.get("target_configuration", {}).get("image") == gate.IMAGE_PREFIX + FT_TARGET
    )
    if not pair_matches:
        raise RuntimeError("Exact completed FT Container rollout is not owned")


def run_ft_forward(plan, current, w0_infra, w1_infra):
    pair = load_pair()
    gate = pair.load_gate()
    pair.need(
        os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_REF") == "refs/heads/main"
        and os.environ.get("READERPOD_PROTECTED_RELEASE") == "production-approved"
        and os.environ.get("READERPOD_FT_OWNED_RESUME") == "explicitly-approved"
        and current == plan.get("original_worker") == pair.PRELAUNCH_INCUMBENT
        and time.time() >= pair.PRELAUNCH_PREVIOUS_TICKET_EXPIRY
        and plan.get("w0_source") == pair.PRELAUNCH_SOURCE and plan.get("from_digest") == pair.PRELAUNCH_OLD_IMAGE
        and plan.get("source") == FT_SOURCE and plan.get("to_digest") == FT_TARGET
        and plan.get("artifact_id") == FT_ARTIFACT and plan.get("change_id") == FT_CHANGE,
        "not the reviewed FT Worker-only recovery",
    )
    pair.check_position(gate, plan, current, FT_TARGET)
    ft_owned_rollout(gate, plan)
    pair.need(public_deep(gate), "current FT Container deep readiness did not prove ready")
    require_running(gate, plan, current)
    base = json.loads((w0_infra / "wrangler.jsonc").read_text())["vars"]
    pair.need(base["CLERK_ISSUER"].endswith(".clerk.accounts.dev"), "resume must preserve the existing issuer")
    with ReleaseSigner(gate.OPERATOR_HOST, FT_SOURCE, FT_ARTIFACT, timeout_seconds=1200) as signer:
        w1 = pair.upload(w1_infra, pair.rendered(w1_infra, base, "W-D", signer, FT_TARGET, gate), gate)
        require_running(gate, plan, current)
        ft_owned_rollout(gate, plan)
        try:
            pair.activate(w1_infra, w1)
            pair.check_position(gate, plan, w1, FT_TARGET)
            return pair.pair(gate, plan, signer, "W-D", w1, direct=True)
        except Exception as failure:
            first = pair.safe_reason(failure)
            restored = "not_owned"
            try:
                state = gate.snapshot(gate.cf)
                if (
                    state["app_path"] == plan["app_path"] and state["active_rollout_id"] is None
                    and state["container_image"] == gate.IMAGE_PREFIX + FT_TARGET and state["worker_version"] == w1
                ):
                    # Same-image competing Container revisions do not
                    # qualify as our completed recovery position.
                    ft_owned_rollout(gate, plan)
                    pair.check_position(gate, plan, w1, FT_TARGET)
                    pair.activate(w0_infra, current)
                    pair.check_position(gate, plan, current, FT_TARGET)
                    restored = "exact_prior_worker"
            except Exception as recovery_error:
                restored = pair.safe_reason(recovery_error).value
            raise RuntimeError(f"FT worker-only resume held; reason={first.value}; recovery={restored}") from None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--current-worker", required=True)
    parser.add_argument("--w0-infra", type=Path, required=True)
    parser.add_argument("--w1-infra", type=Path, required=True)
    parser.add_argument("--ft-owned-forward", action="store_true")
    args = parser.parse_args()
    resume = run_ft_forward if args.ft_owned_forward else run
    print(json.dumps(resume(json.loads(args.manifest.read_text()), args.current_worker,
                         args.w0_infra.resolve(), args.w1_infra.resolve())))


if __name__ == "__main__":
    main()
