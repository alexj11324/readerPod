import assert from "node:assert/strict";
import test from "node:test";
import {
  hasConflictingStructuredAuthorEvidence, hasExplicitAuthorAttribution,
  hasMixedStructuredAuthorEvidence, verifyCrossWebCandidatesWithJev,
} from "../author-firecrawl.ts";

const example = { title: "Mapping the changing shores of a mountain lake", url: "https://journal.example/report" };
const labels = ["byline", "meta_author", "jsonld_author"];
const formats = [
  name => ({ author_name: name }),
  ...labels.map(label => name => ({ page_evidence: label + ": " + name })),
  name => ({ page_evidence: "jsonld_author: Jo Lane | " + name }),
  name => ({ summary: "By " + name }),
  name => ({ summary: "Written by " + name + "." }),
  name => ({ summary: "Byline: " + name }),
  name => ({ title: "Interview with " + name }),
  name => ({ title: "Podcast episode 7 with " + name }),
  name => ({ title: "Conversation with " + name }),
  name => ({ summary: "This week's guest is " + name }),
  name => ({ summary: "Featuring " + name + " and Jo Lane" }),
];

for (const [name, other] of [
  ["Jane Smith", "Jane Smithson"], ["Anne Noël", "Anne Noëlle"],
  ["金明", "金明宇"], ["Toni Bell", "Toni Bellé"], ["Ari Vale", "Ari Vale2"],
]) {
  test("author evidence requires the complete name " + name, async () => {
    for (const format of formats) {
      const right = { ...example, ...format(name) };
      const wrong = { ...example, ...format(other) };
      assert.equal(hasExplicitAuthorAttribution(right, name), true, JSON.stringify(right));
      assert.equal(hasExplicitAuthorAttribution(wrong, name), false, JSON.stringify(wrong));
      assert.equal(hasExplicitAuthorAttribution(right, other), false, JSON.stringify(right));
    }
    const conflict = { ...example, page_evidence: "meta_author: Jo Lane\nInterview with " + other };
    assert.equal(hasConflictingStructuredAuthorEvidence(conflict, name), true);
    assert.equal(hasMixedStructuredAuthorEvidence(conflict, name), false);
    assert.equal(hasMixedStructuredAuthorEvidence(conflict, other), true);
    const result = await verifyCrossWebCandidatesWithJev({}, [
      { ...example, author_name: other, url: example.url + "-other" },
      { ...example, page_evidence: "byline: " + other, url: example.url + "-different" },
      { ...example, page_evidence: "meta_author: Jo Lane | " + name },
    ], { authorName: name, primaryDomain: "journal.example" });
    assert.deepEqual(result.accepted.map(article => article.url), [example.url]);
  });
}
