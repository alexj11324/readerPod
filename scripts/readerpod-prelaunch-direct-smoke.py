"""Actual controller under a closed synthetic platform; no calls or credentials."""
import importlib.util
import json
import os
import subprocess
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
path=Path(__file__).with_name("readerpod-paired-release.py")
spec=importlib.util.spec_from_file_location("release",path)
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
current = m.current_capability
old="99999999-9999-4999-8999-999999999999"; d0="sha256:"+"9"*64; d1="sha256:"+"1"*64
base_source="9"*40
base_schema="sha256:"+"f"*64
base_app="/fixture-app"
w1="11111111-1111-4111-8111-111111111111"
owned="22222222-2222-4222-8222-222222222222"
competing="44444444-4444-4444-8444-444444444444"
rollback="33333333-3333-4333-8333-333333333333"
plan={"original_worker":old,"w0_source":base_source,"from_digest":d0,"to_digest":d1,
      "source":"a"*40,"change_id":"fixture-review","artifact_id":"d"*64,
      "migration_leaf_digest":base_schema,"app_path":base_app,"account_id":"fixture-account","worker_name":"fixture-worker"}
env={"GITHUB_ACTIONS":"true","GITHUB_REF":"refs/heads/main","READERPOD_PROTECTED_RELEASE":"production-approved",
     "READERPOD_PRELAUNCH_DIRECT":"explicitly-approved","GITHUB_SHA":plan["source"], "GITHUB_REPOSITORY":m.custody.REPOSITORY,"REVIEWED_TARGET":"exact-fixture","GITHUB_RUN_ID":"1234"}
STARTUP_FAILURES = {
    "cached_health": "proof_not_private",
    "wrong_health": "candidate_django_http_unconfirmed",
    "startup_timeout": "timeout",
    "startup_ownership": "competing_rollout",
    "startup_budget": "proof_deadline_exhausted",
}

def incumbent_clerk_pair_controls():
    stock_config = json.loads((path.parent.parent / "infra" / "wrangler.jsonc").read_text())
    production = "https://clerk.getreaderpod.app"
    development = "https://relaxed-oriole-2742.clerk.accounts.dev"

    def configured(issuer):
        return {
            **stock_config,
            "vars": {**stock_config["vars"], "CLERK_ISSUER": issuer,
                     "CLERK_JWKS_URL": issuer + "/.well-known/jwks.json"},
        }

    def rejects(fn, *args):
        try:
            fn(*args)
        except RuntimeError:
            return
        raise AssertionError("unbound issuer or issuer transition was accepted")

    prod, dev = configured(production), configured(development)
    for same in (prod, dev):
        current.check_config(same, same)
        m.require_incumbent_clerk_pair(same["vars"])
    for prior, target in ((dev, prod), (prod, dev)):
        rejects(current.check_config, prior, target)
        rejects(m.require_incumbent_clerk_pair, {
            **prior["vars"], "CLERK_JWKS_URL": target["vars"]["CLERK_JWKS_URL"],
        })
    for invalid in ("http://clerk.getreaderpod.app", production + "/", production + "?alternate=1",
                    "https://clerk.getreaderpod.app@alternate.invalid", ""):
        rejects(m.require_incumbent_clerk_pair, configured(invalid)["vars"])


incumbent_clerk_pair_controls()


def trial(fault=None,override=None,*,race=False,cold=False,fleet_case=None):
    state=dict(worker=old,do_worker=old,image=d0,rollout=None,app_version=137); calls=[]; observed=dict(plan,**(override or {}))
    receipt_reads, startup_reads, fleet_reads = [], [], []
    class Signer:
        def __init__(self,*a,**kw):pass
        def __enter__(self):return self
        def __exit__(self,*a):return False
    gate=SimpleNamespace(cf=None,IMAGE_PREFIX="fixture@",OPERATOR_HOST="fixture.invalid", A="fixture-account",
        WORKER="fixture-worker", gate=SimpleNamespace(DIGEST=m.re.compile(r"sha256:[a-f0-9]{64}"),
        VERSION=m.re.compile(r"[a-f0-9-]{36}"),
        normalize=lambda *_: {"traffic":[{"version_id":state["worker"],"percentage":100}],
                              "container":{"rollout_complete": True, "active_image_digests": [state["image"]],
                                           "configuration":{"image":"fixture@"+state["image"]},
                                           "running_instance_count": 1}}))
    if race:
        # Exercise the real signer, ordered verifier and exact pair evaluator.
        gate = m.load_gate()
        gate.OPERATOR_HOST = "fixture.invalid"
        gate.A = gate.gate.ACCOUNT = plan["account_id"]
        gate.WORKER = gate.gate.WORKER = plan["worker_name"]
        gate.IMAGE_PREFIX = f"registry.cloudflare.com/{gate.A}/{gate.APP}@"
    def snapshot(_):
        return dict(app_path=plan["app_path"],worker_version=state["worker"],active_rollout_id=state["rollout"],
           container_image=gate.IMAGE_PREFIX+state["image"],app_version=state["app_version"])
    def cf(method, route, *, timeout=None):
        assert method == "GET"
        if route == plan["app_path"] + "/instances-v2":
            fleet_reads.append(state["worker"])
            def instance(image, state="running"):
                return {"status":{"state":state}, "image":gate.IMAGE_PREFIX+image}
            if fleet_case and state["worker"] == w1:
                if not signed:
                    # A genuine HTTP-ready process can precede provider running evidence.
                    # No release should fail this unused pre-proof snapshot or wait on it.
                    return [instance(d1, "provisioning")]
                if fleet_case == "none":
                    return []
                if fleet_case == "wrong":
                    return [instance(d0)]
                if fleet_case == "mixed":
                    return [instance(d0), instance(d1)]
                if fleet_case in ("unhealthy", "unknown"):
                    return [instance(d1), instance(d1, fleet_case)]
                if fleet_case == "ownership":
                    state["app_version"] += 1
            return [instance(state["image"])]
        if route == plan["app_path"] + "/rollouts/" + rollback:
            return {"id": rollback, "target_version": 139, "status": "completed",
                    "description": "ReaderPod protected rollback-django " + plan["change_id"] + " run:1234",
                    "current_configuration": {"image": gate.IMAGE_PREFIX + d1},
                    "target_configuration": {"image": gate.IMAGE_PREFIX + d0}}
        assert route == plan["app_path"] + "/rollouts/" + owned
        receipt_reads.append(state["worker"])
        if fault == "worker_races_ownership_read" and state["worker"] == w1 and "typed-proof" in calls:
            state["worker"] = "unrelated"
        return {
            "id": owned, "target_version": 138, "status": "completed",
            "description": "ReaderPod protected django-first " + (
                "unrelated-operation" if fault == "wrong_operation" and state["worker"] == w1 and "typed-proof" in calls else plan["change_id"]
            ),
            "current_configuration": {"image": gate.IMAGE_PREFIX + d0},
            "target_configuration": {"image": gate.IMAGE_PREFIX + d1},
        }
    def authority(get):
        assert race or get is cf
        return plan["app_path"], {
            "name":gate.APP if race else "fixture", "scheduling_policy":"default",
            "version": state["app_version"], "active_rollout_id": state["rollout"],
            "configuration": {"image": gate.IMAGE_PREFIX + state["image"]},
        }, {"id":"12121212-1212-4121-8121-121212121212",
            "versions": [{"version_id": state["worker"], "percentage": 100}]}
    gate.snapshot,gate.cf,gate.authority=snapshot,cf,authority
    def apply(change,p,phase):
        assert p["expected_worker_in_phase"]==state["worker"]==old
        assert p["from_digest"]==state["image"]
        expected_revision = 138 if phase == "rollback-django" else 137
        assert p["expected_app_version"] == state["app_version"] == expected_revision
        assert p.get("rollback_run_id") == ("1234" if phase == "rollback-django" else None)
        calls.append(phase)
        if fault=="before_receipt" and phase=="django-first":
            state["image"]=d1
            raise RuntimeError("ambiguous lost apply response")
        state["image"]=p["to_digest"]
        state["app_version"]+=1
        if fault=="competing_rollout" and phase=="django-first":state["rollout"]=competing
        return {"rollout_id":owned if phase=="django-first" else rollback}
    gate.apply=apply
    def render(p,base,phase,signer,digest,g):
        assert phase=="W-D" and digest==d1
        return {}
    def upload(_p, config, _g):
        assert config["triggers"]["crons"] == [current.QUARTER_HOUR]
        calls.append("upload-W1")
        return w1
    def activate(p,worker,*,immediate_do_update=False):
        if worker == w1 and cold:
            assert not startup_reads and not fleet_reads
        state["worker"]=worker
        if immediate_do_update:
            state["do_worker"]=worker
        calls.append("activate-W1" if worker==w1 else "restore-incumbent")
        if worker == old and fault == "competing_revision_after_worker_restore":
            state["app_version"] += 1
    def prove(g,p,signer,phase,worker,*,direct,recheck_owner=None,native=False):
        assert direct and native
        assert (state["worker"],state["image"],phase)==(w1,d1,"W-D")
        calls.append("typed-proof")
        if fault=="other_worker":state["worker"]="unrelated"
        if fault in ("same_image_competing_revision", "success_pair_competing_revision"):
            state["app_version"] += 1
        if fault and fault not in ("after_activate_schedule_drift", "success_pair_competing_revision"):
            raise RuntimeError("synthetic readiness unavailable")
        return {"worker":worker}
    from contextlib import ExitStack
    with ExitStack() as stack:
        stack.enter_context(patch.dict(os.environ,{k:v for k,v in env.items() if k!="READERPOD_PRELAUNCH_DIRECT" or fault!="no_opt_in"},clear=True))
        def restored(g,p,w,d):
            assert (state["worker"],state["do_worker"],state["image"],w,d)==(old,old,d0,old,d0)
            calls.append("restored-health")
            if fault=="rollback_failure":raise RuntimeError("private-artifact DO NOT PRINT")
            if fault=="after_deep_competing_revision":state["app_version"] += 1
        if race:
            from contextlib import contextmanager
            from email.message import Message
            elapsed, signed, arrivals = [0.0], [], []
            @contextmanager
            def opener(req, timeout):
                if req.full_url == "https://fixture.invalid/health":
                    actual = w1 if not startup_reads or len(arrivals) >= 3 else old
                    arrivals.append(actual)
                    headers = Message()
                    headers.add_header("Cache-Control", "private, no-store")
                    headers.add_header("X-ReaderPod-Worker-Version", actual)
                    yield SimpleNamespace(status=200, headers=headers)
                    return
                assert req.full_url.startswith("https://fixture.invalid/v1/ops/release-ready?nonce=")
                nonce = req.full_url.split("=")[1]
                purpose = req.get_header("X-readerpod-release-purpose")
                ticket = req.get_header("X-readerpod-release-ticket")
                if purpose == "ready":
                    assert (state["worker"], state["image"], state["app_version"]) == (w1, d1, 138)
                    assert receipt_reads == [old, w1] and not fleet_reads and arrivals == [w1]
                    assert ticket and not startup_reads and not signed
                    startup_reads.append(timeout)
                    # 49871123225: W1 serves HTTPS but its RPC still executes W0.
                    if state["do_worker"] != w1:
                        raise m.urllib.error.HTTPError(req.full_url, 503, "stale DO code", {}, None)
                    if fault == "startup_timeout":
                        elapsed[0] += timeout
                        raise TimeoutError()
                    if cold:
                        assert timeout >= 29.605
                        elapsed[0] += 29.605
                    headers = {"Cache-Control": "public, max-age=60" if fault == "cached_health" else "private, no-store"}
                    if fault == "startup_ownership":
                        state["app_version"] += 1
                    body = dict(nonce=nonce, workerVersion=old if fault == "wrong_health" else w1)
                    yield SimpleNamespace(status=200, headers=headers, read=lambda n: json.dumps(body).encode())
                    return
                assert purpose == "native-proof" and ticket and startup_reads == [45]
                signed.append((nonce, req.get_header("X-readerpod-release-ticket")))
                if len(signed) == 1:
                    assert arrivals == [w1, old, old, w1] and not fleet_reads
                    if not fleet_case:
                        # 49831556478: two old, then new health, then a signed GET to old.
                        elapsed[0] += 4.794
                        if fault == "revision_drift":
                            state["app_version"] += 1
                        raise m.urllib.error.HTTPError(req.full_url, 404, "masked", {}, None)
                else:
                    assert not fleet_case and len(signed) == 2 and len(arrivals) == 5
                    assert receipt_reads == [old, w1, w1, w1] and not fleet_reads
                    assert calls[-1] == "recheck-main"
                    assert signed[0][0] != nonce and signed[0][1] != signed[1][1]
                if cold:
                    # The exact old controller timed out here; the same open app now has only
                    # the 5.198 s PostgreSQL/migration portion left, not the cold ingress delay.
                    needed = 5.198 + (0 if startup_reads else 29.605)
                    elapsed[0] += min(timeout, needed)
                    if needed > timeout:
                        raise TimeoutError()
                if fault == "second_404":
                    raise m.urllib.error.HTTPError(req.full_url, 404, "masked", {}, None)
                if fault == "second_timeout":
                    raise TimeoutError()
                proof = dict(nonce=nonce, workerVersion=w1, djangoSource=plan["source"],
                             djangoArtifact=plan["artifact_id"], migrationLeafDigest=base_schema,
                             pendingMigrations=0, dbVendor="postgresql")
                yield SimpleNamespace(status=200, headers={"Cache-Control":"private, no-store"},
                                      read=lambda n: json.dumps(proof).encode())
            stack.enter_context(patch.object(m.time, "monotonic", side_effect=lambda: elapsed[0]))
            stack.enter_context(patch.object(m.time, "sleep", side_effect=lambda t: elapsed.__setitem__(0, elapsed[0]+t)))
            stack.enter_context(patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=opener)))
        else:
            stack.enter_context(patch.object(m, "ReleaseSigner", Signer))
            stack.enter_context(patch.object(m, "pair", prove))
            stack.enter_context(patch.object(m, "await_django_http"))
            stack.enter_context(patch.object(m, "await_worker_arrival"))
        for name,val in dict(prove_restored_incumbent=restored,load_gate=lambda:gate,rendered=render,upload=upload,activate=activate).items():
            stack.enter_context(patch.object(m,name,val))
        def incumbent(_gate, _baseline, _capability):
            assert (state["worker"], state["image"]) == (old, d0)
            if fault == "initial_schedule_drift":
                raise RuntimeError("not exact schedules")
            return state["app_version"]
        schedule_reads = []
        def schedules(_gate):
            schedule_reads.append(state["worker"])
            if fault == "before_activate_schedule_drift":
                raise RuntimeError("not exact schedules")
            if fault == "after_activate_schedule_drift" and state["worker"] == w1 and "typed-proof" in calls:
                raise RuntimeError("not exact schedules")
        def bindings(_gate, worker, *, assets_declared):
            assert assets_declared == ("assets" in config)
            return {"binding": worker if fault == "binding_drift" else "unchanged"}
        for name, val in dict(schedules_unchanged=schedules, binding_inventory=bindings).items():
            stack.enter_context(patch.object(current,name,val))
        p=path.parent.parent/"infra"
        w0=Path(stack.enter_context(tempfile.TemporaryDirectory()))
        config=json.loads((p/"wrangler.jsonc").read_text())
        config["triggers"]["crons"]=[current.QUARTER_HOUR]
        (w0/"wrangler.jsonc").write_text(json.dumps(config))
        live = m.custody.Serving(old,"13131313-1313-4131-8131-131313131313",
            m.datetime(2026,12,14,tzinfo=m.UTC),base_source,"8"*64,1797220000,d0,"sha256:"+"b"*64,137,
            "14141414-1414-4141-8141-141414141414","fixture-origin")
        baseline = SimpleNamespace(live=live, anchor=live, deployment_run=1021,
                                   manifest={key: plan[key] for key in ("app_path","account_id","worker_name","migration_leaf_digest")})
        def resolve(*_):
            if fault == "still_live":
                raise RuntimeError("prior signer remains active")
            return baseline
        def main_position(*_):
            if race and fault == "startup_budget" and startup_reads and not signed:
                elapsed[0] = 211
            if race and signed:
                calls.append("recheck-main")
                if fault == "reserve_exhausted":
                    elapsed[0] = 69
            if (fault == "canonical_changed" and calls == ["upload-W1"]) or (
                fault == "canonical_changed_before_worker" and calls == ["upload-W1","django-first"]
            ):
                raise RuntimeError("canonical head moved")
        for name, val in dict(resolve=resolve, require_target=lambda *_: (config,config), check_live=incumbent,
                              require_current_main=main_position).items():
            stack.enter_context(patch.object(m.custody,name,val))
        from contextlib import redirect_stdout
        from io import StringIO
        emitted = stack.enter_context(redirect_stdout(StringIO()))
        try:
            r=m.run_prelaunch_direct(observed,plan["change_id"],w0,p)
            assert r["worker"]==w1 and fault is None and not override
            if fleet_case:
                assert fleet_case == "delayed" and r["container_digest"] == d1 and r["db"] == "postgresql"
        except RuntimeError as error:
            if fleet_case == "delayed":
                raise AssertionError("pre-proof fleet status must not prevent a signed read") from error
            assert fault or override or fleet_case
            assert isinstance(error,m.DirectReleaseHold)
            assert "private-artifact" not in str(error)
            assert "synthetic readiness" not in str(error)
            if fault in STARTUP_FAILURES:
                assert f"stage=await_django_http reason={STARTUP_FAILURES[fault]}" in str(error)
            elif fleet_case == "ownership":
                assert "stage=verify_signed_pair reason=competing_rollout" in str(error)
                assert "rollback_stage=restore_worker rollback_reason=competing_rollout" in str(error)
            elif fleet_case:
                assert "stage=verify_signed_pair reason=running_digest_not_proven" in str(error)
            elif race:
                expected_reason = {"second_404":"proof_http_404", "second_timeout":"timeout",
                                   "revision_drift":"competing_rollout", "reserve_exhausted":"proof_deadline_exhausted"}
                assert f"reason=proof_http_404 latest_reason={expected_reason[fault]}" in str(error)
            if fault=="proof_fail":
                assert "stage=verify_signed_pair reason=operation_failed rollback=exact_incumbent_deep_ready" in str(error)
            if fault=="rollback_failure":
                assert "stage=verify_signed_pair reason=operation_failed" in str(error)
                assert "rollback_stage=prove_restored_deep_readiness rollback_reason=operation_failed" in str(error)
            if fault=="competing_rollout":
                assert "stage=converge_django reason=competing_rollout rollback=rollback_not_owned" in str(error)
            if fault in ("same_image_competing_revision", "success_pair_competing_revision",
                         "worker_races_ownership_read", "wrong_operation"):
                assert "rollback_stage=restore_worker rollback_reason=competing_rollout" in str(error)
            if fault == "competing_revision_after_worker_restore":
                assert "rollback_stage=verify_restored_worker rollback_reason=competing_rollout" in str(error)
        result = [json.loads(line) for line in emitted.getvalue().splitlines() if line.startswith("{")]
        if fault in STARTUP_FAILURES:
            assert startup_reads == [45] and not signed and arrivals == [w1]
        elif fleet_case:
            expected_fleet_reads = [w1] if fleet_case in ("delayed", "ownership") else [w1, old]
            assert startup_reads == [45] and len(signed) == 1 and fleet_reads == expected_fleet_reads
        elif race:
            assert calls.count("recheck-main") == 1 and startup_reads == [45]
            assert len(signed) == (1 if fault in ("revision_drift", "reserve_exhausted") else 2)
        if (fault in ("proof_fail","canonical_changed_before_worker","second_404","second_timeout","reserve_exhausted")
                or fault in STARTUP_FAILURES and fault != "startup_ownership"
                or fleet_case in ("none", "mixed", "wrong", "unhealthy", "unknown")):
            assert len(result) == 1
            assert result[0]["restored"] == {
                "worker":old,"deployment":"12121212-1212-4121-8121-121212121212", "rollout":rollback,
                "revision":139,"source":base_source,"artifact":"8"*64,"image":d0,"app_path":base_app,
                "change":plan["change_id"],
            }
            assert result[0]["event"] == "readerpod_verified_rollback_v1" and result[0]["run"] == 1234
            assert result[0]["origin"] == {
                "run":1021,"deployed_at":"2026-12-14T00:00:00+00:00","rollout":"14141414-1414-4141-8141-141414141414",
            }
        else:
            assert result == []
    return state,calls
def signed_race(fault):
    _, calls = trial(fault, race=True)
    expected = ["upload-W1", "django-first", "activate-W1", "recheck-main"]
    if fault and fault != "revision_drift":
        expected += ["restore-incumbent", "rollback-django", "restored-health"]
    assert calls == expected

for fleet_case in ("delayed", "none", "mixed", "wrong", "unhealthy", "unknown", "ownership"):
    state, calls = trial(race=True, cold=True, fleet_case=fleet_case)
    if fleet_case in ("delayed", "ownership"):
        assert (state["worker"], state["image"], state["app_version"]) == (
            w1, d1, 139 if fleet_case == "ownership" else 138)
        assert calls == ["upload-W1", "django-first", "activate-W1"]
    else:
        assert (state["worker"], state["do_worker"], state["image"]) == (old, old, d0)
        assert calls[-3:] == ["restore-incumbent", "rollback-django", "restored-health"]

for scenario in (None, "second_404", "second_timeout", "revision_drift", "reserve_exhausted"):
    signed_race(scenario)

def django_startup(fault):
    state, calls = trial(fault, race=True, cold=True)
    expected = ["upload-W1", "django-first", "activate-W1"]
    if not fault:
        assert (state["worker"], state["do_worker"], state["image"]) == (w1,w1,d1)
        expected += ["recheck-main"]
    elif fault == "startup_ownership":
        assert (state["worker"], state["image"], state["app_version"]) == (w1, d1, 139)
    else:
        assert (state["worker"], state["do_worker"], state["image"]) == (old,old,d0)
        expected += ["restore-incumbent", "rollback-django", "restored-health"]
    assert calls == expected

for scenario in (None, *STARTUP_FAILURES):
    django_startup(scenario)

# The shallow probe cannot consume the whole convergence budget even when the
# opener ignores its socket timeout; the real wall alarm must interrupt it.
def delayed_startup(*args, **kwargs):
    m.time.sleep(0.2)
    raise AssertionError("late startup response must not be read")


with patch.object(m, "DJANGO_READINESS_HTTP_SECONDS", 0.02), \
     patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=delayed_startup)):
    time_limit = m.ProofBudget(1)
    fixture_gate = m.load_gate()
    with m.ReleaseSigner(fixture_gate.OPERATOR_HOST, plan["source"], plan["artifact_id"]) as signer, \
         m.enforce_proof_deadline(time_limit):
        try:
            m.await_django_http(fixture_gate, time_limit, signer, w1)
            raise AssertionError("startup deadline did not fire")
        except m.ReleaseStepError as error:
            assert error.reason == m.Reason.TIMEOUT
        assert m.signal.getitimer(m.signal.ITIMER_REAL)[0] > 0
assert m.signal.getitimer(m.signal.ITIMER_REAL) == (0, 0)

assert trial()[1]==["upload-W1","django-first","activate-W1","typed-proof"]
s,c=trial("proof_fail");assert (s["worker"],s["image"])==(old,d0) and c[-3:]==["restore-incumbent","rollback-django","restored-health"]
s,c=trial("before_receipt"); assert s["image"]==d1 and c==["upload-W1","django-first"]
s,c=trial("competing_rollout");assert s["rollout"]==competing and c==["upload-W1","django-first"]
s,c=trial("other_worker");assert s["worker"]=="unrelated" and c[-1]=="typed-proof"
for fault in ("same_image_competing_revision", "success_pair_competing_revision"):
    s,c=trial(fault)
    assert (s["worker"],s["image"],s["app_version"],s["rollout"]) == (w1,d1,139,None)
    assert c == ["upload-W1","django-first","activate-W1","typed-proof"]  # No rollback writes.
s,c=trial("worker_races_ownership_read")
assert (s["worker"],s["image"],s["app_version"]) == ("unrelated",d1,138)
assert c == ["upload-W1","django-first","activate-W1","typed-proof"]
s,c=trial("wrong_operation")
assert (s["worker"],s["image"]) == (w1,d1) and c[-1] == "typed-proof"
s,c=trial("competing_revision_after_worker_restore")
assert (s["worker"],s["image"],s["app_version"],s["rollout"]) == (old,d1,139,None)
assert c[-1] == "restore-incumbent" and "rollback-django" not in c
assert trial("no_opt_in")[1]==trial("still_live")[1]==[]
assert trial("canonical_changed")[1] == ["upload-W1"]
assert trial("canonical_changed_before_worker")[1] == ["upload-W1","django-first","rollback-django","restored-health"]
assert trial(override={"w0_source":"0"*40})[1]==trial(override={"from_digest":d1})[1]==[]
assert trial(override={"original_worker":"bc037095-0b54-4ef3-abe3-183ffde0f0e4"})[1]==[]
assert trial(override={"from_digest":"sha256:1ed233ac1d4dc79ecbcde1a488ef822c7a13d45158f2c42b65385d835ba44868"})[1]==[]
trial("rollback_failure")
s,c=trial("after_deep_competing_revision"); assert s["app_version"]==140 and c[-1]=="restored-health"
def versions_only_commands():
    import tempfile

    observed = []
    simulation_gate = SimpleNamespace(WORKER="fixture-worker",gate=SimpleNamespace(VERSION=m.re.compile(r"[a-f0-9-]{36}")))
    config = {"triggers":{"crons":[current.QUARTER_HOUR]}}
    def command(_infra,args,*,output=None):
        observed.append(args)
        if output is not None:
            assert args[:3] == ["versions","upload","--config"]
            assert m.json.loads(Path(args[-1]).read_text()) == config
            output.write_text(m.json.dumps({"type":"version-upload","worker_name":"fixture-worker","version_id":w1}))
    with tempfile.TemporaryDirectory() as path, patch.object(m,"command",side_effect=command):
        assert m.upload(Path(path),config,simulation_gate)==w1
        m.activate(Path(path),w1)
        m.activate(Path(path),w1,immediate_do_update=True)
        m.activate(Path(path),old,immediate_do_update=True)
    assert observed[0][:2] == ["versions","upload"]
    assert observed[1:] == [
        ["versions","deploy",w1+"@100%","--yes"],
        ["versions","deploy",w1+"@100%","--yes","--durable-objects-code-update-mode","immediate"],
        ["versions","deploy",old+"@100%","--yes","--durable-objects-code-update-mode","immediate"],
    ]


versions_only_commands()
scope=m.load_gate()
for method, scope_path in (
    ("PUT",f"/workers/scripts/{scope.WORKER}/schedules"),
    ("POST",f"/workers/scripts/{scope.WORKER}/schedules"),
    ("GET","/workers/scripts/worker-not-approved/schedules"),
):
    try:
        scope.cf(method,scope_path)
    except scope.Fatal as error:
        assert str(error) in ("unsupported CF method/path","API scope mismatch")
    else:
        raise AssertionError("unexpected access to provider schedule mutation or other Worker")

assert trial("initial_schedule_drift")[1] == []
assert trial("binding_drift")[1] == ["upload-W1"]
assert trial("before_activate_schedule_drift")[1] == ["upload-W1","django-first"]
s,c=trial("after_activate_schedule_drift")
assert s["worker"] == w1 and c == ["upload-W1","django-first","activate-W1","typed-proof"]

def fixture_arrival(_gate, _worker, _budget):
    m.time.sleep(8)


def pair_trial(failures, competing=False, initial_drift=False):
    calls=[]
    def verify(expected,probe,get):
        assert expected["worker_version"]==w1 and expected["container_digest"]==d1
        calls.append("typed")
        if failures: raise failures.pop(0)
        return {"worker":w1}
    def position(*args,**kwargs):
        calls.append("recheck")
        if initial_drift or (competing and len(calls)>1): raise m.ReleaseStepError(m.Reason.POSITION)
    with patch.object(m, "await_worker_arrival", side_effect=fixture_arrival), \
         patch.object(m,"check_position",side_effect=position),patch.object(m.time,"sleep") as wait:
        try:
            assert m.pair(SimpleNamespace(verify=verify),plan,object(),"W-D",w1,direct=True,
                          recheck_owner=lambda: calls.append("unexpected confirmation")) == {"worker":w1}
            return calls,wait.call_count,None
        except m.ReleaseStepError as error:
            return calls,wait.call_count,(error.reason,error.latest)

assert pair_trial([TimeoutError("fixture hidden")])==(["recheck","typed","recheck","typed"],2,None)
assert pair_trial([m.urllib.error.URLError(ConnectionResetError("fixture hidden"))])==(["recheck","typed","recheck","typed"],2,None)
assert pair_trial([m.ReleaseStepError(m.Reason.PROBE_404)])==(["recheck","typed"],1,(m.Reason.PROBE_404,m.Reason.PROBE_404))
assert pair_trial([m.ReleaseStepError(m.Reason.PROBE_503)])==(["recheck","typed"],1,(m.Reason.PROBE_503,m.Reason.PROBE_503))
assert pair_trial([m.json.JSONDecodeError("fixture hidden","not JSON",0)])==(["recheck","typed"],1,(m.Reason.JSON,m.Reason.JSON))
assert pair_trial([m.urllib.error.URLError(m.ssl.SSLCertVerificationError("fixture cert"))])==(["recheck","typed"],1,(m.Reason.TLS,m.Reason.TLS))
assert pair_trial([m.urllib.error.URLError("policy rejection")])==(["recheck","typed"],1,(m.Reason.FAILED,m.Reason.FAILED))
assert pair_trial([m.urllib.error.URLError(PermissionError("fixture permission"))])==(["recheck","typed"],1,(m.Reason.FAILED,m.Reason.FAILED))
bad=ValueError("nonce/protocol/actual Django build/schema mismatch")
assert pair_trial([TimeoutError(),bad])==(["recheck","typed","recheck","typed"],2,(m.Reason.TIMEOUT,m.Reason.PROBE_PAIR))
assert pair_trial([TimeoutError()],competing=True)==(["recheck","typed","recheck"],2,(m.Reason.TIMEOUT,m.Reason.POSITION))
assert pair_trial([TimeoutError() for _ in range(7)])[1:]==(7,(m.Reason.TIMEOUT,m.Reason.TIMEOUT))

assert pair_trial([],initial_drift=True)==(["recheck"],1,(m.Reason.POSITION,None))
for denial in (m.Reason.PROBE_401,m.Reason.PROBE_403):
    assert pair_trial([m.ReleaseStepError(denial)])==(["recheck","typed"],1,(denial,denial))

def verify_bounded_rechecks():
    """Only transient failures may continue. Every retry must recheck ownership."""
    for count in range(9):
        failures = [TimeoutError() if i % 2 == 0 else ConnectionResetError() for i in range(count)]
        calls, waits, error = pair_trial(list(failures))
        attempts = min(count + 1, 7)
        assert calls == ["recheck", "typed"] * attempts
        assert waits == attempts
        assert (error is None) == (count < 7)
        if count >= 7:
            assert error == (m.Reason.TIMEOUT, m.Reason.TIMEOUT)
        else:
            for reason in (m.Reason.PROBE_PAIR, m.Reason.PROBE_503, m.Reason.PROBE_404):
                calls, waits, error = pair_trial([*failures, m.ReleaseStepError(reason), TimeoutError()])
                assert calls == ["recheck", "typed"] * attempts
                assert waits == attempts
                assert error == (m.Reason.TIMEOUT if count else reason, reason)
        if count:
            calls, waits, error = pair_trial(list(failures), competing=True)
            assert calls == ["recheck", "typed", "recheck"]
            assert waits == 2 and error == (m.Reason.TIMEOUT, m.Reason.POSITION)


verify_bounded_rechecks()


def retry_actual_transport(wrap):
    from contextlib import contextmanager
    challenges=[]
    requests=[]
    @contextmanager
    def opener(req,timeout):
        requests.append(req)
        assert timeout==m.DIRECT_ATTEMPT_HTTP_SECONDS
        if len(requests)==1:
            raise m.urllib.error.URLError(TimeoutError("private")) if wrap else TimeoutError("private")
        yield SimpleNamespace(status=200,headers={"Cache-Control":"private, no-store"},
                              read=lambda n:m.json.dumps({"nonce":challenges[-1]}).encode())
    def verify(expected,probe,get):
        nonce="a"*31+str(len(challenges))
        challenges.append(nonce)
        assert probe(nonce)=={"nonce":nonce}
        return {"worker":expected["worker_version"]}
    signer=SimpleNamespace(next_request=lambda *args,nonce:("https://synthetic.invalid/v1/ops/release-ready",nonce,nonce))
    gate=SimpleNamespace(verify=verify,NoRedirect=m.urllib.request.HTTPRedirectHandler)
    with patch.object(m, "await_worker_arrival", side_effect=fixture_arrival), \
         patch.object(m,"check_position") as position,patch.object(m.time,"sleep") as wait, \
         patch.object(m.urllib.request,"build_opener",return_value=SimpleNamespace(open=opener)):
        assert m.pair(gate,plan,signer,"W-D",w1,direct=True)=={"worker":w1}
        assert (position.call_count,wait.call_count,len(requests))==(2,2,2)
        assert requests[0].get_header("X-readerpod-release-ticket")!=requests[1].get_header("X-readerpod-release-ticket")

retry_actual_transport(False)
retry_actual_transport(True)

def observed_edge_race(outcome):
    from contextlib import contextmanager
    from email.message import Message

    elapsed = [0.0]
    events = []
    def request_ticket(phase, worker, *, nonce):
        assert phase == "W-D" and worker == w1
        events.append(("ticket", round(elapsed[0], 3)))
        return ("https://synthetic.invalid/v1/ops/release-ready", nonce, "synthetic-ticket")

    @contextmanager
    def opener(req, timeout):
        if req.full_url == "https://synthetic.invalid/health":
            assert req.get_header("X-readerpod-observe-version") == "1"
            assert req.get_header("Cache-control") == "no-cache" and 0 < timeout <= 2
            assert req.get_header("X-readerpod-release-ticket") is None
            assert not req.has_header("Cloudflare-workers-version-overrides")
            if outcome == "late_candidate":
                if elapsed[0] == 0:
                    elapsed[0] += 0.7
                elif round(elapsed[0], 3) == 12.7:
                    elapsed[0] += 1.999
            events.append(("arrival HTTP", round(elapsed[0], 3)))
            if outcome == "timeout_always" or (outcome == "timeout_then_candidate" and elapsed[0] == 0):
                raise m.urllib.error.URLError(TimeoutError("synthetic delayed connection"))
            if outcome == "reset_then_candidate" and elapsed[0] == 0:
                raise ConnectionResetError("synthetic reset")
            if outcome == "tls":
                raise m.urllib.error.URLError(m.ssl.SSLCertVerificationError("synthetic cert"))
            if outcome == "permission":
                raise PermissionError("synthetic policy denial")
            if outcome in {"redirect", "unauthorized", "throttle"}:
                code = {"redirect": 302, "unauthorized": 401, "throttle": 429}[outcome]
                raise m.urllib.error.HTTPError(req.full_url, code, "invalid arrival transport", {}, None)
            headers = Message()
            if outcome != "absent" and (elapsed[0] >= 2 or outcome in {"cached", "duplicate"}):
                headers.add_header("Cache-Control", "public, max-age=60" if outcome == "cached" else "private, no-store")
                before_candidate = outcome == "old" or (outcome == "late_candidate" and elapsed[0] < 16)
                headers.add_header("X-ReaderPod-Worker-Version", old if before_candidate else w1)
                if outcome == "duplicate":
                    headers.add_header("X-ReaderPod-Worker-Version", w1)
                if outcome == "positive_age":
                    headers.add_header("Age", "1")
                if outcome == "proxy_hit":
                    headers.add_header("CF-Cache-Status", "HIT")
            yield SimpleNamespace(status=200, headers=headers)
            return
        assert req.full_url == "https://synthetic.invalid/v1/ops/release-ready"
        assert req.get_header("X-readerpod-release-ticket") == "synthetic-ticket"
        events.append(("signed HTTP", round(elapsed[0], 3)))
        if outcome == "signed_404":
            raise m.urllib.error.HTTPError(req.full_url, 404, "masked", {}, None)
        yield SimpleNamespace(status=200, headers={"Cache-Control":"private, no-store"},
            read=lambda n:m.json.dumps({"nonce": "a"*32}).encode())

    def verify(expected, probe, get):
        if outcome == "proof_reserve_exhausted":
            elapsed[0] = 69
        assert probe("a"*32) == {"nonce": "a"*32}
        return {"worker": expected["worker_version"]}

    def position(*args, **kwargs):
        events.append(("position", round(elapsed[0], 3)))
        if outcome == "drift":
            raise m.ReleaseStepError(m.Reason.POSITION)

    signer = SimpleNamespace(next_request=request_ticket)
    gate = SimpleNamespace(verify=verify, NoRedirect=m.urllib.request.HTTPRedirectHandler, OPERATOR_HOST="synthetic.invalid")
    with patch.object(m, "check_position", side_effect=position), \
         patch.object(m.time, "monotonic", side_effect=lambda: elapsed[0]), \
         patch.object(m.time, "sleep", side_effect=lambda s: elapsed.__setitem__(0, elapsed[0]+s)), \
         patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=opener)):
        try:
            assert m.pair(gate, plan, signer, "W-D", w1, direct=True) == {"worker": w1}
            assert outcome in {"candidate", "late_candidate", "timeout_then_candidate", "reset_then_candidate"}
        except m.ReleaseStepError as error:
            reason = {
                "signed_404": m.Reason.PROBE_404, "drift": m.Reason.POSITION,
                "proof_reserve_exhausted": m.Reason.DEADLINE,
            }.get(outcome, m.Reason.EDGE_ARRIVAL)
            assert outcome not in {"candidate", "late_candidate", "timeout_then_candidate", "reset_then_candidate"}
            assert error.reason == reason
            if outcome == "signed_404":
                assert error.latest == reason
        except OSError as error:
            assert outcome in {"tls", "permission"}
            assert m.safe_reason(error) == (m.Reason.TLS if outcome == "tls" else m.Reason.FAILED)
    if outcome in {"candidate", "signed_404", "timeout_then_candidate", "reset_then_candidate"}:
        assert events == [("arrival HTTP", 0), ("arrival HTTP", 3),
                          ("position", 3), ("ticket", 3), ("signed HTTP", 3)]
    elif outcome == "late_candidate":
        assert ("arrival HTTP", 14.699) in events
        assert events[-4:] == [("arrival HTTP", 17.699), ("position", 17.699),
                               ("ticket", 17.699), ("signed HTTP", 17.699)]
    else:
        assert not any(kind in {"ticket", "signed HTTP"} for kind, _ in events)
        assert elapsed[0] == {"drift": 3, "redirect": 0, "unauthorized": 0, "throttle": 0,
                              "tls": 0, "permission": 0, "proof_reserve_exhausted": 69}.get(
            outcome, m.DIRECT_EDGE_ARRIVAL_SECONDS,
        )


for outcome in ("candidate", "late_candidate", "signed_404", "old", "absent", "cached",
                "duplicate", "positive_age", "proxy_hit", "drift", "redirect", "unauthorized",
                "throttle", "proof_reserve_exhausted", "timeout_then_candidate", "reset_then_candidate",
                "timeout_always", "tls", "permission"):
    observed_edge_race(outcome)

def real_arrival_wall_alarm(blocked):
    from contextlib import contextmanager
    from email.message import Message

    events = []
    started = m.time.monotonic()
    original = m.signal.getsignal(m.signal.SIGALRM)

    @contextmanager
    def opener(_request, timeout):
        events.append("arrival")
        # A resolver/header path need not heed the socket timeout.
        m.time.sleep(0.18 if blocked else 0.02)
        events.append("headers")
        headers = Message()
        headers["Cache-Control"] = "private, no-store"
        headers["X-ReaderPod-Worker-Version"] = w1
        yield SimpleNamespace(status=200, headers=headers)

    def verify(*_args, **_kwargs):
        assert not blocked
        events.append("signed-gate")
        remaining, interval = m.signal.getitimer(m.signal.ITIMER_REAL)
        # Verify that finishing the inner observation did not grant a fresh
        # 120ms outer timer or accidentally leave the 45ms alarm running.
        expected = 0.12 - (m.time.monotonic() - started)
        assert interval == 0 and abs(remaining - expected) < 0.015
        m.time.sleep(0.18)
        raise AssertionError("outer wall deadline was not restored")

    def no_ticket(*_args, **_kwargs):
        raise AssertionError("wall-deadline fixture must not mint a ticket")

    gate = SimpleNamespace(OPERATOR_HOST="synthetic.invalid", verify=verify, NoRedirect=m.urllib.request.HTTPRedirectHandler)
    with patch.object(m, "DIRECT_PROOF_SECONDS", 0.12), patch.object(m, "DIRECT_EDGE_ARRIVAL_SECONDS", 0.045), \
         patch.object(m, "DIRECT_ATTEMPT_HTTP_SECONDS", 0.03), patch.object(m, "check_position"), \
         patch.object(m.urllib.request, "build_opener", return_value=SimpleNamespace(open=opener)):
        try:
            m.pair(gate, plan, SimpleNamespace(next_request=no_ticket), "W-D", w1, direct=True)
            raise AssertionError("expected bounded interruption")
        except m.ReleaseStepError as error:
            assert error.reason == (m.Reason.EDGE_ARRIVAL if blocked else m.Reason.DEADLINE)
    assert events == (["arrival"] if blocked else ["arrival", "headers", "signed-gate"])
    assert m.signal.getitimer(m.signal.ITIMER_REAL) == (0, 0)
    assert m.signal.getsignal(m.signal.SIGALRM) == original


real_arrival_wall_alarm(blocked=True)
real_arrival_wall_alarm(blocked=False)


def slow_direct_receipt(legacy=False):
    from contextlib import contextmanager
    elapsed = [0.0]
    attempts = []
    nonce = "b" * 32
    proof = {
        "nonce": nonce, "workerVersion": w1, "djangoSource": plan["source"],
        "migrationLeafDigest": plan["migration_leaf_digest"], "pendingMigrations": 0,
        "dbVendor": "postgresql", "djangoArtifact": plan["artifact_id"],
    }

    @contextmanager
    def opener(req, timeout):
        attempts.append(timeout)
        assert req.get_header("X-readerpod-release-ticket") == "isolated-fixture-ticket"
        elapsed[0] += min(timeout, 23)
        if timeout < 23:
            raise TimeoutError("isolated cold deadline")
        yield SimpleNamespace(status=200, headers={"Cache-Control":"private, no-store"},
                              read=lambda count: m.json.dumps(proof).encode())

    def verify(expected, probe, get):
        result = probe(nonce)
        assert result == proof
        assert result["workerVersion"] == expected["worker_version"]
        assert result["djangoArtifact"] == expected["artifact_id"]
        return result

    signer = SimpleNamespace(next_request=lambda *args, nonce: (
        "https://synthetic.invalid/v1/ops/release-ready", nonce, "isolated-fixture-ticket"
    ))
    gate = SimpleNamespace(verify=verify, NoRedirect=m.urllib.request.HTTPRedirectHandler)
    with patch.object(m, "await_worker_arrival", side_effect=fixture_arrival), \
         patch.object(m.urllib.request,"build_opener",return_value=SimpleNamespace(open=opener)), \
         patch.object(m.time,"monotonic",side_effect=lambda: elapsed[0]), \
         patch.object(m.time,"sleep",side_effect=lambda s:elapsed.__setitem__(0,elapsed[0]+s)), \
         patch.object(m,"check_position"):
        if legacy:
            try:
                m.signed_proof(signer, "W-D", w1, nonce, gate)
                assert False
            except TimeoutError:
                assert elapsed[0] == 18 and attempts == [18]
        else:
            assert m.pair(gate, plan, signer, "W-D", w1, direct=True) == proof
            assert attempts == [32] and elapsed[0] == 31
            assert m.DIRECT_PROOF_SECONDS == 100

slow_direct_receipt(legacy=True)
slow_direct_receipt()

def deadline_trial():
    clock=[0]
    timeouts=[]
    def control(method,path,*,timeout):
        assert method=="GET"
        timeouts.append(timeout)
        clock[0] += timeout
        return {}
    def verify(expected,probe,get):
        for i in range(7):
            get("GET","/synthetic")
        raise AssertionError("late success must not be considered")
    gate=SimpleNamespace(verify=verify,cf=control)
    with patch.object(m, "await_worker_arrival", side_effect=fixture_arrival), \
         patch.object(m.time,"monotonic",side_effect=lambda:clock[0]), \
         patch.object(m,"check_position"),patch.object(m.time,"sleep",side_effect=lambda t:clock.__setitem__(0,clock[0]+t)) as wait:
        try:m.pair(gate,plan,object(),"W-D",w1,direct=True);assert False
        except m.ReleaseStepError as error:
            assert error.reason==error.latest==m.Reason.DEADLINE
    assert clock[0]==100 and timeouts==[16,16,16,16,16,12] and wait.call_count==1

deadline_trial()

# Actual interruption, not only simulated per-call budget.
with patch.object(m,"DIRECT_PROOF_SECONDS",0.02), \
     patch.object(m,"await_worker_arrival",side_effect=fixture_arrival),patch.object(m,"check_position"):
    try:
        m.pair(SimpleNamespace(verify=lambda *args,**kwargs:m.time.sleep(2)),plan,object(),"W-D",w1,direct=True)
        assert False
    except m.ReleaseStepError as error:
        assert error.reason==m.Reason.DEADLINE
assert m.signal.getitimer(m.signal.ITIMER_REAL)==(0,0)

def exact_ci_receipt_trial():
    sha = "a" * 40
    workflow = ".github/workflows/security-ci.yml"
    run = dict(head_sha=sha, path=workflow, head_branch="main", event="push",
               status="completed", conclusion="success")
    command = ["jq", "-e", "--arg", "sha", sha, "--arg", "path", workflow,
               "-f", str(path.with_name("readerpod-exact-main-ci.jq"))]

    def accepts(records):
        result = subprocess.run(command, input=json.dumps({"workflow_runs": records}),
                                text=True, capture_output=True, check=False)
        assert (result.returncode, result.stdout.strip()) in ((0, "true"), (1, "false")), result.stderr
        return result.returncode == 0

    assert accepts([run])
    assert not accepts([])
    partial = []
    for changed in [
        {"head_sha": "b" * 40}, {"path": ".github/workflows/backend-ci.yml"},
        {"head_branch": "release"}, {"event": "pull_request"},
        {"status": "in_progress"}, {"conclusion": "failure"},
    ]:
        rejected = dict(run, **changed)
        assert not accepts([rejected])
        assert accepts([rejected, run])
        partial.extend((rejected, {k: v for k, v in run.items() if k not in changed}))

    # A successful run for another revision cannot complete a pending run for this one.
    assert not accepts(partial)
    for index in range(len(partial) + 1):
        assert accepts([*partial[:index], run, *partial[index:]]), index


exact_ci_receipt_trial()

print("direct replacement controls passed: typed forward/rollback, bounded retry and fail-hard proof")
