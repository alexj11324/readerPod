import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { lookupWikidataAuthorIdentity } from "../author-identity.ts";
import {
  authorRegistryByIdKey,
  authorRegistryPersonalSiteKey,
  computeCompositeAuthorId,
  computeDeterministicAuthorId,
  disambiguateAuthorIdentityWithJev,
  isSharedHostingApexHost,
  lookupAuthorRegistry,
  registryNameCompatibility,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";
import { namesConflict, shouldRejectPublicationAuthorName } from "../authors.ts";

function createMemoryBucket() {
  const data = new Map();
  return {
    data,
    async get(key) {
      if (!data.has(key)) return null;
      const raw = data.get(key);
      return {
        async json() {
          return JSON.parse(raw);
        },
        async text() {
          return raw;
        },
      };
    },
    async put(key, value) {
      data.set(key, typeof value === "string" ? value : String(value));
    },
    async list({ prefix = "" } = {}) {
      const objects = [...data.keys()]
        .filter((k) => k.startsWith(prefix))
        .map((key) => ({ key }));
      return { objects, truncated: false };
    },
  };
}

function makeRecord(overrides) {
  const now = new Date().toISOString();
  return {
    schema_version: 2,
    author_id: "11111111-1111-5111-8111-111111111111",
    domain: "example.org",
    display_name: "Test Author",
    normalized_name: "test author",
    is_personal_site: true,
    avatar_source_url: null,
    avatar_r2_key: null,
    avatar_source: "none",
    avatar_license: null,
    avatar_attribution: null,
    feed_url: null,
    profile_url: null,
    rsshub_route: null,
    bio: null,
    same_as: [],
    articles: [],
    article_count: 0,
    fetched_page_urls: [],
    next_archive_urls: [],
    source: "none",
    enrichment_layer: "native_rss",
    enrichment_status: "ready",
    identity_conflict: false,
    cached_at: now,
    updated_at: now,
    ...overrides,
  };
}

describe("Issue #12 cross-site author identity & disambiguation invariants", () => {
  it("reconciles a moved author across sites via Wikidata QID even with variant display names and 10+ same_as links", async () => {
    const bucket = createMemoryBucket();
    const env = { CONTENT_BUCKET: bucket };
    const oldId = await computeCompositeAuthorId("slatestarcodex.com", "Scott Alexander", true);
    const newId = await computeCompositeAuthorId("astralcodexten.com", "Scott Alexander Siskind", true);
    assert.notEqual(oldId, newId);

    // Put >8 alphabetically-earlier URLs before wikidata.org ("w") to verify strength-first indexing
    const paddedLinks = [
      "https://archive.example/1",
      "https://blogroll.example/2",
      "https://catalog.example/3",
      "https://directory.example/4",
      "https://essays.example/5",
      "https://forum.example/6",
      "https://goodreads.example/7",
      "https://hub.example/8",
      "https://index.example/9",
      "https://slatestarcodex.com/",
      "https://www.wikidata.org/wiki/Q66370958",
    ];

    await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: oldId,
        domain: "slatestarcodex.com",
        display_name: "Scott Alexander",
        normalized_name: "scott alexander",
        same_as: paddedLinks,
        articles: [
          {
            title: "Meditations on Moloch",
            url: "https://slatestarcodex.com/2014/07/30/meditations-on-moloch/",
            published_at: "2014-07-30T00:00:00Z",
            content_kind: "article",
          },
        ],
        article_count: 1,
      })
    );

    // Lookup via lowercase Wikidata QID variant succeeds despite >8 earlier same_as links
    const directHit = await lookupAuthorRegistry(env, {
      authorName: "Scott Alexander Siskind",
      sameAs: ["https://wikidata.org/wiki/q66370958"],
    });
    assert.equal(directHit.hit, true);
    assert.equal(directHit.matchedBy, "same_as");
    assert.equal(directHit.record?.author_id, oldId);

    // Save the moved-site record under a separate composite ID with the same Wikidata QID
    const saved = await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: newId,
        domain: "astralcodexten.com",
        display_name: "Scott Alexander Siskind",
        normalized_name: "scott alexander siskind",
        same_as: ["https://astralcodexten.com/", "https://wikidata.org/wiki/q66370958"],
        articles: [
          {
            title: "Book Review: The Dawn of Everything",
            url: "https://astralcodexten.com/p/book-review-the-dawn-of-everything",
            published_at: "2022-01-15T00:00:00Z",
            content_kind: "article",
          },
        ],
        article_count: 1,
      })
    );

    assert.equal(saved.author_id, oldId, "moved author must converge onto the existing canonical author_id");
    assert.equal(saved.articles.length, 2, "works from both old and new sites must be unioned");

    // Second ID must be tombstoned to alias_of oldId
    const aliasPointer = JSON.parse(bucket.data.get(authorRegistryByIdKey(newId)));
    assert.equal(aliasPointer.alias_of, oldId);

    // Both old and new composite lookups must resolve to the single unified author
    const fromNewSite = await lookupAuthorRegistry(env, {
      domain: "astralcodexten.com",
      authorName: "Scott Alexander Siskind",
    });
    assert.equal(fromNewSite.hit, true);
    assert.equal(fromNewSite.record?.author_id, oldId);
    assert.equal(fromNewSite.record?.articles.length, 2);
  });

  it("disambiguates personal-site namesakes on Wikidata using P856 official websites while staying fail-closed on shared hosts", async () => {
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = new URL(typeof input === "string" ? input : input.url);
        if (url.searchParams.get("action") === "wbsearchentities") {
          return Response.json({ search: [{ id: "Q100" }, { id: "Q200" }] });
        }
        return Response.json({
          entities: {
            Q100: {
              id: "Q100",
              labels: { en: { value: "John Smith" } },
              descriptions: { en: { value: "Software essayist" } },
              claims: {
                P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                P856: [{ mainsnak: { datavalue: { value: "https://johnsmith-essays.example/" } } }],
                P2002: [{ mainsnak: { datavalue: { value: "jsmith_essays" } } }],
              },
            },
            Q200: {
              id: "Q200",
              labels: { en: { value: "John Smith" } },
              descriptions: { en: { value: "Track athlete" } },
              claims: {
                P31: [{ mainsnak: { datavalue: { value: { id: "Q5" } } } }],
                P856: [{ mainsnak: { datavalue: { value: "https://johnsmith-track.example/" } } }],
              },
            },
          },
        });
      };

      const resolved = await lookupWikidataAuthorIdentity("John Smith", {
        domain: "johnsmith-essays.example",
        allowWorkDomainDisambiguation: true,
      });
      assert.ok(resolved);
      assert.equal(resolved.ambiguous, false);
      assert.equal(resolved.qid, "Q100");
      assert.ok(resolved.sameAs.includes("https://www.wikidata.org/wiki/Q100"));

      const onSharedHost = await lookupWikidataAuthorIdentity("John Smith", {
        domain: "medium.com",
        allowWorkDomainDisambiguation: true,
      });
      assert.equal(onSharedHost?.ambiguous, true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("never false-merges same-name writers on shared hosting apex domains or with conflicting profile URLs", async () => {
    for (const sharedHost of ["medium.com", "substack.com", "x.com", "bsky.app"]) {
      assert.equal(isSharedHostingApexHost(sharedHost), true);
      const decision = await disambiguateAuthorIdentityWithJev(
        {
          displayName: "Alex Rivera",
          domain: sharedHost,
          isPersonalSite: false,
          bio: "Machine learning researcher",
          sameAs: [`https://${sharedHost}/@alex-rivera-ml`],
        },
        {
          displayName: "Alex Rivera",
          domain: sharedHost,
          isPersonalSite: false,
          bio: "Food and wine critic",
          sameAs: [`https://${sharedHost}/@alex-rivera-food`],
        },
        {}
      );
      assert.equal(decision.decision, "uncertain_keep_separate", `${sharedHost} namesakes must not auto-merge`);
      assert.equal(decision.identityConflict, true);
    }

    // Bare shared-platform roots and reserved routes must never trigger same_as_overlap
    for (const weakUrl of [
      "https://medium.com",
      "https://substack.com/",
      "https://x.com",
      "https://x.com/share",
      "https://github.com/explore",
    ]) {
      const decision = await disambiguateAuthorIdentityWithJev(
        {
          displayName: "Jordan Lee",
          domain: "alpha.example",
          isPersonalSite: false,
          bio: null,
          sameAs: [weakUrl],
        },
        {
          displayName: "Jordan Lee",
          domain: "beta.example",
          isPersonalSite: false,
          bio: null,
          sameAs: [weakUrl],
        },
        {}
      );
      assert.equal(decision.decision, "uncertain_keep_separate", `${weakUrl} must not merge namesakes`);
    }

    // Same publisher domain with distinct author profile URLs must not short-circuit via same_domain_name
    const samePublisherConflict = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Jordan Lee",
        domain: "journal.example",
        isPersonalSite: false,
        bio: null,
        sameAs: ["https://journal.example/authors/jordan-lee-1"],
      },
      {
        displayName: "Jordan Lee",
        domain: "journal.example",
        isPersonalSite: false,
        bio: null,
        sameAs: ["https://journal.example/authors/jordan-lee-2"],
      },
      {}
    );
    assert.equal(samePublisherConflict.decision, "uncertain_keep_separate");
    assert.equal(samePublisherConflict.identityConflict, true);
  });

  it("refuses cross-id reconciliation when Wikidata QIDs, Substack user IDs, or names conflict", async () => {
    const bucket = createMemoryBucket();
    const env = { CONTENT_BUCKET: bucket };
    const idA = "aaaaaaaa-0000-5000-8000-000000000001";
    const idB = "bbbbbbbb-0000-5000-8000-000000000002";
    const idC = "cccccccc-0000-5000-8000-000000000003";

    await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: idA,
        domain: "alpha.example",
        display_name: "John Smith",
        normalized_name: "john smith",
        same_as: ["https://www.wikidata.org/wiki/Q111111", "https://x.com/shared_outlet_acct"],
      })
    );

    // Different Wikidata QID must NEVER merge into idA even with a shared X handle
    const savedB = await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: idB,
        domain: "beta.example",
        display_name: "John Smith",
        normalized_name: "john smith",
        same_as: ["https://www.wikidata.org/wiki/Q222222", "https://x.com/shared_outlet_acct"],
      })
    );
    assert.equal(savedB.author_id, idB);

    // Different person name must NEVER merge into idA even with a shared X handle
    const savedC = await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: idC,
        domain: "gamma.example",
        display_name: "David Leonhardt",
        normalized_name: "david leonhardt",
        same_as: ["https://x.com/shared_outlet_acct"],
      })
    );
    assert.equal(savedC.author_id, idC);

    // Disjoint Substack numeric user IDs must yield strong_identity_conflict
    const substackConflict = await disambiguateAuthorIdentityWithJev(
      {
        displayName: "Chris Taylor",
        domain: "alpha.substack.com",
        bio: null,
        sameAs: ["https://substack.com/profile/10001"],
      },
      {
        displayName: "Chris Taylor",
        domain: "beta.substack.com",
        bio: null,
        sameAs: ["https://substack.com/profile/20002"],
      },
      {}
    );
    assert.equal(substackConflict.decision, "different_person");
    assert.equal(substackConflict.method, "strong_identity_conflict");
  });

  it("never promotes uncorroborated evidence, Bluesky post URLs, or guessed handles into same_as, and never writes bare site keys on shared hosts", async () => {
    const bucket = createMemoryBucket();
    const env = { CONTENT_BUCKET: bucket };
    const id1 = "dddddddd-0000-5000-8000-000000000001";
    const id2 = "eeeeeeee-0000-5000-8000-000000000002";

    await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: id1,
        domain: "medium.com",
        display_name: "Taylor Brooks",
        normalized_name: "taylor brooks",
        is_personal_site: true, // mis-flagged by caller; must still suppress bare site key!
        cross_platform_evidence: [
          {
            kind: "social_post_link",
            publisher_domain: "other.example",
            claim_source: "https://bsky.app/profile/taylorbrooks.bsky.social/post/3abc",
            corroborated: true,
          },
          {
            kind: "social_bio",
            publisher_domain: "other.example",
            claim_source: "https://bsky.app/profile/uncorroborated.bsky.social",
            corroborated: false,
          },
          {
            kind: "social_bio",
            publisher_domain: "other.example",
            claim_source: "bluesky_guessed_candidate",
            corroborated: true,
          },
        ],
      })
    );

    assert.equal(
      bucket.data.has(authorRegistryPersonalSiteKey("medium.com")),
      false,
      "shared hosting apex domain must never own a bare __site__.json key"
    );
    const stored1 = JSON.parse(bucket.data.get(authorRegistryByIdKey(id1)));
    assert.deepEqual(stored1.same_as, [], "post URLs, uncorroborated edges, and guessed handles must not enter same_as");

    // Second namesake with the same post URL must remain completely separate
    const saved2 = await saveAuthorRegistryRecord(
      env,
      makeRecord({
        author_id: id2,
        domain: "beta.example",
        display_name: "Taylor Brooks",
        normalized_name: "taylor brooks",
        cross_platform_evidence: [
          {
            kind: "social_post_link",
            publisher_domain: "other.example",
            claim_source: "https://bsky.app/profile/taylorbrooks.bsky.social/post/3abc",
            corroborated: true,
          },
        ],
      })
    );
    assert.equal(saved2.author_id, id2);
  });

  it("keeps namesConflict accurate for shared first/last names, accents, and short substrings", () => {
    assert.equal(namesConflict("David Brooks", "David Leonhardt"), true);
    assert.equal(namesConflict("Jane Smith", "Bob Smith"), true);
    assert.equal(namesConflict("Al", "Malcom"), true);
    assert.equal(registryNameCompatibility("Ann", "Hannah"), "conflict");
    assert.equal(namesConflict("José Martí", "Jose Marti"), false);
    assert.equal(namesConflict("Scott Alexander", "Scott Alexander Siskind"), false);
    assert.equal(namesConflict("Matt Yglesias", "Matthew Yglesias"), false);
    assert.equal(shouldRejectPublicationAuthorName("The Editorial Board", "paper.example"), true);
    assert.equal(shouldRejectPublicationAuthorName("Troy Hunt", "troyhunt.com"), false);
  });

  it("ignores bare shared hosting URLs when computing deterministic author IDs", async () => {
    const idWithWeakMedium = await computeDeterministicAuthorId({
      domain: "alpha.example",
      authorName: "Jordan Lee",
      isPersonalSite: false,
      sameAs: ["https://medium.com/"],
    });
    const idOtherWithWeakMedium = await computeDeterministicAuthorId({
      domain: "beta.example",
      authorName: "Jordan Lee",
      isPersonalSite: false,
      sameAs: ["https://medium.com/"],
    });
    assert.notEqual(
      idWithWeakMedium,
      idOtherWithWeakMedium,
      "namesakes across domains must not collide on bare shared hosting URLs"
    );
  });
});
