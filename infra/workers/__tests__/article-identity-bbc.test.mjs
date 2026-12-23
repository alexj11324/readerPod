import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { canonicalizeUrl, directoryFeedKey, feedEntryIdentity } from "../article-identity.ts";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");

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

test("BBC RSS attribution covers weather, sport, and resource article paths without collapsing hostnames", () => {
  const paths = [
    "https://www.bbc.co.uk/weather/articles/cweather01",
    "https://www.bbc.co.uk/sport/football/articles/csport01",
    "https://www.bbc.com/sport/articles/csport02",
    "https://www.bbc.co.uk/news/resources/idt-1234",
  ];
  for (const base of paths) {
    assert.equal(canonicalizeUrl(base + "?" + attribution), base);
  }
  assert.notEqual(
    canonicalizeUrl("https://www.bbc.co.uk/weather/articles/cweather01?" + attribution),
    canonicalizeUrl("https://www.bbc.com/weather/articles/cweather01?" + attribution),
  );
  // Non-article promo paths remain untouched
  assert.notEqual(
    new URL(canonicalizeUrl("https://www.bbc.co.uk/iplayer/episode/m00123?" + attribution)).search,
    "",
  );
});

test("canonicalizeUrl strips DW maca, social tracking params, and share/gift tokens while preserving real query params", () => {
  assert.equal(
    canonicalizeUrl("https://www.dw.com/en/europe-energy-grid/a-71234567?maca=en-rss-en-all-1573-rdf"),
    "https://www.dw.com/en/europe-energy-grid/a-71234567",
  );
  assert.equal(
    canonicalizeUrl(
      "https://www.nytimes.com/2026/12/23/technology/chip-supply.html?smid=url-share&unlocked_article_code=1.ABC.xyz",
    ),
    "https://www.nytimes.com/2026/12/23/technology/chip-supply.html",
  );
  assert.equal(
    canonicalizeUrl(
      "https://www.bloomberg.com/news/articles/2026-12-23/markets-outlook?accessToken=secret-gift-token&ocid=social",
    ),
    "https://www.bloomberg.com/news/articles/2026-12-23/markets-outlook",
  );
  assert.equal(
    canonicalizeUrl(
      "https://www.reuters.com/world/europe/trade-deal-2026-12-23/?taid=99&link_source=ta_bluesky&pk_campaign=rss&pk_kwd=news&view_token=v1&gift_code=g1",
    ),
    "https://www.reuters.com/world/europe/trade-deal-2026-12-23",
  );
  // Non-tracking edition parameter stays intact
  assert.equal(
    canonicalizeUrl("https://www.dw.com/en/story/a-123?maca=en-rss&edition=intl"),
    "https://www.dw.com/en/story/a-123?edition=intl",
  );
});

test("gift-token and attribution tracking params stay synced between TS article-identity.ts and Python security.py", () => {
  const pySrc = fs.readFileSync(
    path.join(REPO_ROOT, "backend/apps/extraction/security.py"),
    "utf8",
  );
  const block = /TRACKING_PARAMS\s*=\s*\{([\s\S]*?)\}/.exec(pySrc);
  assert.ok(block, "Could not locate TRACKING_PARAMS in backend/apps/extraction/security.py");
  const pyParams = new Set([...block[1].matchAll(/"([^"]+)"/g)].map((m) => m[1]));
  for (const required of [
    "maca",
    "smid",
    "ocid",
    "taid",
    "link_source",
    "pk_campaign",
    "pk_kwd",
    "unlocked_article_code",
    "accesstoken",
    "view_token",
    "gift_code",
  ]) {
    assert.ok(pyParams.has(required), `Missing ${required} in Python security.py TRACKING_PARAMS`);
  }
});
