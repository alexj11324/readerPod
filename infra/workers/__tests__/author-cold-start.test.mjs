import assert from "node:assert/strict";
import { describe, it, test } from "node:test";
import {
  AUTHOR_COLD_START_MANIFEST_PREFIX,
  catalogCandidateToColdStart,
  catalogCandidateToColdStartVariants,
  coldStartCandidateSeedArticleUrls,
  dedupeColdStartCandidatesByStrongIdentity,
  splitCatalogBylineAuthorNames,
  fetchAlDailyCandidates,
  fetchBlueskyStarterPackCandidates,
  fetchBlogrollCandidates,
  fetchFlipboardCandidates,
  fetchHackerBlogPostsCandidates,
  fetchLongreadsCandidates,
  fetchMediumEditorialCandidates,
  fetchMediumTagCandidates,
  fetchSubstackLeaderboardCandidates,
  fetchSubstackReadsCandidates,
  fetchTraditionalMediaSitemapCandidates,
  fetchKagiSmallWebCandidates,
  fetchXWorkMindArticleCandidates,
  buildColdStartAdmissionReport,
  handleAuthorColdStartRun,
  parseXWorkMindArticleRankingEntries,
  processAuthorColdStartQueueMessage,
  reclassifyColdStartCandidateCategories,
  runColdStartAuthorSelection,
  sourceDirectoryEntryToColdStartCandidate,
  selectColdStartCandidates,
  claimColdStartRun,
} from "../author-cold-start.ts";
import {
  authorRegistryByCompositeKey,
  authorResolveEnvironmentForQueueTrigger,
  computeCompositeAuthorId,
  enqueueAuthorEnrichJob,
  lookupAuthorRegistry,
  processAuthorEnrichQueueBatch,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";

function createMemoryR2() {
  const store = new Map();
  let etagCounter = 0;
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        etag: entry.etag,
        async json() { return JSON.parse(entry.value); },
        async text() { return entry.value; },
      };
    },
    async put(key, value, options) {
      const existing = store.get(key);
      const onlyIf = options?.onlyIf;
      if (onlyIf?.etagMatches && existing?.etag !== onlyIf.etagMatches) return null;
      if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*" && existing) return null;
      etagCounter += 1;
      const entry = { value: String(value), etag: `etag-${etagCounter}` };
      store.set(key, entry);
      return { etag: entry.etag };
    },
    async delete(keys) {
      for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key);
    },
  };
}

function createMemoryQueue() {
  const sent = [];
  const sentOptions = [];
  return {
    sent,
    sentOptions,
    async send(message, options) {
      sent.push(message);
      sentOptions.push(options);
    },
  };
}

function substackMockFetch() {
  const calls = [];
  return {
    calls,
    async fetch(input) {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calls.push(url);
      if (url === "https://substack.com/api/v1/categories?purpose=leaderboard") {
        return Response.json([{ id: 96, slug: "culture", name: "Culture", rank: 1 }]);
      }
      if (url === "https://substack.com/api/v1/category/leaderboard/96/paid?page=1") {
        return Response.json({
          more: false,
          items: [
            {
              publication: {
                name: "The Audacity.",
                base_url: "https://roxanegay.substack.com",
                primary_user_id: 1849120,
                contributors: [{ user_id: 1849120, owner: true, name: "Roxane Gay", handle: "roxanegay" }],
              },
              user: { id: 1849120, name: "Roxane Gay", handle: "roxanegay" },
            },
            {
              publication: {
                name: "The 4 Percent Club",
                base_url: "https://shallon.substack.com",
                author_id: 2306895,
                primary_user_id: null,
                contributors: [{ user_id: 2306895, owner: true, name: "Shallon Lester", handle: "shallon" }],
              },
              user: null,
            },
            {
              publication: {
                name: "Tova | Wholesome Filth",
                base_url: "https://cheftova.substack.com",
                primary_user_id: 13857261,
                copyright: "Tova Sterling",
                contributors: [{ user_id: 13857261, owner: true, name: "Tova | Wholesome Filth", handle: "cheftova" }],
              },
              user: { id: 13857261, name: "Tova | Wholesome Filth", handle: "cheftova" },
            },
            {
              publication: {
                name: "Institutional Review",
                base_url: "https://institutional.substack.com",
                primary_user_id: null,
                contributors: [],
              },
              user: null,
            },
          ],
        });
      }
      if (url === "https://substack.com/api/v1/category/leaderboard/96/trending?page=1") {
        return Response.json({ more: false, items: [] });
      }
      return new Response("Not Found", { status: 404 });
    },
  };
}


function sharedPublicationMockFetch(publications) {
  return {
    async fetch(input) {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (url === "https://substack.com/api/v1/categories?purpose=leaderboard") {
        return Response.json([{ id: 96, slug: "culture", name: "Culture", rank: 1 }]);
      }
      if (url === "https://substack.com/api/v1/category/leaderboard/96/paid?page=1") {
        return Response.json({
          more: false,
          items: publications.map((publication, publicationIndex) => ({
            publication: {
              name: publication.name,
              base_url: publication.baseUrl,
              primary_user_id: publication.ownerId || 42 + publicationIndex,
              contributors: [{ user_id: publication.ownerId || 42 + publicationIndex, owner: true, name: publication.ownerName || "Shared Writer", handle: publication.ownerHandle || "sharedwriter" }],
            },
            user: { id: publication.ownerId || 42 + publicationIndex, name: publication.ownerName || "Shared Writer", handle: publication.ownerHandle || "sharedwriter" },
          })),
        });
      }
      if (url === "https://substack.com/api/v1/category/leaderboard/96/trending?page=1") {
        return Response.json({ more: false, items: [] });
      }
      return new Response("Not Found", { status: 404 });
    },
  };
}

async function saveColdStartRegistryRecord(bucket, overrides = {}) {
  const authorId = overrides.author_id || await computeCompositeAuthorId("one.substack.com", "Shared Writer", false, "sharedwriter");
  const nowIso = "2026-12-10T00:00:00.000Z";
  await saveAuthorRegistryRecord(
    { CONTENT_BUCKET: bucket },
    {
      schema_version: 2,
      author_id: authorId,
      domain: "one.substack.com",
      display_name: "Shared Writer",
      normalized_name: "shared writer",
      is_personal_site: false,
      avatar_source_url: null,
      avatar_r2_key: null,
      avatar_source: "none",
      avatar_license: null,
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://substack.com/@sharedwriter",
      rsshub_route: null,
      source_feeds: [],
      bio: null,
      same_as: ["https://substack.com/@sharedwriter"],
      articles: [],
      article_count: 0,
      source: "test",
      enrichment_layer: "none",
      enrichment_status: "partial",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
      ...overrides,
    }
  );
  return authorId;
}

describe("author cold-start admission report", () => {
  it("derives truthful admitted, podcast-only, missing, and rejected counts from the registry", async () => {
    const bucket = createMemoryR2();
    const admittedId = "11111111-1111-5111-8111-111111111111";
    const podcastOnlyId = "22222222-2222-5222-8222-222222222222";
    const missingId = "33333333-3333-5333-8333-333333333333";
    const conflictedId = "44444444-4444-5444-8444-444444444444";
    const unsourcedId = "55555555-5555-5555-8555-555555555555";
    await saveColdStartRegistryRecord(bucket, {
      author_id: admittedId,
      display_name: "Admitted Writer",
      normalized_name: "admitted writer",
      enrichment_status: "completed",
      feed_url: "https://one.substack.com/feed",
      source_feeds: [{ layer: "native_rss", sourceUrl: "https://one.substack.com", feedUrl: "https://one.substack.com/feed", rsshubRoute: null }],
      articles: [{
        title: "A real essay",
        url: "https://one.substack.com/p/a-real-essay",
        published_at: "2026-12-01T00:00:00.000Z",
        summary: "A real essay",
        cover_image_url: null,
        reading_time_minutes: null,
        source_domain: "one.substack.com",
        source_name: "One",
        content_kind: "article",
        audio_url: null,
      }],
      article_count: 1,
    });
    await saveColdStartRegistryRecord(bucket, {
      author_id: podcastOnlyId,
      display_name: "Podcast Guest",
      normalized_name: "podcast guest",
      articles: [{
        title: "Podcast Guest on a Show",
        url: "https://podcasts.apple.com/us/podcast/example/id1?i=1",
        published_at: "2026-12-01T00:00:00.000Z",
        summary: "Guest appearance",
        cover_image_url: null,
        reading_time_minutes: 30,
        source_domain: "podcasts.apple.com",
        source_name: "Show",
        content_kind: "podcast",
        audio_url: "https://example.com/audio.mp3",
      }],
      article_count: 1,
    });
    await saveColdStartRegistryRecord(bucket, {
      author_id: unsourcedId,
      display_name: "Unsourced Writer",
      normalized_name: "unsourced writer",
      articles: [{
        title: "A verified-looking essay without durable source memory",
        url: "https://unsourced.example/p/a-real-essay",
        published_at: "2026-12-01T00:00:00.000Z",
        summary: "A real essay",
        cover_image_url: null,
        reading_time_minutes: null,
        source_domain: "unsourced.example",
        source_name: "Unsourced",
        content_kind: "article",
        audio_url: null,
      }],
      article_count: 1,
    });
    await saveColdStartRegistryRecord(bucket, {
      author_id: conflictedId,
      display_name: "Conflicted Writer",
      normalized_name: "conflicted writer",
      identity_conflict: true,
      articles: [{
        title: "A real essay with unresolved identity conflict",
        url: "https://conflicted.example/p/a-real-essay",
        published_at: "2026-12-01T00:00:00.000Z",
        summary: "A real essay",
        cover_image_url: null,
        reading_time_minutes: null,
        source_domain: "conflicted.example",
        source_name: "Conflicted",
        content_kind: "article",
        audio_url: null,
      }],
      article_count: 1,
    });
    const manifest = {
      schema_version: 1,
      run_id: "run-test",
      generated_at: "2026-12-10T00:00:00.000Z",
      target_total: 1000,
      quota_targets: { traditional_media: 350, substack: 250, medium: 200, independent_blog: 150, x_articles: 50 },
      selected_count: 5,
      entries: [
        {
          seed_key: "admitted", author_name: "Admitted Writer", primary_domain: "one.substack.com", primary_category: "substack",
          discovery_channel: "test", evidence: [{ kind: "author_feed", url: "https://one.substack.com/feed" }], input_priority: 1,
          state: "queued", canonical_author_id: admittedId, missing_fields: [],
        },
        {
          seed_key: "podcast", author_name: "Podcast Guest", primary_domain: "example.com", primary_category: "traditional_media",
          discovery_channel: "test", evidence: [], input_priority: 2,
          state: "queued", canonical_author_id: podcastOnlyId, missing_fields: [],
        },
        {
          seed_key: "missing", author_name: "Missing Writer", primary_domain: "missing.example", primary_category: "medium",
          discovery_channel: "test", evidence: [], input_priority: 3,
          state: "queued", canonical_author_id: missingId, missing_fields: [],
        },
        {
          seed_key: "unsourced", author_name: "Unsourced Writer", primary_domain: "unsourced.example", primary_category: "traditional_media",
          discovery_channel: "test", evidence: [], input_priority: 4,
          state: "queued", canonical_author_id: unsourcedId, missing_fields: [],
        },
        {
          seed_key: "conflicted", author_name: "Conflicted Writer", primary_domain: "conflicted.example", primary_category: "independent_blog",
          discovery_channel: "test", evidence: [], input_priority: 4,
          state: "queued", canonical_author_id: conflictedId, missing_fields: [],
        },
        {
          seed_key: "rejected", author_name: "Rejected Writer", primary_domain: "rejected.example", primary_category: "uncategorized",
          discovery_channel: "test", evidence: [], input_priority: 4,
          state: "rejected", canonical_author_id: null, missing_fields: [],
        },
      ],
      rejected_candidates: [],
    };
    await bucket.put(`${AUTHOR_COLD_START_MANIFEST_PREFIX}runs/run-test.json`, JSON.stringify(manifest));

    const report = await buildColdStartAdmissionReport({ CONTENT_BUCKET: bucket }, "run-test");
    assert.equal(report.admitted_author_count, 1);
    assert.equal(report.podcast_only_count, 1);
    assert.equal(report.missing_registry_record_count, 1);
    assert.equal(report.rejected_seed_count, 1);
    assert.equal(report.incomplete_count, 3);
    assert.equal(report.admitted_category_counts.substack, 1);
    assert.equal(report.admitted_quota_gaps.medium, 200);
    const admittedRow = report.rows.find((row) => row.seed_key === "admitted");
    assert.equal(admittedRow.admission_state, "admitted");
    assert.equal(admittedRow.editorial_work_count, 1);
    assert.equal(admittedRow.verified_sources[0].feed_url, "https://one.substack.com/feed");
    assert.deepEqual(admittedRow.missing_fields, [], "admission missing-fields must describe the current verified record, not the incomplete seed input");
    const conflictedRow = report.rows.find((row) => row.seed_key === "conflicted");
    assert.equal(conflictedRow.admission_state, "incomplete");
    assert.equal(conflictedRow.identity_verification_state, "identity_conflict");
    assert.equal(conflictedRow.editorial_work_count, 1);
    const unsourcedRow = report.rows.find((row) => row.seed_key === "unsourced");
    assert.equal(unsourcedRow.admission_state, "incomplete");
    assert.equal(unsourcedRow.editorial_work_count, 1);
    assert.ok(unsourcedRow.missing_fields.includes("verified_work_source"));

    const response = await handleAuthorColdStartRun(
      new Request("https://api.readerpod.internal/v1/authors/cold-start/run?run_id=run-test&admission=1"),
      undefined,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.admitted_author_count, 1);
  });

  it("does not admit publication-name mismatches or unresolved exact-name duplicate identities", async () => {
    const bucket = createMemoryR2();
    const mismatchId = "55555555-5555-5555-8555-555555555555";
    const duplicateOneId = "66666666-6666-5666-8666-666666666666";
    const duplicateTwoId = "77777777-7777-5777-8777-777777777777";
    const article = (url) => ({
      title: "A real essay",
      url,
      published_at: "2026-12-01T00:00:00.000Z",
      source_domain: new URL(url).hostname,
      content_kind: "article",
    });
    await saveColdStartRegistryRecord(bucket, {
      author_id: mismatchId,
      domain: "slatestarcodex.com",
      display_name: "Slate Star Codex",
      normalized_name: "slate star codex",
      articles: [article("https://slatestarcodex.com/post")],
      article_count: 1,
      enrichment_status: "completed",
    });
    await saveColdStartRegistryRecord(bucket, {
      author_id: duplicateOneId,
      domain: "sivers.org",
      display_name: "Derek Sivers",
      normalized_name: "derek sivers",
      articles: [article("https://sivers.org/post")],
      article_count: 1,
      source_feeds: [{ layer: "native_rss", sourceUrl: "https://sivers.org", feedUrl: null, rsshubRoute: null }],
      enrichment_status: "completed",
    });
    await saveColdStartRegistryRecord(bucket, {
      author_id: duplicateTwoId,
      domain: "sive.rs",
      display_name: "Derek Sivers",
      normalized_name: "derek sivers",
      articles: [article("https://sive.rs/post")],
      article_count: 1,
      source_feeds: [{ layer: "native_rss", sourceUrl: "https://sive.rs", feedUrl: null, rsshubRoute: null }],
      enrichment_status: "completed",
    });
    const manifest = {
      schema_version: 1,
      run_id: "run-identity-report",
      generated_at: "2026-12-10T00:00:00.000Z",
      target_total: 1000,
      quota_targets: { traditional_media: 350, substack: 250, medium: 200, independent_blog: 150, x_articles: 50 },
      selected_count: 3,
      entries: [
        {
          seed_key: "ssc", author_name: "Scott Alexander", primary_domain: "slatestarcodex.com", primary_category: "independent_blog",
          discovery_channel: "test", evidence: [], input_priority: 1,
          state: "queued", canonical_author_id: mismatchId, missing_fields: [],
        },
        {
          seed_key: "sivers-org", author_name: "Derek Sivers", primary_domain: "sivers.org", primary_category: "independent_blog",
          discovery_channel: "test", evidence: [], input_priority: 2,
          state: "queued", canonical_author_id: duplicateOneId, missing_fields: [],
        },
        {
          seed_key: "sive-rs", author_name: "Derek Sivers", primary_domain: "sive.rs", primary_category: "independent_blog",
          discovery_channel: "test", evidence: [], input_priority: 3,
          state: "queued", canonical_author_id: duplicateTwoId, missing_fields: [],
        },
      ],
      rejected_candidates: [],
    };
    await bucket.put(`${AUTHOR_COLD_START_MANIFEST_PREFIX}runs/run-identity-report.json`, JSON.stringify(manifest));

    const report = await buildColdStartAdmissionReport({ CONTENT_BUCKET: bucket }, "run-identity-report");
    assert.equal(report.admitted_author_count, 1);
    assert.equal(report.duplicate_admitted_identity_count, 1);
    assert.equal(report.rows.find((row) => row.seed_key === "ssc").identity_verification_state, "identity_name_mismatch");
    assert.equal(report.rows.find((row) => row.seed_key === "sivers-org").admission_state, "admitted");
    assert.equal(report.rows.find((row) => row.seed_key === "sive-rs").identity_verification_state, "unresolved_exact_name_duplicate");
  });
});

describe("author cold-start selection", () => {
  it("extracts verified natural-person owners from Substack leaderboards without treating publications as people", async () => {
    const mock = substackMockFetch();
    const result = await fetchSubstackLeaderboardCandidates({
      maxCategories: 1,
      maxPagesPerCategory: 1,
      minIntervalMs: 0,
      fetchImpl: mock.fetch,
      nowIso: "2026-12-10T00:00:00.000Z",
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 3);
    assert.ok(result.candidates.some((candidate) => candidate.author_name === "Roxane Gay"));
    assert.ok(
      result.candidates.some((candidate) => candidate.author_name === "Shallon Lester"),
      "owner-only leaderboard rows with a verified owner contributor are valid person evidence"
    );
    assert.ok(
      result.candidates.some((candidate) => candidate.author_name === "Tova Sterling"),
      "a single verified owner may use the publication copyright legal name when the display name is publication-shaped"
    );
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "publication_without_verified_person_owner");
    const roxane = result.candidates.find((candidate) => candidate.author_name === "Roxane Gay");
    assert.equal(roxane.feed_url, "https://roxanegay.substack.com/feed");
    assert.equal(roxane.primary_category, "substack");
    assert.equal(roxane.original_rank, 1);
  });


  it("slows and retries Substack leaderboard requests once after HTTP 429", async () => {
    const calls = [];
    const result = await fetchSubstackLeaderboardCandidates({
      maxCategories: 1,
      maxPagesPerCategory: 1,
      minIntervalMs: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = String(input);
        calls.push(url);
        if (url === "https://substack.com/api/v1/categories?purpose=leaderboard" && calls.length === 1) {
          return new Response("rate limited", { status: 429, headers: { "retry-after": "0" } });
        }
        if (url === "https://substack.com/api/v1/categories?purpose=leaderboard") {
          return Response.json([{ id: 96, slug: "culture", name: "Culture", rank: 1 }]);
        }
        return Response.json({ more: false, items: [] });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(calls.filter((url) => url === "https://substack.com/api/v1/categories?purpose=leaderboard").length, 2);
  });

  it("selects deterministically by quota and rejects organizations or source-less candidates", () => {
    const candidate = (name, category, rank, domain = `${name.toLowerCase().replaceAll(" ", "-")}.example`) => ({
      seed_key: `${category}:${domain}:${name.toLowerCase()}`,
      author_name: name,
      primary_domain: domain,
      primary_category: category,
      discovery_channel: "test",
      feed_url: `https://${domain}/feed`,
      original_rank: rank,
      evidence: [{ kind: "author_feed", url: `https://${domain}/feed` }],
      input_priority: rank,
    });
    const result = selectColdStartCandidates(
      [
        candidate("Zed Writer", "traditional_media", 3),
        candidate("Ada Writer", "traditional_media", 1),
        candidate("Sub Writer", "substack", 2, "subwriter.substack.com"),
        {
          ...candidate("Example.com", "independent_blog", 4, "example.com"),
          author_name: "The Editors",
        },
        {
          ...candidate("Heather Cocks and Jessica Morgan", "substack", 5, "joint.substack.com"),
          author_name: "Heather Cocks and Jessica Morgan",
        },
        candidate("The Week UK", "traditional_media", 6, "theweek.com"),
        candidate("OpenGrants Network", "medium", 7, "medium.com"),
        candidate("Edu Reviews", "medium", 8, "medium.com"),
        {
          ...candidate("The DSR Network", "substack", 9, "dsrnetwork.substack.com"),
          evidence: [{ kind: "substack_leaderboard", title: "The DSR Network", url: "https://substack.com/leaderboard/us-politics" }],
        },
      ],
      { traditional_media: 1, substack: 1, medium: 0, independent_blog: 1, x_articles: 0 },
      3
    );
    assert.deepEqual(result.selected.map((entry) => entry.author_name), ["Ada Writer", "Sub Writer", "Zed Writer"]);
    assert.equal(result.quota_counts.traditional_media, 2);
    assert.equal(result.initial_quota_counts.traditional_media, 1);
    assert.equal(result.eligible_supply_counts.traditional_media, 2);
    assert.equal(result.eligible_supply_counts.substack, 1);
    assert.equal(result.redistributed_count, 1);
    const organizationRejections = result.rejected.filter((entry) => entry.reason === "organization_or_publication_not_natural_person");
    assert.ok(organizationRejections.length >= 5);

    for (const name of ["The Week UK", "OpenGrants Network", "Edu Reviews", "The DSR Network"]) {
      assert.ok(organizationRejections.some((entry) => entry.author_name === name), `${name} must not fill a natural-person cold-start slot`);
    }
  });

  it("brand-shaped single-token publication aliases fail closed without external natural-person corroboration", () => {
    const candidate = (name, domain, evidence, discoveryChannel = "substack_leaderboard") => ({
      seed_key: `substack:${domain}:${name.toLowerCase()}`,
      author_name: name,
      primary_domain: domain,
      primary_category: "substack",
      discovery_channel: discoveryChannel,
      feed_url: `https://${domain}/feed`,
      original_rank: 1,
      evidence,
      input_priority: 1,
    });
    const selfFeedEvidence = (name, domain) => [
      { kind: "substack_leaderboard", title: name, url: "https://substack.com/leaderboard/culture" },
      { kind: "author_feed", url: `https://${domain}/feed`, title: name },
    ];
    const result = selectColdStartCandidates(
      [
        // Negative regressions: brand/collective names whose only evidence is the
        // publication's own self-titled feed must never occupy natural-person seats.
        candidate("NomoFomo", "nomofomo.substack.com", selfFeedEvidence("NomoFomo", "nomofomo.substack.com")),
        candidate("Eyes On Ice", "eyesonice.substack.com", selfFeedEvidence("Eyes On Ice", "eyesonice.substack.com")),
        candidate("Snaxshot", "snaxshot.substack.com", selfFeedEvidence("Snaxshot", "snaxshot.substack.com")),
        candidate("UnPresidented", "unpresidented.substack.com", selfFeedEvidence("UnPresidented", "unpresidented.substack.com")),
        // Positive control: a pseudonymous blogger attested by a curated person directory
        // (the dynomight/gwern pattern) remains admissible.
        candidate("dynomight", "dynomight.net", selfFeedEvidence("dynomight", "dynomight.net"), "blogroll_curated_directory"),
        // Positive control: a normal person name is unaffected.
        {
          ...candidate("Andrea Hernández", "andrea.example", selfFeedEvidence("Andrea Hernández", "andrea.example")),
          seed_key: "substack:andrea.example:andrea",
        },
      ],
      { traditional_media: 0, substack: 6, medium: 0, independent_blog: 0, x_articles: 0 },
      6
    );
    const rejectedNames = result.rejected.filter((entry) => entry.reason === "organization_or_publication_not_natural_person").map((entry) => entry.author_name);
    for (const name of ["NomoFomo", "Snaxshot", "UnPresidented"]) {
      assert.ok(rejectedNames.includes(name), `${name} is a publication/brand alias and must fail closed, not occupy a natural-person seat`);
    }
    const selectedNames = result.selected.map((entry) => entry.author_name);
    assert.ok(selectedNames.includes("dynomight"), "curated-directory-attested pseudonymous bloggers stay admissible");
    assert.ok(selectedNames.includes("Andrea Hernández"), "person-shaped names are unaffected");
  });


  it("extracts natural-person bylines from official Medium editorial topic sections", async () => {
    const html = `<!doctype html><html><body>
      <a href="https://medium.com/@janewriter?source=topic_portal---popular_stories---technology---0-85--------------------x-----------------">Jane Writer</a>
      <a href="https://medium.com/@janewriter/popular-essay-abcdef123456?source=topic_portal---popular_stories---technology---0-85--------------------x-----------------"><h2>Popular Essay</h2><span>Dec 2</span></a>
      <a href="https://medium.com/some-publication?source=topic_portal---selected_stories---technology---0-107--------------------x-----------------">Some Publication</a>
      <a href="https://kian-brooks.medium.com/?source=topic_portal---selected_stories---technology---0-107--------------------x-----------------">Kian Brooks</a>
      <a href="https://medium.com/some-publication/selected-essay-abcdef123457?source=topic_portal---selected_stories---technology---0-107--------------------x-----------------"><h2>Selected Essay</h2><span>Nov 26</span></a>
    </body></html>`;
    const result = await fetchMediumEditorialCandidates({
      tags: ["technology"],
      maxTags: 1,
      minIntervalMs: 0,
      fetchImpl: async () => new Response(html, { status: 200, headers: { "Content-Type": "text/html" } }),
      nowIso: "2026-12-10T00:00:00.000Z",
    });

    assert.equal(result.errors.length, 0);
    assert.equal(result.candidates.length, 2);
    const popular = result.candidates.find((candidate) => candidate.author_name === "Jane Writer");
    assert.equal(popular.handle, "janewriter");
    assert.equal(popular.article_url, "https://medium.com/@janewriter/popular-essay-abcdef123456");
    assert.equal(popular.evidence[0].title, "Popular Essay");
    assert.equal(popular.evidence[0].source_name, "Medium Popular This Week");
    const selected = result.candidates.find((candidate) => candidate.author_name === "Kian Brooks");
    assert.equal(selected.handle, "kian-brooks");
    assert.equal(selected.article_url, "https://medium.com/some-publication/selected-essay-abcdef123457");
    assert.equal(selected.evidence[0].source_name, "Selected by Medium");
  });


  it("keeps the current byline when a stronger-ranked historical Medium label is stale", () => {
    const candidate = (name, priority, observedAt, articleUrl) => ({
      seed_key: `medium:janewriter:${name.toLowerCase().replaceAll(" ", "-")}`,
      author_name: name,
      primary_domain: "medium.com",
      primary_category: "medium",
      discovery_channel: "medium_tag_rss",
      handle: "janewriter",
      profile_url: "https://medium.com/@janewriter",
      feed_url: "https://medium.com/feed/@janewriter",
      article_url: articleUrl,
      observed_at: observedAt,
      evidence: [{ kind: "catalog_article", url: articleUrl, observed_at: observedAt }],
      input_priority: priority,
    });

    const result = dedupeColdStartCandidatesByStrongIdentity([
      candidate("AI Writing Daily", 10, "2026-01-01T00:00:00.000Z", "https://medium.com/@janewriter/old"),
      candidate("Jane Writer", 20, "2026-12-01T00:00:00.000Z", "https://medium.com/@janewriter/new"),
    ]);

    assert.equal(result.length, 1);
    assert.equal(result[0].author_name, "Jane Writer");
    assert.equal(result[0].article_url, "https://medium.com/@janewriter/new");
    assert.equal(result[0].input_priority, 10);
  });


  it("deduplicates same-platform handle variants before cold-start selection", () => {
    const candidate = (name, priority, articleUrl) => ({
      seed_key: `medium:bellabittencourtvargas:${name.toLowerCase().replaceAll(" ", "-")}`,
      author_name: name,
      primary_domain: "medium.com",
      primary_category: "medium",
      discovery_channel: "medium_tag_rss",
      handle: "bellabittencourtvargas",
      profile_url: "https://medium.com/@bellabittencourtvargas",
      feed_url: "https://medium.com/feed/@bellabittencourtvargas",
      article_url: articleUrl,
      evidence: [{ kind: "catalog_article", url: articleUrl }],
      input_priority: priority,
    });

    const result = dedupeColdStartCandidatesByStrongIdentity([
      candidate("Isabella B. Vargas", 20, "https://medium.com/@bellabittencourtvargas/older"),
      candidate("Isabella Vargas", 10, "https://medium.com/@bellabittencourtvargas/newer"),
    ]);

    assert.equal(result.length, 1);
    assert.equal(result[0].author_name, "Isabella Vargas");
    assert.equal(result[0].evidence.length, 2);
  });


  it("accepts structured article bylines whose surname is Post while rejecting the publication itself", () => {
    const candidate = (authorName, domain) => ({
      seed_key: `flipboard:${domain}:${authorName.toLowerCase().replaceAll(" ", "-")}`,
      author_name: authorName,
      primary_domain: domain,
      primary_category: "traditional_media",
      discovery_channel: "flipboard_editorial_picks",
      article_url: `https://${domain}/story/example`,
      evidence: [{ kind: "curated_article_recommendation", url: `https://${domain}/story/example` }],
      input_priority: 1,
    });
    const result = selectColdStartCandidates(
      [candidate("Emily Post", "example-media.com"), candidate("Washington Post", "washingtonpost.com")],
      { traditional_media: 2, substack: 0, medium: 0, independent_blog: 0, x_articles: 0 },
      2
    );
    assert.deepEqual(result.selected.map((entry) => entry.author_name), ["Emily Post"]);
    assert.equal(result.rejected.find((entry) => entry.author_name === "Washington Post")?.reason, "organization_or_publication_not_natural_person");
  });


  it("does not reject a verified Substack writer whose newsletter uses their full name", () => {
    const result = selectColdStartCandidates(
      [{
        seed_key: "substack:roxanegay.substack.com:roxane gay",
        author_name: "Roxane Gay",
        primary_domain: "roxanegay.substack.com",
        primary_category: "substack",
        discovery_channel: "substack_leaderboard_paid",
        feed_url: "https://roxanegay.substack.com/feed",
        evidence: [
          { kind: "substack_leaderboard", title: "Roxane Gay", url: "https://substack.com/leaderboard/culture" },
          { kind: "author_feed", title: "Roxane Gay", url: "https://roxanegay.substack.com/feed" },
        ],
        input_priority: 1,
      }],
      { traditional_media: 0, substack: 1, medium: 0, independent_blog: 0, x_articles: 0 },
      1
    );
    assert.deepEqual(result.selected.map((entry) => entry.author_name), ["Roxane Gay"]);
    assert.equal(result.rejected.length, 0);
  });


  it("does not let unresolved exact-name cross-domain duplicates consume first-wave slots", () => {
    const candidate = (name, category, rank, domain) => ({
      seed_key: `${category}:${domain}:${name.toLowerCase().replaceAll(" ", "-")}`,
      author_name: name,
      primary_domain: domain,
      primary_category: category,
      discovery_channel: "test",
      feed_url: `https://${domain}/feed`,
      evidence: [{ kind: "author_feed", url: `https://${domain}/feed` }],
      input_priority: rank,
    });
    const result = selectColdStartCandidates(
      [
        candidate("Derek Sivers", "independent_blog", 1, "sivers.org"),
        candidate("Derek Sivers", "independent_blog", 2, "sive.rs"),
        candidate("Ada Writer", "independent_blog", 3, "ada.example"),
      ],
      { traditional_media: 0, substack: 0, medium: 0, independent_blog: 2, x_articles: 0 },
      2
    );
    assert.deepEqual(result.selected.map((entry) => entry.primary_domain), ["sivers.org", "ada.example"]);
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.primary_domain, "sive.rs");
    assert.equal(result.rejected[0]?.reason, "unresolved_exact_name_duplicate");
  });

  it("deduplicates strongly linked exact-name cross-platform candidates into one seed", () => {
    const candidate = (category, rank, domain, profileUrl, feedUrl, name = "Jane Writer") => ({
      seed_key: `${category}:${domain}:${name.toLowerCase().replaceAll(" ", "-")}`,
      author_name: name,
      primary_domain: domain,
      primary_category: category,
      discovery_channel: "test",
      handle: "janewriter",
      profile_url: profileUrl,
      feed_url: feedUrl,
      evidence: [{ kind: "author_feed", url: feedUrl }],
      input_priority: rank,
    });
    const result = selectColdStartCandidates(
      [
        candidate("substack", 1, "janewriter.substack.com", "https://janewriter.substack.com", "https://janewriter.substack.com/feed"),
        candidate("medium", 2, "medium.com", "https://medium.com/@janewriter", "https://medium.com/feed/@janewriter"),
        candidate("independent_blog", 3, "ada.example", "https://ada.example", "https://ada.example/feed", "Ada Writer"),
      ],
      { traditional_media: 0, substack: 1, medium: 1, independent_blog: 1, x_articles: 0 },
      2
    );
    assert.equal(result.selected.length, 2);
    assert.equal(result.selected[0]?.author_name, "Jane Writer");
    assert.equal(result.selected[0]?.evidence.length, 2);
    assert.equal(result.rejected.find((entry) => entry.primary_domain === "medium.com")?.reason, "duplicate_cross_platform_identity");
  });

  it("carries merged X Article seeds into the enrichment job contract", async () => {
    const xArticleUrl = "https://x.com/janewriter/article/1234567890123456789";
    const xCandidate = {
      seed_key: "xworkmind:janewriter",
      author_name: "Jane Writer",
      primary_domain: "x.com",
      primary_category: "x_articles",
      discovery_channel: "xworkmind_article_rankings",
      article_url: xArticleUrl,
      profile_url: "https://x.com/janewriter",
      handle: "janewriter",
      evidence: [{ kind: "xworkmind_article", url: xArticleUrl, canonical_url: xArticleUrl, content_kind: "x_article" }],
      input_priority: 1,
    };
    const mediumCandidate = {
      seed_key: "medium:janewriter:jane writer",
      author_name: "Jane Writer",
      primary_domain: "medium.com",
      primary_category: "medium",
      discovery_channel: "medium_tag_rss",
      article_url: "https://medium.com/@janewriter/essay-abcdef123456",
      profile_url: "https://medium.com/@janewriter",
      feed_url: "https://medium.com/feed/@janewriter",
      handle: "janewriter",
      evidence: [{ kind: "author_feed", url: "https://medium.com/feed/@janewriter" }],
      input_priority: 2,
    };
    const result = selectColdStartCandidates(
      [xCandidate, mediumCandidate],
      { traditional_media: 0, substack: 0, medium: 1, independent_blog: 0, x_articles: 1 },
      1
    );
    assert.equal(result.selected.length, 1);
    assert.deepEqual(coldStartCandidateSeedArticleUrls(result.selected[0]), [xArticleUrl]);

    const reverseResult = selectColdStartCandidates(
      [{ ...mediumCandidate, input_priority: 1 }, { ...xCandidate, input_priority: 2 }],
      { traditional_media: 0, substack: 0, medium: 1, independent_blog: 0, x_articles: 1 },
      1
    );
    assert.equal(reverseResult.selected.length, 1);
    assert.equal(reverseResult.selected[0]?.primary_domain, "medium.com");
    const seedArticleUrls = coldStartCandidateSeedArticleUrls(reverseResult.selected[0]);
    assert.deepEqual(seedArticleUrls, [xArticleUrl]);

    const queue = createMemoryQueue();
    await enqueueAuthorEnrichJob({ IMPORT_QUEUE: queue }, {
      domain: "medium.com",
      authorName: "Jane Writer",
      articleUrl: mediumCandidate.article_url,
      handle: "janewriter",
      seedArticleUrls: [xArticleUrl],
      trigger: "cold_start",
    });
    assert.deepEqual(queue.sent[0]?.seedArticleUrls, [xArticleUrl]);
  });

  it("merges historical source recall candidates when a time-varying origin is rate limited", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ledgerCandidate = {
      seed_key: "medium:janewriter:jane writer",
      author_name: "Jane Writer",
      primary_domain: "medium.com",
      primary_category: "medium",
      discovery_channel: "medium_tag_rss",
      article_url: "https://medium.com/@janewriter/essay-abcdef123456",
      profile_url: "https://medium.com/@janewriter",
      feed_url: "https://medium.com/feed/@janewriter",
      handle: "janewriter",
      original_rank: 1,
      observed_at: "2026-12-09T00:00:00.000Z",
      evidence: [{ kind: "catalog_article", url: "https://medium.com/@janewriter/essay-abcdef123456", canonical_url: "https://medium.com/@janewriter/essay-abcdef123456" }],
      input_priority: 20000,
    };
    await bucket.put(`${AUTHOR_COLD_START_MANIFEST_PREFIX}source-ledger/medium_tag_rss.json`, JSON.stringify({
      schema_version: 1,
      source: "medium_tag_rss",
      generated_at: "2026-12-09T00:00:00.000Z",
      candidates: [ledgerCandidate],
    }));

    const manifest = await runColdStartAuthorSelection({ CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue }, {
      nowIso: "2026-12-10T00:00:00.000Z",
      runId: "ledger-test",
      maxSelections: 1,
      includeTraditionalSitemaps: false,
      includeFlipboard: false,
      includeBlueskyStarterPacks: false,
      includeXWorkMind: false,
      includeSubstack: false,
      includeSubstackReads: false,
      includeHackerBlogPosts: false,
      includeBlogroll: false,
      includeLongreads: false,
      includeAlDaily: false,
      includeKagiSmallWeb: false,
      includeMedium: true,
      includeMediumEditorial: false,
      mediumMaxTags: 1,
      mediumMinIntervalMs: 0,
      fetchImpl: async () => new Response("rate limited", { status: 429 }),
    });

    assert.equal(manifest.input_counts.medium_tag_rss, 1);
    assert.equal(manifest.ledger_candidate_counts.medium_tag_rss, 1);
    assert.equal(manifest.entries[0]?.author_name, "Jane Writer");
    assert.equal(queue.sent.length, 2);
    assert.deepEqual(queue.sent.map((message) => message.trigger), ["cold_start", "incomplete_revalidate"]);
    assert.equal(queue.sent[1]?.disablePaidFallback, true);
    assert.equal(queue.sentOptions[1]?.delaySeconds, 1800);
    const sanitized = authorResolveEnvironmentForQueueTrigger(
      { FIRECRAWL_API_KEY: "paid-key", CF_AIG_TOKEN: "aig-token", CF_AIG_FIRECRAWL_PROVIDER: "firecrawl" },
      "incomplete_revalidate",
      { disablePaidFallback: true }
    );
    assert.deepEqual(sanitized, { FIRECRAWL_API_KEY: "", CF_AIG_TOKEN: "", CF_AIG_FIRECRAWL_PROVIDER: "" });
  });

  it("does not reuse a source ledger when that discovery channel is disabled", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const ledgerCandidate = {
      seed_key: "medium:janewriter:jane writer",
      author_name: "Jane Writer",
      primary_domain: "medium.com",
      primary_category: "medium",
      discovery_channel: "medium_tag_rss",
      article_url: "https://medium.com/@janewriter/essay-abcdef123456",
      profile_url: "https://medium.com/@janewriter",
      feed_url: "https://medium.com/feed/@janewriter",
      handle: "janewriter",
      observed_at: "2026-12-09T00:00:00.000Z",
      evidence: [{ kind: "catalog_article", url: "https://medium.com/@janewriter/essay-abcdef123456" }],
      input_priority: 20000,
    };
    await bucket.put(`${AUTHOR_COLD_START_MANIFEST_PREFIX}source-ledger/medium_tag_rss.json`, JSON.stringify({
      schema_version: 1,
      source: "medium_tag_rss",
      generated_at: "2026-12-09T00:00:00.000Z",
      candidates: [ledgerCandidate],
    }));

    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeFlipboard: false,
        includeBlueskyStarterPacks: false,
        includeXWorkMind: false,
        includeSubstack: false,
        includeSubstackReads: false,
        includeHackerBlogPosts: false,
        includeBlogroll: false,
        includeLongreads: false,
        includeAlDaily: false,
        includeKagiSmallWeb: false,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    assert.equal(manifest.input_counts.medium_tag_rss, 0);
    assert.equal(manifest.selected_count, 0);
    assert.equal(queue.sent.length, 0);
  });

  it("removes paid Firecrawl credentials from cold-start queue enrichment environments", () => {
    const baseEnv = {
      FIRECRAWL_API_KEY: "fc-live-key",
      CF_AIG_TOKEN: "aig-token",
      CF_AIG_FIRECRAWL_PROVIDER: "firecrawl",
      OTHER_SETTING: "preserved",
    };
    const coldStartEnv = authorResolveEnvironmentForQueueTrigger(baseEnv, "cold_start");
    assert.equal(coldStartEnv.FIRECRAWL_API_KEY, "");
    assert.equal(coldStartEnv.CF_AIG_TOKEN, "");
    assert.equal(coldStartEnv.CF_AIG_FIRECRAWL_PROVIDER, "");
    assert.equal(coldStartEnv.OTHER_SETTING, "preserved");
    assert.equal(baseEnv.FIRECRAWL_API_KEY, "fc-live-key", "the original queue environment must not be mutated");
    const manualEnv = authorResolveEnvironmentForQueueTrigger(baseEnv, "manual_enrich");
    assert.equal(manualEnv.FIRECRAWL_API_KEY, "fc-live-key");
    assert.equal(manualEnv.CF_AIG_TOKEN, "aig-token");
  });

  it("writes an auditable manifest and enqueues cold-start registry jobs", async () => {
    const mock = substackMockFetch();
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    assert.equal(manifest.selected_count, 3);
    assert.equal(manifest.queued_count, 3);
    assert.equal(manifest.queue_failed_count, 0);
    assert.equal(queue.sent.length, 6);
    assert.equal(queue.sent.filter((message) => message.trigger === "cold_start").length, 3);
    assert.equal(queue.sent.filter((message) => message.trigger === "incomplete_revalidate").length, 3);
    assert.ok(queue.sent.every((message) => message.kind === "author_enrich"));
    assert.equal(queue.sentOptions.filter((options) => options?.delaySeconds === 1800).length, 3);
    const roxaneMessage = queue.sent.find((message) => message.authorName === "Roxane Gay" && message.trigger === "cold_start");
    assert.equal(roxaneMessage?.handle, "roxanegay");
    assert.equal(roxaneMessage?.profileUrl, "https://substack.com/@roxanegay");
    assert.equal(roxaneMessage?.homepageUrl, "https://roxanegay.substack.com");
    assert.equal(roxaneMessage?.feedUrl, "https://roxanegay.substack.com/feed");
    assert.ok(manifest.input_errors.includes("catalog:missing_django_backend"));
    assert.ok(bucket.store.has(`${AUTHOR_COLD_START_MANIFEST_PREFIX}latest.json`));
    const persisted = JSON.parse(bucket.store.get(`${AUTHOR_COLD_START_MANIFEST_PREFIX}latest.json`).value);
    assert.equal(persisted.run_id, manifest.run_id);
    assert.equal(persisted.entries.filter((entry) => entry.state === "queued").length, 3);
    assert.ok(persisted.entries.filter((entry) => entry.state === "queued").every((entry) => entry.identity_verification_state === "queued_for_verification"));
    assert.equal(typeof persisted.cross_platform_candidate_count, "number");
    assert.equal(persisted.estimated_paid_cost_usd, 0);
    assert.equal(
      persisted.channel_coverage.find((coverage) => coverage.channel === "reuters_official_author_sitemap")?.status,
      "coverage_gap"
    );
    assert.equal(
      persisted.channel_coverage.find((coverage) => coverage.channel === "medium_editorial_curation")?.status,
      "active"
    );
    assert.equal(
      persisted.channel_coverage.find((coverage) => coverage.channel === "medium_staff_picks_list")?.status,
      "coverage_gap"
    );
  });




  it("reports final quota gaps when selected candidates fail instead of counting initial picks", async () => {
    const mock = sharedPublicationMockFetch([
      { name: "Failed Publication", baseUrl: "https://failed.substack.com" },
    ]);
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: createMemoryR2() },
      {
        maxSelections: 1,
        quotas: { traditional_media: 0, substack: 1, medium: 0, independent_blog: 0, x_articles: 0 },
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    assert.equal(manifest.selected_count, 0);
    assert.equal(manifest.queue_failed_count, 1);
    assert.equal(manifest.initial_quota_counts.substack, 1);
    assert.equal(manifest.supply_quota_gaps.substack, 0);
    assert.equal(manifest.quota_gaps.substack, 1);
  });

  it("extracts auditable traditional-media authors from public contributor sitemaps and profiles", async () => {
    const source = {
      sourceName: "Example Review",
      sitemapUrl: "https://traditional.example/authors-sitemap.xml",
      parser: "conde_og_title",
    };
    const result = await fetchTraditionalMediaSitemapCandidates({
      sources: [source],
      maxProfilesPerSource: 3,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = String(input);
        if (url === source.sitemapUrl) {
          return new Response(`<?xml version="1.0"?><urlset><url><loc>https://traditional.example/contributors/jane-writer</loc><lastmod>2026-12-09T00:00:00Z</lastmod></url><url><loc>https://traditional.example/contributors/subject-person</loc><lastmod>2026-12-08T00:00:00Z</lastmod></url><url><loc>https://traditional.example/contributors/archive-writer</loc><lastmod>2026-12-07T00:00:00Z</lastmod></url></urlset>`, { status: 200 });
        }
        if (url === "https://traditional.example/contributors/jane-writer") {
          return new Response(`<html><head><meta property="og:title" content="Jane Writer"><script type="application/ld+json">{"@type":"Person","description":"Jane Writer is a staff writer.","name":"Jane Writer"}</script><title>Jane Writer Latest Articles | Example Review</title></head></html>`, { status: 200 });
        }
        if (url === "https://traditional.example/contributors/subject-person") {
          return new Response(`<html><head><meta property="og:title" content="Subject Person"><script type="application/ld+json">{"@type":"Person","description":"","name":"Subject Person"}</script><title>Subject Person Latest Articles | Example Review</title></head><body><script>window.__PRELOADED_STATE__ = {"transformed":{"recentWork":{"items":[{"contentType":"article","url":"/story/about-subject"}]}}};</script></body></html>`, { status: 200 });
        }
        if (url === "https://traditional.example/contributors/archive-writer") {
          return new Response(`<html><head><meta property="og:title" content="Archive Writer"><script type="application/ld+json">{"@type":"Person","description":"","name":"Archive Writer"}</script><title>Archive Writer Latest Articles | Example Review</title></head><body><script>window.__PRELOADED_STATE__ = {"transformed":{"recentWork":{"items":[{"contentType":"article","url":"/story/archive-piece"}]}}};</script></body></html>`, { status: 200 });
        }
        if (url === "https://traditional.example/story/archive-piece") {
          return new Response(`<html><head><title>Archive Piece</title><script type="application/ld+json">{"@graph":[{"@type":"WebPage","url":"https://traditional.example/story/archive-piece","mainEntity":{"@id":"#primary-article"}},{"@type":"NewsArticle","@id":"#primary-article","author":{"@type":"Person","name":"Archive Writer"}},{"@type":"Article","headline":"Unrelated recommendation","author":{"name":"Unrelated Writer"}}]}</script></head></html>`, { status: 200 });
        }
        if (url === "https://traditional.example/story/about-subject") {
          return new Response(`<html><head><meta name="author" content="Other Writer"><script type="application/ld+json">{"@graph":[{"@type":"NewsArticle","headline":"About Subject Person","author":{"name":"Other Writer"}},{"@type":"Article","headline":"Related article actually by the subject","author":{"name":"Subject Person"}}]}</script></head></html>`, { status: 200 });
        }
        return new Response("Not Found", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 2);
    const candidate = result.candidates[0];
    assert.equal(candidate.author_name, "Jane Writer");
    assert.equal(candidate.primary_category, "traditional_media");
    assert.equal(candidate.profile_url, "https://traditional.example/contributors/jane-writer");
    assert.equal(candidate.original_rank, 1);
    assert.equal(candidate.evidence[0]?.kind, "author_archive");
    const archiveCandidate = result.candidates.find((entry) => entry.author_name === "Archive Writer");
    assert.equal(archiveCandidate.article_url, "https://traditional.example/story/archive-piece");
    assert.ok(archiveCandidate.evidence.some((entry) => entry.kind === "catalog_article" && entry.canonical_url === archiveCandidate.article_url));
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "author_profile_biography_missing");
  });


  it("deduplicates one Substack person across multiple publications while preserving source evidence", async () => {
    const mock = sharedPublicationMockFetch([
      { name: "One Publication", baseUrl: "https://one.substack.com", ownerId: 42 },
      { name: "Two Publication", baseUrl: "https://two.substack.com", ownerId: 42 },
    ]);
    const result = await fetchSubstackLeaderboardCandidates({
      maxCategories: 1,
      maxPagesPerCategory: 1,
      minIntervalMs: 0,
      fetchImpl: mock.fetch,
      nowIso: "2026-12-10T00:00:00.000Z",
    });
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Shared Writer");
    const feedEvidence = result.candidates[0]?.evidence.filter((entry) => entry.kind === "author_feed").map((entry) => entry.url);
    assert.deepEqual(feedEvidence, ["https://one.substack.com/feed", "https://two.substack.com/feed"]);
  });

  it("repairs publication-style dedupe names and queues all verified Substack publication feeds", async () => {
    const mock = sharedPublicationMockFetch([
      { name: "Platform Weekly", baseUrl: "https://platform.example.com", ownerId: 42, ownerName: "Platform Weekly" },
      { name: "Casey Letters", baseUrl: "https://casey.substack.com", ownerId: 42, ownerName: "Casey Newton" },
    ]);
    const result = await fetchSubstackLeaderboardCandidates({
      maxCategories: 1,
      maxPagesPerCategory: 1,
      minIntervalMs: 0,
      fetchImpl: mock.fetch,
      nowIso: "2026-12-10T00:00:00.000Z",
    });
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Casey Newton");

    const queue = createMemoryQueue();
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: createMemoryR2(), IMPORT_QUEUE: queue },
      {
        maxSelections: 1,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    assert.equal(manifest.queued_count, 1);
    assert.equal(queue.sent.length, 2);
    const initialMessage = queue.sent.find((message) => message.trigger === "cold_start");
    assert.deepEqual(initialMessage?.feedUrl, "https://platform.example.com/feed");
    assert.deepEqual(initialMessage?.seedFeedUrls, ["https://casey.substack.com/feed"]);
  });

  it("verifies ranked Hacker Blog Posts people through their documented site feeds", async () => {
    const listHtml = `<html><body><table><tbody>
      <tr><td class="num rank">1</td><td><a class="blog-cell" href="/blog/krebsonsecurity.com"><span><strong>Krebs on Security</strong><small>krebsonsecurity.com</small></span></a></td><td class="hide-sm top-post"><a href="/p/one">Post</a></td><td class="num">10</td><td class="num">1,000</td></tr>
      <tr><td class="num rank">2</td><td><a class="blog-cell" href="/blog/paulgraham.com"><span><strong>Paul Graham</strong><small>paulgraham.com</small></span></a></td><td class="hide-sm top-post"><a href="/p/two">Post</a></td><td class="num">9</td><td class="num">900</td></tr>
    </tbody></table></body></html>`;
    const detailHtml = (domain, feedUrl) => `<html><body>
      <a class="btn primary" href="https://${domain}/">Visit ${domain}</a>
      <a class="btn" href="${feedUrl}" rel="noopener">RSS feed</a>
    </body></html>`;
    const paulFeed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Paul Graham: Essays</title>
      <item><title>Essay</title><link>https://paulgraham.com/essay.html</link></item>
    </channel></rss>`;
    const krebsFeed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Krebs on Security</title>
      <item><title>Security post</title><link>https://krebsonsecurity.com/post/</link></item>
    </channel></rss>`;
    const result = await fetchHackerBlogPostsCandidates({
      maxEntries: 2,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://hackerblogposts.com/blogs?")) return new Response(listHtml, { status: 200 });
        if (url === "https://hackerblogposts.com/blog/paulgraham.com") return new Response(detailHtml("paulgraham.com", "https://paulgraham.com/feed.xml"), { status: 200 });
        if (url === "https://hackerblogposts.com/blog/krebsonsecurity.com") return new Response(detailHtml("krebsonsecurity.com", "https://krebsonsecurity.com/feed/"), { status: 200 });
        if (url === "https://paulgraham.com/feed.xml") return new Response(paulFeed, { status: 200 });
        if (url === "https://krebsonsecurity.com/feed/") return new Response(krebsFeed, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Paul Graham");
    assert.equal(result.candidates[0]?.primary_domain, "paulgraham.com");
    assert.equal(result.candidates[0]?.homepage_url, "https://paulgraham.com/");
    assert.equal(result.candidates[0]?.feed_url, "https://paulgraham.com/feed.xml");
    assert.equal(result.candidates[0]?.evidence[0]?.kind, "curated_blog_ranking");
    assert.equal(result.candidates[0]?.evidence[1]?.kind, "author_feed");
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "hacker_blog_feed_author_unverified");
  });

  it("verifies a ranked natural person through a well-known feed even when the publication domain differs", async () => {
    const listHtml = `<html><body><table><tbody>
      <tr><td class="num rank">6</td><td><a class="blog-cell" href="/blog/stratechery.com"><span><strong>Ben Thompson</strong><small>stratechery.com</small></span></a></td><td class="hide-sm top-post"><a href="/p/post">Post</a></td><td class="num">9</td><td class="num">900</td></tr>
    </tbody></table></body></html>`;
    const detailHtml = `<html><body>
      <a class="btn primary" href="https://stratechery.com/">Visit stratechery.com</a>
      <h3 class="post-title"><a href="https://stratechery.com/article">Article</a></h3>
    </body></html>`;
    const feed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Stratechery</title>
      <item><title>Article</title><link>https://stratechery.com/article</link><author>Ben Thompson</author></item>
      <item><title>Article 2</title><link>https://stratechery.com/article-2</link><author>Ben Thompson</author></item>
    </channel></rss>`;
    const result = await fetchHackerBlogPostsCandidates({
      maxEntries: 1,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://hackerblogposts.com/blogs?")) return new Response(listHtml, { status: 200 });
        if (url === "https://hackerblogposts.com/blog/stratechery.com") return new Response(detailHtml, { status: 200 });
        if (url === "https://stratechery.com/feed/") return new Response(feed, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Ben Thompson");
    assert.equal(result.candidates[0]?.feed_url, "https://stratechery.com/feed/");
    assert.deepEqual(result.rejected, []);
  });

  it("admits an eponymous personal pseudonym only when feed evidence verifies the same identity", () => {
    const result = selectColdStartCandidates([
      {
        seed_key: "hacker-blog-posts:dynomight.net",
        author_name: "Dynomight",
        primary_domain: "dynomight.net",
        primary_category: "independent_blog",
        discovery_channel: "hacker_blog_posts_personal_ranking",
        homepage_url: "https://dynomight.net/",
        feed_url: "https://dynomight.net/feed.xml",
        evidence: [
          { kind: "curated_blog_ranking", url: "https://hackerblogposts.com/blog/dynomight.net", title: "Dynomight" },
          { kind: "author_feed", url: "https://dynomight.net/feed.xml", title: "Dynomight" },
        ],
        input_priority: 1,
      },
    ], { independent_blog: 1 }, 1);
    assert.equal(result.selected.length, 1);
    assert.equal(result.selected[0]?.author_name, "Dynomight");
  });

  it("verifies an eponymous one-word personal pseudonym through exact feed evidence", async () => {
    const listHtml = `<html><body><table><tbody>
      <tr><td class="num rank">1</td><td><a class="blog-cell" href="/blog/dynomight.net"><span><strong>Dynomight</strong><small>dynomight.net</small></span></a></td><td class="hide-sm top-post"><a href="/p/post">Post</a></td><td class="num">9</td><td class="num">900</td></tr>
    </tbody></table></body></html>`;
    const detailHtml = `<html><body>
      <a class="btn primary" href="https://dynomight.net/">Visit dynomight.net</a>
      <a class="btn" href="https://dynomight.net/feed.xml" rel="noopener">RSS feed</a>
    </body></html>`;
    const feed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Dynomight</title>
      <item><title>Essay</title><link>https://dynomight.net/essay</link></item>
    </channel></rss>`;
    const result = await fetchHackerBlogPostsCandidates({
      maxEntries: 1,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://hackerblogposts.com/blogs?")) return new Response(listHtml, { status: 200 });
        if (url === "https://hackerblogposts.com/blog/dynomight.net") return new Response(detailHtml, { status: 200 });
        if (url === "https://dynomight.net/feed.xml") return new Response(feed, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Dynomight");
    assert.equal(result.candidates[0]?.feed_url, "https://dynomight.net/feed.xml");
  });

  it("does not count one guest byline twice as feed ownership evidence", async () => {
    const listHtml = `<html><body><table><tbody>
      <tr><td class="num rank">1</td><td><a class="blog-cell" href="/blog/owner.example"><span><strong>Site Owner</strong><small>owner.example</small></span></a></td><td class="hide-sm top-post"><a href="/p/post">Post</a></td><td class="num">9</td><td class="num">900</td></tr>
    </tbody></table></body></html>`;
    const detailHtml = `<html><body>
      <a class="btn primary" href="https://owner.example/">Visit owner.example</a>
      <a class="btn" href="https://owner.example/feed.xml" rel="noopener">RSS feed</a>
    </body></html>`;
    const guestFeed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Owner Example</title>
      <item><title>Guest post</title><link>https://owner.example/guest</link><author>Guest Writer</author></item>
    </channel></rss>`;
    const result = await fetchHackerBlogPostsCandidates({
      maxEntries: 1,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://hackerblogposts.com/blogs?")) return new Response(listHtml, { status: 200 });
        if (url === "https://hackerblogposts.com/blog/owner.example") return new Response(detailHtml, { status: 200 });
        if (url === "https://owner.example/feed.xml") return new Response(guestFeed, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Site Owner");
    assert.equal(result.candidates[0]?.feed_url, null);
  });

  it("does not let an eponymous domain override conflicting feed authorship", async () => {
    const listHtml = `<html><body><table><tbody>
      <tr><td class="num rank">1</td><td><a class="blog-cell" href="/blog/siteowner.example"><span><strong>Site Owner</strong><small>siteowner.example</small></span></a></td><td class="hide-sm top-post"><a href="/p/post">Post</a></td><td class="num">9</td><td class="num">900</td></tr>
    </tbody></table></body></html>`;
    const detailHtml = `<html><body>
      <a class="btn primary" href="https://siteowner.example/">Visit siteowner.example</a>
      <a class="btn" href="https://siteowner.example/feed.xml" rel="noopener">RSS feed</a>
    </body></html>`;
    const conflictingFeed = `<?xml version="1.0"?><rss version="2.0"><channel><title>Site Owner</title>
      <item><title>Guest post</title><link>https://siteowner.example/guest</link><author>Guest Writer</author></item>
      <item><title>Guest post 2</title><link>https://siteowner.example/guest-2</link><author>Guest Writer</author></item>
    </channel></rss>`;
    const result = await fetchHackerBlogPostsCandidates({
      maxEntries: 1,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.startsWith("https://hackerblogposts.com/blogs?")) return new Response(listHtml, { status: 200 });
        if (url === "https://hackerblogposts.com/blog/siteowner.example") return new Response(detailHtml, { status: 200 });
        if (url === "https://siteowner.example/feed.xml") return new Response(conflictingFeed, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Guest Writer");
  });

  it("verifies Flipboard editorial candidates against structured original-article bylines", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0"><channel>
      <item><title>Reported Feature</title><link>https://news.example/reported-feature?utm_source=flipboard</link></item>
    </channel></rss>`;
    const articleHtml = '<html><head><meta name="author" content="Alex Reporter and Jordan Writer"></head><body>article</body></html>';
    const result = await fetchFlipboardCandidates({
      maxArticles: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://flipboard.com/@flipboard.rss") return new Response(rss, { status: 200 });
        if (url === "https://news.example/reported-feature?utm_source=flipboard") return new Response(articleHtml, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 2);
    assert.deepEqual(result.candidates.map((candidate) => candidate.author_name).sort(), ["Alex Reporter", "Jordan Writer"]);
    assert.equal(result.candidates[0]?.primary_category, "traditional_media");
  });

  it("extracts natural-person journalists only from verified media Bluesky starter packs", async () => {
    const search = {
      starterPacks: [{
        uri: "at://did:plc:publisher/app.bsky.graph.starterpack/pack",
        record: { name: "Example News Journalists", description: "Reporters from Example News", list: "at://did:plc:publisher/app.bsky.graph.list/list" },
        creator: { handle: "example-news.com", displayName: "Example News", verification: { verifiedStatus: "valid" } },
      }],
    };
    const list = {
      items: [
        { subject: { handle: "janereporter.example", displayName: "Jane Reporter" } },
        { subject: { handle: "examplenews.example", displayName: "Example News" } },
      ],
    };
    const result = await fetchBlueskyStarterPackCandidates({
      maxEntries: 10,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("searchStarterPacks")) return Response.json(search);
        if (url.includes("getList")) return Response.json(list);
        return new Response("missing", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Jane Reporter");
    assert.equal(result.candidates[0]?.primary_category, "traditional_media");
    assert.equal(result.candidates[0]?.profile_url, "https://bsky.app/profile/janereporter.example");
    assert.equal(result.candidates[0]?.primary_domain, "janereporter.example");
    assert.equal(result.rejected.length, 1);
  });

  it("never lends a personal pack creator domain to other journalists", async () => {
    const search = {
      starterPacks: [{
        uri: "at://did:plc:person/app.bsky.graph.starterpack/pack",
        record: { name: "NBC News journalists", description: "NBC reporters", list: "at://did:plc:person/app.bsky.graph.list/list" },
        creator: { handle: "mikehixenbaugh.com", displayName: "Mike Hixenbaugh", verification: { verifiedStatus: "valid" } },
      }],
    };
    const list = {
      items: [
        { subject: { handle: "smmimms.bsky.social", displayName: "Sarah Mimms" } },
        { subject: { handle: "mikehixenbaugh.com", displayName: "Mike Hixenbaugh" } },
      ],
    };
    const result = await fetchBlueskyStarterPackCandidates({
      maxEntries: 10,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("searchStarterPacks")) return Response.json(search);
        if (url.includes("getList")) return Response.json(list);
        return new Response("missing", { status: 404 });
      },
    });
    const sarah = result.candidates.find((candidate) => candidate.author_name === "Sarah Mimms");
    const mike = result.candidates.find((candidate) => candidate.author_name === "Mike Hixenbaugh");
    assert.equal(sarah?.primary_domain, "");
    assert.equal(mike?.primary_domain, "mikehixenbaugh.com");
  });

  it("lends an organization-run newsroom pack domain to members without custom handles", async () => {
    const search = {
      starterPacks: [{
        uri: "at://did:plc:org/app.bsky.graph.starterpack/pack",
        record: { name: "NBC News Family", description: "NBC newsroom journalists", list: "at://did:plc:org/app.bsky.graph.list/list" },
        creator: { handle: "nbcnews.com", displayName: "NBC News", verification: { verifiedStatus: "valid" } },
      }],
    };
    const list = {
      items: [{ subject: { handle: "smmimms.bsky.social", displayName: "Sarah Mimms" } }],
    };
    const result = await fetchBlueskyStarterPackCandidates({
      maxEntries: 10,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("searchStarterPacks")) return Response.json(search);
        if (url.includes("getList")) return Response.json(list);
        return new Response("missing", { status: 404 });
      },
    });
    assert.equal(result.candidates[0]?.primary_domain, "nbcnews.com");
  });

  it("extracts natural-person independent blogs from the curated Blogroll directory", async () => {
    const html = `<html><body><main>
      <article class="entry entry-website" data-cat="personal"><a class="entry-main" href="https://charliebleecker.com/" target="_blank"><h1 class="entry-title">Charlie Bleecker</h1><p class="entry-description">Honest reflections.</p></a></article>
      <article class="entry entry-website" data-cat="technology"><a class="entry-main" href="https://example-blog.dev/" target="_blank"><h1 class="entry-title">Signals &amp; Noise</h1><p class="entry-description">A group blog.</p></a></article>
    </main></body></html>`;
    const result = await fetchBlogrollCandidates({
      maxEntries: 5,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://blogroll.org/") return new Response(html, { status: 200 });
        if (url === "https://charliebleecker.com/") {
          return new Response('<html><head><link href="/feed.xml" type="application/rss+xml" rel="alternate"></head></html>', { status: 200 });
        }
        if (url === "https://charliebleecker.com/feed.xml") {
          return new Response(`<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Charlie Bleecker</title><item><title>Post</title><link>https://charliebleecker.com/post</link><dc:creator>Charlie Bleecker</dc:creator></item></channel></rss>`, { status: 200 });
        }
        return new Response("not found", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Charlie Bleecker");
    assert.equal(result.candidates[0]?.primary_domain, "charliebleecker.com");
    assert.equal(result.candidates[0]?.homepage_url, "https://charliebleecker.com/");
    assert.equal(result.candidates[0]?.feed_url, "https://charliebleecker.com/feed.xml");
    assert.equal(result.candidates[0]?.evidence[0]?.kind, "curated_blog_directory");
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "blogroll_title_not_verified_natural_person");
  });

  it("rejects Blogroll homepage redirects into private or blocked network targets", async () => {
    const html = `<html><body><article class="entry entry-website"><a class="entry-main" href="https://charliebleecker.com/"><h1 class="entry-title">Charlie Bleecker</h1><p class="entry-description">Honest reflections.</p></a></article></body></html>`;
    const requested = [];
    const result = await fetchBlogrollCandidates({
      maxEntries: 1,
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        requested.push(url);
        if (url === "https://blogroll.org/") return new Response(html, { status: 200 });
        if (url === "https://charliebleecker.com/") {
          return new Response("", { status: 301, headers: { location: "http://169.254.169.254/latest/meta-data" } });
        }
        return new Response("secret", { status: 200 });
      },
    });
    assert.equal(result.candidates.length, 0);
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "blogroll_verification_fetch_failed");
    assert.equal(requested.includes("http://169.254.169.254/latest/meta-data"), false);
  });

  it("uses structured original-article bylines for Longreads recommendations instead of curator feed metadata", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel>
      <item><title>Deep Essay</title><link>https://longreads.com/2026/12/10/deep-essay/</link><dc:creator>Curator Name</dc:creator><content:encoded><![CDATA[<p>Recommendation</p><a class="wp-block-button__link" href="https://publisher.example/deep-essay?utm=longreads">Read the story</a>]]></content:encoded></item>
    </channel></rss>`;
    const articleHtml = `<html><head><script type="application/ld+json">${JSON.stringify({
      "@context": "https://schema.org",
      "@type": "NewsArticle",
      headline: "Deep Essay",
      url: "https://publisher.example/deep-essay?utm=longreads",
      author: [{ "@type": "Person", name: "Claire Writer" }],
    })}</script></head><body>article</body></html>`;
    const result = await fetchLongreadsCandidates({
      maxArticles: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://longreads.com/feed/") return new Response(rss, { status: 200 });
        if (url === "https://publisher.example/deep-essay?utm=longreads") return new Response(articleHtml, { status: 200 });
        return new Response("not found", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Claire Writer");
    assert.equal(result.candidates[0]?.primary_domain, "publisher.example");
    assert.equal(result.candidates[0]?.article_url, "https://publisher.example/deep-essay?utm=longreads");
    assert.equal(result.candidates[0]?.evidence[0]?.kind, "curated_article_recommendation");
  });

  it("extracts natural-person authors and profile evidence from Substack Reads without inventing author feeds", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <item><title>Curated Essay</title><link>https://post.substack.com/p/curated-essay</link><dc:creator>Jenny Writer</dc:creator><content:encoded xmlns:content="http://purl.org/rss/1.0/modules/content/"><![CDATA[<p>First appeared at <a href="https://substack.com/@jennywriter">Jenny Writer</a></p>]]></content:encoded></item>
      <item><title>House Post</title><link>https://post.substack.com/p/house-post</link><dc:creator>Substack</dc:creator></item>
    </channel></rss>`;
    const guestArticleHtml = '<html><body><div class="post-contributor-bio"><div class="post-contributor-bio-preamble">A guest post by</div><a href="https://substack.com/@jennywriter">Jenny Writer</a></div></body></html>';
    const profileHtml = '<html><script>window._preloads={"primaryPublication":{"id":1,"subdomain":"jennywriter","custom_domain":null,"name":"Jenny Writes"}}</script></html>';
    const result = await fetchSubstackReadsCandidates({
      maxEntries: 2,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://post.substack.com/p/curated-essay") return new Response(guestArticleHtml, { status: 200 });
        if (url === "https://substack.com/@jennywriter") return new Response(profileHtml, { status: 200 });
        return new Response(rss, { status: 200 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Jenny Writer");
    assert.equal(result.candidates[0]?.profile_url, "https://substack.com/@jennywriter");
    assert.equal(result.candidates[0]?.handle, "jennywriter");
    assert.equal(result.candidates[0]?.primary_domain, "jennywriter.substack.com");
    assert.equal(result.candidates[0]?.feed_url, undefined);
    assert.equal(result.candidates[0]?.primary_category, "substack");
    assert.equal(result.rejected.length, 1);
  });

  it("never treats Substack Reads editorial host attribution or body links as guest identity evidence", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <item><title>House Curated Essay</title><link>https://post.substack.com/p/house-essay</link><dc:creator>Jane Housewriter</dc:creator></item>
    </channel></rss>`;
    // The article has no contributor bio box but does link to a profile inside the body —
    // interviewee/subject links must never be treated as the writer's identity.
    const articleHtml = '<html><body><p>Interview with <a href="https://substack.com/@someinterviewee">a subject</a></p></body></html>';
    const result = await fetchSubstackReadsCandidates({
      maxEntries: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://post.substack.com/p/house-essay") return new Response(articleHtml, { status: 200 });
        return new Response(rss, { status: 200 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.handle, null);
    assert.equal(result.candidates[0]?.primary_domain, "post.substack.com");
  });

  it("uses AL Daily outbound articles as recall candidates only when structured authorship exists", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0"><channel>
      <item><title>Essay One</title><link>https://magazine.example/essay-one</link></item>
      <item><title>Essay Two</title><link>https://magazine.example/essay-two</link></item>
    </channel></rss>`;
    const articleHtml = '<html><head><meta name="author" content="Pat Essayist"></head><body>article</body></html>';
    const result = await fetchAlDailyCandidates({
      maxArticles: 2,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.aldaily.com/feed/") return new Response(rss, { status: 200 });
        if (url === "https://magazine.example/essay-one") return new Response(articleHtml, { status: 200 });
        return new Response("missing", { status: 404 });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Pat Essayist");
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "al_daily_article_http_404");
  });

  it("extracts auditable Medium authors only when the article exposes a verified Medium handle", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Medium Technology</title>
      <item><title>Real Essay</title><link>https://medium.com/@janewriter/real-essay-abcdef123456?source=rss------technology-5</link><dc:creator><![CDATA[Jane Writer]]></dc:creator><pubDate>Thu, 10 Dec 2026 00:00:00 GMT</pubDate></item>
      <item><title>Publication Essay</title><link>https://medium.com/publication/publication-essay-abcdef123457</link><dc:creator><![CDATA[No Handle]]></dc:creator><pubDate>Thu, 10 Dec 2026 00:00:00 GMT</pubDate></item>
    </channel></rss>`;
    const result = await fetchMediumTagCandidates({
      tags: ["technology"],
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async () => new Response(rss, { status: 200, headers: { "Content-Type": "application/rss+xml" } }),
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    const candidate = result.candidates[0];
    assert.equal(candidate.author_name, "Jane Writer");
    assert.equal(candidate.handle, "janewriter");
    assert.equal(candidate.profile_url, "https://medium.com/@janewriter");
    assert.equal(candidate.feed_url, "https://medium.com/feed/@janewriter");
    assert.equal(candidate.article_url, "https://medium.com/@janewriter/real-essay-abcdef123456");
    assert.equal(result.rejected.length, 1);
    assert.equal(result.rejected[0]?.reason, "missing_verified_medium_profile_or_byline");
  });



  it("backs off and retries transient Medium RSS rate limits", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <item><title>Retry Essay</title><link>https://medium.com/@janewriter/retry-essay-abcdef123456</link><dc:creator>Jane Writer</dc:creator></item>
    </channel></rss>`;
    let calls = 0;
    const result = await fetchMediumTagCandidates({
      tags: ["technology"],
      minIntervalMs: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async () => {
        calls += 1;
        if (calls === 1) return new Response("rate limited", { status: 429, headers: { "Retry-After": "0" } });
        return new Response(rss, { status: 200, headers: { "Content-Type": "application/rss+xml" } });
      },
    });
    assert.equal(calls, 2);
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates[0]?.author_name, "Jane Writer");
  });


  it("does not wait for a Medium retry beyond the harvest deadline", async () => {
    let calls = 0;
    const started = Date.now();
    const result = await fetchMediumTagCandidates({
      tags: ["technology"],
      minIntervalMs: 1,
      maxDurationMs: 1_000,
      fetchImpl: async () => {
        calls += 1;
        return new Response("rate limited", { status: 429, headers: { "Retry-After": "5" } });
      },
    });
    assert.equal(calls, 1);
    assert.ok(Date.now() - started < 900, `deadline wait leaked past the configured budget: ${Date.now() - started}ms`);
    assert.ok(result.errors.some((error) => error.includes("medium_time_budget_exhausted")));
  });

  it("opens a bounded Medium origin circuit after consecutive rate-limited tags", async () => {
    let calls = 0;
    const result = await fetchMediumTagCandidates({
      tags: ["technology", "culture", "science"],
      minIntervalMs: 1,
      maxConsecutiveRateLimitedTags: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async () => {
        calls += 1;
        return new Response("rate limited", { status: 429 });
      },
    });
    assert.equal(calls, 2, "one tag gets a bounded retry, then the origin circuit stops the remaining tags");
    assert.ok(result.errors.some((error) => error === "medium_origin_rate_limit_circuit_open"));
    assert.equal(result.candidates.length, 0);
  });

  it("does not keep applying a consumed Medium Retry-After cooldown after success", async () => {
    const rss = `<?xml version="1.0"?><rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
      <item><title>Retry Essay</title><link>https://medium.com/@janewriter/retry-essay-abcdef123456</link><dc:creator>Jane Writer</dc:creator></item>
    </channel></rss>`;
    const calls = [];
    const result = await fetchMediumTagCandidates({
      tags: ["technology", "culture"],
      minIntervalMs: 1,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        calls.push({ url: String(input), at: Date.now() });
        if (calls.length === 1) return new Response("rate limited", { status: 429, headers: { "Retry-After": "1" } });
        return new Response(rss, { status: 200, headers: { "Content-Type": "application/rss+xml" } });
      },
    });
    assert.deepEqual(result.errors, []);
    assert.equal(calls.length, 3);
    assert.ok(calls[1].at - calls[0].at >= 900, "the explicit server cooldown is honored once");
    assert.ok(calls[2].at - calls[1].at < 400, `successful retry must consume the long cooldown, got ${calls[2].at - calls[1].at}ms`);
  });

  it("derives X cold-start handles from article evidence instead of ambiguous display names", () => {
    const candidate = catalogCandidateToColdStart({
      seed_key: "catalog:x.com:tobiadonadon",
      author_name: "@tobiadonadon",
      author_slug: "tobiadonadon",
      primary_domain: "x.com",
      categories: ["x_articles"],
      distinct_article_count: 1,
      independent_source_count: 1,
      evidence: [{
        canonical_url: "https://x.com/tobiadonadon_/status/123",
        title: "Long-form article seed",
        content_kind: "x_article",
      }],
    }, 1);
    assert.equal(candidate.handle, "tobiadonadon_");
    assert.equal(candidate.profile_url, "https://x.com/tobiadonadon_");

    const unresolved = catalogCandidateToColdStart({
      seed_key: "catalog:x.com:person",
      author_name: "Person Display",
      author_slug: "person",
      primary_domain: "x.com",
      categories: ["x_articles"],
      distinct_article_count: 1,
      independent_source_count: 1,
      evidence: [{
        canonical_url: "https://x.com/i/article/123",
        title: "Legacy article share",
        content_kind: "x_article",
      }],
    }, 1);
    assert.equal(unresolved.handle, null);
    assert.equal(unresolved.profile_url, null);
  });



  it("splits compound catalog bylines and strips narration or affiliation noise", () => {
    assert.deepEqual(splitCatalogBylineAuthorNames("Brian Barrett, Zoë Schiffer, Manisha Krishnan"), ["Brian Barrett", "Zoë Schiffer", "Manisha Krishnan"]);
    assert.deepEqual(splitCatalogBylineAuthorNames("Sebastian Raschka, PhD"), ["Sebastian Raschka"]);
    assert.deepEqual(
      splitCatalogBylineAuthorNames("Written by Samira Shackle and read by Seyan Sarvan. Produced by Nicola Alexandrou and Jack Claramunt."),
      ["Samira Shackle"]
    );
    assert.deepEqual(
      splitCatalogBylineAuthorNames("Written by Imogen West-Knightsand read by Avena Mansergh-Wallace. Produced by Nicola Alexandrou."),
      ["Imogen West-Knights"]
    );
    assert.deepEqual(splitCatalogBylineAuthorNames("Paresh Dave, WIRED.com"), ["Paresh Dave"]);
    assert.deepEqual(splitCatalogBylineAuthorNames("Beth Daley, Executive Editor and General Manager, The Conversation"), ["Beth Daley"]);

    const variants = catalogCandidateToColdStartVariants({
      seed_key: "catalog:wired.com:compound",
      author_name: "Brian Barrett, Zoë Schiffer, Manisha Krishnan",
      author_slug: "compound",
      primary_domain: "wired.com",
      categories: ["traditional_media"],
      distinct_article_count: 1,
      independent_source_count: 1,
      evidence: [{ canonical_url: "https://wired.com/story/example", title: "Example", source_feed_url: "https://www.wired.com/feed/rss" }],
    }, 10);
    assert.deepEqual(variants.map((candidate) => candidate.author_name), ["Brian Barrett", "Zoë Schiffer", "Manisha Krishnan"]);
    assert.equal(new Set(variants.map((candidate) => candidate.seed_key)).size, 3);
  });

  it("keeps newsletter platform categories ahead of traditional host inference", () => {
    const candidate = catalogCandidateToColdStart({
      seed_key: "catalog:thediff.co:byrne-hobart",
      author_name: "Byrne Hobart",
      author_slug: "byrne-hobart",
      primary_domain: "thediff.co",
      categories: ["substack", "traditional_media"],
      distinct_article_count: 1,
      independent_source_count: 1,
      evidence: [{ canonical_url: "https://thediff.co/p/example", title: "Example" }],
    }, 1);
    assert.equal(candidate.primary_category, "substack");
  });

  it("uses per-article source categories instead of traditional host-count inference", () => {
    const candidate = catalogCandidateToColdStart({
      seed_key: "catalog:rootsofprogress.org:jason-crawford",
      author_name: "Jason Crawford",
      author_slug: "jason-crawford",
      primary_domain: "rootsofprogress.org",
      categories: ["traditional_media", "independent_blog"],
      distinct_article_count: 1,
      independent_source_count: 1,
      evidence: [{
        canonical_url: "https://rootsofprogress.org/example",
        title: "Example",
        source_feed_url: "https://rootsofprogress.org/feed.xml",
        source_category: "independent_blog",
      }],
    }, 1);
    assert.equal(candidate.primary_category, "independent_blog");
  });

  it("extracts independent blog authors and byline evidence from Kagi Small Web", async () => {
    const atom = `<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Kagi Small Web</title>
  <entry>
    <title>Independent Essay</title>
    <id>https://janewriter.example/essays/independent-essay</id>
    <updated>2026-12-10T00:00:00Z</updated>
    <link href="https://janewriter.example/essays/independent-essay" />
    <author><name>jane@janewriter.example Jane Writer</name></author>
  </entry>
</feed>`;
    const result = await fetchKagiSmallWebCandidates({
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async () => new Response(atom, { status: 200 }),
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Jane Writer");
    assert.equal(result.candidates[0]?.primary_category, "independent_blog");
    assert.equal(result.candidates[0]?.primary_domain, "janewriter.example");
    assert.equal(result.candidates[0]?.homepage_url, "https://janewriter.example");
    assert.equal(result.candidates[0]?.evidence[0]?.source_feed_url, "https://kagi.com/smallweb/feed");
  });


  const xworkmindFlight = (entries) => {
    const escapeFlight = (value) => value.replaceAll('"', '\\"');
    return entries.map((entry, index) => [
      `${index + 62}:["$","li","${entry.postId}",{"data-card":"article"}]`,
      `a${index}t:["$","$L3d",null,{"href":"/en/rankings/articles/overseas/${entry.postId}","prefetch":false,"title":"${entry.title}","className":"line-clamp"}]`,
      `a${index}a:{"src":"https://pbs.twimg.com/profile_images/example_normal.jpg","name":"${entry.name}","size":"xs","hiRes":false}],["$","$L3d",null,{"href":"/en/u/${entry.handle}","className":"x"}]`,
      `a${index}x:["$","a",null,{"href":"https://x.com/${entry.handle}/status/${entry.postId}","target":"_blank"}]`,
    ].join("\n")).map(escapeFlight).join("\n");
  };

  it("extracts auditable natural-person X long-form candidates from XWorkMind rankings", async () => {
    const flight = xworkmindFlight([{
      postId: "1234567890123456789",
      handle: "janewriter",
      name: "Jane Writer",
      title: "A Real Long-form Essay",
    }]);
    const entries = parseXWorkMindArticleRankingEntries(flight);
    assert.equal(entries.length, 1);
    assert.deepEqual(entries[0], {
      postId: "1234567890123456789",
      handle: "janewriter",
      displayName: "Jane Writer",
      title: "A Real Long-form Essay",
      articleUrl: "https://x.com/janewriter/status/1234567890123456789",
    });

    const result = await fetchXWorkMindArticleCandidates({
      sorts: ["bookmarks"],
      maxEntriesPerSort: 10,
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async () => new Response(flight, { status: 200 }),
    });
    assert.deepEqual(result.errors, []);
    assert.equal(result.candidates.length, 1);
    assert.equal(result.candidates[0]?.author_name, "Jane Writer");
    assert.equal(result.candidates[0]?.handle, "janewriter");
    assert.equal(result.candidates[0]?.primary_category, "x_articles");
    assert.equal(result.candidates[0]?.evidence[0]?.kind, "xworkmind_article");
  });


  it("preserves the best-ranked XWorkMind sort as rank provenance", async () => {
    const target = {
      postId: "1234567890123456789",
      handle: "janewriter",
      name: "Jane Writer",
      title: "A Real Long-form Essay",
    };
    const other = {
      postId: "2234567890123456789",
      handle: "otherwriter",
      name: "Other Writer",
      title: "Other Essay",
    };
    const result = await fetchXWorkMindArticleCandidates({
      sorts: ["bookmarks", "likes"],
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = String(input);
        if (url.includes("sort=bookmarks")) return new Response(xworkmindFlight([other, target]), { status: 200 });
        if (url.includes("sort=likes")) return new Response(xworkmindFlight([target]), { status: 200 });
        return new Response("Not Found", { status: 404 });
      },
    });
    const candidate = result.candidates.find((entry) => entry.handle === "janewriter");
    assert.equal(candidate.original_rank, 1);
    assert.equal(candidate.topic, "likes");
    assert.equal(candidate.article_url, target ? `https://x.com/janewriter/status/1234567890123456789` : null);
    const targetEvidence = candidate.evidence.filter((entry) => entry.canonical_url === candidate.article_url);
    assert.equal(targetEvidence.length, 1);
    assert.equal(targetEvidence[0]?.original_rank, 1);
    assert.equal(targetEvidence[0]?.topic, "likes");
  });


  it("keeps the evidence for a sixth XWorkMind article when it becomes the best-ranked seed", async () => {
    const authorEntries = [2, 3, 4, 5, 6].map((suffix) => ({
      postId: `12345678901234567${suffix}`,
      handle: "janewriter",
      name: "Jane Writer",
      title: `Earlier Essay ${suffix}`,
    }));
    const best = {
      postId: "1234567890123456789",
      handle: "janewriter",
      name: "Jane Writer",
      title: "Best Essay",
    };
    const other = {
      postId: "2234567890123456789",
      handle: "otherwriter",
      name: "Other Writer",
      title: "Other Essay",
    };
    const result = await fetchXWorkMindArticleCandidates({
      sorts: ["bookmarks", "likes"],
      minIntervalMs: 0,
      nowIso: "2026-12-10T00:00:00.000Z",
      fetchImpl: async (input) => {
        const url = String(input);
        if (url.includes("sort=bookmarks")) return new Response(xworkmindFlight([other, ...authorEntries]), { status: 200 });
        if (url.includes("sort=likes")) return new Response(xworkmindFlight([best]), { status: 200 });
        return new Response("Not Found", { status: 404 });
      },
    });
    const candidate = result.candidates.find((entry) => entry.handle === "janewriter");
    assert.equal(candidate.article_url, "https://x.com/janewriter/status/1234567890123456789");
    assert.ok(candidate.evidence.some((entry) => entry.canonical_url === candidate.article_url));
    assert.equal(candidate.evidence.find((entry) => entry.canonical_url === candidate.article_url)?.original_rank, 1);
  });

  it("does not count handle-only or organization X Article accounts as verified natural-person writers", () => {
    const xCandidate = (seedKey, authorName, handle, priority) => ({
      seed_key: seedKey,
      author_name: authorName,
      primary_domain: "x.com",
      primary_category: "x_articles",
      discovery_channel: "existing_catalog_byline",
      article_url: `https://x.com/${handle}/status/123`,
      profile_url: `https://x.com/${handle}`,
      handle,
      evidence: [{
        kind: "catalog_article",
        url: `https://x.com/${handle}/status/123`,
        canonical_url: `https://x.com/${handle}/status/123`,
        content_kind: "x_article",
      }],
      input_priority: priority,
    });
    const result = selectColdStartCandidates([
      xCandidate("catalog:x.com:writerhandle", "@writerhandle", "writerhandle", 1),
      xCandidate("catalog:x.com:janewriter", "Jane Writer", "janewriter", 2),
      xCandidate("catalog:x.com:robinhoodcrypto", "Robinhood Crypto", "RobinhoodCrypto", 3),
      xCandidate("catalog:x.com:actionmodelai", "Action Model", "ActionModelAI", 4),
      xCandidate("catalog:x.com:therealplanc", "Plan C", "TheRealPlanC", 5),
      xCandidate("catalog:x.com:michaeljburry", "Cassandra Unchained", "michaeljburry", 6),
      xCandidate("catalog:x.com:faradayyoutube", "Daniel Faraday", "FaradayYouTube", 7),
      xCandidate("catalog:x.com:rauchg", "Guillermo Rauch", "rauchg", 8),
    ], { traditional_media: 0, substack: 0, medium: 0, independent_blog: 0, x_articles: 8 }, 8);
    assert.deepEqual(result.selected.map((entry) => entry.author_name), ["Jane Writer", "Guillermo Rauch"]);
    assert.equal(result.rejected.length, 6);
    assert.ok(result.rejected.every((entry) => entry.reason === "natural_person_evidence_missing" || entry.reason === "organization_or_publication_not_natural_person"));
  });

  it("rejects brand-shaped publication accounts even when the name is syntactically capitalized", () => {
    const candidate = (name) => ({
      seed_key: `medium:medium.com:${name.toLowerCase().replaceAll(" ", "-")}`,
      author_name: name,
      primary_domain: "medium.com",
      primary_category: "medium",
      discovery_channel: "medium_tag_rss",
      feed_url: "https://medium.com/feed/@example",
      evidence: [{ kind: "author_feed", url: "https://medium.com/feed/@example" }],
      input_priority: 1,
    });
    const result = selectColdStartCandidates(
      [
        candidate("Khasm Labs"),
        candidate("Fathom News"),
        candidate("Nextora Studio"),
        {
          ...candidate("ByteByteGo"),
          author_name: "ByteByteGo",
          primary_domain: "blog.bytebytego.com",
          evidence: [{ kind: "catalog_article", url: "https://blog.bytebytego.com/p/example", source_name: "ByteByteGo Newsletter" }],
        },
        candidate("Jane Writer"),
      ],
      { traditional_media: 0, substack: 0, medium: 4, independent_blog: 0, x_articles: 0 },
      4
    );
    assert.deepEqual(result.selected.map((entry) => entry.author_name), ["Jane Writer"]);
    assert.equal(result.rejected.length, 4);
  });


  it("uses the canonical by-id record instead of a stale cross-domain composite snapshot", async () => {
    const bucket = createMemoryR2();
    const authorId = await saveColdStartRegistryRecord(bucket, {
      updated_at: "2026-12-10T00:02:00.000Z",
      articles: [{
        title: "Canonical Work",
        url: "https://one.substack.com/p/canonical-work",
        published_at: "2026-12-10T00:01:00.000Z",
        content_kind: "article",
      }],
      article_count: 1,
    });
    const staleKey = authorRegistryByCompositeKey("old.example", "Shared Writer");
    await bucket.put(staleKey, JSON.stringify({
      schema_version: 2,
      author_id: authorId,
      domain: "old.example",
      display_name: "Shared Writer",
      normalized_name: "shared writer",
      is_personal_site: false,
      articles: [],
      article_count: 0,
      source_feeds: [],
      same_as: [],
      cached_at: "2026-12-10T00:00:00.000Z",
      updated_at: "2026-12-10T00:00:00.000Z",
    }));
    const lookup = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, {
      domain: "old.example",
      authorName: "Shared Writer",
    });
    assert.equal(lookup.hit, true);
    assert.equal(lookup.record?.domain, "one.substack.com");
    assert.equal(lookup.record?.article_count, 1);
    const healedComposite = JSON.parse(bucket.store.get(staleKey)?.value || "{}");
    assert.equal(healedComposite.domain, "one.substack.com");
  });

  it("marks completed enrichment jobs in dedup state so new evidence can be requeued", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
    const first = await enqueueAuthorEnrichJob(env, {
      domain: "writer.example",
      authorName: "Finished Writer",
      trigger: "cold_start",
    });
    assert.equal(first.enqueued, true);
    const blocked = await enqueueAuthorEnrichJob(env, {
      domain: "writer.example",
      authorName: "Finished Writer",
      trigger: "cold_start",
    });
    assert.equal(blocked.reason, "dedup_cooldown");
    const message = {
      body: queue.sent[0],
      attempts: 1,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };
    await processAuthorEnrichQueueBatch([message], env, undefined, async () => {});
    assert.equal(message.acked, true);
    const repeated = await enqueueAuthorEnrichJob(env, {
      domain: "writer.example",
      authorName: "Finished Writer",
      trigger: "incomplete_revalidate",
    });
    assert.equal(repeated.enqueued, false);
    assert.equal(repeated.reason, "dedup_cooldown");
    const second = await enqueueAuthorEnrichJob(env, {
      domain: "writer.example",
      authorName: "Finished Writer",
      feedUrl: "https://writer.example/new-feed.xml",
      trigger: "cold_start",
      forceRefresh: true,
    });
    assert.equal(second.enqueued, true);
    assert.equal(queue.sent.length, 2);
    assert.equal(queue.sent[1]?.feedUrl, "https://writer.example/new-feed.xml");
  });



  it("queues long-running cold-start harvests and records resumable run status", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const response = await handleAuthorColdStartRun(
      new Request("https://worker.test/v1/authors/cold-start/run", {
        method: "POST",
        body: JSON.stringify({
          max_selections: 1,
          include_substack: false,
          include_medium: false,
          include_traditional_sitemaps: false,
          include_xworkmind: false,
          include_hacker_blog_posts: false,
          include_blogroll: false,
          include_longreads: false,
          include_al_daily: false,
          include_substack_reads: false,
          include_flipboard: false,
          include_bluesky_starter_packs: false,
          include_kagi_small_web: false,
        }),
      }),
      undefined,
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue }
    );
    assert.equal(response.status, 202);
    const accepted = await response.json();
    assert.equal(accepted.state, "queued");
    assert.equal(queue.sent.length, 1);
    assert.equal(queue.sent[0]?.kind, "author_cold_start");
    const message = {
      body: queue.sent[0],
      attempts: 1,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };
    await processAuthorColdStartQueueMessage(message, { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue });
    assert.equal(message.acked, true);
    const statusResponse = await handleAuthorColdStartRun(
      new Request(`https://worker.test/v1/authors/cold-start/run?run_id=${encodeURIComponent(accepted.run_id)}`),
      undefined,
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue }
    );
    const status = await statusResponse.json();
    assert.equal(status.state, "completed");
    assert.equal(status.selected_count, 0);
    assert.equal(status.queued_count, 0);
  });

  it("does not let a finished no-work dedup cooldown consume a cold-start slot", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
    const first = await enqueueAuthorEnrichJob(env, {
      domain: "finished.example",
      authorName: "Finished Writer",
      handle: "finishedwriter",
      profileUrl: "https://substack.com/@finishedwriter",
      homepageUrl: "https://finished.example",
      feedUrl: "https://finished.example/feed",
      trigger: "cold_start",
    });
    assert.equal(first.enqueued, true);
    const message = {
      body: queue.sent[0],
      attempts: 1,
      ack() { this.acked = true; },
      retry() { this.retried = true; },
    };
    await processAuthorEnrichQueueBatch([message], env, undefined, async () => {});
    assert.equal(message.acked, true);

    const mock = sharedPublicationMockFetch([
      { name: "Finished Publication", baseUrl: "https://finished.example", ownerName: "Finished Writer", ownerHandle: "finishedwriter" },
      { name: "Replacement Publication", baseUrl: "https://replacement.example", ownerName: "Replacement Writer", ownerHandle: "replacementwriter" },
    ]);
    const manifest = await runColdStartAuthorSelection(env, {
      maxSelections: 2,
      substackMaxCategories: 1,
      substackMaxPagesPerCategory: 1,
      substackMinIntervalMs: 0,
      includeMedium: false,
      includeTraditionalSitemaps: false,
      includeXWorkMind: false,
      includeKagiSmallWeb: false,
      fetchImpl: mock.fetch,
      nowIso: "2026-12-10T00:00:00.000Z",
    });
    const finished = manifest.entries.find((entry) => entry.author_name === "Finished Writer");
    const replacement = manifest.entries.find((entry) => entry.author_name === "Replacement Writer");
    assert.equal(finished.state, "queue_failed");
    assert.equal(finished.queue_reason, "dedup_cooldown");
    assert.equal(replacement.state, "queued");
    assert.equal(manifest.selected_count, 1);
    assert.equal(queue.sent.length, 3);
    assert.equal(queue.sent[1]?.authorName, "Replacement Writer");
  });

  it("does not spend multiple cold-start slots on publications that resolve to the same registered author", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const authorId = await saveColdStartRegistryRecord(bucket, {
      articles: [{
        title: "Existing Work",
        url: "https://one.substack.com/p/existing-work",
        published_at: null,
      }],
      article_count: 1,
      enrichment_status: "completed",
    });
    const mock = sharedPublicationMockFetch([
      { name: "One Publication", baseUrl: "https://one.substack.com" },
      { name: "Two Publication", baseUrl: "https://two.substack.com" },
    ]);
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    const nonRejected = manifest.entries.filter((entry) => entry.state !== "rejected");
    assert.equal(nonRejected.length, 1, "the second publication must not consume another effective author slot");
    assert.equal(nonRejected[0]?.canonical_author_id, authorId);
    const evidenceUrls = new Set((nonRejected[0]?.evidence || []).map((item) => item.url));
    assert.ok(evidenceUrls.has("https://one.substack.com/feed"));
    assert.ok(evidenceUrls.has("https://two.substack.com/feed"));
  });

  it("does not admit an existing registry author whose only work is a podcast guest appearance", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    await saveColdStartRegistryRecord(bucket, {
      articles: [{
        title: "Shared Writer on creativity",
        url: "https://podcasts.apple.com/us/podcast/shared-writer-on-creativity/id123",
        published_at: "2026-12-01T00:00:00.000Z",
        content_kind: "podcast",
        audio_url: "https://audio.example/episode.mp3",
      }],
      article_count: 1,
      enrichment_status: "completed",
    });
    const mock = sharedPublicationMockFetch([
      { name: "One Publication", baseUrl: "https://one.substack.com" },
    ]);
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    const entry = manifest.entries.find((item) => item.author_name === "Shared Writer");
    assert.notEqual(entry.state, "admitted_existing_registry");
    assert.equal(manifest.admitted_existing_count, 0);
    assert.equal(queue.sent.length, 2, "podcast-only evidence must trigger textual-work enrichment instead of admission");
  });

  it("requeues an existing author whose works lack durable source memory", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    await saveColdStartRegistryRecord(bucket, {
      articles: [{
        title: "A real essay",
        url: "https://one.substack.com/p/a-real-essay",
        published_at: "2026-12-01T00:00:00.000Z",
        content_kind: "article",
      }],
      article_count: 1,
      enrichment_status: "completed",
      feed_url: null,
      source_feeds: [],
    });
    const mock = sharedPublicationMockFetch([{ name: "One Publication", baseUrl: "https://one.substack.com" }]);
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    const entry = manifest.entries.find((row) => row.author_name === "Shared Writer");
    assert.equal(entry.state, "queued");
    assert.equal(queue.sent.length, 2);
  });

  it("requeues an admitted-shape existing author when a merged seed carries a new verified feed", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const existingAuthorId = await saveColdStartRegistryRecord(bucket, {
      articles: [{
        title: "A real essay",
        url: "https://existing.example/p/a-real-essay",
        published_at: "2026-12-01T00:00:00.000Z",
        content_kind: "article",
      }],
      article_count: 1,
      enrichment_status: "completed",
      feed_url: "https://existing.example/feed",
      source_feeds: [{ layer: "native_rss", sourceUrl: "https://existing.example/feed", feedUrl: "https://existing.example/feed", rsshubRoute: null }],
    });
    const mock = sharedPublicationMockFetch([{ name: "One Publication", baseUrl: "https://one.substack.com" }]);
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    const entry = manifest.entries.find((row) => row.author_name === "Shared Writer");
    assert.equal(entry.state, "queued");
    assert.equal(entry.canonical_author_id, existingAuthorId);
    assert.equal(queue.sent.length, 2);
    assert.equal(queue.sent[0]?.feedUrl, "https://one.substack.com/feed");
  });

  it("queues new evidence for an incomplete existing registry author instead of skipping it", async () => {
    const bucket = createMemoryR2();
    const queue = createMemoryQueue();
    const authorId = await saveColdStartRegistryRecord(bucket);
    const mock = sharedPublicationMockFetch([
      { name: "One Publication", baseUrl: "https://one.substack.com" },
    ]);
    const manifest = await runColdStartAuthorSelection(
      { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      {
        maxSelections: 10,
        substackMaxCategories: 1,
        substackMaxPagesPerCategory: 1,
        substackMinIntervalMs: 0,
        includeMedium: false,
        includeTraditionalSitemaps: false,
        includeXWorkMind: false,
        includeKagiSmallWeb: false,
        fetchImpl: mock.fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      }
    );
    assert.equal(queue.sent.length, 2);
    assert.equal(queue.sent[0]?.authorId, authorId);
    assert.equal(queue.sent[0]?.forceRefresh, true);
    const entry = manifest.entries.find((item) => item.author_name === "Shared Writer");
    assert.equal(entry?.state, "queued");
    assert.equal(entry?.canonical_author_id, authorId);
  });

  it("uses catalog article source categories to keep curated traditional media out of blog quotas", () => {
    const [reclassified] = reclassifyColdStartCandidateCategories([
      {
        seed_key: "longreads:wired.com:peiyue wu",
        author_name: "Peiyue Wu",
        primary_domain: "wired.com",
        primary_category: "independent_blog",
        discovery_channel: "longreads_editors_picks",
        article_url: "https://www.wired.com/story/example",
        evidence: [],
        input_priority: 1,
      },
    ], [
      {
        seed_key: "catalog:wired.com:peiyue wu",
        author_name: "Peiyue Wu",
        primary_domain: "wired.com",
        evidence: [{ canonical_url: "https://www.wired.com/story/example", source_category: "traditional_media" }],
      },
    ]);
    assert.equal(reclassified.primary_category, "traditional_media");
  });

  it("classifies Substack custom domains by their official leaderboard identity", () => {
    const [reclassified] = reclassifyColdStartCandidateCategories([
      {
        seed_key: "substack:readtpa.com:parker molloy",
        author_name: "Parker Molloy",
        primary_domain: "readtpa.com",
        primary_category: "independent_blog",
        discovery_channel: "substack_leaderboard_paid",
        profile_url: "https://substack.com/@parkermolloy",
        feed_url: "https://www.readtpa.com/feed",
        evidence: [],
        input_priority: 1,
      },
    ]);
    assert.equal(reclassified.primary_category, "substack");
  });

  it("uses the authoritative source directory before catalog provenance when classifying quota categories", () => {
    const [reclassified] = reclassifyColdStartCandidateCategories([
      {
        seed_key: "flipboard:vox.com:allie volpe",
        author_name: "Allie Volpe",
        primary_domain: "vox.com",
        primary_category: "independent_blog",
        discovery_channel: "flipboard_editorial_picks",
        article_url: "https://www.vox.com/example",
        evidence: [],
        input_priority: 1,
      },
    ], [
      {
        seed_key: "catalog:vox.com:allie volpe",
        author_name: "Allie Volpe",
        primary_domain: "vox.com",
        evidence: [{ canonical_url: "https://www.vox.com/example", source_category: "independent_blog" }],
      },
    ], { "vox.com": "traditional_media" });
    assert.equal(reclassified.primary_category, "traditional_media");
  });

  it("does not downgrade explicit traditional editorial recall using author-bibliography provenance", () => {
    const [reclassified] = reclassifyColdStartCandidateCategories([
      {
        seed_key: "flipboard:vox.com:allie volpe",
        author_name: "Allie Volpe",
        primary_domain: "vox.com",
        primary_category: "traditional_media",
        discovery_channel: "flipboard_editorial_picks",
        article_url: "https://www.vox.com/example",
        evidence: [],
        input_priority: 1,
      },
    ], [
      {
        seed_key: "catalog:vox.com:allie volpe",
        author_name: "Allie Volpe",
        primary_domain: "vox.com",
        evidence: [{ canonical_url: "https://www.vox.com/example", source_category: "independent_blog" }],
      },
    ]);
    assert.equal(reclassified.primary_category, "traditional_media");
  });


it("turns active curated author source-directory entries into cold-start candidates", () => {
  const candidate = sourceDirectoryEntryToColdStartCandidate({
    slug: "wait-but-why",
    name: "Wait But Why",
    domain: "waitbutwhy.com",
    feed_url: "https://waitbutwhy.com/feed",
    source_category: "independent_blog",
    default_author: "Tim Urban",
    kind: "author",
    is_active: true,
    is_withdrawn: false,
  }, 8000);
  assert.equal(candidate?.author_name, "Tim Urban");
  assert.equal(candidate?.primary_domain, "waitbutwhy.com");
  assert.equal(candidate?.primary_category, "independent_blog");
  assert.equal(candidate?.feed_url, "https://waitbutwhy.com/feed");
  assert.equal(candidate?.discovery_channel, "curated_source_directory");
});

it("rejects publication-shaped curated source-directory names", () => {
  const candidate = sourceDirectoryEntryToColdStartCandidate({
    slug: "example-media",
    name: "Example Media",
    domain: "example.com",
    feed_url: "https://example.com/feed",
    source_category: "traditional_media",
    default_author: "Six Colors Podcasts",
    kind: "author",
    is_active: true,
    is_withdrawn: false,
  }, 8000);
  assert.equal(candidate, null);
});

});

// ---------------------------------------------------------------------------
// Duplicate-delivery claim-once regression (Alex review): same runId delivered
// concurrently must be claimed exactly once; retry after partial downstream
// must be able to reclaim a failed/stale receipt and finish.
// ---------------------------------------------------------------------------

test("claimColdStartRun: concurrent same-runId deliveries are claimed exactly once", async () => {
  const bucket = createMemoryR2();
  const results = await Promise.all([
    claimColdStartRun(bucket, "run-concurrent", "2026-12-11T00:00:00Z"),
    claimColdStartRun(bucket, "run-concurrent", "2026-12-11T00:00:00Z"),
    claimColdStartRun(bucket, "run-concurrent", "2026-12-11T00:00:00Z"),
  ]);
  const claimed = results.filter((r) => r === "claimed").length;
  assert.equal(claimed, 1, `exactly one claimant must win, got ${claimed}`);
  const losers = results.filter((r) => r === "owned_by_other").length;
  assert.equal(losers, 2);
});

test("claimColdStartRun: fresh running receipt blocks duplicate; failed receipt is reclaimable", async () => {
  const bucket = createMemoryR2();
  const first = await claimColdStartRun(bucket, "run-states", "2026-12-11T00:00:00Z");
  assert.equal(first, "claimed");
  // A second delivery while the first is actively running must not double-process.
  const dup = await claimColdStartRun(bucket, "run-states", "2026-12-11T00:00:00Z");
  assert.equal(dup, "owned_by_other");

  // Simulate the first attempt crashing after partial downstream dispatch: receipt
  // transitions to failed, and the queue retry must be able to reclaim and finish.
  const key = "authors/cold-start/v1/runs/run-states.status.json";
  const obj = await bucket.get(key);
  const status = await obj.json();
  status.state = "failed";
  await bucket.put(key, JSON.stringify(status));
  const retry = await claimColdStartRun(bucket, "run-states", "2026-12-11T00:00:00Z");
  assert.equal(retry, "claimed", "failed receipt must be reclaimable by retry");

  // Completed runs are never reprocessed.
  const obj2 = await bucket.get(key);
  const done = await obj2.json();
  done.state = "completed";
  await bucket.put(key, JSON.stringify(done));
  const afterDone = await claimColdStartRun(bucket, "run-states", "2026-12-11T00:00:00Z");
  assert.equal(afterDone, "already_completed");
});

test("claimColdStartRun: stale running receipt beyond TTL is reclaimable via CAS", async () => {
  const bucket = createMemoryR2();
  const key = "authors/cold-start/v1/runs/run-stale.status.json";
  const staleStarted = new Date(Date.now() - 60 * 60 * 1000).toISOString();
  await bucket.put(key, JSON.stringify({
    schema_version: 1,
    run_id: "run-stale",
    state: "running",
    requested_at: staleStarted,
    started_at: staleStarted,
  }));
  const reclaim = await claimColdStartRun(bucket, "run-stale", "2026-12-11T01:00:00Z");
  assert.equal(reclaim, "claimed", "stale running receipt must be reclaimable");
  const obj = await bucket.get(key);
  const status = await obj.json();
  assert.equal(status.state, "running");
});

test("enqueueAuthorEnrichJob: retry after partial downstream does not duplicate sends", async () => {
  // Partial-dispatch retry regression: a cold-start run that dispatched some downstream
  // enrich jobs then crashed is retried; stable downstream idempotency + dedup cooldown
  // must absorb the redispatch so authors are not double-processed.
  const bucket = createMemoryR2();
  const queue = createMemoryQueue();
  const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };
  const job = {
    domain: "example.com",
    authorName: "Dana Reyes",
    trigger: "cold_start",
  };
  const first = await enqueueAuthorEnrichJob(env, job);
  assert.equal(first.enqueued, true);
  const redispatch = await enqueueAuthorEnrichJob(env, job);
  assert.equal(redispatch.enqueued, false, "redispatch within cooldown must be absorbed");
  assert.equal(redispatch.reason, "dedup_cooldown");
  assert.equal(queue.sent.length, 1, "exactly one downstream message may be sent");
  assert.ok(queue.sent[0].idempotencyKey.startsWith("author-enrich:example.com:"));
});

test("exactly one delivery owns a cold start across retries, crashes and completed runs", async () => {
  for (const size of [1, 2, 7, 32]) {
    for (const initial of ["missing", "queued", "failed", "stale", "running", "completed"]) {
      const runId = "race-" + initial + "-" + size;
      const bucket = createMemoryR2();
      const key = "authors/cold-start/v1/runs/" + runId + ".status.json";
      const requestedAt = new Date().toISOString();
      if (initial !== "missing") {
        await bucket.put(key, JSON.stringify({
          run_id: runId, state: initial === "stale" ? "running" : initial, requested_at: requestedAt,
          started_at: initial === "stale" ? "2000-01-01T00:00:00Z" : requestedAt,
        }));
      }
      const outcomes = await Promise.all(Array.from({ length: size }, () => claimColdStartRun(bucket, runId, requestedAt)));
      const winners = ["completed", "running"].includes(initial) ? 0 : 1;
      assert.equal(outcomes.filter(outcome => outcome === "claimed").length, winners);
      const others = initial === "completed" ? "already_completed" : "owned_by_other";
      assert.equal(outcomes.filter(outcome => outcome === others).length, size - winners);
      assert.equal(await claimColdStartRun(bucket, runId, requestedAt), others);
      assert.equal((await (await bucket.get(key)).json()).state, initial === "completed" ? "completed" : "running");
    }
  }
});

test("candidate order and duplicate receipts preserve the selected writers and independent publications", () => {
  const names = ["Ada Grove", "Sofia Lee", "Kim Bell", "Iris Green", "Max Oliver", "Tom Wood"];
  const candidates = names.map((name, rank) => {
    const domain = "reporting-" + rank + ".example";
    const feed = "https://" + domain + "/feed";
    return {
      seed_key: "writer-" + rank, author_name: name, primary_domain: domain, original_rank: rank + 1,
      primary_category: "traditional_media", discovery_channel: "test", feed_url: feed,
      input_priority: rank + 1, evidence: [{ kind: "author_feed", url: feed }],
    };
  });
  for (const cap of [1, 2, 4, candidates.length]) {
    for (let offset = 0; offset < candidates.length; offset++) {
      const order = [...candidates.slice(offset), ...candidates.slice(0, offset)];
      const selected = selectColdStartCandidates([...order, ...order.toReversed()], {
        traditional_media: cap, independent_blog: 0, substack: 0, medium: 0, x_articles: 0,
      }, cap).selected;
      assert.deepEqual(selected.map(row => row.author_name), names.slice(0, cap));
      assert.deepEqual(selected.map(row => row.feed_url), candidates.slice(0, cap).map(row => row.feed_url));
    }
  }
});

test("shared owner consolidation keeps all distinct publication feeds under input permutations", async () => {
  for (const size of [2, 3, 5]) {
    const group = Array.from({ length: size }, (_, i) =>
      ({ name: "Publication " + i, baseUrl: "https://column" + i + ".substack.com", ownerId: 42 }));
    for (const ordered of [group, group.toReversed()]) {
      const { fetch } = sharedPublicationMockFetch(ordered);
      const result = await fetchSubstackLeaderboardCandidates({
        maxCategories: 1, maxPagesPerCategory: 1, minIntervalMs: 0, fetchImpl: fetch,
        nowIso: "2026-12-10T00:00:00.000Z",
      });
      assert.equal(result.candidates.length, 1);
      assert.equal(result.candidates[0].author_name, "Shared Writer");
      const feeds = result.candidates[0].evidence.filter(row => row.kind === "author_feed");
      assert.deepEqual(feeds.map(row => row.url).sort(), group.map(item => item.baseUrl + "/feed").sort());
    }
  }
});
