import assert from "node:assert/strict";
import { test } from "node:test";
import { replayDjangoAuthorSync, scheduleDjangoAuthorSync } from "../author-registry.ts";

test("sync failures queue only the id and retry uses the latest complete record", async () => {
  const id = "f9733496-892f-48e4-986a-7f6c153efcac";
  const record = { author_id:id, domain:"example.com", display_name:"A Writer", normalized_name:"a writer",
    articles:[], article_count:0, same_as:[], is_personal_site:false, schema_version:2,
    updated_at:new Date().toISOString(), enrichment_status:"partial" };
  const posts=[], jobs=[], receipts=[];
  const env = {
    CONTENT_BUCKET: { get: async () => ({json:async()=>record}), put:async k=>receipts.push(k) },
    IMPORT_QUEUE: { send: async j=>jobs.push(j) },
    DJANGO_BACKEND: { async __fetch(req) {
      posts.push(await req.json());
      return new Response("{}", {status:posts.length === 1 ? 500 : 200});
    } },
  };
  let task;
  scheduleDjangoAuthorSync(env,record,{ctx:{waitUntil(t){task=t;}}});
  await task;
  assert.deepEqual(jobs,[{kind:"author_registry_sync",authorId:id}]);
  record.article_count=1;
  await assert.rejects(replayDjangoAuthorSync(env,id), /snapshot_unavailable/);
  record.articles.push({title:"Why the oceans are getting warmer",url:"https://example.com/oceans"});
  await replayDjangoAuthorSync(env,id);
  assert.equal(posts.length,2);
  assert.equal(posts[1].articles.length,1);
  assert.equal(receipts.length,1);
});
