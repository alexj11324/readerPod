import assert from "node:assert/strict";
import { test } from "node:test";
import { reconcilePublisherEdgeDuplicateIdentities, saveAuthorRegistryRecord } from "../author-registry.ts";

const writerId = "bbbbbbbb-1111-2222-3333-000000000000";
const publisherId = "aaaaaaaa-1111-2222-3333-000000000000";
const archive = "https://publisher.example/authors/test-writer";
const binding = "authors/by-publisher-edge/publisher.example/test-writer";
const byId = (id) => "authors/by-id/" + id + ".json";

function pair() {
  const common = {
    schema_version: 2, display_name: "Test Writer", normalized_name: "test writer",
    source: "native_rss_feed", is_personal_site: false, identity_conflict: false,
    same_as: [], source_feeds: [], fetched_page_urls: [], cached_at: new Date().toISOString(),
    updated_at: new Date().toISOString(), enrichment_layer: "native_rss",
  };
  const works = [1, 2].map((n) => ({
    url: "https://publisher.example/essays/unique-post-" + n,
    title: "An essay about software number " + n, source_domain: "publisher.example",
    evidence_url: archive + "/rss", byline_authors: ["Test Writer"], content_kind: "article",
  }));
  const edge = {
    kind: "cross_platform_employer", publisher_domain: "publisher.example", corroborated: true,
    claim_text: "Writer for Publisher", corroboration_url: archive,
    recall_exhausted: true, recall_work_count: 2,
  };
  const writer = {
    ...common, author_id: writerId, domain: "writer.example", profile_url: "https://writer.example/",
    next_archive_urls: ["https://writer.example/api/v1/archive?cursor=next"],
    enrichment_status: "partial", bibliography_exhausted: false,
    cross_platform_evidence: [{ ...edge, claim_source: "author_owned_about" }],
    articles: [...works, {
      url: "https://writer.example/p/why-independent-reporting-matters", title: "Why independent reporting matters",
      source_domain: "writer.example", content_kind: "newsletter", author_name: "Test Writer",
      evidence_url: "https://writer.example/api/v1/archive", substack_user_id: "4202",
      byline_authors: ["Test Writer"],
    }], article_count: 3,
  };
  const publisher = {
    ...common, author_id: publisherId, domain: "publisher.example", profile_url: archive,
    next_archive_urls: [], enrichment_status: "completed", bibliography_exhausted: true,
    exhaustion_evidence: "structured_source_closure",
    cross_platform_evidence: [{ ...edge, claim_source: "primary_publisher_adapter" }],
    articles: structuredClone(works), article_count: 2,
  };
  return { writer, publisher };
}

function memory() {
  const data = new Map();
  return {
    data,
    async get(key) { return data.has(key) ? { json: async () => structuredClone(data.get(key)) } : null; },
    async put(key, value) { data.set(key, JSON.parse(value)); },
    async list({ prefix }) {
      return { objects: [...data.keys()].filter((key) => key.startsWith(prefix)).map((key) => ({ key })), truncated: false };
    },
  };
}

function simultaneous({ writer, publisher }) {
  const bucket = memory();
  bucket.data.set(byId(writerId), writer);
  bucket.data.set(byId(publisherId), publisher);
  bucket.data.set(binding + ".json", { author_id: publisherId });
  bucket.data.set(binding + "__pk_substack:uid:4202__aid_" + writerId + ".json", {
    author_id: writerId, platform_person_key: "substack:uid:4202",
  });
  return { CONTENT_BUCKET: bucket };
}

function checkMerged(data) {
  assert.equal(data.get(byId(publisherId)).alias_of, writerId);
  const record = data.get(byId(writerId));
  assert.equal(record.article_count, 3);
  assert.equal(record.domain, "writer.example");
  assert.equal(record.bibliography_exhausted, false);
  assert.equal(record.enrichment_status, "partial");
  assert.deepEqual(record.next_archive_urls, ["https://writer.example/api/v1/archive?cursor=next"]);
  assert.equal(data.get("authors/by-key/publisher.example::test-writer.json").author_id, writerId);
}

test("publisher and independent writer converge in both save orders with the writer cursor still open", async () => {
  for (const order of [["writer", "publisher"], ["publisher", "writer"]]) {
    const env = { CONTENT_BUCKET: memory() };
    const records = pair();
    for (const role of order) await saveAuthorRegistryRecord(env, records[role]);
    checkMerged(env.CONTENT_BUCKET.data);
  }
});

test("sweep resolves a corroborated publisher race exactly once", async () => {
  const env = simultaneous(pair());
  assert.equal((await reconcilePublisherEdgeDuplicateIdentities(env)).merged_groups, 1);
  checkMerged(env.CONTENT_BUCKET.data);
  assert.equal((await reconcilePublisherEdgeDuplicateIdentities(env)).merged_groups, 0);
});

test("a shared name and archive cannot override missing or conflicting evidence", async () => {
  for (const change of [
    ({ writer }) => { writer.cross_platform_evidence[0].corroborated = false; },
    ({ writer }) => { writer.cross_platform_evidence[0].claim_source = "primary_publisher_adapter"; },
    ({ publisher }) => { publisher.articles[0].byline_authors.push("A coauthor"); },
    ({ publisher }) => { publisher.articles[0].substack_user_id = "999"; },
    ({ publisher }) => { publisher.articles = []; },
    ({ writer }) => { writer.articles.pop(); },
    ({ writer, publisher }) => { writer.same_as = ["https://x.com/first"]; publisher.same_as = ["https://x.com/second"]; },
    ({ publisher }) => { publisher.profile_url = archive + "-other"; },
  ]) {
    const records = pair();
    change(records);
    const env = simultaneous(records);
    assert.equal((await reconcilePublisherEdgeDuplicateIdentities(env)).merged_groups, 0, String(change));
    assert.equal(env.CONTENT_BUCKET.data.get(byId(publisherId)).author_id, publisherId);
  }
});

test("structured solo bylines require the exact archive when work evidence is absent", async () => {
  for (const scenario of ["archive", "wrong-path", "unstructured", "conflict"]) {
    const records = pair();
    for (const work of records.writer.articles.slice(0, 2)) {
      delete work.evidence_url;
      work.kind_authoritative = scenario !== "unstructured";
      work.evidence_source_url = scenario === "wrong-path" ? archive + "-other" : archive;
      if (scenario === "conflict") work.evidence_url = "https://unrelated.example/article";
    }
    const env = simultaneous(records);
    const result = await reconcilePublisherEdgeDuplicateIdentities(env);
    assert.equal(result.merged_groups, scenario === "archive" ? 1 : 0, scenario);
    if (scenario === "archive") checkMerged(env.CONTENT_BUCKET.data);
  }
});
