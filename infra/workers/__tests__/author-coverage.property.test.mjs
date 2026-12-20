import assert from "node:assert/strict";
import { test } from "node:test";
import {
  DEFAULT_AUTHOR_PAGE_SIZE, fetchIncrementalArchivePage, shouldRevalidateIncompleteAuthorRecord,
} from "../authors.ts";
import {
  AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION, AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  MAX_FETCHED_PAGE_URLS, MAX_NEXT_ARCHIVE_URLS, computeAuthorArticleFacets, healAuthorRegistryRecord,
  mergePaginationLedgers,
} from "../author-registry.ts";
import { parseFeedDocument } from "../author-rsshub.ts";

const authorName = "Ada Writer";
const context = { authorName, authorId: "author-test", domain: "journal.example", isPersonalSite: false };
const article = id => `https://journal.example/essays/article-${id}`;
const entry = (id, names) => `<entry><title>Reporting on the state of the oceans ${id}</title>
  <id>${article(id)}</id><link href="${article(id)}"/>
  ${names.map(name => `<author><name>${name}</name></author>`).join("")}</entry>`;
const feed = entries => `<feed xmlns="http://www.w3.org/2005/Atom"><title>Journal</title>
  <author><name>Ada Writer</name></author>${entries.join("")}</feed>`;

test("A target author beyond the preview limit gets the same slots as one at the front", () => {
  const guests = Array.from({ length: 1011 }, (_, i) => entry(i, ["Guest Writer"]));
  const ours = [entry("first", [authorName]), entry("last", ["Other Writer", authorName])];
  for (const index of [0, 999, 1000, guests.length]) {
    const rows = guests.toSpliced(index, 0, ...ours);
    const parsed = parseFeedDocument(feed(rows), "https://journal.example/feed", "application/atom+xml", 2, context);
    assert.deepEqual(parsed.articles.map(a => a.url), [article("first"), article("last")], String(index));
  }
});

test("Column membership admits unsigned work without admitting guest posts or losing coauthors", async t => {
  let xml;
  t.mock.method(globalThis, "fetch", async () =>
    new Response(xml, { headers: { "content-type": "application/atom+xml" } }));
  for (const section of ["authors/ada-writer", "writers/ada-writer", "authors/ada-writer-jr", "news"]) {
    const page = `https://journal.example/${section}/feed?page=4`;
    for (const rank of [0, 1, 4, 10, 12]) {
      const credits = Array.from({ length: 12 }, (_, i) => "Writer " + i);
      credits.splice(rank, 0, authorName);
      const rows = [entry("guest", ["Other Writer"]), entry("unsigned", []), entry("joint", credits)];
      xml = feed(rank % 2 ? rows.reverse() : rows);
      const result = await fetchIncrementalArchivePage(page, context);
      const expected = [article("joint")];
      if (section.endsWith("/ada-writer")) expected.push(article("unsigned"));
      assert.deepEqual(result.articles.map(a => a.url).sort(), expected, page);
      const joint = result.articles.find(a => a.url === article("joint"));
      assert.deepEqual(joint.byline_authors, credits);
      assert.equal(joint.evidence_url, page);
      const unsigned = result.articles.find(a => a.url === article("unsigned"));
      assert.equal(unsigned?.byline_authors, undefined);
    }
  }
});

test("a complete author stops refreshing only after every continuation and attribution check is settled", () => {
  for (const count of [0, 1, 19, 20, 21, 50, 105]) {
    const articles = Array.from({ length: count }, (_, i) => ({
      url: article(i), title: "An illustrated history of ocean navigation, part " + i,
      content_kind: "article", kind_authoritative: true,
    }));
    for (let mask = 0; mask < 64; mask++) {
      const exhausted = Boolean(mask & 1);
      const current = Boolean(mask & 2);
      const hasPhoto = Boolean(mask & 4);
      const hasPending = Boolean(mask & 8);
      const stalePrecision = Boolean(mask & 16);
      const unfinishedSource = Boolean(mask & 32);
      const record = {
        display_name: authorName, domain: context.domain, articles, article_count: articles.length,
        enrichment_status: exhausted ? "completed" : "partial",
        bibliography_exhausted: exhausted,
        bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION - (current ? 0 : 1),
        bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION - (stalePrecision ? 1 : 0),
        avatar_source_url: hasPhoto ? "https://journal.example/ada.jpg" : null,
        next_archive_urls: hasPending ? ["https://journal.example/author/ada?page=2"] : [],
        cross_platform_evidence: [{ corroborated: true, recall_exhausted: !unfinishedSource }],
      };
      const complete = (exhausted && current) || (hasPhoto && count >= DEFAULT_AUTHOR_PAGE_SIZE);
      assert.equal(shouldRevalidateIncompleteAuthorRecord(record),
        stalePrecision || hasPending || unfinishedSource || !complete, "count " + count + " mask " + mask);
    }
  }
});

test("replayed archive checkpoints cannot requeue consumed pages or mark a truncated queue complete", () => {
  const page = i => "https://journal.example/author/ada?page=" + i;
  for (const past of [0, 3, MAX_FETCHED_PAGE_URLS, MAX_FETCHED_PAGE_URLS + 27]) {
    for (const remaining of [0, 1, 9, MAX_NEXT_ARCHIVE_URLS, MAX_NEXT_ARCHIVE_URLS + 5]) {
      const consumed = Array.from({ length: past + 2 }, (_, i) => page(i));
      const outstanding = Array.from({ length: remaining }, (_, i) => page(i + consumed.length));
      const result = mergePaginationLedgers({
        existingFetched: consumed.slice(0, past), incomingFetched: consumed.slice(past),
        existingNext: [...consumed, ...outstanding], incomingNext: [...outstanding].reverse(),
      });
      assert.deepEqual(result.fetchedPageUrls, consumed.slice(-MAX_FETCHED_PAGE_URLS));
      assert.deepEqual(result.nextArchiveUrls.slice(0, MAX_NEXT_ARCHIVE_URLS), outstanding.slice(0, MAX_NEXT_ARCHIVE_URLS));
      const overflow = remaining > MAX_NEXT_ARCHIVE_URLS;
      assert.equal(result.nextArchiveUrls.some(value => value.startsWith("ledger-overflow://")), overflow);
      assert.equal(result.nextArchiveUrls.length === 0, remaining === 0);
      const replay = mergePaginationLedgers({
        existingFetched: result.fetchedPageUrls, existingNext: result.nextArchiveUrls,
        incomingFetched: consumed.slice(past), incomingNext: outstanding,
      });
      assert.deepEqual(replay, result);
    }
  }
});

test("healing a legacy index is idempotent and its filters describe only the distinct surviving works", () => {
  for (const count of [1, 2, 3, 6, 19, 20, 45]) {
    const entries = Array.from({ length: count }, (_, i) => ({
      url: "https://press-" + i % 3 + ".example/essays/navigation-" + i,
      title: "The history of maritime navigation and the stars, part " + i,
      content_kind: ["article", "book", "podcast"][i % 3], kind_authoritative: true,
    }));
    for (const rows of [entries, [...entries].reverse()]) {
      const duplicate = rows.map(item => ({ ...item, url: item.url + "?utm_source=share" }));
      const obsolete = { url: "https://journal.example/privacy", title: "Privacy Policy" };
      const healed = healAuthorRegistryRecord({
        display_name: authorName, domain: context.domain, is_personal_site: true,
        articles: [...rows, obsolete, ...duplicate], article_count: 99_999,
      });
      assert.equal(healed.record.article_count, rows.length);
      assert.equal(healed.record.articles.length, rows.length);
      assert.equal(healAuthorRegistryRecord(healed.record).didHeal, false);
      const facets = computeAuthorArticleFacets(healed.record.articles);
      assert.deepEqual(new Set(facets.contentKinds), new Set(rows.map(row => row.content_kind)));
      assert.deepEqual(facets.sourceDomains, [...new Set(rows.map(row => new URL(row.url).hostname))]);
    }
  }
});
