import test from "node:test";
import assert from "node:assert/strict";
import { gates, observe, plan } from "./readerpod-release-eligibility.mjs";

const sha="a".repeat(40), repo={full_name:"alexj11324/readerPod"};
const pair=Object.keys(gates).map((id,i)=>({
  id:100+i, workflow_id:Number(id), path:gates[id], repository:repo, head_repository:repo,
  event:"push", head_branch:"main", head_sha:sha, status:"completed", conclusion:"success",
  updated_at:`2026-12-16T13:0${i}:00Z`, run_attempt:1,
}));
const input=()=>({event:{action:"completed",repository:repo,workflow_run:{...pair[1]}},main:sha,
  runLists:Object.fromEntries(pair.map(r=>[r.workflow_id,{total_count:1,workflow_runs:[{...r}]}])),
  paths:["infra/workers/discover.ts"]});
const green="checks_green_owner_custody_required";
for (const [label, mutate, expected] of [
  ["exact canonical pair", ()=>{}, green],
  ["duplicate delivery has same plan", ()=>{}, green],
  ["prior completion observer does not emit", a=>{a.event.workflow_run={...pair[0]};}, "held"],
  ["stale runtime is pending but never the next release", a=>{a.main="b".repeat(40);}, "pending_superseded_runtime"],
  ["fork head", a=>{a.event.workflow_run.head_repository={full_name:"other/readerPod"};}, "held"],
  ["pull request source", a=>{a.event.workflow_run.event="pull_request";}, "held"],
  ["wrong workflow identity", a=>{a.event.workflow_run.path=".github/workflows/untrusted.yml";}, "held"],
  ["unknown workflow and omitted path cannot impersonate terminal run", a=>{
    a.event.workflow_run.workflow_id=999999; delete a.event.workflow_run.path;
  }, "held"],
  ["known peer workflow cannot impersonate terminal run even with reused ID", a=>{
    a.event.workflow_run.workflow_id=pair[0].workflow_id; a.event.workflow_run.path=pair[0].path;
  }, "held"],
  ["fork job in API response", a=>{Object.values(a.runLists)[0].workflow_runs[0].head_repository={full_name:"other/readerPod"};}, "held"],
  ["peer failed", a=>{Object.values(a.runLists)[0].workflow_runs[0].conclusion="failure";}, "held"],
  ["peer pending", a=>{Object.values(a.runLists)[0].workflow_runs[0].status="in_progress";}, "held"],
  ["duplicate matching CI rows", a=>{Object.values(a.runLists)[0].total_count=2;}, "held"],
  ["stale attempt event", a=>{Object.values(a.runLists)[1].workflow_runs[0].run_attempt=2;}, "held"],
  ["non-release paths", a=>{a.paths=["ios/a.swift","docs/readme.md"];}, "skipped"],
  ["unclassified review not deployment", a=>{a.paths=["infra/wrangler.jsonc"];}, green],
  ["unknown/missing paths", a=>{a.paths=undefined;}, "held"],
  ["truncated path list", a=>{a.paths=Array(100).fill("infra/workers/x.ts");}, "held"],
]) {
  test(label, () => {
    const a=input();
    mutate(a);
    assert.equal(plan(a).state,expected);
    if (expected===green) {
      assert.equal(plan(a).plan_key,`readerpod-release:${sha}`);
      assert.deepEqual(plan(a),plan(a));
    }
    if (label.startsWith("unclassified")) assert.equal(plan(a).scope,"mixed_or_unclassified");
  });
}

function fakeGithub(a, changed) {
  const gets=[];
  let refCount=0;
  return {gets, read(path) {
    gets.push(path);
    if (path.endsWith("/git/ref/heads/main")) {
      refCount++;
      return {object:{sha:changed && refCount===2?"b".repeat(40):sha}};
    }
    if (path.includes("/commits/")) return {sha,files:[{status:"renamed",previous_filename:"infra/workers/discover.ts",filename:"docs/old.md"}]};
    for (const id of Object.keys(gates)) if (path.includes(`/workflows/${id}/runs?`)) return a.runLists[id];
    throw new Error("unexpected read");
  }};
}

test("adapter reads exact allowlisted metadata and treats rename away from runtime as a candidate",()=>{
  const a=input(), mock=fakeGithub(a,false);
  const out=observe(a.event,mock.read);
  assert.equal(out.state,green);
  assert.equal(out.scope,"backend_candidate");
  assert.equal(mock.gets.length,5);
  assert.equal(mock.gets.some(x=>/artifact|dispatch|production/.test(x)),false);
});
test("adapter rechecks current main after exact gate reads",()=>{
  const a=input(), mock=fakeGithub(a,true);
  const result=observe(a.event,mock.read);
  assert.equal(result.state,"pending_superseded_runtime");
  assert.equal(result.source,sha);
  assert.equal(result.observed_main,"b".repeat(40));
});
test("adapter ignores pull requests before issuing any API read",()=>{
  const a=input(), mock=fakeGithub(a,false);
  a.event.workflow_run.event="pull_request";
  assert.deepEqual(observe(a.event,mock.read),{state:"held",reason:"untrusted_trigger"});
  assert.deepEqual(mock.gets,[]);
});

for (const path of [
  "backend/apps/discover/migrations/0001_changed.py", "backend/apps/accounts/api.py",
  "backend/readerpod/settings.py", "backend/apps/discover/data/fixtures.json",
  "infra/workers/release-readiness.ts", "infra/workers/auth.ts", "infra/wrangler.jsonc",
]) {
  test(`sensitive path stays manual-review candidate: ${path}`,()=>{
    const a=input();
    a.paths=["infra/workers/discover.ts",path];
    const result=plan(a);
    assert.equal(result.state,green);
    assert.equal(result.scope,"mixed_or_unclassified");
  });
}

test("docs-only successor with no canonical gates cannot erase exact previous runtime debt",()=>{
  const old=input();
  const successor="b".repeat(40);
  old.main=successor;
  const pending=plan(old);
  assert.equal(pending.state,"pending_superseded_runtime");
  assert.equal(pending.source,sha);
  assert.equal(pending.observed_main,successor);
  assert.equal(pending.plan_key,`readerpod-release:${sha}`);
  assert.equal(pending.reason,"successor_needs_exact_main_gates_and_serving_diff");
  // A redelivered later gate yields the same ledger record. An earlier gate
  // delivered afterwards cannot emit a second plan or erase the debt.
  assert.deepEqual(plan(old),pending);
  old.event.workflow_run={...pair[0]};
  assert.deepEqual(plan(old),{state:"held",reason:"observe_other_terminal_gate"});
  const docs=input();
  docs.main=successor;
  docs.event.workflow_run.head_sha=successor;
  docs.paths=["docs/readme.md"];
  docs.runLists={};
  assert.deepEqual(plan(docs),{state:"held",reason:"exact_gate_missing_or_ambiguous"});
  for(const r of pair) docs.runLists[r.workflow_id]={total_count:1,workflow_runs:[{...r,head_sha:successor}]};
  const observedDocs=plan(docs);
  assert.equal(observedDocs.state,"skipped");
  assert.equal(observedDocs.prior_runtime_backlog,"not_evaluated_or_cleared");
});
test("adapter sees newer main before gate reads and keeps stale runtime pending without dispatch",()=>{
  const a=input(), now="b".repeat(40), mock=fakeGithub(a,false);
  const result=observe(a.event,path=>path.endsWith("/git/ref/heads/main")?{object:{sha:now}}:mock.read(path));
  assert.equal(result.state,"pending_superseded_runtime");
  assert.equal(result.observed_main,now);
  assert.equal(mock.gets.every(path=>path.includes(sha)),true);
});
