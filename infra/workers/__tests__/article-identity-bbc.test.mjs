import assert from "node:assert/strict";
import { test } from "node:test";
import { canonicalizeUrl, directoryFeedKey, feedEntryIdentity } from "../article-identity.ts";

const uk = "https://www.bbc.co.uk/news/articles/cfixture01";
const global = "https://www.bbc.com/news/articles/cfixture01";
const attribution = "at_medium=RSS&at_campaign=rss";

test("BBC RSS attribution deduplicates only an exact public article spelling", () => {
  assert.equal(canonicalizeUrl(uk + "?" + attribution), uk);
  assert.equal(canonicalizeUrl(global + "?at_campaign=rss&at_medium=RSS"), global);
  assert.notEqual(canonicalizeUrl(uk + "?" + attribution), canonicalizeUrl(global));
  assert.equal(feedEntryIdentity(uk + "?" + attribution), uk + "?" + attribution);
  assert.equal(directoryFeedKey(uk + "?" + attribution), uk + "?" + attribution);
});

test("BBC RSS attribution cannot widen ambiguous addresses or other authorities", () => {
  for (const url of [
    uk + "?" + attribution + "&edition=world",
    uk + "?" + attribution + "&at_campaign=rss",
    uk + "?at_medium=RSS&at_campaign=news",
    uk + "?at_medium=RSS",
    uk.replace("/news/articles/", "/news/preview/") + "?" + attribution,
    uk.replace("www.bbc.co.uk", "www.bbc.co.uk.fixture.invalid") + "?" + attribution,
    uk.replace("https:", "http:") + "?" + attribution,
    uk.replace("https://", "https://fixture@") + "?" + attribution,
  ]) assert.notEqual(new URL(canonicalizeUrl(url)).search, "", url);
});

test("RSS tracking is cosmetic only for exact BBC story links and never for the feed identity", () => {
  for (let i = 0; i < 32; i++) {
    for (const article of [uk, global]) {
      const path = article + i;
      for (const campaign of [attribution, "at_campaign=rss&at_medium=RSS"]) {
        const decorated = path + "?" + campaign;
        assert.equal(canonicalizeUrl(decorated), path);
        assert.equal(canonicalizeUrl(canonicalizeUrl(decorated)), path);
        assert.equal(feedEntryIdentity(decorated), decorated);
        assert.equal(directoryFeedKey(decorated), decorated);
        assert.notEqual(canonicalizeUrl(decorated + "&edition=" + i), path);
      }
    }
  }
});
