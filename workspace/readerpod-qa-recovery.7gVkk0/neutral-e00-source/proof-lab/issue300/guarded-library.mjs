import assert from "node:assert/strict";
import {request as localHTTP} from "node:http";
import {pathToFileURL} from "node:url";
import {readFileSync} from "node:fs";
import {randomUUID} from "node:crypto";

const W=process.argv[2], bridge=new URL(process.argv[3]);
const {default:worker,setClerkJwtVerifierForTests,setContainerFetchForTests}=await import(pathToFileURL(W+"/index.ts"));
const {currentBodyReceipt}=await import(pathToFileURL(W+"/publication-body-receipt.ts"));
const {readingKey,PUBLISHED_READING_KEY}=await import(pathToFileURL(W+"/public-reading.ts"));
const {servingFixture}=await import(pathToFileURL(W+"/__tests__/fixtures/serving-authority.mjs"));
const {rows:sql,tokens,ordinary}=JSON.parse(readFileSync(process.argv[4],"utf8"));
const artifact="b".repeat(64), secret="bound-synthetic-product-mount";
const catalog="/v1/discover/catalog/reading-candidates", library="/v1/library/items",
  read="/v1/discover/reading-events", privateRead="/v1/discover/reading-receipts-v1",
  imports="/v1/library/imports", search="/v1/search", snapshot="/v1/sync/snapshot", push="/v1/sync/push",
  privateSnapshot="/v1/sync/internal/snapshot-v1", privatePush="/v1/sync/internal/push-v1",
  ownerSetup="/v1/users/session/initialize", privateSetup="/v1/internal/users/session/initialize-v1";
const alpha="user_fixturealpha", beta="user_fixturebeta";
const stamp=new Date(Date.now()-2300).toISOString();
const cards=sql.map(row=>({...row,catalog_source_id:row.source_id,jev_assessed_at:stamp,jev_assessed:true,
  jev_triage_action:"pass",jev_content_format:"standalone_essay_or_report",content_kind:"article",
  quality_weight:0.7,reading_time_minutes:9}));
servingFixture(cards,secret);
for (let i=0;i<cards.length;i++) Object.assign(cards[i],{id:sql[i].id,catalog_source_id:sql[i].source_id});

const publication={automated:true,generated_at:stamp,run_completed_at:stamp,items:cards,version:1,synced_sources:1};
const fixtures=new Map(cards.map((r,i)=>{
  const plaintext=("The birds crossed the garden while the research team followed their familiar route. ").repeat(13);
  const blocks=Array.from({length:6},(_,j)=>({locator_id:"blk_v1_"+String(j).padStart(4,"0")+"_11223344",position:j,block_type:"paragraph",plain_text:plaintext+j}));
  const article={canonical_url:r.canonical_url,access_state:"public_full",markdown_body:blocks.map(b=>b.plain_text).join("\n\n"),
    title:r.title,quality_signals:{word_count:650},blocks};
  const metadata={key:readingKey(r.canonical_url),etag:"fixture-e-"+i,version:"fixture-v-"+i,size:4096,
    uploaded:new Date(Date.now()-4000)};
  return [metadata.key,{metadata,article}];
}));
const io={body:0,dbCatalog:0,dbSave:0,head:0,external:0};
const mountCounts={all:0};
let missingArtifact=false;
async function forward(path,method,incoming,body) {
  assert([catalog,imports,library,search,privateSetup,privateSnapshot,privatePush,privateRead,privateRead+"/lookup"].some(p=>path===p||path.startsWith(p+"?"))
    || path.startsWith(library+"/") || path.startsWith("/fixture-control/"),path);
  const headers=Object.fromEntries(new Headers(incoming));
  if(body!==undefined) headers["content-length"]=Buffer.byteLength(body);
  return new Promise((resolve,reject)=>{
    const req=localHTTP(new URL(path,bridge),{method,headers},res=>{
      const chunks=[];
      res.on("data",chunk=>chunks.push(chunk));
      res.on("end",()=>resolve(new Response(Buffer.concat(chunks),{status:res.statusCode,headers:res.headers})));
    });
    req.on("error",reject); req.end(body);
  });
}
globalThis.fetch=async (input,init)=>{
  const url=String(input);
  if(url!=="https://catalog.fixture.invalid"+catalog){io.external++;assert.fail("unexpected egress "+url);}
  assert.equal(init.method,"POST");
  io.dbCatalog++; return forward(catalog,"POST",init.headers,init.body);
};
setClerkJwtVerifierForTests(async token=>{
  const subject=Object.entries(tokens).find(([,value])=>value===token)?.[0];
  return subject?{ok:true,sub:subject}:{ok:false,reason:"invalid"};
});
setContainerFetchForTests(async request=>{
  const url=new URL(request.url);
  mountCounts.all++;
  const headers=new Headers(request.headers), body=request.body === null ? undefined : await request.text();
  if(url.pathname===imports){ io.dbSave++;
    if(missingArtifact) headers.set("X-ReaderPod-Expected-Django-Artifact","e".repeat(64)); }
  const result=await forward(url.pathname+url.search,request.method,headers,body);
  if (process.env.FIXTURE_TRACE==="1" && url.pathname===imports) console.error(
    "contained import boundary", {status:result.status,
      mounted:result.headers.has("X-ReaderPod-Django-Artifact"),
      response:(await result.clone().json()).code || "accepted"});
  return result;
});
const env={BACKEND_ORIGIN:"https://catalog.fixture.invalid",WORKER_SHARED_SECRET:secret,
  RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact,DISCOVER_AUTOMATIC_READING:"true",
  DISCOVER_PUBLIC_READING:"true",CONTENT_BUCKET:{
    async get(key){
      if(key===PUBLISHED_READING_KEY)return {json:async()=>publication};
      if(!fixtures.has(key))return null;
      io.body++; const f=fixtures.get(key);
      return {...f.metadata,json:async()=>structuredClone(f.article)};
    },
    async head(){io.head++;assert.fail("a saved reader open must never HEAD an object");},
    async list(){assert.fail("a reader open must never list storage");},
  }};
const request=(path,subject,method="GET",payload=undefined,extra={})=>worker.fetch(
  new Request("https://product.fixture.invalid"+path,{method,
    headers:{...(subject?{Authorization:"Bearer "+tokens[subject]}:{}),...extra,
      ...(payload?{"Content-Type":"application/json"}:{})},
    ...(payload?{body:JSON.stringify(payload)}:{})}),env,{waitUntil(){}});
const expect=async (res,status)=>{
  const body=await res.json(); assert.equal(res.status,status,JSON.stringify(body));
  assert.match(res.headers.get("Cache-Control")||"",/private.*no-store/);
  assert.match(res.headers.get("Vary")||"",/authorization/i);
  return body;
};
const condition = (row,owner) => currentBodyReceipt(publication,row,readingKey(row.canonical_url),
  fixtures.get(readingKey(row.canonical_url)).metadata,owner);
const [article,link]=cards;
const pin=condition(article,alpha); assert.match(pin,/^[0-9a-f]{64}$/);
await expect(await request(ownerSetup,null,"POST",{}),401);
for(const who of [alpha,beta,alpha]){
  const setup=await expect(await request(ownerSetup,who,"POST",{}),200);
  assert.deepEqual(setup,{policy:"readerpod-account-v1",ready:true});
}
await expect(await request(ownerSetup,alpha,"POST",{owner:beta}),400);
const erasure="/v1/sync/account/erasure-requests";
const beforeErasure=mountCounts.all;
const eraseBody={policy:"readerpod-erasure-v1",confirmation_phrase:"DELETE MY ACCOUNT"};
for(const body of [eraseBody,{...eraseBody,recent_auth_token:"legacy-fictional"}]){
  const blocked=await expect(await request(erasure,alpha,"POST",body),503);
  assert.equal(blocked.error_code,"account_erasure_unavailable");
  assert.equal(blocked.job_id,undefined);
}
await expect(await request(erasure,null,"POST",eraseBody),401);
assert.equal(mountCounts.all,beforeErasure,"mixed mounted artifact must receive no destructive request");

const data={url:article.canonical_url,from_discover:true,saved_via:"manual",publication_version:pin,note:"Private α"};
const stable="discover-pending-"+randomUUID();
const idempotent={"Idempotency-Key":stable};
await expect(await request(imports,null,"POST",data,idempotent),401);
assert.equal(io.dbSave,0);
missingArtifact=true;
await expect(await request(imports,alpha,"POST",data,idempotent),503);
missingArtifact=false;
const accepted=await expect(await request(imports,alpha,"POST",data,idempotent),201);
const saved=accepted.library_item;
assert.equal(accepted.publication_version,pin);
assert.equal(saved.import_status,"ready");
assert.equal(saved.guarded_published_body,true);
assert.equal(saved.article.access_state,"public_full");
const replay=await expect(await request(imports,alpha,"POST",data,idempotent),200);
assert.equal(replay.library_item.id,saved.id);
const beforeWrong=io.body;
await expect(await request(imports,beta,"POST",data,idempotent),409);
assert.equal(io.body,beforeWrong+1);
const selected=await request(library+"?state=queue",alpha);
assert.equal(selected.status,200);
const list=(await selected.json()).items;
assert.equal(list.length,1);
assert.equal(list[0].guarded_published_body,true);
assert.equal(list[0].import_status,"fallback");
assert.equal(list[0].article.access_state,"metadata_only");
const snap=await expect(await request(snapshot+"?entity_type=library_item",alpha),200);
const cachedShell=snap.items.find(item=>item.id===saved.id);
assert.equal(cachedShell.article.canonical_url,article.canonical_url);
assert.equal(cachedShell.guarded_published_body,true);
const check={"X-ReaderPod-Saved-Copy":"check"};
const bodyPath=library+"/"+saved.id+"/content";
const beforeOpen={...io};
await expect(await request(bodyPath,beta,"GET",undefined,check),404);
assert.equal(io.body,beforeOpen.body);
await expect(await request(bodyPath,alpha),404);
assert.equal(io.body,beforeOpen.body);
const opened=await request(bodyPath,alpha,"GET",undefined,check);
assert.equal(opened.headers.get("X-ReaderPod-Saved-Copy"),"verified");
const content=await expect(opened,200);
assert.equal(content.article_id,saved.article_id);
assert.ok(content.markdown_body.startsWith("The birds crossed"));
assert.deepEqual({b:io.body-beforeOpen.body,c:io.dbCatalog-beforeOpen.dbCatalog},{b:1,c:1});
assert.equal(opened.headers.get("X-ReaderPod-Discover-Edition"),pin);
const noVisit=await forward("/fixture-control/check-no-visits","POST",{});
const beforeReading=await noVisit.json(); assert.equal(beforeReading.count,0);
const foreground={item_url:article.canonical_url,event_type:"completion",dwell_seconds:32,session_id:randomUUID(),
  occurred_at:new Date().toISOString(),publication_version:pin};
const acceptedRead=await expect(await request(read,alpha,"POST",foreground),202);
assert.equal(acceptedRead.session_id,foreground.session_id);
assert.equal(acceptedRead.publication_version,pin);
await expect(await request(read,beta,"POST",foreground),409);
const recent=await expect(await request(snapshot+"?entity_type=recent_read",alpha),200);
assert.ok(recent.items.some(item=>item.article_id===saved.article_id));
assert.ok(["library_note_cas_v1","reader_anchors_v2","discover_save_v1"].every(bit=>snap.capabilities.includes(bit)));
const edit=(entity_type,entity_id,payload,base_version=null,operation="upsert")=>({
  mutation_id:randomUUID(),entity_id,entity_type,operation,base_version,payload,client_ts:new Date().toISOString(),
});
const sync=async (actor,mutations,device_id="paired-reader-native")=>
  (await expect(await request(push,actor,"POST",{device_id,platform:"ios",app_version:"fixture",mutations}),200)).results;
const firstNote=edit("library_item",saved.id,{base_note:"Private α",note:"Private α (updated)"});
assert.equal((await sync(alpha,[firstNote]))[0].status,"applied");
const stale=edit("library_item",saved.id,{base_note:"Private α",note:"Stale device debt",is_pinned:true});
assert.equal((await sync(alpha,[stale], "paired-old-device"))[0].error_code,"note_conflict");
assert.equal((await sync(alpha,[firstNote], "paired-old-device"))[0].status,"duplicate_ignored");
assert.equal((await sync(alpha,[{...firstNote,entity_id:randomUUID()}]))[0].error_code,"mutation_identity_conflict");
const ordinaryContent=await expect(await request(library+"/"+ordinary+"/content",alpha),200);
assert.equal(ordinaryContent.blocks[0].plain_text,"前文 🙂!");
await expect(await request(library+"/"+ordinary+"/content",beta),404);
const highlight=randomUUID(), noteId=randomUUID(), guardAnchor=randomUUID();
const bound={anchor_version:2,library_item_id:ordinary,article_id:ordinaryContent.article_id,
  content_version:ordinaryContent.content_version,locator_id:ordinaryContent.blocks[0].locator_id};
const selection={...bound,kind:"highlight",quoted_text:"🙂",prefix_context:"前文 ",suffix_context:"!",
  start_utf16:3,length_utf16:2,track:"translation",is_legacy_track_inferred:false,presentation_style:"underline",
  color:"pink",view_language:"zh-Hans",client_created_at:"2026-12-14T07:00:00.000Z",
  client_updated_at:"2026-12-14T07:00:00.012Z",base_note_versions:{}};
const guardSelection={...selection,library_item_id:saved.id,article_id:saved.article_id,
  content_version:content.content_version,locator_id:content.blocks[0].locator_id};
assert.equal((await sync(alpha,[edit("highlight",guardAnchor,guardSelection,0)]))[0].status,"rejected");
const hcmd=edit("highlight",highlight,selection,0);
const ncmd=edit("note",noteId,{...bound,highlight_id:highlight,base_highlight_version:1,body:"备注"},0);
const [hResult,nResult]=await sync(alpha,[hcmd,ncmd]);
assert.equal(hResult.status,"applied",JSON.stringify(hResult));
assert.equal(nResult.status,"applied",JSON.stringify(nResult));
assert.equal(hResult.merged_payload.track,"translation");
assert.deepEqual([hResult.merged_payload.start_utf16,hResult.merged_payload.length_utf16],[3,2]);
assert.equal(nResult.merged_payload.body,"备注");
assert.deepEqual((await sync(alpha,[hcmd,ncmd], "paired-old-device")).map(r=>r.status),
  ["duplicate_ignored","duplicate_ignored"]);
assert.equal((await sync(alpha,[{...ncmd,payload:{...ncmd.payload,body:"Unexpected body"}}]))[0].error_code,
  "mutation_identity_conflict");
assert.equal((await sync(beta,[hcmd,ncmd]))[0].status,"rejected");
const getInventory=async (kind,actor)=>await expect(await request(snapshot+"?entity_type="+kind,actor),200);
assert.equal((await getInventory("highlight",alpha)).items[0].quoted_text,"🙂");
assert.equal((await getInventory("note",alpha)).items[0].body,"备注");
assert.deepEqual((await getInventory("note",beta)).items,[]);
const row=(await getInventory("library_item",alpha)).items.find(item=>item.id===saved.id);
assert.equal(row.note,"Private α (updated)");
assert.equal(row.is_pinned,false);
const staleAnnotation=edit("note",noteId,{...ncmd.payload,body:"Stale annotation"},0);
assert.equal((await sync(alpha,[staleAnnotation]))[0].error_code,"anchor_conflict");
const removal=edit("highlight",highlight,{...selection,base_note_versions:{[noteId]:1}},1,"delete");
assert.equal((await sync(alpha,[removal]))[0].status,"applied");
assert.ok((await getInventory("note",alpha)).items.length===0);
const linkPin=condition(link,alpha);
const linkData={url:link.canonical_url,from_discover:true,saved_via:"manual",publication_version:linkPin};
const denied=await expect(await request(imports,alpha,"POST",linkData,{"Idempotency-Key":"discover-pending-"+randomUUID()}),409);
assert.equal(denied.code,"discover_link_only");
const linked=await expect(await request(imports,alpha,"POST",{...linkData,saved_via:"discover_link_v1"},
    {"Idempotency-Key":"discover-link-"+randomUUID()}),201);
assert.equal(linked.save_mode,"link_only");
assert.equal(linked.library_item.article.access_state,"metadata_only");
assert.notEqual(linked.library_item.guarded_published_body,true);
const b=io.body;
await expect(await request(library+"/"+linked.library_item.id+"/content",alpha,"GET",undefined,check),404);
assert.equal(io.body,b);
const searchInput={q:"PRIVATE α",scope:"notes",limit:20,continuity:"v1"};
const one=await expect(await request(search,alpha,"POST",searchInput),200);
assert.equal(one.total,1); assert.equal(one.search_continuity,"v1"); assert.equal(one.next_page_token,null);
const none=await expect(await request(search,beta,"POST",searchInput),200);
assert.equal(none.total,0);
const change=await forward("/fixture-control/withdraw","POST",{});
assert.equal(change.status,200);
await expect(await request(bodyPath,alpha,"GET",undefined,check),404);
assert.equal(io.head,0); assert.equal(io.external,0);
process.stdout.write(JSON.stringify({io,mounts:mountCounts.all,item:saved.id,link:linked.library_item.id,visit:foreground.session_id,beforeReading}));
