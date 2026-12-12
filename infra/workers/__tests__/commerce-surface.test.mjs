// Regression: commerce/publisher-product surfaces excluded structurally — no host rules.
import assert from "node:assert/strict";
import { describe, it } from "node:test";

// Access the internal classifier via the module's enforcement behavior on rows.
// Direct unit probe through re-exported internals is brittle; test the contract through
// URLs shaped exactly like the Nigel Warburton pilot pollution.
describe("commerce/product surface structural classification", () => {
  it("Nigel-shaped product URLs are commerce; article URLs are not", async () => {
    // Dynamic import of the module internals through the public enforcement path is
    // covered in adapter-enforcement integration tests; here we assert the URL grammar
    // contract directly against the exported-for-test helper when present.
    const mod = await import("../authors.ts");
    const classifier = mod.__test_isCommerceOrProductSurface;
    assert.equal(typeof classifier, "function", "classifier exposed for tests");
    // positive: pilot pollution shapes
    assert.equal(classifier("https://www.penguinrandomhouse.com/books/606432/free-speech-by-nigel-warburton/"), true, "catalog numeric id");
    assert.equal(classifier("https://www.johnmurraygroup.co.uk/titles/nigel-warburton/free-speech/9781399403479/"), true, "ISBN terminal");
    assert.equal(classifier("https://bookshop.example.org/isbn/9781399403479"), true, "isbn segment");
    // negative: real bibliographic rows must survive
    assert.equal(classifier("https://aeon.co/essays/without-conversation-philosophy-is-just-dogma"), false);
    assert.equal(classifier("https://www.theguardian.com/commentisfree/2024/jan/05/example-article"), false);
    assert.equal(classifier("https://someblog.com/books-i-loved-in-2024"), false, "topical books post is not a product page");
  });
});
