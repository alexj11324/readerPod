"""Run the reviewed release as one process so its diagnostic signer never leaves RAM."""
from pathlib import Path
import argparse
import importlib.util
import json
import os
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

from readerpod_release_signer import ReleaseSigner, OPERATOR_USER_AGENT

def load_gate():
    spec = importlib.util.spec_from_file_location("ordered", Path(__file__).with_name("readerpod-ordered-cloudflare-rollout.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

def need(ok, message):
    if not ok:
        raise RuntimeError(message)

def signed_proof(signer, phase, worker, nonce, gate):
    url, checked, ticket = signer.next_request(phase, worker, nonce=nonce)
    need(checked == nonce, "nonce is not current")
    request = urllib.request.Request(url, headers={
        "X-ReaderPod-Release-Ticket": ticket, "User-Agent": OPERATOR_USER_AGENT, "Accept": "application/json",
    })
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), gate.NoRedirect())
    try:
        with opener.open(request, timeout=18) as response:
            need(response.status == 200 and response.headers.get("Cache-Control") == "private, no-store", "private receipt missing")
            data = response.read(4097)
            need(len(data) <= 4096, "oversize private receipt")
            return json.loads(data)
    except urllib.error.HTTPError as error:
        raise RuntimeError("private release receipt not ready: HTTP "+str(error.code)) from None

def check_position(gate, plan, worker, digest):
    snap = gate.snapshot(gate.cf)
    need(snap["worker_version"] == worker and snap["app_path"] == plan["app_path"] and
         snap["container_image"] == gate.IMAGE_PREFIX + digest and snap["active_rollout_id"] is None,
         "unexpected serving Worker, image, rollout or application")

def rendered(infra, actor_vars, phase, signer, digest, gate):
    path = infra / "wrangler.jsonc"
    config = json.loads(path.read_text())
    need(config["name"] == gate.WORKER and config["vars"] == actor_vars, "unexpected Worker or changed stock configuration")
    need(all(not name.startswith(("RELEASE_", "READERPOD_CLERK_", "READERPOD_PREBIND_", "READERPOD_PUBLISHER_CAPTURE_"))
             for name in actor_vars), "unexpected prerelease flags")
    config["vars"].update(signer.worker_bindings(phase), RELEASE_PAIR_MODE="artifact-v1")
    config["version_metadata"] = {"binding": "RELEASE_VERSION"}
    containers = [v for v in config["containers"] if v["class_name"] == "DjangoBackendContainer"]
    need(len(containers) == 1, "exact Django runtime requirement")
    containers[0]["image"] = gate.IMAGE_PREFIX + digest
    containers[0].pop("image_build_context", None)
    return config

def command(infra, args, *, output=None):
    env = {k: v for k, v in os.environ.items() if k in
           {"HOME", "PATH", "CI", "CLOUDFLARE_API_TOKEN", "CLOUDFLARE_ACCOUNT_ID"}}
    if output is not None:
        env["WRANGLER_OUTPUT_FILE_PATH"] = str(output)
    # Private ticket/signing key do not reach subprocess environment or arguments.
    p = subprocess.run(["npm", "exec", "--yes", "--package=wrangler@4.173.1", "--", "wrangler", *args],
                       cwd=infra, env=env, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=100, check=False)
    need(p.returncode == 0, "pinned Wrangler operation failed")

def upload(infra, config, gate):
    with tempfile.TemporaryDirectory(prefix="readerpod-upload-") as pickup:
        receipt = Path(pickup) / "output.jsonl"
        with tempfile.NamedTemporaryFile(mode="w+", prefix=".paired-", suffix=".json", dir=infra) as f:
            json.dump(config, f)
            f.flush()
            command(infra, ["versions", "upload", "--config", f.name], output=receipt)
        need(receipt.is_file() and receipt.stat().st_size < 65536, "missing bounded Worker upload receipt")
        records = [json.loads(line) for line in receipt.read_text().splitlines() if line]
    selected = [r for r in records if r.get("type") == "version-upload"]
    need(len(selected) == 1 and selected[0].get("worker_name") == gate.WORKER and
         gate.gate.VERSION.fullmatch(selected[0].get("version_id", "")), "missing exact uploaded Worker version")
    return selected[0]["version_id"]

def activate(infra, worker):
    command(infra, ["versions", "deploy", worker+"@100%", "--yes"])

def pair(gate, plan, signer, phase, worker):
    expected = {**plan, "worker_version": worker, "container_digest": plan["to_digest"]}
    for attempt in range(7):
        try:
            return gate.verify(expected, probe=lambda nonce: signed_proof(signer, phase, worker, nonce, gate))
        except (RuntimeError, ValueError):
            if attempt == 6:
                break
            time.sleep(8)
    raise RuntimeError("new exact same-source Worker and Django pair did not prove ready")

def run(plan, change, w0_infra, w1_infra, migrate):
    gate = load_gate()
    need(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_REF") == "refs/heads/main" and
         os.environ.get("READERPOD_PROTECTED_RELEASE") == "production-approved" and
         plan["source"] == os.environ.get("GITHUB_SHA") and plan["change_id"] == change, "not reviewed main release")
    old, old_digest = plan["original_worker"], plan["from_digest"]
    need(gate.gate.VERSION.fullmatch(old) and gate.gate.DIGEST.fullmatch(old_digest) and
         gate.gate.DIGEST.fullmatch(plan["to_digest"]) and plan["to_digest"] != old_digest, "invalid old/new manifest")
    base = json.loads((w0_infra / "wrangler.jsonc").read_text())["vars"]
    need(base["CLERK_ISSUER"].endswith(".clerk.accounts.dev"), "release must preserve existing development issuer")
    check_position(gate, plan, old, old_digest)
    with ReleaseSigner(gate.OPERATOR_HOST, plan["source"], plan["artifact_id"]) as signer:
        w0 = upload(w0_infra, rendered(w0_infra, base, "W0-D", signer, old_digest, gate), gate)
        w1 = upload(w1_infra, rendered(w1_infra, base, "W-D", signer, plan["to_digest"], gate), gate)
        check_position(gate, plan, old, old_digest)  # uploads do not activate
        try:
            activate(w0_infra, w0)
            check_position(gate, plan, w0, old_digest)
            migrate()
            check_position(gate, plan, w0, old_digest)
            gate.apply(change, {**plan, "expected_worker_in_phase": w0}, "django-first")
            pair(gate, plan, signer, "W0-D", w0)
            check_position(gate, plan, w0, plan["to_digest"])
            activate(w1_infra, w1)
            ready = pair(gate, plan, signer, "W-D", w1)
            return ready
        except Exception:
            snap = gate.snapshot(gate.cf)
            if snap["app_path"] == plan["app_path"] and snap["active_rollout_id"] is None:
                if snap["worker_version"] == w1 and snap["container_image"] == gate.IMAGE_PREFIX + plan["to_digest"]:
                    activate(w0_infra, w0)
                    pair(gate, plan, signer, "W0-D", w0)
                elif snap["worker_version"] == w0 and snap["container_image"] == gate.IMAGE_PREFIX + old_digest:
                    activate(w0_infra, old)
                    check_position(gate, plan, old, old_digest)
            raise RuntimeError("paired release held; no schema or Container rollback was issued") from None

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--w0-infra", type=Path, required=True)
    parser.add_argument("--w1-infra", type=Path, required=True)
    parser.add_argument("--change", required=True)
    args = parser.parse_args()
    def migrate():
        url = os.environ.get("PROD_DATABASE_URL")
        need(url and os.environ.get("DJANGO_SECRET_KEY"), "required database authority missing")
        for mode in ("--apply", "--check"):
            code = subprocess.run(["python", "manage.py", "ensure_db_migrations", mode],
                                  cwd=args.w1_infra.parent / "backend", env={
                                      **{k: v for k, v in os.environ.items() if k in ("PATH", "DJANGO_SECRET_KEY")},
                                      "DATABASE_URL": url,
                                  },
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=110, check=False)
            need(code.returncode == 0, "additive migration gate failed")
    print(json.dumps(run(json.loads(args.manifest.read_text()), args.change, args.w0_infra.resolve(),
                         args.w1_infra.resolve(), migrate)))

if __name__ == "__main__":
    main()
