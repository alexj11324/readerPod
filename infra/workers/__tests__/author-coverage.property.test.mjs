import assert from "node:assert/strict";
import { test } from "node:test";
import { fetchIncrementalArchivePage } from "../authors.ts";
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
