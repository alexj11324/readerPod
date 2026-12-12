import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { extractArticlesFromHtml } from "../authors.ts";

const card = (href, title, author) =>
  `<a href="${href}"><div class="group/card"><p class="font-bold">${title}</p><p>Standfirst text for this article</p><p>${author}</p></div></a>`;

const extract = (html) =>
  extractArticlesFromHtml(html, "https://publisher.example/users/nigel-warburton", "publisher.example", "publisher.example", {
    isPersonalSite: false,
    authorName: "Nigel Warburton",
  });

describe("archive card role-aware author evidence", () => {
  it("keeps written-by author sections and rejects edited-by sections", () => {
    const html = `<html><body><main><h1>Nigel Warburton</h1>
      <section><h2>Written by Nigel Warburton</h2><div class="grid">
        ${card("/essays/correct-one", "Correct Philosophy Title", "Nigel Warburton")}
        ${card("/essays/correct-two", "Another Philosophy Title", "Nigel Warburton")}
      </div></section>
      <section><h2>Edited by Nigel Warburton</h2><div class="grid">
        ${card("/essays/edited-one", "Edited Mental Health Title", "Alexander Pereira")}
        ${card("/essays/edited-two", "Edited Equality Title", "Teresa M Bejan")}
      </div></section>
    </main></body></html>`;
    const rows = extract(html);
    const byPath = new Map(rows.map((row) => [new URL(row.url).pathname, row.author_name]));
    assert.equal(byPath.get("/essays/correct-one"), "Nigel Warburton");
    assert.equal(byPath.get("/essays/correct-two"), "Nigel Warburton");
    assert.equal(byPath.get("/essays/edited-one"), undefined);
    assert.equal(byPath.get("/essays/edited-two"), undefined);
  });

  it("treats compact written-and-read-by as authorship but read-by alone as non-author evidence", () => {
    const html = `<html><body><main>
      <section><h2>Written and read by Nigel Warburton</h2><div>
        ${card("/essays/narrated-author", "Narrated Author Title", "Nigel Warburton")}
      </div></section>
      <section><h2>Read by Nigel Warburton</h2><div>
        ${card("/essays/narrated-only", "Narrated Only Title", "Other Writer")}
      </div></section>
    </main></body></html>`;
    const rows = extract(html);
    const byPath = new Map(rows.map((row) => [new URL(row.url).pathname, row.author_name]));
    assert.equal(byPath.get("/essays/narrated-author"), "Nigel Warburton");
    assert.equal(byPath.get("/essays/narrated-only"), undefined);
  });

  it("does not count target names hidden only in script or JSON-LD metadata", () => {
    const html = `<html><head><script type="application/ld+json">${JSON.stringify({ author: { name: "Nigel Warburton" } })}</script></head><body><main>
      <div>${card("/essays/no-visible-byline", "Visible Byline Missing", "Another Author")}
      ${card("/essays/other-no-byline", "Other Visible Title", "Third Author")}</div>
    </main></body></html>`;
    const rows = extract(html);
    assert.ok(rows.length >= 1);
    assert.equal(rows.every((row) => row.author_name !== "Nigel Warburton"), true);
  });
});
