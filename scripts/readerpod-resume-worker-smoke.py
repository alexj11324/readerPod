from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch
import importlib.util
import json
import os
import re

path = Path(__file__).with_name("readerpod-resume-worker.py")
spec = importlib.util.spec_from_file_location("resume", path)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
old="210444c3-d9f3-4a89-8223-6a1ee0e975c7"
w0,w1 = [f"{c*8}-{c*4}-{c*4}-{c*4}-{c*12}" for c in "43"]
digest = "sha256:" + "1"*64
plan = dict(app_path="sample-app",source="a"*40,artifact_id="b"*64,to_digest=digest)

def trial(fault=None):
    state = {"worker": old, "digest": digest}
    calls = []
    class Pair:
        def load_gate(self):
            return gate
        def need(self, ok, reason):
            if not ok: raise RuntimeError(reason)
        def check_position(self, g, p, worker, d):
            assert g is gate and p == plan and worker == state["worker"] and d == state["digest"]
        def rendered(self, path, base, phase, signer, d, g):
            assert d == digest
            info=signer.worker_bindings(phase)
            assert info["RELEASE_VERIFY_DJANGO_SOURCE"]==plan["source"]
            assert "RELEASE_VERIFY_SECRET" not in info
            return phase
        def upload(self, path, phase, g):
            calls.append("upload:"+phase)
            return w0 if phase=="W0-D" else w1
        def activate(self, path, worker):
            calls.append("activate:"+worker[0])
            state["worker"]=worker
            if worker==w1 and fault=="unrelated":
                state["worker"]="externally-changed"
                raise RuntimeError("simulated concurrent actor")
    pair=Pair()
    gate=SimpleNamespace(
        OPERATOR_HOST="ops.example.test", IMAGE_PREFIX="verified-image@",
        gate=SimpleNamespace(VERSION=re.compile(r"[a-f0-9-]{36}"),DIGEST=re.compile(r"sha256:[0-9a-f]{64}")),
        cf=object(),
        snapshot=lambda _: dict(app_path=plan["app_path"],active_rollout_id=None,
                              container_image="verified-image@"+state["digest"],worker_version=state["worker"])
    )
    def health(g):
        calls.append("health")
        return fault!="deep"
    def require_running(g,p,worker):
        calls.append("running:"+worker[0])
        if fault=="no-running": raise RuntimeError("no running digest proof")
        assert state["worker"]==worker and state["digest"]==digest
    def prove(g,payload,p,signer,phase,worker):
        calls.append("paired:"+phase)
        assert state["worker"]==worker and p["source"]==plan["source"] and state["digest"]==digest
        if fault==phase: raise RuntimeError("synthetic typed receipt unavailable")
        return {"worker":worker,"source":p["source"],"container_digest":digest}
    with TemporaryDirectory() as tmp,patch.dict(os.environ,{"GITHUB_ACTIONS":"true","GITHUB_REF":"refs/heads/main",
            "READERPOD_PROTECTED_RELEASE":"production-approved"},clear=True):
        a,b=Path(tmp)/"w0",Path(tmp)/"w1"
        a.mkdir(); b.mkdir()
        (a/"wrangler.jsonc").write_text(json.dumps({"vars":{"CLERK_ISSUER":"https://existing.clerk.accounts.dev"}}))
        with patch.object(m.time,"sleep",return_value=None),patch.object(m.time,"time",return_value=1797357154-1 if fault=="cutoff" else 1797357154+1),patch.object(m,"load_pair",return_value=pair),patch.object(m,"public_deep",side_effect=health),patch.object(m,"require_running",side_effect=require_running),patch.object(m,"prove",side_effect=prove):
            try:
                receipt=m.run(plan,w1 if fault=="wrong-version" else old,a,b)
                assert not fault and receipt["worker"]==w1
            except RuntimeError:
                assert fault
    return state,calls

assert trial()[1]==["health","running:2","upload:W0-D","upload:W-D","running:2","activate:4","paired:W0-D","running:4","activate:3","paired:W-D"]
assert trial("deep")[1]==["health"] * 5
assert trial("no-running")[1]==["health","running:2"]
assert trial("cutoff")[1]==[]
assert trial("wrong-version")[1]==[]
s,c=trial("W0-D")
assert s["worker"]==w0 and "activate:3" not in c
s,c=trial("W-D")
assert s["worker"]==w0 and c[-2:]==["activate:4","health"]
assert trial("unrelated")[0]["worker"]=="externally-changed"
assert m.reason(RuntimeError("private release receipt not ready: HTTP 404"))=="readiness_http_404"
assert m.reason(RuntimeError("internal request or header that should not appear"))=="transport_held"
print("Worker-only resume: eight ordered success/deny/rollback scenarios, no mutation API or Django credentials available")

# Exercise the actual HTTP request constructors and deny behavior without egress.
from contextlib import contextmanager, redirect_stdout
from io import StringIO
from urllib.error import HTTPError

ua = "ReaderPod-Release-Verification/1.0"
actual_pair = m.load_pair()
transport_gate = SimpleNamespace(OPERATOR_HOST="ops.example.test", NoRedirect=object)
@contextmanager
def http_ok(req, timeout):
    assert req.get_header("User-agent") == ua and req.get_header("Accept") == "application/json"
    assert req.full_url.startswith("https://ops.example.test/v1/")
    assert req.get_method() == "GET"
    body = b'{"status":"ok"}'
    if req.full_url.endswith("/health/deep"):
        assert timeout == 45 and req.get_header("X-readerpod-release-ticket") is None
    else:
        assert timeout == 18 and req.get_header("X-readerpod-release-ticket") == "unit-test-ticket"
        body = b'{"nonce":"unit-test"}'
    yield SimpleNamespace(status=200, headers={"Cache-Control": "private, no-store"}, read=lambda n: body)

signer = SimpleNamespace(next_request=lambda *a, **k: (
    "https://ops.example.test/v1/ops/release-ready", "unit-test", "unit-test-ticket"))
with patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=http_ok)):
    assert m.public_deep(transport_gate)
    assert actual_pair.signed_proof(signer, "W0-D", w0, "unit-test", transport_gate) == {"nonce": "unit-test"}
def forbidden(req, timeout):
    assert req.get_header("User-agent") == ua
    raise HTTPError(req.full_url, 403, "sample untrusted response", {}, None)
out = StringIO()
with patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=forbidden)), redirect_stdout(out):
    assert m.public_deep(transport_gate) is False
    try:
        actual_pair.signed_proof(signer, "W0-D", w0, "unit-test", transport_gate)
        raise AssertionError("403 was not rejected")
    except RuntimeError as e:
        assert isinstance(e, actual_pair.ReleaseStepError) and e.reason == actual_pair.Reason.PROBE_403
        assert "sample untrusted response" not in str(e)
assert out.getvalue().strip() == "Public deep probe returned HTTP 403"
print("Safe release HTTP identity: public/typed headers and 403 rejection; no route or auth change")
@contextmanager
def non_object(req, timeout):
    yield SimpleNamespace(status=200, read=lambda n: b'["ok"]')
with patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=non_object)):
    assert m.public_deep(transport_gate) is False

# Same protected workflow manifest predicate, not a reimplemented oracle.
import subprocess
workflow = Path(__file__).resolve().parent.parent / ".github/workflows/resume-readerpod-worker.yml"
raw = workflow.read_text()
manifest_filter = re.search(r'jq -e --arg source "\$IMAGE_SOURCE" --arg w0 "\$W0" \'([\s\S]+?)\' \.readerpod-resume/manifest\.json', raw)
assert manifest_filter is not None
image_source = "d1448d53e4af99747726d2477418f61487f39610"
w0_source = "8a8f1b0c6349569facfc5d432446314191f5a36e"
matching = dict(source=image_source, w0_source=w0_source, change_id="RPOD-258-20261215",
                original_worker="35e40fa1-c85a-446d-8bea-0d74f191f4d3",
                app_path="/containers/applications/a03c8db2-aa89-47ab-939a-b02854a3196d",
                from_digest="sha256:30f2f54552665564c434732f0278c4582c6be6b73b4df9286b24bd1c3c514d8d",
                to_digest="sha256:1ed233ac1d4dc79ecbcde1a488ef822c7a13d45158f2c42b65385d835ba44868")
def manifest_ok(data):
    return subprocess.run(["jq","-e","--arg","source",image_source,"--arg","w0",w0_source,
                           manifest_filter.group(1)], input=json.dumps(data), text=True,
                          capture_output=True, check=False).returncode == 0
assert manifest_ok(matching)
assert all(not manifest_ok({**matching, k: "unexpected"}) for k in matching)

real_gate = actual_pair.load_gate()
app_id = matching["app_path"].split("/")[-1]
image = real_gate.IMAGE_PREFIX + matching["to_digest"]
def authority(versions):
    def get(method,path):
        assert method == "GET"
        if path == "/containers/applications":
            return [{"id":app_id, "name":real_gate.APP}]
        if path == matching["app_path"]:
            return {"id":app_id,"name":real_gate.APP,"scheduling_policy":"default","configuration":{"image":image}}
        assert path == f"/workers/scripts/{real_gate.WORKER}/deployments"
        return {"deployments":[{"created_on":"2026-12-15T17:33:25.635788Z", "versions":versions}]}
    return get
alone = [{"version_id":old,"percentage":100}]
with patch.object(real_gate, "cf", authority(alone)):
    actual_pair.check_position(real_gate, matching, old, matching["to_digest"])
for versions in ([{"version_id":w0,"percentage":100}], alone+[{"version_id":w0,"percentage":0}]):
    with patch.object(real_gate, "cf", authority(versions)):
        try:
            actual_pair.check_position(real_gate, matching, old, matching["to_digest"])
            raise AssertionError("unexpected Worker distribution accepted")
        except RuntimeError:
            pass
print("Exact workflow manifest rejects seven mismatches; competing 100% and appended 0% role blocked")


def ft_trial(fault=None):
    current = actual_pair.PRELAUNCH_INCUMBENT
    target = m.FT_TARGET
    state = {"worker": current, "app_revision": 137}
    trace = []
    app_path = "/containers/applications/" + "a03c8db2-aa89-47ab-939a-b02854a3196d"
    ft_plan = dict(
        app_path=app_path, source=m.FT_SOURCE, w0_source=actual_pair.PRELAUNCH_SOURCE, change_id=m.FT_CHANGE,
        original_worker=current, artifact_id=m.FT_ARTIFACT, from_digest=actual_pair.PRELAUNCH_OLD_IMAGE,
        to_digest=target,
    )
    if fault == "wrong-artifact":
        ft_plan["artifact_id"] = "0" * 64
    receipt = {
        "id": m.FT_ROLLOUT, "status": "completed", "target_version": 137,
        "description": "ReaderPod protected django-first " + m.FT_CHANGE,
        "current_configuration": {"image": "verified@" + ft_plan["from_digest"]},
        "target_configuration": {"image": "verified@" + target},
    }
    if fault == "wrong-rollout":
        receipt["description"] = "competing change"

    def private_get(method, path):
        assert method == "GET"
        trace.append("owned-get")
        if path == app_path:
            return {"version": 138 if fault == "wrong-version" else state["app_revision"]}
        assert path == app_path + "/rollouts/" + m.FT_ROLLOUT
        return receipt

    gate = SimpleNamespace(
        OPERATOR_HOST="ops.example.test", IMAGE_PREFIX="verified@", cf=private_get,
        snapshot=lambda receive: dict(app_path=app_path, active_rollout_id=None,
                                      container_image="verified@" + target, worker_version=state["worker"]),
    )

    def rendered(path, base, phase, signer, d, g):
        assert d == target and phase == "W-D"
        assert signer.worker_bindings(phase)["RELEASE_VERIFY_DJANGO_SOURCE"] == m.FT_SOURCE
        trace.append("render-W1")
        return phase

    def active(path, worker):
        trace.append("activate:" + worker)
        state["worker"] = "unrelated" if worker == w1 and fault == "unrelated" else worker

    def proof(g, p, signer, phase, worker, *, direct=False):
        trace.append("signed")
        assert direct and p["artifact_id"] == m.FT_ARTIFACT and phase == "W-D" and worker == w1
        if fault == "same-image-competing":
            state["app_revision"] = 138
        if fault in ("signed", "same-image-competing"):
            raise actual_pair.ReleaseStepError(actual_pair.Reason.PROBE_PAIR)
        return {"source": p["source"], "worker": worker, "container_digest": target}

    def running(g, p, worker):
        trace.append("running")
        if fault == "not-running":
            raise RuntimeError("target is configured but not running")

    def upload(path, phase, g):
        trace.append("upload-W1")
        assert phase == "W-D"
        return w1

    pair = SimpleNamespace(
        PRELAUNCH_INCUMBENT=current, PRELAUNCH_SOURCE=actual_pair.PRELAUNCH_SOURCE,
        PRELAUNCH_OLD_IMAGE=actual_pair.PRELAUNCH_OLD_IMAGE,
        PRELAUNCH_PREVIOUS_TICKET_EXPIRY=actual_pair.PRELAUNCH_PREVIOUS_TICKET_EXPIRY,
        load_gate=lambda: gate, check_position=actual_pair.check_position, need=actual_pair.need,
        rendered=rendered, activate=active, pair=proof, safe_reason=actual_pair.safe_reason, upload=upload,
    )
    env = dict(GITHUB_ACTIONS="true", GITHUB_REF="refs/heads/main",
               READERPOD_PROTECTED_RELEASE="production-approved",
               READERPOD_FT_OWNED_RESUME="" if fault == "unapproved" else "explicitly-approved")
    with TemporaryDirectory() as tmp, patch.dict(os.environ, env, clear=True):
        a = Path(tmp)
        (a / "wrangler.jsonc").write_text(json.dumps({"vars": {"CLERK_ISSUER": "https://example.clerk.accounts.dev"}}))
        with patch.object(m, "load_pair", return_value=pair), patch.object(m, "require_running", side_effect=running),              patch.object(m, "public_deep", side_effect=lambda _: trace.append("deep") or fault != "not-healthy"),              patch.object(m.time, "time", return_value=actual_pair.PRELAUNCH_PREVIOUS_TICKET_EXPIRY + 1):
            try:
                assert m.run_ft_forward(ft_plan, current, a, a)["worker"] == w1
                assert not fault
            except RuntimeError:
                assert fault
    return trace, state["worker"]


ft_trace, ft_worker = ft_trial()
assert ft_worker == w1
assert ft_trace == ["owned-get", "owned-get", "deep", "running", "render-W1", "upload-W1",
                    "running", "owned-get", "owned-get", "activate:" + w1, "signed"]
for fault in ("unapproved", "wrong-rollout", "wrong-version", "wrong-artifact", "not-healthy", "not-running"):
    ft_trace, ft_worker = ft_trial(fault)
    assert not any(t.startswith(("activate:", "upload")) for t in ft_trace)
    assert ft_worker == actual_pair.PRELAUNCH_INCUMBENT
assert ft_trial("signed")[1] == actual_pair.PRELAUNCH_INCUMBENT
assert ft_trial("unrelated")[1] == "unrelated"
ft_trace, ft_worker = ft_trial("same-image-competing")
assert ft_worker == w1
assert "activate:" + actual_pair.PRELAUNCH_INCUMBENT not in ft_trace
print("FT owned resume: one signed W1, exact running Container and rollout, negative and owned Worker rollback controls")
