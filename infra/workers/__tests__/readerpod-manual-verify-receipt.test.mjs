import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {mkdtemp,rm,writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {test as runTest} from "node:test";
import {dirname,join} from "node:path";
import {fileURLToPath} from "node:url";
import {inspectManualReceipt as next} from "../../../scripts/readerpod-manual-verify-receipt.mjs";
runTest("manual inspector reports durable expiry shape without promoting completion or exposing receipt fields",async t=>{
  const here=dirname(fileURLToPath(import.meta.url));
  const day="2026-01-02", run="a0000000-1111-4444-8111-000000000001";
  const request={kind:"discover_manual_collect",day,run_id:run};
  const plan={entries:[{kind:"source"},{kind:"author"}]};
  const position={cursor:0,offset:0,indexPage:2,observed:24,acknowledged:24,unsuccessful:0,authorsAccepted:0,authorsSkipped:0};
  const hold={kind:"expired_reconciled",run_id:run,cursor:0,index_page:2,
    request_etag:"synthetic-request",plan_etag:"synthetic-plan",position_etag:"synthetic-position",
    active_etag:"synthetic-active",lease_etag:"synthetic-lease",released_etag:"synthetic-release"};
  const original={request,plan,position,hold};
  function test(fn,objects){
    return fn({day,run,read:async key=>{
      assert.match(key,new RegExp("^discover/manual-collection/v1/"+day+"/"+run+"/(request|plan|position|complete|hold)\\.json$"));
      return objects[key.split("/").at(-1).split(".")[0]]??null;
    }});
  }
  const result=await test(next,original);
  assert.deepEqual([result.state,result.complete,result.entriesRemaining,result.publisherCandidatesAcknowledged],
    ["terminal_expired_reconciled",false,2,24]);
  assert.ok(!JSON.stringify(result).includes("synthetic")&&!JSON.stringify(result).includes(run));
  const {index_page,...pageZero}=hold;
  const zero=await test(next,{request,plan,hold:{...pageZero,position_etag:null}});
  assert.deepEqual(zero,{state:"terminal_expired_reconciled",admitted:true,planned:{sources:1,authors:1},complete:false});
  for(const objects of [
    {...original,hold:{...hold,index_page:1}},
    {...original,hold:{...hold,run_id:"wrong"}},
    {...original,hold:{...hold,released_etag:""}},
    {...original,hold:{...hold,position_etag:null}},
    {...original,hold:{...hold,cursor:1}},
    {...original,plan:null},
    {...original,plan:{entries:[{kind:"author"}]}},
    {...original,hold:{...hold,kind:"not_recognized"}},
    {...original,complete:{}},
  ]) await assert.rejects(test(next,objects));
  const oldHold={...hold,kind:"origin_authority_unavailable"};
  assert.equal((await test(next,{request,plan,position,hold:oldHold})).state,"terminal_origin_hold");
  assert.equal((await test(next,{request,plan,hold:oldHold})).state,"terminal_origin_hold");
  assert.deepEqual(await test(next,{}),{state:"not_verified_or_not_admitted",admitted:false,complete:false});
  assert.equal((await test(next,{request,plan,position})).state,"in_progress_or_held");
  const folder=await mkdtemp(join(tmpdir(),"readerpod-manual-inspector."));
  t.after(()=>rm(folder,{recursive:true,force:true}));
  for(const [name,data] of Object.entries(original))await writeFile(join(folder,name+".json"),JSON.stringify(data));
  const args=[join(here,"../../../scripts/readerpod-manual-verify-receipt.mjs"),day,run,folder];
  let cli=spawnSync(process.execPath,args,{encoding:"utf8"});
  assert.equal(cli.status,0);
  assert.deepEqual(JSON.parse(cli.stdout),result);
  assert.equal(cli.stderr.trim(),"Local receipt shape only; R2 authenticity is not verified.");
  await writeFile(join(folder,"hold.json"),JSON.stringify({...hold,index_page:9}));
  cli=spawnSync(process.execPath,args,{encoding:"utf8"});
  assert.equal(cli.status,1);assert.equal(cli.stdout,"");
  assert.equal(cli.stderr.trim(),"Manual collection receipt not verified");
});
