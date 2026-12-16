#!/usr/bin/env python3
"""Held protected ReaderPod default-scheduler orchestration; never apply implicitly."""
import argparse,json,os,re,secrets,urllib.error,urllib.request
from datetime import datetime
from pathlib import Path
import importlib.util
P=Path(__file__).with_name("readerpod-paired-rollout-gate.py")
spec=importlib.util.spec_from_file_location("pair_gate",P)
gate=importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
A=gate.ACCOUNT
APP=gate.APP
WORKER=gate.WORKER
APIPREFIX="https://api.cloudflare.com/client/v4/accounts/"+A
OPERATOR_HOST="api.getreaderpod.app"
IMAGE_PREFIX="registry.cloudflare.com/"+A+"/"+APP+"@"

class Fatal(RuntimeError): pass
def require(p,m):
    if not p:raise Fatal(m)
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*a,**k):return None

def latest_worker_inventory(envelope):
    """Cloudflare's documented first raw deployment is the actively serving one."""
    paging=envelope.get("result_info") or {}
    rows=envelope.get("result",{}).get("deployments")
    total=paging.get("total_count")
    require(type(total) is int and total >= 1 and not paging.get("cursor") and
            all(type(paging.get(k)) is int and paging[k] == 1 for k in ("page","per_page","count")) and
            type(paging.get("total_pages")) is int and paging["total_pages"] == total and
            isinstance(rows,list) and len(rows) == 1 and isinstance(rows[0],dict) and
            isinstance(rows[0].get("id"),str) and gate.VERSION.fullmatch(rows[0]["id"]),
            "missing authoritative Worker active deployment page")
    # The rest of the paginated records are history, not fleet or rollback authority.
    active_deployment(rows)
    return {"deployments":rows}

def cf(method,path,body=None,*,timeout=16):
    require(method in ("GET","POST") and path.startswith("/"),"unsupported CF method/path")
    require(not any(x in path for x in ("..","?","#","\r","\n")),"invalid API path")
    tail=path.split("/")
    require(path in (f"/workers/scripts/{WORKER}/deployments","/containers/applications")
            or (method=="GET" and path==f"/workers/scripts/{WORKER}/schedules")
            or (method=="GET" and len(tail)==6 and tail[:5]==["","workers","scripts",WORKER,"versions"]
                and gate.VERSION.fullmatch(tail[5]))
            or (len(tail) in (4,5) and tail[:3]==["","containers","applications"] and gate.VERSION.fullmatch(tail[3])
                and (len(tail)==4 or tail[4] in ("rollouts","instances-v2")))
            or (method=="GET" and len(tail)==6 and tail[:3]==["","containers","applications"]
                and gate.VERSION.fullmatch(tail[3]) and tail[4]=="rollouts"
                and gate.VERSION.fullmatch(tail[5])),"API scope mismatch")
    if method=="POST":require(len(tail)==5 and tail[4]=="rollouts","mutations limited to scoped Container scheduler")
    token=os.environ.get("CLOUDFLARE_API_TOKEN","")
    require(token and "\n" not in token and "\r" not in token,"missing protected operator token")
    worker_current=method=="GET" and path==f"/workers/scripts/{WORKER}/deployments"
    query="?page=1&per_page=1" if worker_current else ""
    req=urllib.request.Request(APIPREFIX+path+query,data=json.dumps(body).encode() if body is not None else None,
       headers={"Authorization":"Bearer "+token,"Accept":"application/json","Content-Type":"application/json"},
       method=method)
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect()).open(req,timeout=timeout) as reply:
            require(reply.status==(201 if method=="POST" else 200),"unexpected CF status")
            raw=reply.read(2_000_001)
    except urllib.error.HTTPError as e:
        raise Fatal("CF scoped control returned HTTP "+str(e.code)) from None
    require(len(raw)<=2_000_000,"unbounded CF inventory")
    d=json.loads(raw)
    require(d.get("success") is True,"CF did not accept scoped call")
    if worker_current:
        return latest_worker_inventory(d)
    paging=d.get("result_info") or {}
    require(paging.get("total_pages",1)<=1 and not paging.get("cursor"),"must implement full inventory before mutation")
    return d["result"]

def active_deployment(deployments):
    require(isinstance(deployments, list) and bool(deployments), "missing observed Worker deployments")
    ranked = []
    for deployment in deployments:
        created = deployment.get("created_on")
        require(isinstance(created, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z", created),
                "invalid Worker deployment clock")
        ranked.append((datetime.fromisoformat(created.replace("Z", "+00:00")), deployment))
    newest = max(t for t, _ in ranked)
    selected = [row for t, row in ranked if t == newest]
    require(len(selected) == 1, "ambiguous latest Worker deployment")
    return selected[0]

def authority(get):
    apps=get("GET","/containers/applications")
    require(isinstance(apps,list),"unexpected app inventory")
    matched=[x for x in apps if x.get("name")==APP]
    require(len(matched)==1,"exact production Container name must be unique")
    identifier=matched[0].get("id","")
    require(gate.VERSION.fullmatch(identifier),"invalid app UUID")
    path="/containers/applications/"+identifier
    app=get("GET",path)
    require(app.get("id")==identifier and app.get("name")==APP and app.get("scheduling_policy")=="default","not exact scheduler-backed app")
    configured=app.get("configuration",{}).get("image","")
    require(configured.startswith(IMAGE_PREFIX) and gate.DIGEST.fullmatch(configured[len(IMAGE_PREFIX):]),"unexpected previous image repository/digest")
    d=get("GET",f"/workers/scripts/{WORKER}/deployments")
    deployed=active_deployment(d.get("deployments"))
    v=deployed["versions"]
    require(len(v)==1 and v[0]["percentage"]==100 and gate.VERSION.fullmatch(v[0]["version_id"]),"unexpected split Worker fleet")
    return path,app,deployed

def snapshot(get):
    path,app,w=authority(get)
    return {"account_id":A,"worker":WORKER,"app_path":path,"worker_version":w["versions"][0]["version_id"],
       "container_image":app["configuration"]["image"],"active_rollout_id":app.get("active_rollout_id"),
       "app_version":app.get("version")}

def rollback_run_id(plan,stage):
    if stage!="rollback-django":
        require("rollback_run_id" not in plan,"unexpected rollback run identity on forward rollout")
        return None
    run=plan.get("rollback_run_id")
    require(isinstance(run,str) and re.fullmatch(r"[1-9][0-9]{0,19}",run),
            "valid protected rollback run identity required")
    return run


def rollout_body(before,plan,stage,change):
    require(re.fullmatch(r"[A-Za-z0-9._-]{8,56}",change) and plan.get("change_id")==change,"approved manifest change ID required")
    require(before["active_rollout_id"] is None,"another Container rollout is active")
    if stage=="rollback-django" or "expected_app_version" in plan:
        revision=plan.get("expected_app_version")
        require(type(revision) is int and revision > 0,"owned application revision required")
        require(type(before.get("app_version")) is int and before["app_version"]==revision,
                "current application version changed after owned receipt")
    expected=plan["expected_worker_in_phase"]
    require(before["worker_version"]==expected,"unexpected Worker before image mutation")
    source=plan["from_digest"]
    out=plan["to_digest"]
    require(gate.DIGEST.fullmatch(source) and gate.DIGEST.fullmatch(out) and source!=out,"invalid protected digest transition")
    require(before["container_image"]==IMAGE_PREFIX+source,"current image changed after protected snapshot")
    require(plan["app_path"]==before["app_path"] and plan["account_id"]==A and plan["worker_name"]==WORKER,"manifest scope mismatch")
    require(stage in ("django-first","rollback-django"),"wrong rollout phase")
    description = "ReaderPod protected "+stage+" "+change
    run=rollback_run_id(plan,stage)
    if run is not None:description += " run:" + run
    return {"description":description,"strategy":"rolling","kind":"full_auto",
            "step_percentage":100,"target_configuration":{"image":IMAGE_PREFIX+out}}

def operator_proof(nonce,expected_host=OPERATOR_HOST):
    require(expected_host==OPERATOR_HOST,"operator route host must be existing production ingress")
    key=os.environ.get("RELEASE_VERIFY_SECRET","")
    require(re.fullmatch(r"[a-f0-9]{64}",key),"missing ephemeral operator proof transport")
    req=urllib.request.Request("https://"+expected_host+"/v1/ops/release-ready?nonce="+nonce,
       headers={"X-ReaderPod-Release-Verify":key,"Accept":"application/json"})
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect()).open(req,timeout=45) as r:
            require(r.status==200 and r.headers.get("Cache-Control")=="private, no-store","not private readiness")
            raw=r.read(4097)
    except urllib.error.HTTPError as e:
        raise Fatal("protected route not ready HTTP "+str(e.code)) from None
    require(len(raw)<=4096,"oversize proof")
    return json.loads(raw)

def verify(plan,get=cf,probe=operator_proof):
    path,a,w=authority(get)
    require(plan["app_path"]==path,"protected Container UUID changed")
    now=secrets.token_hex(16)
    proof=probe(now)
    # Fetch actual application/Worker/instance state after the live nonce response.
    follow,b,q=authority(get)
    require(path==follow and a["configuration"]["image"]==b["configuration"]["image"] and w["versions"]==q["versions"],
       "pair shifted during proof")
    inventory=get("GET",follow+"/instances-v2")
    return gate.evaluate(plan,gate.normalize(A,WORKER,q,b,inventory),proof,now)

def apply(change,plan,stage,get=cf):
    # Only a protected production workflow with owner-approved deployment inputs
    # may call this; never decide from a public fixture or opt-out shell.
    require(os.environ.get("GITHUB_ACTIONS")=="true" and os.environ.get("READERPOD_PROTECTED_RELEASE")=="production-approved",
       "mutation allowed only in reviewed protected CI job")
    run=rollback_run_id(plan,stage)
    if run is not None:
        require(run==os.environ.get("GITHUB_RUN_ID"), "reverse rollout run identity does not match the protected caller")
    snap=snapshot(get)
    body=rollout_body(snap,plan,stage,change)
    out=get("POST",snap["app_path"]+"/rollouts",body)
    require(gate.VERSION.fullmatch(out.get("id","")),"expected exact rollout receipt")
    return {"rollout_id":out["id"],"before":snap,"requested_image":body["target_configuration"]["image"]}

def selftest():
    cid="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    w0="eeeeeeee-ffff-1111-2222-333333333333"
    old="sha256:"+"3"*64; digest="sha256:"+"d"*64
    path="/containers/applications/"+cid; trace=[]
    application={"id":cid,"name":APP,"scheduling_policy":"default","version":138,"configuration":{"image":IMAGE_PREFIX+digest}}
    deployment={"created_on":"2026-12-14T10:44:22.087491Z","versions":[{"version_id":w0,"percentage":100}]}
    old_deployment={"created_on":"2026-12-13T02:12:47Z","versions":[{"version_id":"1"*32,"percentage":100}]}
    only={**deployment,"id":"f53c3292-cf08-4e41-bd99-8f38a0c8528f"}
    page={"page":1,"per_page":1,"count":1,"total_count":202,"total_pages":202}
    envelope={"result":{"deployments":[only]},"result_info":page}
    assert latest_worker_inventory(envelope)["deployments"] == [only]
    for malformed in ({**envelope,"result_info":{**page,"page":2}},
                      {**envelope,"result_info":{**page,"total_pages":201}},
                      {**envelope,"result_info":{**page,"cursor":"unexpected"}},
                      {**envelope,"result":{"deployments":[]}},
                      {**envelope,"result":{"deployments":[{**only,"id":"unverified"}]}}):
        try:latest_worker_inventory(malformed);assert False
        except Fatal:pass
    assert active_deployment([deployment, old_deployment]) == deployment
    assert active_deployment([old_deployment, deployment]) == deployment
    try:active_deployment([deployment, deployment]);assert False
    except Fatal:pass
    plan=dict(change_id="RPOD-release-verified",account_id=A,worker_name=WORKER,app_path=path,source="a"*40,worker_version=w0,artifact_id="e"*64,
              migration_leaf_digest="sha256:"+"c"*64,container_digest=digest,from_digest=old,to_digest=digest,expected_worker_in_phase=w0)
    def read(method,p):
        assert method=="GET"
        trace.append(p)
        if p=="/containers/applications":return [application]
        if p==path:return application
        if p==path+"/instances-v2":return [{"image":IMAGE_PREFIX+digest,"status":{"state":"running"}}]
        return {"deployments":[old_deployment,deployment]}
    def probe(n):return dict(nonce=n,workerVersion=w0,djangoSource=plan["source"],djangoArtifact=plan["artifact_id"],
                migrationLeafDigest=plan["migration_leaf_digest"],pendingMigrations=0,dbVendor="postgresql")
    baseline={**snapshot(read),"container_image":IMAGE_PREFIX+old}
    payload=rollout_body(baseline,plan,"django-first","RPOD-release-verified")
    assert payload["target_configuration"]=={"image":IMAGE_PREFIX+digest} and payload["step_percentage"]==100
    assert verify(plan,read,probe)["container_digest"]==digest
    for k,v in (("worker_version","other"),("active_rollout_id","existing"),("container_image",IMAGE_PREFIX+digest)):
        try:rollout_body({**baseline,k:v},plan,"django-first","RPOD-release-verified");assert False
        except Fatal:pass
    try:verify(plan,read,lambda n:{**probe(n),"djangoArtifact":None});assert False
    except ValueError:pass
    # Exercise apply's own fresh read, not merely the controller's earlier one.
    # A new completed same-image operation must not reach the POST.
    from unittest.mock import patch
    reverse={**plan,"from_digest":digest,"to_digest":old,"expected_app_version":138,"rollback_run_id":"1234"}
    assert rollout_body(snapshot(read),reverse,"rollback-django",plan["change_id"])["target_configuration"] == {
        "image": IMAGE_PREFIX+old,
    }
    with patch.dict(os.environ,{"GITHUB_ACTIONS":"true","READERPOD_PROTECTED_RELEASE":"production-approved",
                               "GITHUB_RUN_ID":"1234"}):
        for run_id in (None,"","junk","1235"):
            candidate={key:value for key,value in reverse.items() if key!="rollback_run_id"}
            if run_id is not None:candidate["rollback_run_id"]=run_id
            reads=len(trace)
            try:apply(plan["change_id"],candidate,"rollback-django",get=read);assert False
            except Fatal:assert len(trace)==reads
        for revision in (None,True,0):
            unowned={key:value for key,value in reverse.items() if key!="expected_app_version"}
            if revision is not None:unowned["expected_app_version"]=revision
            try:apply(plan["change_id"],unowned,"rollback-django",get=read);assert False
            except Fatal as error:assert str(error) == "owned application revision required"
        for version in (139,None,True):
            application["version"]=version
            try:apply(plan["change_id"],reverse,"rollback-django",get=read);assert False
            except Fatal as error:assert str(error) == "current application version changed after owned receipt"
    assert all(p != path+"/rollouts" for p in trace)
    print("D/W protected plan PASS: exact old digest/Worker changed-state refusals, live running-digest + nonce, no API writes in fixture")

def main():
    p=argparse.ArgumentParser()
    p.add_argument("operation",choices=("self-test","snapshot","render-rollout","apply-rollout","verify"))
    p.add_argument("--plan",type=Path);p.add_argument("--change");p.add_argument("--phase",choices=("django-first","rollback-django"))
    x=p.parse_args()
    try:
        if x.operation=="self-test":return selftest()
        if x.operation=="snapshot":return print(json.dumps(snapshot(cf)))
        require(x.plan,"missing protected plan")
        plan=json.loads(x.plan.read_text())
        if x.operation=="verify":return print(json.dumps(verify(plan)))
        require(x.phase and x.change,"explicit rollout approval inputs missing")
        if x.operation=="render-rollout":
            return print(json.dumps(rollout_body(snapshot(cf),plan,x.phase,x.change)))
        return print(json.dumps(apply(x.change,plan,x.phase)))
    except (Fatal,ValueError,KeyError,TypeError,OSError) as e:
        # Documented exceptions are controlled text; never print any request/header.
        raise SystemExit("ReaderPod protected pair hold: "+str(e))
if __name__=="__main__":main()
