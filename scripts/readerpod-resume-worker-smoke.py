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
old="c8e3e9ff-ad16-48b9-beb8-1268a7734f53"
w0,w1 = [f"{c*8}-{c*4}-{c*4}-{c*4}-{c*12}" for c in "23"]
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
        with patch.object(m.time,"sleep",return_value=None),patch.object(m.time,"time",return_value=1797355651-1 if fault=="cutoff" else 1797355651+1),patch.object(m,"load_pair",return_value=pair),patch.object(m,"public_deep",side_effect=health),patch.object(m,"require_running",side_effect=require_running),patch.object(m,"prove",side_effect=prove):
            try:
                receipt=m.run(plan,w1 if fault=="wrong-version" else old,a,b)
                assert not fault and receipt["worker"]==w1
            except RuntimeError:
                assert fault
    return state,calls

assert trial()[1]==["health","running:c","upload:W0-D","upload:W-D","running:c","activate:2","paired:W0-D","running:2","activate:3","paired:W-D"]
assert trial("deep")[1]==["health"] * 5
assert trial("no-running")[1]==["health","running:c"]
assert trial("cutoff")[1]==[]
assert trial("wrong-version")[1]==[]
s,c=trial("W0-D")
assert s["worker"]==w0 and "activate:3" not in c
s,c=trial("W-D")
assert s["worker"]==w0 and c[-2:]==["activate:2","health"]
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
        assert str(e) == "private release receipt not ready: HTTP 403"
assert out.getvalue().strip() == "Public deep probe returned HTTP 403"
print("Safe release HTTP identity: public/typed headers and 403 rejection; no route or auth change")
@contextmanager
def non_object(req, timeout):
    yield SimpleNamespace(status=200, read=lambda n: b'["ok"]')
with patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=non_object)):
    assert m.public_deep(transport_gate) is False
