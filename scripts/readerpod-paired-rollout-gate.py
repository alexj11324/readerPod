#!/usr/bin/env python3
"""Read-only paired deploy receipt check. Inputs are from protected CI/operator, not public JSON."""
import argparse,json,re,sys
from pathlib import Path
ACCOUNT="d8f6630c7869111a5139bc5ed4d24ace"
WORKER="readerpod-edge-gateway"
APP=WORKER+"-djangobackendcontainer"
DIGEST=re.compile(r"sha256:[a-f0-9]{64}\Z")
ARTIFACT=re.compile(r"[a-f0-9]{64}\Z")
SOURCE=re.compile(r"[a-f0-9]{40}\Z")
VERSION=re.compile(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\Z")
NONCE=re.compile(r"[a-f0-9]{32}\Z")

def need(x,why):
    if not x:raise ValueError(why)

def evaluate(plan, live, proof, nonce):
    need(plan.get("account_id")==ACCOUNT and plan.get("worker_name")==WORKER,"wrong intended deployment")
    need(SOURCE.fullmatch(plan["source"]) and VERSION.fullmatch(plan["worker_version"]) and
        ARTIFACT.fullmatch(plan["artifact_id"]) and DIGEST.fullmatch(plan["migration_leaf_digest"]) and
        DIGEST.fullmatch(plan["container_digest"]),"manifest malformed")
    need(NONCE.fullmatch(nonce),"bad live challenge")
    expected_img="registry.cloudflare.com/"+ACCOUNT+"/"+APP+"@"+plan["container_digest"]
    need(live.get("account_id")==ACCOUNT and live.get("worker") == WORKER and live["container"]["name"]==APP,
         "wrong observed account/application")
    need(live["traffic"]==[{"version_id":plan["worker_version"],"percentage":100}],"unexpected Worker carries traffic")
    need(live["container"]["scheduling_policy"]=="default" and
         live["container"]["configuration"]["image"]==expected_img,"unexpected configured Container digest")
    need(live["container"].get("rollout_complete") is True and
         live["container"].get("active_image_digests")==[plan["container_digest"]] and
         type(live["container"].get("running_instance_count")) is int and live["container"]["running_instance_count"]>=1,
         "container fleet not yet converged or no running digest proof")
    need(proof=={"nonce":nonce,"workerVersion":plan["worker_version"],"djangoSource":plan["source"],
            "djangoArtifact":plan["artifact_id"],"migrationLeafDigest":plan["migration_leaf_digest"],
            "pendingMigrations":0,"dbVendor":"postgresql"},"nonce/protocol/actual Django build/schema mismatch")
    return {"source":plan["source"],"worker":plan["worker_version"],"container_digest":plan["container_digest"],"db":"postgresql"}

def normalize(account, name, deployment, application, instances):
    # These inputs must be the authenticated Cloudflare GET responses for the exact
    # target, with all listing pages fetched. No fallback to configured digest.
    need(account==ACCOUNT and name==WORKER,"cloud scope")
    rows=instances.get("instances") if isinstance(instances,dict) else instances
    need(isinstance(rows,list),"no instance inventory")
    running=[]
    all_known=True
    prefix="registry.cloudflare.com/"+ACCOUNT+"/"+APP+"@"
    for row in rows:
        state=(row.get("status") or {}).get("state")
        if state=="running":
            image=row.get("image","")
            need(isinstance(image,str) and image.startswith(prefix) and DIGEST.fullmatch(image[len(prefix):]),
                 "running image identity unverified")
            running.append(image[len(prefix):])
        elif state not in ("inactive","stopped","exited"):
            all_known=False
    app={**application,"active_image_digests":sorted(set(running)),"running_instance_count":len(running),
         "rollout_complete":(application.get("active_rollout_id") is None and all_known)}
    return dict(account_id=account,worker=name,traffic=deployment["versions"],container=app)

def selftest():
    from copy import deepcopy
    digest="sha256:"+"d"*64
    v="f31bab04-eeb1-442c-8c11-cd798f00aef9"
    nonce="e"*32
    plan=dict(source="a"*40,artifact_id="b"*64,migration_leaf_digest="sha256:"+"c"*64,account_id=ACCOUNT,
              worker_name=WORKER,worker_version=v,container_digest=digest)
    live=dict(account_id=ACCOUNT,worker=WORKER,traffic=[dict(version_id=v,percentage=100)],
              container=dict(name=APP,scheduling_policy="default",active_image_digests=[digest],rollout_complete=True,running_instance_count=1,
              configuration=dict(image="registry.cloudflare.com/"+ACCOUNT+"/"+APP+"@"+digest)))
    proof=dict(nonce=nonce,workerVersion=v,djangoSource=plan["source"],djangoArtifact=plan["artifact_id"],
               migrationLeafDigest=plan["migration_leaf_digest"],pendingMigrations=0,dbVendor="postgresql")
    assert evaluate(plan,live,proof,nonce)["container_digest"]==digest
    normalized=normalize(ACCOUNT,WORKER,{"versions":live["traffic"]},
       {**live["container"],"active_rollout_id":None},
       [{"image":live["container"]["configuration"]["image"],"status":{"state":"running"}},
        {"status":{"state":"inactive"},"image":"unused previous inactive"}])
    assert evaluate(plan,normalized,proof,nonce)["container_digest"]==digest
    cases=[("account_id","bad"),("worker","unexpected"),("traffic",[{"version_id":v,"percentage":99}])]
    for k,x in cases:
        miss=deepcopy(live);miss[k]=x
        try:evaluate(plan,miss,proof,nonce);assert False
        except ValueError:pass
    for k,x in [("rollout_complete",False),("active_image_digests",[digest,"sha256:"+"e"*64]),("scheduling_policy","durable_object"),("running_instance_count",0)]:
        mixed=deepcopy(live);mixed["container"][k]=x
        try:evaluate(plan,mixed,proof,nonce);assert False
        except ValueError:pass
    for k,x in [("nonce","f"*32),("djangoArtifact","a"*64),("djangoSource","c"*40),("pendingMigrations",1)]:
        bad=deepcopy(proof);bad[k]=x
        try:evaluate(plan,live,bad,nonce);assert False
        except ValueError:pass
    print("paired receipt pin: one valid composer, eleven missing/stale/mixed/old negative controls")

def main():
    a=argparse.ArgumentParser()
    a.add_argument("--self-test",action="store_true")
    a.add_argument("--manifest",type=Path)
    a.add_argument("--live",type=Path)
    a.add_argument("--proof",type=Path)
    a.add_argument("--nonce")
    o=a.parse_args()
    if o.self_test:return selftest()
    if not (o.manifest and o.live and o.proof and o.nonce):a.error("protected manifest, live inventory, proof and nonce required")
    try:print(json.dumps(evaluate(*[json.loads(p.read_text()) for p in (o.manifest,o.live,o.proof)],o.nonce),sort_keys=True))
    except (ValueError,KeyError,TypeError) as ex:raise SystemExit("Paired rollout held: "+str(ex))

if __name__=="__main__": main()
