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
    next_archive_urls: ["https://writer.example/archive?page=2"],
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
  assert.deepEqual(record.next_archive_urls, ["https://writer.example/archive?page=2"]);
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

for (const phase of ["pre-write", "post-write"]) {
  test(phase + " publisher lookup merges matching person keys without a bare pointer", async () => {
    for (const reverse of phase === "post-write" ? [false, true] : [false]) {
      const { writer, publisher } = pair();
      const extra = {
        ...publisher.articles[0], substack_user_id: "4202",
        url: "https://publisher.example/essays/unique-post-3", title: "An essay about software number 3",
      };
      publisher.articles.push(extra);
      publisher.article_count = publisher.articles.length;
      publisher.cross_platform_evidence[0].recall_work_count = publisher.article_count;
      const bucket = memory();
      const save = record => saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, record);
      if (phase === "pre-write") {
        await save(writer);
        await save(publisher);
      } else {
        // The lower ID wins a race. Make both bindings visible before either save reads back.
        [writer.author_id, publisher.author_id] = [publisherId, writerId];
        const ready = Promise.withResolvers();
        const put = bucket.put;
        let bindings = 0;
        bucket.put = async (key, value) => {
          await put(key, value);
          if (!key.startsWith(binding + "__pk_")) return;
          if (++bindings === 2) ready.resolve();
          await ready.promise;
        };
        await Promise.all((reverse ? [publisher, writer] : [writer, publisher]).map(save));
      }
      assert.equal(bucket.data.has(binding + ".json"), false);
      assert.equal(bucket.data.get(byId(publisher.author_id)).alias_of, writer.author_id);
      const saved = bucket.data.get(byId(writer.author_id));
      const indexed = bucket.data.get("authors/by-key/publisher.example::test-writer.json");
      assert.equal(indexed.author_id, writer.author_id);
      const expected = [...writer.articles, extra].map(a => a.url).sort();
      for (const record of [saved, indexed]) {
        assert.equal(record.article_count, 4);
        assert.deepEqual(record.articles.map(a => a.url).sort(), expected);
      }
    }
  });
}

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

test("independent and publication histories retain the union through permuted saves and repeated sweeps", async () => {
  for (const count of [1, 2, 11, 35]) {
    for (const reverse of [true, false]) {
      const records = pair();
      const { writer, publisher } = records;
      const extra = Array.from({ length: count }, (_, i) => ({
        ...publisher.articles[0],
        title: "An additional publisher essay number " + i,
        url: "https://publisher.example/essays/extra-work-" + i,
      }));
      publisher.articles.push(...extra);
      publisher.article_count = publisher.articles.length;
      publisher.cross_platform_evidence[0].recall_work_count = publisher.articles.length;
      if (reverse) publisher.articles.reverse();
      writer.works_reconcile_revision = reverse ? 3 : 8;
      publisher.works_reconcile_revision = reverse ? 8 : 3;
      const expected = new Set([...writer.articles, ...publisher.articles].map(a => a.url));
      const direct = await saveAuthorRegistryRecord({ CONTENT_BUCKET: memory() }, {
        ...writer, articles: [...extra, ...writer.articles], article_count: expected.size,
      });
      assert.ok(direct.works_snapshot_hash);
      for (const mode of ["writer-first", "publisher-first", "concurrent"]) {
        const snapshots = structuredClone(records);
        const env = mode === "concurrent" ? simultaneous(snapshots) : { CONTENT_BUCKET: memory() };
        if (mode !== "concurrent") {
          const order = mode === "writer-first" ? ["writer", "publisher"] : ["publisher", "writer"];
          for (const role of order) await saveAuthorRegistryRecord(env, snapshots[role]);
        }
        for (let pass = 0; pass < 3; pass++) {
          const result = await reconcilePublisherEdgeDuplicateIdentities(env);
          if (pass > 0) assert.equal(result.merged_groups, 0);
          const canonical = env.CONTENT_BUCKET.data.get(byId(writerId));
          assert.equal(env.CONTENT_BUCKET.data.get(byId(publisherId)).alias_of, writerId);
          assert.equal(canonical.article_count, expected.size);
          assert.equal(canonical.articles.length, expected.size);
          assert.deepEqual(new Set(canonical.articles.map(a => a.url)), expected);
          assert.equal(canonical.works_snapshot_hash, direct.works_snapshot_hash, mode);
          assert.equal(canonical.works_reconcile_revision, 8, mode);
          assert.deepEqual(canonical.next_archive_urls, writer.next_archive_urls);
          assert.equal(canonical.bibliography_exhausted, false);
        }
      }
    }
  }
});

test("a replacement advances the saved revision only once, even after a stale replay", async () => {
  for (const removed of [1, 2]) {
    const env = { CONTENT_BUCKET: memory() };
    const { writer } = pair();
    const original = await saveAuthorRegistryRecord(env, { ...writer, works_reconcile_revision: 7 });
    const articles = writer.articles.slice(removed);
    const replacement = { ...writer, articles, article_count: articles.length, works_reconcile_revision: 2 };
    const changed = await saveAuthorRegistryRecord(env, replacement);
    assert.notEqual(changed.works_snapshot_hash, original.works_snapshot_hash);
    assert.equal(changed.works_reconcile_revision, 8);
    for (const rows of [articles.toReversed(), articles]) {
      await saveAuthorRegistryRecord(env, { ...replacement, articles: rows });
      const saved = env.CONTENT_BUCKET.data.get(byId(writerId));
      assert.equal(saved.works_snapshot_hash, changed.works_snapshot_hash);
      assert.equal(saved.works_reconcile_revision, 8);
      assert.deepEqual(saved.articles.map(row => row.url).sort(), articles.map(row => row.url).sort());
    }
  }
});

test("reconciliation supersedes only matching cursors and never reopens exhausted sources", async () => {
  const deep = (domain, cursor) => `deepwalk://adapter/${domain}?cursor=${cursor}`;
  const x = (uid, cursor) => `x-articles://id:${uid}/articles?cursor=${cursor}`;
  for (const xClosed of [true, false]) {
    for (const reverse of [true, false]) {
      const { writer, publisher } = pair();
      const independent = [deep("weekly.example", "first")];
      writer.next_archive_urls = [deep("journal.example", "new%2B")];
      if (xClosed) {
        writer.cross_platform_evidence.push({ publisher_domain: "x.com", x_user_id: "42", recall_exhausted: true });
      } else {
        writer.next_archive_urls.push(x(42, "new%3D"));
        independent.push(x(421, "next"));
      }
      publisher.next_archive_urls = [deep("journal.example", "old"), x(42, "old"), deep(publisher.domain, "done"), ...independent];
      if (reverse) publisher.next_archive_urls.reverse();
      const expected = [...writer.next_archive_urls, ...independent];
      const env = simultaneous({ writer, publisher });
      assert.equal((await reconcilePublisherEdgeDuplicateIdentities(env)).merged_groups, 1);
      const saved = env.CONTENT_BUCKET.data.get(byId(writerId));
      assert.deepEqual(saved.next_archive_urls.toSorted(), expected.toSorted());
      assert.equal(saved.bibliography_exhausted, false);
    }
  }
});
