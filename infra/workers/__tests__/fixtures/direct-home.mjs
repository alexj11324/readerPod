import assert from "node:assert/strict";
import { PUBLISHED_READING_KEY, readingKey } from "../../public-reading.ts";
import { servingFixture } from "./serving-authority.mjs";

// No source fetch, third-party provider or new product eligibility. The test
// creates a synthetic current edition and separately answers its exact grants.
export async function mountDirectHome(bucket, input, {prove=()=>true}={}) {
  const snapshot = structuredClone(input);
  Object.assign(snapshot,{automated:true,run_completed_at:snapshot.run_completed_at??snapshot.generated_at,
    daily_run_date:snapshot.daily_run_date??snapshot.generated_at.slice(0,10)});
  for(const item of snapshot.items) item.content_kind??="article";
  const grant=servingFixture(snapshot.items);
  const keys=new Map(snapshot.items.filter(prove).map(row=>[readingKey(row.canonical_url),
    {key:readingKey(row.canonical_url),uploaded:new Date()}]));
  const originalHead=bucket.head?.bind(bucket);
  bucket.head=async key=>keys.get(key)??await originalHead?.(key)??null;
  await bucket.put(PUBLISHED_READING_KEY,JSON.stringify(snapshot));
  return {snapshot,grant,env:{CONTENT_BUCKET:bucket,DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true",...grant.env}};
}
export function directOwnerReply(request, {completed="-", excluded="-", meaningful="-", state="cold_start_new_user", topics=[]}={}) {
  assert.equal(request.headers.get("X-ReaderPod-Discover-Projection"),"owner-window");
  return Response.json({sections:[],personalization_state:state,preferred_topics:topics},{headers:{
    "X-ReaderPod-Discover-Policy":"completed-v3",
    "X-ReaderPod-Discover-Owner-Window":"owner-window-v1",
    "X-ReaderPod-Discover-Completed-V3":completed,
    "X-ReaderPod-Discover-Excluded":excluded,
    "X-ReaderPod-Discover-Read-History-Policy":"meaningful-v1",
    "X-ReaderPod-Discover-Read-History-V1":meaningful,
  }});
}

// Supporting qualification rows for feature fixtures whose specific cards
// are only two of at least twenty independently renderable publishers.
export function withDistinctPublishers(snapshot, count=24) {
  const sample=snapshot.items[0];
  const extra=Array.from({length:count},(_,i)=>{
    const domain="supplemental-"+i+".example.org";
    return {...sample,id:"fixture-supplemental-"+i,catalog_source_id:undefined,source_id:undefined,
      canonical_url:"https://"+domain+"/articles/example", source_name:"Supplemental "+i,
      source_domain:domain,source_slug:"supplemental-"+i,author_name:"Fixture Staff",
      title:"Supplemental Synthetic Report "+i,quality_weight:0.75};
  });
  return {...snapshot,items:[...snapshot.items,...extra],item_count:snapshot.items.length+count};
}
