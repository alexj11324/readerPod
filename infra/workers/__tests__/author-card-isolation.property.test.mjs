import assert from "node:assert/strict";
import test from "node:test";
import { extractArticlesFromHtml, fetchIncrementalArchivePage } from "../authors.ts";

const owner = "Taylor Reed";
const guest = "Taylor Reedson";
const domain = "journal.example";
const url = key => "https://" + domain + "/2026/02/03/field-notes-on-the-lake-" + key;
const page = "https://" + domain + "/by/taylor-reed";
const context = { authorName: owner, authorId: "writer", domain, isPersonalSite: false };
const credits = names => names.map((name, index) =>
  '<a rel="author" href="/by/writer-' + index + '">' + name + "</a>").join(" and ");
function card(tag, id, names, depth = 1) {
  const byline = names.length ? '<div class="byline">By ' + credits(names) + "</div>" : "";
  return "<" + tag + ">" + "<div>".repeat(depth) + '<a href="' + url(id) +
    '"><h2>What ' + owner + " discovered at the lake " + id + "</h2></a>" +
    "</div>".repeat(depth) + byline + "</" + tag + ">";
}
const document = rows => '<html><body><h1>Taylor Reed</h1><main><div class="post-list">' +
  rows.join("") + '</div></main><aside class="duet--layout--rail">' + card("article", "rail", [owner]) + "</aside></body></html>";

for (const tag of ["div", "li", "article"]) {
  test("a " + tag + " byline cannot be borrowed from a neighboring card or headline", () => {
    for (const depth of [0, 1, 3, 4]) {
      for (const position of [0, 1, 2]) {
        const rows = [card(tag, "other", [guest], depth), card(tag, "unsigned", [], depth)];
        const joint = position % 2 ? [owner, guest] : [guest, owner];
        rows.splice(position, 0, card(tag, "joint", joint, depth));
        const result = extractArticlesFromHtml(document(rows), page, domain, "Journal", context);
        assert.deepEqual(result.map(a => a.url).sort(), ["joint", "other", "unsigned"].map(url).sort());
        const mine = result.find(a => a.url === url("joint"));
        assert.equal(mine.author_name, owner);
        assert.deepEqual(mine.byline_authors, joint);
        assert.deepEqual(result.find(a => a.url === url("other")).byline_authors, [guest]);
        assert.deepEqual(result.filter(a => a.author_name === owner).map(a => a.url), [mine.url]);
        assert.equal(result.find(a => a.url === url("unsigned")).byline_authors, undefined);
      }
    }
  });
}

test("named HTML columns retain unsigned and coauthored work but skip explicit guests", async t => {
  let html;
  t.mock.method(globalThis, "fetch", async () => new Response(html, { headers: { "content-type": "text/html" } }));
  for (const tag of ["div", "li", "article"]) {
    const rows = [card(tag, "guest", [guest]), card(tag, "joint", [guest, owner]), card(tag, "unsigned", [])];
    for (const order of [rows, rows.toReversed()]) {
      html = document(order);
      for (const source of [page, "https://" + domain + "/archive"]) {
        const result = await fetchIncrementalArchivePage(source, context);
        const expected = source === page ? ["joint", "unsigned"] : ["joint"];
        assert.deepEqual(result.articles.map(a => a.url).sort(), expected.map(url).sort(), tag + " " + source);
        assert.deepEqual(result.articles.find(a => a.url === url("joint")).byline_authors, [guest, owner]);
      }
    }
  }
});

test("two different same-title pieces retain their own bylines and separate links", () => {
  for (const [first, second] of [[owner, guest], [guest, owner]]) {
    const rows = [first, second].map((name, i) =>
      '<div><a href="' + url(i) + '">What happened this week</a><p class="byline">By ' + name + '</p></div>');
    const result = extractArticlesFromHtml(document(rows), page, domain, "Journal", context);
    assert.deepEqual(result.map(row => row.byline_authors), [[first], [second]]);
    assert.deepEqual(result.filter(row => row.author_name).map(row => row.url), [url(first === owner ? 0 : 1)]);
  }
});

test("personal archives keep unsigned work and reject only explicit guest credits", async t => {
  let html;
  t.mock.method(globalThis, "fetch", async () => new Response(html, { headers: { "content-type": "text/html" } }));
  for (const separator of [", ", " and ", " &amp; ", " | ", "; "]) {
    const rows = [card("article", "guest", [guest]), card("article", "unsigned", []),
      '<article><a href="' + url("joint") + '">Notes from a field trip</a><div class="byline">By ' +
      guest + separator + owner + '</div></article>'];
    for (const order of [rows, rows.toReversed()]) {
      html = document(order);
      const result = await fetchIncrementalArchivePage("https://" + domain + "/essays", { ...context, isPersonalSite: true });
      assert.deepEqual(result.articles.map(a => a.url).sort(), ["joint", "unsigned"].map(url));
      assert.deepEqual(result.articles.find(a => a.url === url("joint")).byline_authors, [guest, owner]);
    }
  }
});
