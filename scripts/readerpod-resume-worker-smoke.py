"""Offline tests for the retained paired rollback proof helpers."""
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
import importlib.util

pair_path = Path(__file__).with_name("readerpod-paired-release.py")
spec = importlib.util.spec_from_file_location("paired_runtime", pair_path)
actual_pair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(actual_pair)
m = actual_pair.load_resume_probe()
w0,w1 = [f"{c*8}-{c*4}-{c*4}-{c*4}-{c*12}" for c in "43"]
digest = "sha256:" + "1"*64
plan = {"app_path": "/containers/applications/fixture", "to_digest":digest}

# Exercise the actual HTTP request constructors and deny behavior without egress.
from contextlib import contextmanager, redirect_stdout
from io import BytesIO, StringIO
from urllib.error import HTTPError

ua = "ReaderPod-Release-Verification/1.0"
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

# An independently owned incumbent must still be the exact, complete and running pair.
def gate_with(active):
    app = {
        "rollout_complete": True, "configuration": {"image": "fixture@" + digest},
        "active_image_digests": [digest], "running_instance_count": 1,
    }
    app.update(active.get("app", {}))
    traffic = active.get("traffic", [{"version_id": w0, "percentage": 100}])
    scope = active.get("scope", plan["app_path"])
    def read(method, path):
        assert method == "GET" and path == scope + "/instances-v2"
        return [{"synthetic": True}]
    def normalize(account, worker, deployment, application, instances):
        assert account == "fixture" and worker == "fixture" and deployment == traffic
        assert application == app and instances == [{"synthetic": True}]
        return {"traffic": traffic, "container": app}
    return SimpleNamespace(A="fixture", WORKER="fixture", IMAGE_PREFIX="fixture@", cf=read,
         authority=lambda _: (scope, app, traffic), gate=SimpleNamespace(normalize=normalize))

m.require_running(gate_with({}), plan, w0)
for negative in (
    {"scope": "/containers/applications/not-the-incumbent"},
    {"traffic": [{"version_id": w1, "percentage": 100}]},
    {"traffic": [{"version_id": w0, "percentage": 100}, {"version_id":w1, "percentage":0}]},
    {"app": {"rollout_complete": False}},
    {"app": {"configuration": {"image": "fixture@sha256:" + "2"*64}}},
    {"app": {"active_image_digests": [digest, "sha256:" + "2"*64]}},
    {"app": {"running_instance_count": 0}},
):
    try:
        m.require_running(gate_with(negative), plan, w0)
    except RuntimeError:
        continue
    raise AssertionError("unproven incumbent must not pass rollback verification")

with patch.object(m, "public_deep", side_effect=(False, False, True)) as probe, patch.object(m.time, "sleep"):
    assert m.await_public_deep(transport_gate) and probe.call_count == 3
with patch.object(m, "public_deep", return_value=False) as probe, patch.object(m.time, "sleep"):
    assert not m.await_public_deep(transport_gate) and probe.call_count == 5


def bounded_rollback_readiness():
    ok = b'{"status":"ok"}'
    for rejected in ((503, ok), (200, b'{"status":"starting"}'), (200, ok.ljust(4097))):
        for ready_at in range(1, 7):
            responses = [rejected] * (ready_at - 1) + [(200, ok.ljust(4096))]

            @contextmanager
            def open_probe(request, timeout):
                assert request.full_url == "https://ops.example.test/v1/health/deep"
                assert request.get_header("User-agent") == ua and timeout == 45
                status, body = responses.pop(0)
                yield SimpleNamespace(status=status, read=BytesIO(body).read)

            with patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=open_probe)), \
                 patch.object(m.time, "sleep") as pause:
                assert m.await_public_deep(transport_gate) == (ready_at <= 5), ready_at
            assert len(responses) == max(0, ready_at - 5)
            assert pause.call_count == min(4, ready_at - 1)


bounded_rollback_readiness()
print("Paired rollback probe: exact sole Worker, completed running image and bounded public readiness")
