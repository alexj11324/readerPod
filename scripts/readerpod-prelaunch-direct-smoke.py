"""Actual controller under a closed synthetic platform; no calls or credentials."""
import importlib.util
import os
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
path=Path(__file__).with_name("readerpod-paired-release.py")
spec=importlib.util.spec_from_file_location("release",path)
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
old=m.PRELAUNCH_INCUMBENT; d0=m.PRELAUNCH_OLD_IMAGE; d1="sha256:"+"1"*64
w1="11111111-1111-4111-8111-111111111111"
owned="22222222-2222-4222-8222-222222222222"
competing="44444444-4444-4444-8444-444444444444"
rollback="33333333-3333-4333-8333-333333333333"
plan={"original_worker":old,"w0_source":m.PRELAUNCH_SOURCE,"from_digest":d0,"to_digest":d1,
      "source":"a"*40,"change_id":"fixture-review","artifact_id":"d"*64,
      "migration_leaf_digest":"sha256:"+"1"*64,"app_path":"fixture-app"}
env={"GITHUB_ACTIONS":"true","GITHUB_REF":"refs/heads/main","READERPOD_PROTECTED_RELEASE":"production-approved",
     "READERPOD_PRELAUNCH_DIRECT":"explicitly-approved","GITHUB_SHA":plan["source"]}
def trial(fault=None,override=None):
    state=dict(worker=old,image=d0,rollout=None); calls=[]; observed=dict(plan,**(override or {}))
    class Signer:
        def __init__(self,*a,**kw):pass
        def __enter__(self):return self
        def __exit__(self,*a):return False
    gate=SimpleNamespace(cf=None,IMAGE_PREFIX="fixture@",OPERATOR_HOST="fixture.invalid",
        gate=SimpleNamespace(DIGEST=m.re.compile(r"sha256:[a-f0-9]{64}"),VERSION=m.re.compile(r"[a-f0-9-]{36}")))
    def snapshot(_):
        return dict(app_path=plan["app_path"],worker_version=state["worker"],active_rollout_id=state["rollout"],
           container_image=gate.IMAGE_PREFIX+state["image"])
    gate.snapshot=snapshot
    def apply(change,p,phase):
        assert p["expected_worker_in_phase"]==state["worker"]==old
        assert p["from_digest"]==state["image"]
        calls.append(phase)
        if fault=="before_receipt" and phase=="django-first":
            state["image"]=d1
            raise RuntimeError("ambiguous lost apply response")
        state["image"]=p["to_digest"]
        if fault=="competing_rollout" and phase=="django-first":state["rollout"]=competing
        return {"rollout_id":owned if phase=="django-first" else rollback}
    gate.apply=apply
    def render(p,base,phase,signer,digest,g):
        assert phase=="W-D" and digest==d1
        return {}
    def upload(*args):
        calls.append("upload-W1")
        return w1
    def activate(p,worker):
        state["worker"]=worker
        calls.append("activate-W1" if worker==w1 else "restore-incumbent")
    def prove(g,p,signer,phase,worker):
        assert (state["worker"],state["image"],phase)==(w1,d1,"W-D")
        calls.append("typed-proof")
        if fault=="other_worker":state["worker"]="unrelated"
        if fault:raise RuntimeError("synthetic readiness unavailable")
        return {"worker":worker}
    from contextlib import ExitStack
    with ExitStack() as stack:
        stack.enter_context(patch.dict(os.environ,{k:v for k,v in env.items() if k!="READERPOD_PRELAUNCH_DIRECT" or fault!="no_opt_in"},clear=True))
        def restored(g,p,w,d):
            assert (state["worker"],state["image"],w,d)==(old,d0,old,d0)
            calls.append("restored-health")
        for name,val in dict(prove_restored_incumbent=restored,load_gate=lambda:gate,ReleaseSigner=Signer,rendered=render,upload=upload,activate=activate,pair=prove).items():
            stack.enter_context(patch.object(m,name,val))
        stack.enter_context(patch.object(m.time,"time",return_value=m.PRELAUNCH_PREVIOUS_TICKET_EXPIRY+(1 if fault!="still_live" else -1)))
        p=path.parent.parent/"infra"
        try:
            r=m.run_prelaunch_direct(observed,plan["change_id"],p,p)
            assert r["worker"]==w1 and fault is None and not override
        except RuntimeError:
            assert fault or override
    return state,calls
assert trial()[1]==["upload-W1","django-first","activate-W1","typed-proof"]
s,c=trial("proof_fail");assert (s["worker"],s["image"])==(old,d0) and c[-3:]==["restore-incumbent","rollback-django","restored-health"]
s,c=trial("before_receipt"); assert s["image"]==d1 and c==["upload-W1","django-first"]
s,c=trial("competing_rollout");assert s["rollout"]==competing and c==["upload-W1","django-first"]
s,c=trial("other_worker");assert s["worker"]=="unrelated" and c[-1]=="typed-proof"
assert trial("no_opt_in")[1]==trial("still_live")[1]==[]
assert trial(override={"w0_source":"0"*40})[1]==trial(override={"from_digest":d1})[1]==[]
print("9 direct replacement controls: opt-in/custody, D first, proof, owned rollback, unknown/competing held")
