import assert from "node:assert/strict";
import test from "node:test";
import { rssOnly, rssOnlyItem, rssOnlyOrigins, substackChannel, verifiedRssOnlyOrigins } from "../rss-only.ts";

test("a platform decision is about the actual channel and exact publication host",()=>{
  assert.equal(substackChannel("NotSubstack","https://essays.example/feed"),false);
  assert.equal(substackChannel("  https://www.substack.com/  "),true);
  assert.equal(substackChannel(null,"https://custom.example/feed","https://foo.substack.com/feed"),true);
  assert.equal(substackChannel(null,"https://substack.com.other.example/feed"),false);
  assert.equal(rssOnly("https://www.asimov.press/p/a"),true);
  assert.equal(rssOnly("https://mag.asimov.press/p/a"),false);
  assert.equal(rssOnly("https://writer.example/p/asimov.press"),false);
  assert.equal(rssOnlyItem({source_domain:"unrelated.example",canonical_url:"https://foo.substack.com/p/a"},new Set()),true);
});

test("cross-host redirects to another custom domain cannot poison independent non-Substack domains into rss-only", async () => {
  // Independent archive redirecting to a separate custom Substack domain must NOT poison the source domain
  assert.equal(
    substackChannel("Substack", "https://slatestarcodex.com/feed/", "https://astralcodexten.com/feed"),
    false,
  );
  assert.equal(
    substackChannel(null, "https://slatestarcodex.com/feed/", "https://astralcodexten.com/feed"),
    false,
  );
  assert.deepEqual(
    verifiedRssOnlyOrigins(
      "slatestarcodex.com",
      "https://slatestarcodex.com/feed/",
      "https://astralcodexten.com/feed",
      "Substack",
    ),
    [],
  );

  // Same-host Substack generator and native *.substack.com delegation remain recognized
  assert.equal(
    substackChannel("Substack", "https://newsletter.example/feed", "https://www.newsletter.example/feed"),
    true,
  );
  assert.deepEqual(
    verifiedRssOnlyOrigins(
      "newsletter.example",
      "https://newsletter.example/feed",
      "https://www.newsletter.example/feed",
      "Substack",
    ),
    ["newsletter.example"],
  );
  assert.deepEqual(
    verifiedRssOnlyOrigins(
      "custom.example",
      "https://custom.example/feed",
      "https://writer.substack.com/feed",
      null,
    ),
    ["custom.example"],
  );

  // Shared non-Substack platforms (FeedBurner, WordPress, Medium, etc.) can never be persisted to discover/rss-only/v1.json
  let stored = [];
  const bucket = {
    async get() { return stored.length ? { etag: "v1", async json() { return [...stored]; } } : null; },
    async put(_key, body) { stored = JSON.parse(body); return { etag: "v2" }; },
  };
  const facts = await rssOnlyOrigins(bucket, [
    "feeds.feedburner.com",
    "wordpress.com",
    "medium.com",
    "public.api.bsky.app",
    "verified-custom.example",
  ]);
  assert.deepEqual(stored, ["verified-custom.example"]);
  assert.equal(rssOnly("https://feeds.feedburner.com/nymag/intelligencer", facts), false);
  assert.equal(rssOnly("https://verified-custom.example/p/hello", facts), true);
});

test("concurrent channel observations merge conditionally and survive later empty reads",async()=>{
  let attempts=0, stored=["known.example"];
  const bucket={
    async get(){
      const copy=[...stored];
      return {etag:"version-"+attempts,async json(){return copy;}};
    },
    async put(_key,body,options){
      assert.equal(options.onlyIf.etagMatches,"version-"+attempts);
      if(!attempts++){
        stored.push("other.example");
        return null;
      }
      stored=JSON.parse(body);
      return {};
    },
  };
  const facts=await rssOnlyOrigins(bucket,["www.New.example","new.example","foo.substack.com",""]);
  assert.deepEqual(stored,["known.example","new.example","other.example"]);
  assert.equal(rssOnly("https://www.new.example/p/one",facts),true);
  assert.equal(rssOnly("new.example.org",facts),false);
  await rssOnlyOrigins(bucket,["new.example"]);
  assert.equal(rssOnly("other.example",await rssOnlyOrigins(bucket)),true);
  assert.equal(attempts,2);
});

test("a broken platform record is not silently treated as permission to request article pages",async()=>{
  await assert.rejects(rssOnlyOrigins({get:async()=>({json:async()=>({})})}),/invalid_rss_only_registry/);
  await assert.rejects(rssOnlyOrigins({get:async()=>null,put:async()=>null},["new.example"]),/rss_registry_changed/);
});
