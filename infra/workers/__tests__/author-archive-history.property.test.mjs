import assert from "node:assert/strict";
import test from "node:test";
import {
  AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION, AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  CANONICAL_CONTENT_KIND_ORDER, MAX_FETCHED_PAGE_URLS, MAX_NEXT_ARCHIVE_URLS,
  mergePaginationLedgers, mergeRegistryArticlePair, normalizeRegistryArticle, parseAuthorContentKindFilter,
} from "../author-registry.ts";
import {
  countEditorialBibliographyWorks, createArticleAppender, shouldRevalidateIncompleteAuthorRecord,
} from "../authors.ts";

const origin = "https://journal.example";
const work = i => ({
  title: "The history of the northern sea " + i,
  url: origin + "/writing/field-reports-from-the-northern-sea-" + i,
  content_kind: "article", published_at: "2024-03-01T10:00:00Z",
});
const page = n => origin + "/archive?page=" + n;
const current = {
  display_name: "Taylor Reed", domain: "journal.example", is_personal_site: true,
  bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
  bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  bibliography_exhausted: true, articles: [], enrichment_status: "completed",
};

test("page replay removes consumed URLs and preserves independent opaque checkpoints or overflow", () => {
  const opaque = ["deepwalk://vox.com/Next%2B%3D", "x-articles://5319410/Case+Sensitive"];
  const overflow = "ledger-overflow://unmerged-archive-continuation";
  for (const history of [0, 1, MAX_FETCHED_PAGE_URLS - 1, MAX_FETCHED_PAGE_URLS, MAX_FETCHED_PAGE_URLS + 9]) {
    const fetched = Array.from({ length: history }, (_, i) => page(i));
    const consumed = page(history);
    for (const remaining of [0, 1, MAX_NEXT_ARCHIVE_URLS - opaque.length, MAX_NEXT_ARCHIVE_URLS, 271]) {
      const pending = Array.from({ length: remaining }, (_, i) => page(i + 1000));
      for (const cursors of [opaque, opaque.toReversed()]) {
        const result = mergePaginationLedgers({
          existingFetched: fetched, incomingFetched: [consumed + "&utm_source=rss", consumed],
          existingNext: [consumed, ...cursors, ...pending], incomingNext: [...pending, ...cursors, ...fetched],
        });
        const expected = [...cursors, ...pending];
        if (expected.length > MAX_NEXT_ARCHIVE_URLS) expected.splice(MAX_NEXT_ARCHIVE_URLS, Infinity, overflow);
        assert.deepEqual(result.nextArchiveUrls, expected);
        assert.deepEqual(result.fetchedPageUrls, [...fetched, consumed].slice(-MAX_FETCHED_PAGE_URLS));
        const replay = mergePaginationLedgers({ existingFetched: result.fetchedPageUrls, existingNext: result.nextArchiveUrls });
        assert.deepEqual(replay, result);
        assert.equal(shouldRevalidateIncompleteAuthorRecord({ ...current, next_archive_urls: result.nextArchiveUrls }), true);
      }
    }
  }
});

test("open evidence overrides stale completion even when the bibliography already looks large", () => {
  const closed = [
    { corroborated: true, recall_exhausted: true }, { disposition: "negative_verified" },
    { disposition: "excluded_non_bibliographic" }, { incomplete_cause: "structurally_unsupported" },
  ];
  for (const status of ["partial", "completed"]) {
    for (const n of [0, 1, 19, 20, 21, 300]) {
      const record = { ...current, enrichment_status: status, articles: Array.from({ length: n }, (_, i) => work(i)) };
      assert.equal(shouldRevalidateIncompleteAuthorRecord({ ...record, cross_platform_evidence: closed }), false);
      for (const flag of [
        { next_archive_urls: [page(2)] }, { next_archive_urls: ["x-articles://123/Next"] },
        { unresolved_direct_article_url: work(2).url }, { bibliography_precision_version: 0 },
      ]) assert.equal(shouldRevalidateIncompleteAuthorRecord({ ...record, ...flag }), true);
      for (const edge of [
        { corroborated: false }, { corroborated: true, recall_exhausted: false },
        { recall_exhausted: true, incomplete_cause: "hydration_incomplete" }, { incomplete_cause: "retryable_failure" },
      ]) {
        for (let i = 0; i <= closed.length; i++) {
          const input = { ...record, cross_platform_evidence: closed.toSpliced(i, 0, edge) };
          assert.equal(shouldRevalidateIncompleteAuthorRecord(input), true);
        }
      }
    }
  }
});

test("archive credits and publication dates survive either input order and repeated delivery", () => {
  const original = work(0);
  const placeholder = { ...original, title: original.url, byline_authors: ["Taylor Reed", "Sam Lee"] };
  for (const bad of [null, "", "invalid", "1970-01-01T00:00:00Z"]) {
    const shallow = { ...placeholder, published_at: bad, author_attribution_precision_version: 1 };
    const verified = { ...original, byline_authors: ["SAM LEE", "Writer Jones"], author_attribution_precision_version: 3 };
    for (const [first, second] of [[shallow, verified], [verified, shallow]]) {
      const merged = mergeRegistryArticlePair(first, second);
      assert.equal(merged.published_at, original.published_at);
      assert.equal(merged.title, original.title);
      assert.equal(merged.author_attribution_precision_version, 3);
      assert.deepEqual(merged.byline_authors.map(x => x.toLowerCase()).sort(), ["sam lee", "taylor reed", "writer jones"]);
      assert.deepEqual(mergeRegistryArticlePair(merged, first), merged);
    }
    assert.equal(mergeRegistryArticlePair(shallow, shallow).published_at, null);
  }
});

test("same-site republications match substantial prefixes across article and newsletter labels", () => {
  const first = work(1);
  for (const size of [0, 1, 39, 40, 41, 150]) {
    const prefix = "A".repeat(size);
    for (const suffix of ["", " longer text"]) {
      const a = { ...first, byline_authors: ["Taylor Reed"], summary: prefix };
      const b = { ...a, url: work(2).url, byline_authors: ["Sofia Li"], content_kind: "newsletter", summary: prefix + suffix };
      const same = size > 0 && (!suffix || size >= 40);
      for (const pair of [[a, b], [b, a]]) {
        const out = createArticleAppender();
        for (const row of [...pair, ...pair]) out.append(row);
        assert.equal(out.articles.length, same ? 1 : 2, JSON.stringify({ size, suffix }));
        if (same) {
          assert.equal(out.articles[0].content_kind, "newsletter");
          assert.deepEqual(out.articles[0].byline_authors.toSorted(), ["Sofia Li", "Taylor Reed"]);
        }
      }
    }
  }
});

test("every public kind round trips and media volume cannot satisfy a textual target", () => {
  for (const kind of [...CANONICAL_CONTENT_KIND_ORDER, "all", "discussion", "qanda"]) {
    for (const label of [kind, kind.toUpperCase(), "  " + kind + " "]) {
      assert.equal(parseAuthorContentKindFilter(label), kind);
    }
    assert.equal(parseAuthorContentKindFilter(kind + "_unknown"), null);
  }
  const url = "https://x.com/writer/status/123456789012345";
  for (const n of [0, 1, 19, 20, 21, 200]) {
    const media = Array.from({ length: n }, (_, i) => ({ ...work(i), content_kind: i % 2 ? "video" : "podcast", kind_authoritative: true }));
    for (const [verified, id] of [[false, null], [true, null], [false, "541211193122"], [true, "541211193122"]]) {
      const x = { ...work("X"), url, x_article_verified: verified, x_article_id: id, content_kind: "x_article" };
      const rows = [...media, x, { ...work("newsletter"), content_kind: "newsletter" }, work("essay")];
      for (const order of [rows, rows.toReversed()]) {
        assert.equal(countEditorialBibliographyWorks(order), 2 + Number(verified && Boolean(id)));
        assert.equal(countEditorialBibliographyWorks(order, 1), 1);
      }
    }
  }
});

test("article metadata normalization is stable across repeated saves and ignores a wrong source host", () => {
  for (const minutes of [null, -1, 0, 0.2, 1.2, 16, 239.9, 241, Number.NaN, Infinity]) {
    for (const title of [work(1).title, work(1).url]) {
      const row = { ...work(1), title, url: work(1).url + "?utm_source=archive", source_domain: "other.example", reading_time_minutes: minutes };
      const saved = normalizeRegistryArticle(row);
      assert.equal(saved.source_domain, "journal.example");
      assert.doesNotMatch(saved.title, /^https?:/);
      assert.equal(saved.url, work(1).url);
      assert.equal(saved.reading_time_minutes, minutes > 0 && Number.isFinite(minutes) ? Math.min(240, Math.max(1, Math.round(minutes))) : null);
      assert.deepEqual(normalizeRegistryArticle(saved), saved);
    }
  }
});
