// Regression: Aeon profile pages group cards under section headings like "Edited by
// Nigel Warburton". Card author evidence must never escape the single-card subtree into
// that section container, and role-negative text must never count as authorship.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { extractArticlesFromHtml } from "../authors.ts";

const AEON_SHAPED_HTML = `<html><body>
<section>
  <h2>Edited by Nigel Warburton</h2>
  <div class="card-grid">
    <article class="card">
      <a href="https://aeon.co/essays/historical-ideas-of-equality-help-us-imagine-another-world">
        <h3>Teresa M Bejan</h3>
      </a>
      <p class="byline">By Teresa M Bejan</p>
      <p>Some standfirst text that is long enough to look like a real card body.</p>
    </article>
    <article class="card">
      <a href="https://aeon.co/essays/why-the-dilettante-is-the-anti-hero-of-our-time">
        <h3>In praise of the dilettante</h3>
      </a>
      <p class="byline">By Alexander Pereira</p>
      <p>Another standfirst text that is long enough to look like a real card body.</p>
    </article>
  </div>
</section>
<section>
  <h2>Authored by Nigel Warburton</h2>
  <article class="card">
    <a href="https://aeon.co/essays/without-conversation-philosophy-is-just-dogma">
      <h3>Talk with me</h3>
    </a>
    <p class="byline">By Nigel Warburton</p>
    <p>Standfirst for the authored essay row, long enough to be a real card body.</p>
  </article>
</section>
</body></html>`;

describe("aeon card author evidence containment", () => {
  it("edited-section rows are rejected; authored rows survive", () => {
    const articles = extractArticlesFromHtml(
      AEON_SHAPED_HTML,
      "https://aeon.co/users/nigel-warburton",
      "aeon.co",
      "Aeon",
      { authorName: "Nigel Warburton" }
    );
    const byUrl = new Map(articles.map((a) => [a.url, a]));
    const edited1 = byUrl.get("https://aeon.co/essays/historical-ideas-of-equality-help-us-imagine-another-world");
    const edited2 = byUrl.get("https://aeon.co/essays/why-the-dilettante-is-the-anti-hero-of-our-time");
    const authored = byUrl.get("https://aeon.co/essays/without-conversation-philosophy-is-just-dogma");
    if (edited1) assert.notEqual(edited1.author_name, "Nigel Warburton", "edited-section card must not gain author evidence");
    if (edited2) assert.notEqual(edited2.author_name, "Nigel Warburton", "other-author card must not gain author evidence");
    assert.equal(authored?.author_name, "Nigel Warburton", "authored row must keep exact evidence");
  });
});
