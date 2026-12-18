import assert from "node:assert/strict";
import {request as localHTTP} from "node:http";
import {pathToFileURL} from "node:url";
import {readFileSync} from "node:fs";
const W=process.argv[2], bridge=new URL(process.argv[3]);
const {default:worker,setClerkJwtVerifierForTests,setContainerFetchForTests}=await import(pathToFileURL(W+"/index.ts"));
const state=JSON.parse(readFileSync(process.argv[4],"utf8"));
const {tokens,item,article,edition,canonical,feed,media,track,vtt,guid}=state;
const alpha="user_fixturealpha",beta="user_fixturebeta";
const generation="/v1/reader-audio/audio/transcribe", inventory="/v1/library/items",
  content=inventory+"/"+item+"/content";
const cap="/v1/internal/publisher-captions/", setup="/v1/internal/users/session/initialize-v1";
const artifact="b".repeat(64),secret="bound-synthetic-product-mount";
const env={WORKER_SHARED_SECRET:secret,RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact};
const io={feed:0,track:0,plan:0,commit:0,generate:0,content:0,unexpected:0,lost:0,ack:0,retry:0};
let lostReady=false, forbidOrigin=false;
async function forward(path,method,incoming,body) {
  assert([generation,inventory,content,setup,cap+"plan",cap+"commit","/fixture-control/withdraw-podcast",
    "/fixture-control/omit-publisher-track","/fixture-control/replace-podcast-feed",
    "/fixture-control/podcast-state","/fixture-control/verify-bad-commit"].includes(path),path);
  const headers=Object.fromEntries(new Headers(incoming));
  if(body!==undefined) headers["content-length"]=Buffer.byteLength(body);
  return new Promise((resolve,reject)=>{
    const req=localHTTP(new URL(path,bridge),{method,headers},res=>{
      let parts=[];res.on("data",chunk=>parts.push(chunk));
      res.on("end",()=>resolve(new Response(Buffer.concat(parts),{status:res.statusCode,headers:res.headers})));
    });
    req.on("error",reject);req.end(body);
  });
}
const xml=`<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"
  xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel><title>Publisher Series</title>
  <link>${canonical}</link><description>Official episode index</description><language>en</language>
  <item><title>Two voices</title><link>${canonical}</link><description>Reviewed episode</description>
  <guid isPermaLink="false">${guid}</guid><enclosure url="${media}" length="32768" type="audio/mpeg"/>
  <podcast:transcript url="${track}" type="text/vtt" language="en"/>
  </item></channel></rss>`;
globalThis.fetch=async (url,init)=>{
  assert.equal(forbidOrigin,false,"completed captions may not refetch their source");
  if(String(url)===feed){io.feed++;assert.equal(init.redirect,"error");return new Response(xml,{headers:{"Content-Type":"application/rss+xml"}});}
  if(String(url)===track){io.track++;assert.equal(init.redirect,"error");return new Response(vtt,{headers:{"Content-Type":"text/vtt"}});}
  io.unexpected++;assert.fail("protected fixture attempted forbidden network I/O");
};
setClerkJwtVerifierForTests(async token=>{
  const subject=Object.entries(tokens).find(([,value])=>value===token)?.[0];
  return subject?{ok:true,sub:subject}:{ok:false,reason:"invalid"};
});
setContainerFetchForTests(async request=>{
  const path=new URL(request.url).pathname, body=request.body===null?undefined:await request.text();
  if(path===generation){
    io.generate++;
    const op=JSON.parse(body);
    assert.deepEqual(Object.keys(op).sort(),["article_id","content_version","library_item_id"]);
  }
  if(path===cap+"plan")io.plan++;
  if(path===cap+"commit")io.commit++;
  if(path===content)io.content++;
  const response=await forward(path,request.method,request.headers,body);
  if(path===generation&&lostReady&&response.status===409){
    lostReady=false;io.lost++;throw Error("fixture lost the settled no-generation receipt");
  }
  return response;
});
const ctx={waitUntil(){}};
const send=(path,who,method="GET",data)=>worker.fetch(new Request("https://reader.fixture.invalid"+path,{
  method, headers:{...(who?{Authorization:"Bearer "+tokens[who]}:{}),...(data?{"Content-Type":"application/json"}:{})},
  ...(data?{body:JSON.stringify(data)}:{})}),env,ctx);
const result=async (r,status,code=undefined)=>{
  const b=await r.json();assert.equal(r.status,status,JSON.stringify(b));if(code)assert.equal(b.code,code);return b;
};
const expectSilent=()=>assert.equal(io.unexpected,0);
const command={library_item_id:item,article_id:article,content_version:edition,audio_url:"https://not-authority.example.invalid/audio.mp3"};
const early=await result(await send(content,alpha),200);
assert.equal(early.transcript_status,"unavailable");
assert.equal(early.generation_allowed,false);
assert.equal(early.transcript,null);
await result(await send(generation,null,"POST",command),401,"sign_in_required");
await result(await send(generation,alpha,"POST",{audio_url:command.audio_url}),409,"transcript_changed");
await result(await send("/v1/stt/transcribe",alpha,"POST",command),404,"not_found");
assert.equal(io.generate,0);
await result(await send(generation,beta,"POST",command),409,"transcript_changed");
await result(await send(generation,alpha,"POST",command),503,"transcript_unavailable");
assert.equal(io.feed+io.track,0);
const control=(action)=>forward("/fixture-control/"+action,"POST",{});
async function capture({permitRetry=false}={}){
  await worker.queue({queue:"fixture",messages:[{
    attempts:1,body:{kind:"publisher_captions",articleId:article},
    ack(){io.ack++;}, retry(){assert.equal(permitRetry,true);io.retry++;},
  }]},env,ctx);
}
await capture({permitRetry:true});
assert.deepEqual(await result(await control("podcast-state"),200),{rows:0,writes:0,sha256:null});
assert.equal(io.retry,1);
await capture();
assert.equal(io.ack,1);
const admitted=await result(await control("podcast-state"),200);
assert.equal(admitted.rows,1);
assert.equal(admitted.writes,1);
forbidOrigin=true;
await capture();
const ready=await result(await send(content,alpha),200);
assert.equal(ready.transcript_status,"ready");
assert.equal(ready.generation_allowed,false);
assert.deepEqual(ready.allowed_stt_model_keys,[]);
assert.equal(ready.transcript.source_kind,"rss_transcript");
assert.deepEqual(ready.transcript.segments.map(s=>[s.speaker,s.start_ms,s.end_ms]),[["Sam",125,1300],["Jo",1360,2680]]);
await result(await send(content,beta),404);
lostReady=true;
await result(await send(generation,alpha,"POST",command),503,"transcript_unavailable");
const repeats=await Promise.all(Array.from({length:6},()=>send(generation,alpha,"POST",command)));
for(const r of repeats)await result(r,409,"transcript_exists");
assert.equal(io.lost,1);
assert.equal(io.feed+io.track,4);
const drift=await result(await control("omit-publisher-track"),200);
assert.ok(drift.edition>edition);
await capture();
const afterDrift=await result(await send(content,alpha),200);
assert.equal(afterDrift.transcript_status,"ready");
assert.deepEqual(afterDrift.transcript,ready.transcript);
assert.equal(afterDrift.generation_allowed,false);
assert.deepEqual(await result(await control("podcast-state"),200),admitted);
const replacement=await result(await control("replace-podcast-feed"),200);
assert.deepEqual(replacement,{replaced:true,old_is_withdrawn:true,item_rights:"public_or_licensed_full"});
await capture();
const afterReplacement=await result(await send(content,alpha),200);
assert.equal(afterReplacement.transcript_status,"ready");
assert.deepEqual(afterReplacement.transcript,ready.transcript);
const refreshed=(await result(await send(inventory,alpha),200)).items.find(row=>row.id===item);
assert.equal(refreshed.article.access_state,"public_full");
assert.equal(refreshed.article.source_type,"podcast");
assert.deepEqual(await result(await control("podcast-state"),200),admitted);
const latest={...command,content_version:drift.edition};
await result(await send(generation,alpha,"POST",latest),409,"transcript_exists");
await result(await send(content,beta),404);
assert.deepEqual(await result(await control("verify-bad-commit"),200),{status:"repair_required"});
await result(await control("withdraw-podcast"),200);
await capture();
const withdrawn=await result(await send(content,alpha),200);
assert.equal(withdrawn.transcript,null);
assert.equal(withdrawn.transcript_status,"unavailable");
assert.equal(withdrawn.generation_allowed,false);
assert.equal(withdrawn.blocks.length,0);
const masked=(await result(await send(inventory,alpha),200)).items.find(row=>row.id===item);
assert.equal(masked.article.access_state,"metadata_only");
await result(await send(generation,alpha,"POST",latest),503,"transcript_unavailable");
assert.deepEqual(await result(await control("podcast-state"),200),admitted);
assert.equal(io.feed+io.track,4);
expectSilent();
process.stdout.write(JSON.stringify(io));
