import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { canonicalizeUrl, directoryFeedKey, feedEntryIdentity } from "../article-identity.ts";
import { stripHtmlToPlainText } from "../feed-parser.ts";
import { handleDiscoverUserSignalQueue } from "../discover-catalog-sync.ts";
import {
  allocateDiscoverSourceCandidateBudgets,
  applyPublisherDiversityCap,
  buildSectionItems,
  mergeBackendPersonalizedDiscoverFeed,
} from "../discover.ts";

const rotate = (items, offset) => [...items.slice(offset), ...items.slice(0, offset)];
const sum = entries => [...entries].reduce((a, b) => a + b, 0);

test("source ceilings and rotating turns conserve every available candidate slot", () => {
  const ordinary = [0, 2, 10, 35, 36, 500].map((dailyCandidateBudget, i) =>
    ({ slug: "publisher-" + i, dailyCandidateBudget }));
  for (const reserve of [10, 100, 135]) {
    const ranking = { slug: "ranking", adapter: "xworkmind_ranking", dailyCandidateBudget: reserve };
    const reserved = Math.min(100, reserve);
    const limits = [1, 2, 10, 35, 35, 35];
    const total = reserved + sum(limits);
    for (let budget = 0; budget <= total + 1; budget++) {
      const turns = ordinary.map(() => 0);
      for (let round = 0; round < ordinary.length; round++) {
        const allocation = allocateDiscoverSourceCandidateBudgets([...ordinary, ranking], budget, round);
        assert.equal(sum(allocation.values()), Math.min(budget, total));
        assert.equal(allocation.get("ranking"), Math.min(reserved, budget));
        ordinary.forEach(({ slug }, i) => {
          const n = allocation.get(slug);
          assert.ok(Number.isInteger(n) && n >= 0 && n <= limits[i]);
          if (budget >= reserved + ordinary.length) assert.ok(n >= 1);
          if (n > 0) turns[i]++;
        });
      }
      if (budget <= reserved + ordinary.length) {
        assert.deepEqual(turns, ordinary.map(() => Math.max(0, budget - reserved)));
      }
    }
  }
});

test("publisher diversity carries prior counts across pages without reordering accepted cards", () => {
  const domains = ["a", "B", "a", "b", "A", "c", "C", "d"];
  const cards = domains.map((source_domain, id) => ({ source_domain, id }));
  for (let offset = 0; offset < cards.length; offset++) {
    const ranked = rotate(cards, offset);
    for (const cap of [1, 2, 3]) {
      for (const first of [0, 1, 2]) {
        const counts = new Map([["a", first]]);
        const accepted = ranked.filter((card, i) => {
          const name = card.source_domain.toLowerCase();
          const preceding = ranked.slice(0, i).filter(x => x.source_domain.toLowerCase() === name);
          return preceding.length + (name === "a" ? first : 0) < cap;
        });
        for (const limit of [0, 1, 3, cards.length]) {
          assert.deepEqual(applyPublisherDiversityCap(ranked, limit, cap, counts), accepted.slice(0, limit));
          assert.deepEqual([...counts], [["a", first]]);
        }
      }
    }
  }
});

test("hybrid shelves skip dismissed aliases before filling slots and show each work once", () => {
  const urls = Array.from({ length: 6 }, (_, i) => "https://p" + i + ".example.org/read");
  const shelf = (section_key, addresses) => ({
    section_key, cards: addresses.map(canonical_url => ({ canonical_url })), has_more: false,
  });
  const alias = url => url + "/?utm_campaign=mail#paragraph";
  for (let offset = 0; offset < urls.length; offset++) {
    const order = rotate(urls, offset);
    const edge = { sections: [
      shelf("top_picks", [order[0]]),
      shelf("for_you", order.slice(1, 4)),
      shelf("deep_reads", order),
    ] };
    for (let mask = 0; mask < 2 ** urls.length; mask++) {
      const dismissed = urls.filter((_, i) => mask & (1 << i));
      const expected = order.filter(url => !dismissed.includes(url));
      const remote = {
        sections: [
          shelf("for_you", order.map(alias)),
          shelf("because_you_read", order),
        ],
        dismissed_article_urls: dismissed.map(alias),
      };
      for (const limit of [1, 2, 6]) {
        const { sections } = mergeBackendPersonalizedDiscoverFeed(edge, remote, undefined, limit);
        const shown = sections.flatMap(section => section.cards.map(c => canonicalizeUrl(c.canonical_url)));
        assert.deepEqual(shown, expected);
        const personal = sections.find(s => s.section_key === "for_you");
        assert.deepEqual(personal?.cards.map(c => c.canonical_url) ?? [],
          expected.filter(url => url !== order[0]).slice(0, limit).map(alias));
      }
    }
  }
});

test("evergreen stories retain the same share of freshness as Django across ages and input orders", () => {
  const file = new URL("../../../evals/discover-evergreen.json", import.meta.url);
  const { checkpoints, other_ages_days: otherAges } = JSON.parse(readFileSync(file, "utf8"));
  const ages = [...checkpoints.map(row => row.age_days), ...otherAges].sort((a, b) => a - b);
  const nowMs = Date.UTC(2026, 11, 21);
  const options = { nowMs, profile: null, preferredTopics: new Set(), preFiltered: true };
  // Remove interests, quality and artwork from the comparison. The two rankers
  // give freshness different weights, so compare each story with its own day zero.
  const stories = ages.map(days => ({
    id: String(days), canonical_url: "https://essays.example.org/story/" + days,
    source_domain: "essays.example.org", topics: [], quality_weight: 0,
    published_at: new Date(nowMs - days * 86_400_000).toISOString(),
    jev_timeliness_type: "evergreen_deep", reading_time_minutes: 4,
  }));
  for (const section of ["top_picks", "for_you", "topics"]) {
    for (let offset = 0; offset < stories.length; offset++) {
      const ranked = buildSectionItems(section, rotate(stories, offset), options);
      const scores = new Map(ranked.map(row => [Number(row.item.id), row.score]));
      assert.equal(scores.size, ages.length);
      assert.equal(ranked[0].item.id, "0");
      const byAge = ages.map(days => scores.get(days));
      assert.deepEqual(byAge, [...byAge].sort((a, b) => b - a));
      assert.ok(byAge[0] > byAge.at(-1) && byAge.at(-1) > 0);
      assert.equal(byAge.at(-1), byAge.at(-2));
      for (const { age_days, retained } of checkpoints) {
        const share = scores.get(age_days) / scores.get(0);
        // Section scores are published to four decimal places.
        assert.ok(Math.abs(share - retained) < 0.0005, section + " at day " + age_days + " retained " + share);
      }
    }
  }
  // Short-horizon recommendations must still distinguish a three-week-old
  // article from a 45-day-old one, even if both are classified as evergreen.
  const quick = buildSectionItems("five_min_reads", stories, options);
  const quickScores = new Map(quick.map(row => [row.item.id, row.score]));
  assert.ok(quickScores.get("21") > quickScores.get("45"));
});

test("a breaking story loses half its freshness every two days regardless of shelf or input order", () => {
  const nowMs = Date.UTC(2026, 11, 20);
  for (const section of ["top_picks", "for_you"]) {
    const options = { nowMs, profile: null, preferredTopics: new Set(), preFiltered: true };
    const stories = [0, 2, 4, 6, 12].map(days => ({
      canonical_url: "https://news.example.org/" + days, source_domain: "news.example.org",
      quality_weight: 0.8, topics: [], jev_timeliness_type: "breaking_news",
      published_at: new Date(nowMs - days * 86_400_000).toISOString(),
    }));
    for (let offset = 0; offset < stories.length; offset++) {
      const ranked = buildSectionItems(section, rotate(stories, offset), options);
      assert.deepEqual(ranked.map(x => x.item), stories);
      const scores = ranked.map(x => x.score);
      const drop = scores[0] - scores[1];
      assert.ok(drop > 0);
      assert.ok(Math.abs((scores[1] - scores[2]) * 2 - drop) < 0.0003);
      assert.ok(Math.abs((scores[2] - scores[3]) * 4 - drop) < 0.0005);
    }
    const undated = { ...stories[0], published_at: null, discovered_at: stories[0].published_at,
      canonical_url: "https://news.example.org/undated" };
    const [newest, unknown] = buildSectionItems(section, [undated, stories[0]], options);
    assert.equal(newest.item, stories[0]);
    assert.ok(newest.score > unknown.score);
  }
});

test("feed keys preserve source editions and repeated interior slashes through normalization", () => {
  for (const path of ["News", "news", "文章"]) {
    for (const edition of ["global", "local", "中文"]) {
      const urls = [1, 2, 3, 5].map(n => "https://EXAMPLE.org/" + path + "/".repeat(n) + "read");
      for (const key of [directoryFeedKey, feedEntryIdentity, canonicalizeUrl]) {
        const keys = urls.map(url => key(url + "?edition=" + edition));
        assert.equal(new Set(keys).size, urls.length);
        urls.forEach((url, i) => {
          assert.equal(key(keys[i]), keys[i]);
          assert.equal(key(url + "/?edition=" + edition + "#fragment"), keys[i]);
          assert.notEqual(key(url + "?edition=" + edition + "2"), keys[i]);
          assert.notEqual(key(url.replace("/" + path, path === "News" ? "/news" : "/News") + "?edition=" + edition), keys[i]);
          if (key !== canonicalizeUrl) {
            assert.notEqual(key(url + "?source=one"), key(url + "?source=two"));
          }
        });
      }
    }
  }
});

test("mixed feedback batches retry only unconfirmed deliveries and keep each account and event time", async t => {
  const replies = [
    () => Response.json({ accepted: true }, { status: 202 }),
    () => Response.json({ accepted: false }),
    () => Response.json({ accepted: "true" }),
    () => Response.json({}),
    () => new Response("unfinished"),
    () => Response.json({ accepted: true }, { status: 503 }),
    () => { throw new Error("interrupted"); },
  ];
  const sent = [];
  t.mock.method(globalThis, "fetch", async (_, init) => {
    const owner = init.headers["X-ReaderPod-Api-User-Id"];
    const { item_url, signal, timestamp } = JSON.parse(init.body);
    sent.push([owner, item_url, signal, timestamp]);
    return replies[Number(owner.split("-").at(-1))]();
  });
  for (let offset = 0; offset < replies.length; offset++) {
    sent.length = 0;
    const batch = rotate(replies.map((_, i) => ({
      body: { kind: "discover_user_signal", queued_at: "2026-12-20T12:00:00Z",
        timestamp: i % 2 ? "2026-12-19T11:00:00Z" : undefined,
        api_user_id: "reader-" + i, item_url: "https://example.org/" + i,
        signal: ["open", "dismiss", "undo_not_interested"][i % 3] },
      events: [],
      ack() { this.events.push("ack"); },
      retry() { this.events.push("retry"); },
    })), offset);
    await handleDiscoverUserSignalQueue(batch, {
      BACKEND_ORIGIN: "https://backend.example.test", WORKER_SHARED_SECRET: "test-only",
    });
    assert.deepEqual(sent, batch.map(({ body: b }) => [b.api_user_id, b.item_url, b.signal, b.timestamp ?? b.queued_at]));
    for (const { body, events } of batch) {
      assert.deepEqual(events, [body.api_user_id === "reader-0" ? "ack" : "retry"]);
    }
  }
});

test("publisher text decodes one entity layer in plain text and in formatted fragments", () => {
  for (const [entity, value] of [["amp", "&"], ["quot", '"'], ["lt", "<"], ["gt", ">"],
    ["#38", "&"], ["#x26", "&"], ["#128214", "📖"], ["#x4E66", "书"]]) {
    for (const depth of [0, 1, 2, 5]) {
      const input = "&" + "amp;".repeat(depth) + entity + ";";
      const output = depth ? "&" + "amp;".repeat(depth - 1) + entity + ";" : value;
      const title = "Left " + input + "  Right";
      for (const fragment of [title, "<span>" + title + "</span>", "<b>Left</b> " + input + " Right"]) {
        assert.equal(stripHtmlToPlainText(fragment), "Left " + output + " Right");
      }
    }
  }
});
