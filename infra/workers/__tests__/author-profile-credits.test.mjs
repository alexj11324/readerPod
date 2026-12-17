import assert from "node:assert/strict";
import { it } from "node:test";
import { extractArticlesFromHtml } from "../authors.ts";

it("keeps authored cards and excludes editorial sections even on sparse profiles", () => {
  const section = (label, slug) => `<section><h2>${label} <!-- -->Ada Writer</h2>
    <div><a href="/essays/${slug}"><h3>Questions about modern philosophy</h3></a></div></section>`;
  const html = `<html><body>${section("Edited by", "edited-work-about-logic")}
    ${section("Written by", "original-work-about-logic")}</body></html>`;
  for (const isPersonalSite of [true, false]) {
    const rows = extractArticlesFromHtml(html, "https://example.org/users/ada-writer",
      "example.org", "Example", { authorName: "Ada Writer", isPersonalSite });
    assert.deepEqual(rows.map(row => row.url), ["https://example.org/essays/original-work-about-logic"]);
  }
});
