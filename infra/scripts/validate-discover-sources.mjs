#!/usr/bin/env node
/* Live sustainability validation for the Discover free-public source matrix.
 * Fetches each active entrance and requires machine-readable parseable items; a web page that
 * merely opens is not accepted as a validated source. Exits non-zero when any active source fails.
 */
import { CURATED_DISCOVER_SOURCES, DISCOVER_READER_USER_AGENT, fetchWithoutCleartextRedirects, parseXWorkMindRankingsHtml } from "../workers/discover.ts";
import { readPublicationLinks } from "../workers/publication-index.ts";
import { parseCanonicalFeed } from "../workers/feed-parser.ts";

const args = new Set(process.argv.slice(2));
const jsonOutput = args.has("--json");
const concurrencyArg = process.argv.find((arg) => arg.startsWith("--concurrency="));
const concurrency = Math.max(1, Number.parseInt(concurrencyArg?.split("=")[1] || "8", 10) || 8);
const timeoutMs = 10_000;

async function fetchText(url) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const response = await fetchWithoutCleartextRedirects(url, {
      signal: controller.signal,
      redirect: "follow",
      headers: { "user-agent": DISCOVER_READER_USER_AGENT, accept: "application/rss+xml, application/atom+xml, application/json, text/xml, text/html;q=0.8, */*;q=0.5" },
    });
    const body = await response.text();
    return { response, body };
  } finally {
    clearTimeout(timer);
  }
}

async function validateRssLike(source) {
  const { response, body } = await fetchText(source.feedUrl);
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const feed = parseCanonicalFeed(body, source.feedUrl, { contentType: response.headers.get("content-type") || "", maxEntries: 5 });
  const usable = (feed?.entries || []).filter((entry) => entry.url && entry.title);
  if (usable.length === 0) throw new Error("parsed_zero_usable_items");
  return { item_count: feed?.entries?.length || 0, sample_url: usable[0].url, format: feed?.format || "unparsed" };
}

async function validateHnApi() {
  const { response, body } = await fetchText("https://hacker-news.firebaseio.com/v0/topstories.json");
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const ids = JSON.parse(body);
  if (!Array.isArray(ids) || ids.length === 0) throw new Error("parsed_zero_story_ids");
  const first = await fetchText(`https://hacker-news.firebaseio.com/v0/item/${ids[0]}.json`);
  if (!first.response.ok) throw new Error(`item HTTP ${first.response.status}`);
  const item = JSON.parse(first.body);
  if (!item?.title || !item?.url) throw new Error("parsed_zero_usable_items");
  return { item_count: ids.length, sample_url: item.url, format: "hn_firebase" };
}

async function validateHnAlgolia(source) {
  const { response, body } = await fetchText(source.feedUrl);
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const data = JSON.parse(body);
  const hits = Array.isArray(data?.hits) ? data.hits.filter((hit) => hit?.title && hit?.url) : [];
  if (hits.length === 0) throw new Error("parsed_zero_usable_items");
  return { item_count: hits.length, sample_url: hits[0].url, format: "hn_algolia" };
}

async function validateApplePodcasts(source) {
  const { response, body } = await fetchText(source.feedUrl);
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const data = JSON.parse(body);
  const results = data?.feed?.results || data?.results || [];
  const usable = results.filter((entry) => entry?.url && entry?.name);
  if (usable.length === 0) throw new Error("parsed_zero_usable_items");
  return { item_count: usable.length, sample_url: usable[0].url, format: "apple_podcasts" };
}

async function validateXWorkMind(source) {
  const { response, body } = await fetchText(source.feedUrl);
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const items = parseXWorkMindRankingsHtml(body, source, new Date().toISOString(), 5);
  if (items.length === 0) throw new Error("parsed_zero_usable_items");
  return { item_count: items.length, sample_url: items[0].url, format: "xworkmind_ranking" };
}

async function validateSource(source) {
  const started = Date.now();
  try {
    let detail;
    if (source.adapter === "publication_index") {
      const result = await readPublicationLinks(source, new Date().toISOString(), 2, DISCOVER_READER_USER_AGENT);
      if (!result.links.length) throw new Error(result.failure);
      detail = { item_count: result.links.length, sample_url: result.links[0].url, format: result.provider };
    } else if (source.adapter === "hn_api") detail = await validateHnApi(source);
    else if (source.adapter === "hn_algolia") detail = await validateHnAlgolia(source);
    else if (source.adapter === "apple_podcasts_episodes") detail = await validateApplePodcasts(source);
    else if (source.adapter === "xworkmind_ranking") detail = await validateXWorkMind(source);
    else detail = await validateRssLike(source);
    return { slug: source.slug, ok: true, elapsed_ms: Date.now() - started, ...detail };
  } catch (error) {
    return { slug: source.slug, ok: false, elapsed_ms: Date.now() - started, error: error?.name === "AbortError" ? "timeout" : String(error?.message || error) };
  }
}

const activeSources = CURATED_DISCOVER_SOURCES.filter((source) => source.isActive !== false);
const results = [];
for (let index = 0; index < activeSources.length; index += concurrency) {
  const wave = activeSources.slice(index, index + concurrency);
  results.push(...(await Promise.all(wave.map(validateSource))));
}
const failures = results.filter((result) => !result.ok);
const summary = {
  validated_at: new Date().toISOString(),
  active_sources: activeSources.length,
  passed: results.length - failures.length,
  failed: failures.length,
  total_items_observed: results.reduce((sum, result) => sum + (result.item_count || 0), 0),
  failures,
};
if (jsonOutput) {
  console.log(JSON.stringify({ summary, results }, null, 2));
} else {
  console.log(`validated=${summary.passed}/${summary.active_sources} failed=${summary.failed} items=${summary.total_items_observed}`);
  for (const failure of failures) console.log(`FAIL ${failure.slug}: ${failure.error}`);
}
process.exitCode = failures.length === 0 ? 0 : 1;
