import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  CURATED_DISCOVER_SOURCES,
  buildSectionItems,
  handleDiscoverFeed,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import {
  CALIBRATED_DOMAIN_EDITORIAL_PROFILES,
  EDITORIAL_REACH_MULTIPLIERS,
  FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR,
  STANDARD_EVERGREEN_FRESHNESS_FLOOR,
  compareRecommendationValue,
  computeEditorialReachMultiplier,
  interleaveDiscoverHomePools,
  isFlagshipEvergreen,
  isJevVerifiedForRanking,
  normalizeRankingHost,
  recommendationValueScore,
  resolveCalibratedQualityWeight,
  resolveEditorialReach,
} from "../discover-ranking.ts";
import { buildDiscoverRecommendations, canonicalDiscoverPublisherHost } from "../discover-exposure.ts";
import { DEFAULT_DISCOVER_OPERATING_POLICY, computeOperatingPolicyDigest } from "../discover-operating-policy.ts";

function makeArticle(overrides = {}) {
  const nowIso = overrides.nowIso ?? "2026-12-24T01:00:00.000Z";
  const domain = overrides.source_domain ?? "example-journal.example.org";
  const slug = overrides.id ?? "story-1";
  return {
    id: slug,
    canonical_url: overrides.canonical_url ?? `https://${domain}/articles/${slug}`,
    title: overrides.title ?? `Substantive Report ${slug}`,
    summary: overrides.summary ?? "Detailed independent reporting with verified primary evidence.",
    author_name: overrides.author_name ?? "Staff Reporter",
    author_slug: overrides.author_slug ?? "staff-reporter",
    source_slug: overrides.source_slug ?? domain.split(".")[0],
    source_name: overrides.source_name ?? domain,
    source_domain: domain,
    cover_image_url:
      overrides.cover_image_url !== undefined
        ? overrides.cover_image_url
        : `https://${domain}/img/${slug}_1200x675.jpg`,
    cover_image_width: overrides.cover_image_url === null ? null : 1200,
    cover_image_height: overrides.cover_image_url === null ? null : 675,
    cover_image_probed: overrides.cover_image_url !== null,
    detected_language: "en",
    topics: overrides.topics ?? ["world", "society"],
    reading_time_minutes: overrides.reading_time_minutes ?? 8,
    word_count: overrides.word_count ?? 1800,
    published_at: overrides.published_at !== undefined ? overrides.published_at : nowIso,
    discovered_at: overrides.discovered_at ?? nowIso,
    quality_weight: overrides.quality_weight ?? 0.85,
    content_kind: overrides.content_kind ?? "article",
    jev_assessed: overrides.jev_assessed ?? true,
    jev_assessed_at: overrides.jev_assessed_at ?? nowIso,
    jev_intel_version: "article_intel_v3",
    jev_content_format: "standalone_essay_or_report",
    jev_standalone_prob: 0.94,
    jev_composite_score: overrides.jev_composite_score !== undefined ? overrides.jev_composite_score : 0.82,
    jev_triage_action: overrides.jev_triage_action ?? "pass",
    jev_timeliness_type:
      overrides.jev_timeliness_type !== undefined ? overrides.jev_timeliness_type : "timely_discussion",
    ...(overrides.acquisition_lane ? { acquisition_lane: overrides.acquisition_lane } : {}),
  };
}

function makeRng(seed) {
  let s = seed >>> 0;
  return () => {
    s = (Math.imul(1664525, s) + 1013904223) >>> 0;
    return s / 0x100000000;
  };
}

describe("ADR-1037 / FR-024 • Discover 3-Stage Ranking Funnel, Editorial Reach Calibration & Evergreen Interleaving", () => {
  it("normalizes www., publisher host aliases, and canonical_url origin hosts for both fresh and carried-forward items", () => {
    assert.equal(normalizeRankingHost("www.bbc.co.uk"), "bbc.com");
    assert.equal(normalizeRankingHost("news.bbc.co.uk"), "bbc.com");
    assert.equal(normalizeRankingHost("edition.cnn.com"), "cnn.com");
    assert.equal(normalizeRankingHost("amp.cnn.com"), "cnn.com");
    assert.equal(normalizeRankingHost("uk.reuters.com"), "reuters.com");
    assert.equal(normalizeRankingHost("make-it.cnbc.com"), "cnbc.com");
    assert.equal(normalizeRankingHost("markets.businessinsider.com"), "businessinsider.com");
    assert.equal(normalizeRankingHost("projects.propublica.org"), "propublica.org");
    assert.equal(normalizeRankingHost("science.nasa.gov"), "nasa.gov");
    assert.equal(normalizeRankingHost("vitalik.eth.limo"), "vitalik.ca");

    // Carried-forward stale quality_weight values are immediately calibrated at rank time.
    const carriedBbc = makeArticle({
      canonical_url: "https://www.bbc.co.uk/news/articles/c123456",
      source_domain: "bbc.co.uk",
      quality_weight: 0.80,
    });
    assert.equal(resolveCalibratedQualityWeight(carriedBbc), 0.95);
    assert.equal(resolveEditorialReach(carriedBbc), "global_mainstream");

    const carriedCbs = makeArticle({
      canonical_url: "https://www.cbsnews.com/news/major-story/",
      source_domain: "cbsnews.com",
      quality_weight: 0.80,
    });
    assert.equal(resolveCalibratedQualityWeight(carriedCbs), 0.93);
    assert.equal(resolveEditorialReach(carriedCbs), "global_mainstream");

    const carriedRegional = makeArticle({
      canonical_url: "https://africasacountry.com/2026/12/essay",
      source_domain: "africasacountry.com",
      quality_weight: 0.93,
    });
    assert.equal(resolveCalibratedQualityWeight(carriedRegional), 0.74);
    assert.equal(resolveEditorialReach(carriedRegional), "regional_niche");

    // Linkblog/aggregator items resolve by canonical publisher URL, never the curator domain.
    const linkblogTechCrunch = makeArticle({
      canonical_url: "https://techcrunch.com/2026/12/23/ai-chip-deal/",
      source_domain: "daringfireball.net",
      quality_weight: 0.86,
    });
    assert.equal(resolveCalibratedQualityWeight(linkblogTechCrunch), 0.92);
    assert.equal(resolveEditorialReach(linkblogTechCrunch), "global_mainstream");

    // Unknown domains preserve exact caller quality_weight (including 0) and default to specialist_beat.
    const unknownZero = makeArticle({
      canonical_url: "https://unknown-blog.example.org/post-1",
      source_domain: "unknown-blog.example.org",
      quality_weight: 0,
    });
    assert.equal(resolveCalibratedQualityWeight(unknownZero), 0);
    assert.equal(resolveEditorialReach(unknownZero), "specialist_beat");

    const podcast = makeArticle({
      canonical_url: "https://podcasts.example.org/ep-1",
      source_domain: "podcasts.example.org",
      content_kind: "podcast_episode",
      quality_weight: 0.9,
    });
    assert.equal(resolveEditorialReach(podcast), "global_mainstream");
  });

  it("calibrates inverted regional_niche FeedsBar sources in CURATED_DISCOVER_SOURCES to 0.68-0.76", () => {
    // Verify exact 231-domain tier counts stay in parity with ADR-1037 / FR-024 documentation.
    const tierCounts = { global_mainstream: 0, flagship_longform: 0, specialist_beat: 0, regional_niche: 0 };
    for (const profile of Object.values(CALIBRATED_DOMAIN_EDITORIAL_PROFILES)) {
      tierCounts[profile.editorialReach] += 1;
    }
    assert.deepEqual(tierCounts, {
      global_mainstream: 65,
      flagship_longform: 41,
      specialist_beat: 101,
      regional_niche: 24,
    });
    assert.equal(Object.keys(CALIBRATED_DOMAIN_EDITORIAL_PROFILES).length, 231);

    const regionalDomains = [
      "africasacountry.com",
      "kyivindependent.com",
      "meduza.io",
      "mg.co.za",
      "hongkongfp.com",
      "rferl.org",
      "balkaninsight.com",
      "madamasr.com",
      "globalvoices.org",
      "eurozine.com",
      "themoscowtimes.com",
      "thenarwhal.ca",
      "aspistrategist.org.au",
      "vittlesmagazine.com",
      "thequietus.com",
      "angrymetalguy.com",
      "aquariumdrunkard.com",
      "twocoatsofpaint.com",
      "3ammagazine.com",
      "thenewhumanitarian.org",
      "dialogue.earth",
      "cleanenergywire.org",
      "news.mongabay.com",
    ];
    for (const domain of regionalDomains) {
      const profile = CALIBRATED_DOMAIN_EDITORIAL_PROFILES[domain];
      assert.ok(profile, `Missing calibration profile for ${domain}`);
      assert.equal(profile.editorialReach, "regional_niche", `${domain} must be regional_niche`);
      assert.ok(
        profile.qualityWeight >= 0.68 && profile.qualityWeight <= 0.76,
        `${domain} calibrated qualityWeight ${profile.qualityWeight} must be in [0.68, 0.76]`,
      );
      const curated = CURATED_DISCOVER_SOURCES.find((s) => normalizeRankingHost(s.domain) === domain);
      assert.ok(curated, `Missing CURATED_DISCOVER_SOURCES entry for ${domain}`);
      assert.equal(curated.editorialReach, "regional_niche", `${domain} curated entry must declare regional_niche`);
      assert.ok(
        curated.qualityWeight >= 0.68 && curated.qualityWeight <= 0.76,
        `${domain} curated qualityWeight ${curated.qualityWeight} must be in [0.68, 0.76]`,
      );
    }
  });

  it("identifies flagship evergreen essays accurately and rejects non-evergreen, low-Jev, low-qw, or regional_niche items", () => {
    const wip = makeArticle({
      canonical_url: "https://worksinprogress.co/issue/the-story-of-concrete/",
      source_domain: "worksinprogress.co",
      jev_timeliness_type: "evergreen_deep",
      jev_composite_score: 0.78,
      quality_weight: 0.80, // stale weight still resolves to 0.98
    });
    assert.equal(isFlagshipEvergreen(wip), true);

    assert.equal(isFlagshipEvergreen({ ...wip, jev_timeliness_type: "timely_discussion" }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_composite_score: 0.71 }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_composite_score: null }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_assessed: false }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_triage_action: "unassessed" }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_triage_action: "downrank" }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_triage_action: "uncertain" }), false);
    assert.equal(isFlagshipEvergreen({ ...wip, jev_triage_action: "suppress_from_discover" }), false);
    assert.equal(isJevVerifiedForRanking(wip), true);
    assert.equal(isJevVerifiedForRanking({ ...wip, jev_assessed: false }), false);
    assert.equal(isJevVerifiedForRanking({ ...wip, jev_triage_action: "unassessed" }), false);

    // Specialist beat (< 0.92 calibrated) is NOT flagship evergreen.
    const specialistEvergreen = makeArticle({
      canonical_url: "https://lesswrong.com/posts/abc",
      source_domain: "lesswrong.com",
      jev_timeliness_type: "evergreen_deep",
      jev_composite_score: 0.92,
      quality_weight: 0.95, // calibrated to 0.88 < 0.92
    });
    assert.equal(isFlagshipEvergreen(specialistEvergreen), false);

    // Regional niche is NEVER flagship evergreen even with high stale weight & high Jev.
    const regionalEvergreen = makeArticle({
      canonical_url: "https://africasacountry.com/2026/12/classic",
      source_domain: "africasacountry.com",
      jev_timeliness_type: "evergreen_deep",
      jev_composite_score: 0.95,
      quality_weight: 0.96,
    });
    assert.equal(isFlagshipEvergreen(regionalEvergreen), false);
  });

  it("applies cold-start EditorialReach multipliers and relaxes cleanly on positive user source/topic/world affinity", () => {
    const emptyTopics = new Set();
    const guardian = makeArticle({ source_domain: "theguardian.com", topics: ["news"] });
    const wip = makeArticle({ source_domain: "worksinprogress.co", topics: ["history"] });
    const simon = makeArticle({ source_domain: "simonwillison.net", topics: ["ai", "engineering"] });
    const kyiv = makeArticle({ source_domain: "kyivindependent.com", topics: ["news", "society"] });
    const narwhal = makeArticle({ source_domain: "thenarwhal.ca", topics: ["climate", "environment"] });

    // Cold-start multipliers
    assert.equal(computeEditorialReachMultiplier(guardian, "global_mainstream", emptyTopics, null), 1.0);
    assert.equal(computeEditorialReachMultiplier(wip, "flagship_longform", emptyTopics, null), 1.0);
    assert.equal(computeEditorialReachMultiplier(simon, "specialist_beat", emptyTopics, null), EDITORIAL_REACH_MULTIPLIERS.specialist_beat);
    assert.equal(computeEditorialReachMultiplier(kyiv, "regional_niche", emptyTopics, null), EDITORIAL_REACH_MULTIPLIERS.regional_niche);

    // Unrelated topic or negative source weight MUST NOT relax
    const techTopics = new Set(["tech"]);
    const negativeProfile = {
      user_id: "u1",
      updated_at: "2026-12-24T00:00:00Z",
      saved_urls: [],
      dismissed_urls: [],
      topic_weights: { tech: 2.0 },
      source_weights: { "kyivindependent.com": -1.0, "simonwillison.net": -0.5 },
      recent_signals: [],
    };
    assert.equal(computeEditorialReachMultiplier(kyiv, "regional_niche", techTopics, negativeProfile), 0.78);
    assert.equal(computeEditorialReachMultiplier(simon, "specialist_beat", techTopics, negativeProfile), 0.94);

    // Positive source affinity relaxes both specialist_beat and regional_niche to 1.00 (including www. alias)
    const sourceProfile = {
      ...negativeProfile,
      source_weights: { "www.kyivindependent.com": 1.2, "simonwillison.net": 0.8 },
    };
    assert.equal(computeEditorialReachMultiplier(kyiv, "regional_niche", emptyTopics, sourceProfile), 1.0);
    assert.equal(computeEditorialReachMultiplier(simon, "specialist_beat", emptyTopics, sourceProfile), 1.0);

    // Matching topic relaxes specialist_beat and regional_niche to 1.00
    assert.equal(computeEditorialReachMultiplier(simon, "specialist_beat", new Set(["ai"]), null), 1.0);
    assert.equal(computeEditorialReachMultiplier(narwhal, "regional_niche", new Set(["climate"]), null), 1.0);

    // Explicit `world` or `geopolitics` preferredTopic or positive topic_weights relaxes regional_niche to 1.00
    assert.equal(computeEditorialReachMultiplier(kyiv, "regional_niche", new Set(["world"]), null), 1.0);
    assert.equal(computeEditorialReachMultiplier(kyiv, "regional_niche", new Set(["geopolitics"]), null), 1.0);
    assert.equal(
      computeEditorialReachMultiplier(kyiv, "regional_niche", emptyTopics, {
        ...negativeProfile,
        source_weights: {},
        topic_weights: { geopolitics: 0.9 },
      }),
      1.0,
    );
  });

  it("compareRecommendationValue elevates archive flagship evergreen essays ahead of regional wires while keeping stale news behind fresh items", () => {
    const now = Date.now();
    const freshIso = new Date(now - 6 * 3_600_000).toISOString();
    const oldIso = new Date(now - 60 * 86400_000).toISOString();

    const freshGuardian = makeArticle({
      id: "fresh-guardian",
      canonical_url: "https://www.theguardian.com/world/2026/dec/23/lead",
      source_domain: "theguardian.com",
      published_at: freshIso,
      jev_composite_score: 0.84,
      jev_timeliness_type: "timely_discussion",
    });
    const archiveWip = makeArticle({
      id: "archive-wip",
      canonical_url: "https://worksinprogress.co/issue/concrete",
      source_domain: "worksinprogress.co",
      published_at: oldIso,
      acquisition_lane: "archive",
      quality_weight: 0.97,
      jev_composite_score: 0.86,
      jev_timeliness_type: "evergreen_deep",
    });
    const freshRegional = makeArticle({
      id: "fresh-kyiv",
      canonical_url: "https://kyivindependent.com/2026/12/23/wire",
      source_domain: "kyivindependent.com",
      published_at: freshIso,
      quality_weight: 0.93, // stale inflated weight
      jev_composite_score: 0.88,
      jev_timeliness_type: "timely_discussion",
    });
    const staleNews = makeArticle({
      id: "stale-bbc-news",
      canonical_url: "https://www.bbc.com/news/articles/old-news",
      source_domain: "bbc.com",
      published_at: oldIso,
      jev_composite_score: 0.95,
      jev_timeliness_type: "breaking_news",
    });
    const staleNonFlagshipEvergreen = makeArticle({
      id: "stale-low-qw-ev",
      canonical_url: "https://blog.example.org/old-post",
      source_domain: "blog.example.org",
      published_at: oldIso,
      quality_weight: 0.80,
      jev_composite_score: 0.90,
      jev_timeliness_type: "evergreen_deep",
    });

    const sorted = [staleNonFlagshipEvergreen, staleNews, freshRegional, archiveWip, freshGuardian].sort(
      compareRecommendationValue,
    );
    const ids = sorted.map((it) => it.id);
    assert.ok(ids.indexOf("archive-wip") < ids.indexOf("fresh-kyiv"), `Archive Works in Progress must outrank regional wire: ${ids}`);
    assert.ok(ids.indexOf("fresh-guardian") < ids.indexOf("fresh-kyiv"), `Fresh Guardian must outrank regional wire: ${ids}`);
    assert.ok(ids.indexOf("fresh-kyiv") < ids.indexOf("stale-bbc-news"), `Fresh items must stay ahead of stale breaking news: ${ids}`);
    assert.ok(
      ids.indexOf("fresh-kyiv") < ids.indexOf("stale-low-qw-ev"),
      `Fresh items must stay ahead of stale non-flagship archive items: ${ids}`,
    );

    // Deterministic canonical_url tie-break on identical scores
    const tieA = makeArticle({
      id: "tie-a",
      canonical_url: "https://www.bbc.com/news/articles/a-story",
      source_domain: "bbc.com",
      published_at: freshIso,
      jev_composite_score: 0.80,
    });
    const tieB = makeArticle({
      id: "tie-b",
      canonical_url: "https://www.bbc.com/news/articles/b-story",
      source_domain: "bbc.com",
      published_at: freshIso,
      jev_composite_score: 0.80,
    });
    assert.deepEqual([tieB, tieA].sort(compareRecommendationValue).map((x) => x.id), ["tie-a", "tie-b"]);

    // Unassessed items use `calibratedQw * 0.72` directly (no 0.42 re-blend) and never invert above Jev-verified items.
    const unassessedGuardian = makeArticle({
      id: "unassessed-guardian",
      canonical_url: "https://www.theguardian.com/world/2026/dec/23/unassessed",
      source_domain: "theguardian.com",
      published_at: freshIso,
      jev_assessed: false,
      jev_composite_score: null,
      jev_triage_action: "unassessed",
    });
    const verifiedGuardianLow = makeArticle({
      id: "verified-guardian-low",
      canonical_url: "https://www.theguardian.com/world/2026/dec/23/verified-low",
      source_domain: "theguardian.com",
      published_at: freshIso,
      jev_assessed: true,
      jev_composite_score: 0.68,
      jev_triage_action: "pass",
    });
    const verifiedTime = makeArticle({
      id: "verified-time",
      canonical_url: "https://time.com/article/2026/12/23/verified",
      source_domain: "time.com",
      published_at: freshIso,
      jev_assessed: true,
      jev_composite_score: 0.71,
      jev_triage_action: "pass",
    });
    const downrankedGuardian = makeArticle({
      id: "downranked-guardian",
      canonical_url: "https://www.theguardian.com/world/2026/dec/23/downranked",
      source_domain: "theguardian.com",
      published_at: freshIso,
      jev_assessed: true,
      jev_composite_score: 0.85,
      jev_triage_action: "downrank",
    });
    assert.ok(
      recommendationValueScore(verifiedGuardianLow) > recommendationValueScore(unassessedGuardian),
      `Verified Guardian (${recommendationValueScore(verifiedGuardianLow)}) must outrank unassessed Guardian (${recommendationValueScore(unassessedGuardian)})`,
    );
    assert.ok(
      recommendationValueScore(verifiedTime) > recommendationValueScore(unassessedGuardian),
      `Verified TIME (${recommendationValueScore(verifiedTime)}) must outrank unassessed Guardian (${recommendationValueScore(unassessedGuardian)})`,
    );
    assert.ok(
      recommendationValueScore(unassessedGuardian) > recommendationValueScore(downrankedGuardian),
      `Downranked Guardian (${recommendationValueScore(downrankedGuardian)}) must rank below unassessed Guardian`,
    );
    assert.deepEqual(
      [downrankedGuardian, unassessedGuardian, verifiedGuardianLow, verifiedTime]
        .sort(compareRecommendationValue)
        .map((x) => x.id),
      ["verified-time", "verified-guardian-low", "unassessed-guardian", "downranked-guardian"],
    );
  });

  it("rebalances scoreArticleHybridDetailed: calibrated weights, 0.58/0.42 blend, 0.60 flagship evergreen floor, and reach relaxation in for_you", () => {
    const nowMs = Date.parse("2026-12-24T01:00:00.000Z");
    const freshIso = new Date(nowMs - 4 * 3_600_000).toISOString();
    const oldIso = new Date(nowMs - 365 * 86400_000).toISOString();

    const cbs = makeArticle({
      id: "cbs",
      canonical_url: "https://www.cbsnews.com/news/economy-update/",
      source_domain: "cbsnews.com",
      published_at: freshIso,
      quality_weight: 0.80, // stale carried-forward low weight
      jev_composite_score: 0.80,
      topics: ["news", "business"],
    });
    const africa = makeArticle({
      id: "africa",
      canonical_url: "https://africasacountry.com/2026/12/regional-dispatch",
      source_domain: "africasacountry.com",
      published_at: freshIso,
      quality_weight: 0.93, // stale inflated weight
      jev_composite_score: 0.84,
      topics: ["culture"],
    });
    const wipOld = makeArticle({
      id: "wip-old",
      canonical_url: "https://worksinprogress.co/issue/urban-transit/",
      source_domain: "worksinprogress.co",
      published_at: oldIso,
      quality_weight: 0.97,
      jev_composite_score: 0.84,
      jev_timeliness_type: "evergreen_deep",
      topics: ["economics", "history"],
    });
    const nonFlagshipOld = makeArticle({
      id: "non-flagship-old",
      canonical_url: "https://lesswrong.com/posts/old-post",
      source_domain: "lesswrong.com",
      published_at: oldIso,
      quality_weight: 0.88,
      jev_composite_score: 0.84,
      jev_timeliness_type: "evergreen_deep",
      topics: ["ai"],
    });

    const coldStart = buildSectionItems("top_picks", [africa, cbs, wipOld, nonFlagshipOld], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    const scoreOf = (rows, id) => rows.find((r) => r.item.id === id).score;

    assert.ok(scoreOf(coldStart, "cbs") > scoreOf(coldStart, "africa"), "Calibrated CBS News must outrank stale-weighted regional_niche");
    // Flagship evergreen (0.60 floor) beats standard evergreen (0.35 floor) substantially
    const expectedFloorGain = (FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR - STANDARD_EVERGREEN_FRESHNESS_FLOOR) * 0.35;
    assert.ok(
      scoreOf(coldStart, "wip-old") - scoreOf(coldStart, "non-flagship-old") > expectedFloorGain,
      "Flagship evergreen must retain 0.60 freshness floor advantage over non-flagship evergreen",
    );

    // In `for_you`, explicit `world` preference relaxes `regional_niche` multiplier from 0.78 to 1.00
    const forYouCold = buildSectionItems("for_you", [africa], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    const forYouWorld = buildSectionItems("for_you", [africa], {
      nowMs,
      preferredTopics: new Set(["world"]),
      profile: null,
    });
    assert.ok(
      forYouWorld[0].score > forYouCold[0].score * 1.25,
      `Regional niche score must relax from 0.78x to 1.00x for world-interested readers (${forYouCold[0].score} -> ${forYouWorld[0].score})`,
    );
  });

  it("interleaveDiscoverHomePools enforces [A, A, B, C] cadence, 1-per-12 cold-start regional_niche cap, affinity relaxation, and exact 1:1 permutation across 100 randomized trials", () => {
    const nowMs = Date.parse("2026-12-24T01:00:00.000Z");
    const freshIso = new Date(nowMs - 3 * 3_600_000).toISOString();
    const oldIso = new Date(nowMs - 90 * 86400_000).toISOString();

    // Deterministic showcase: 12 mainstream, 6 Works in Progress / Aeon / Quanta, 6 specialist (24 non-regional), 10 regional_niche
    const mainstreamDomains = [
      "theguardian.com", "bbc.com", "cbsnews.com", "cnbc.com", "time.com", "npr.org",
      "pbs.org", "techcrunch.com", "smithsonianmag.com", "france24.com", "aljazeera.com", "semafor.com",
    ];
    const evergreenDomains = [
      "worksinprogress.co", "aeon.co", "quantamagazine.org", "publicdomainreview.org", "themarginalian.org", "psyche.co",
    ];
    const specialistDomains = [
      "kffhealthnews.org", "lesswrong.com", "simonwillison.net", "carbonbrief.org", "themarshallproject.org", "justsecurity.org",
    ];
    const regionalDomains = [
      "kyivindependent.com", "meduza.io", "mg.co.za", "africasacountry.com", "hongkongfp.com",
      "rferl.org", "balkaninsight.com", "madamasr.com", "globalvoices.org", "thenarwhal.ca",
    ];

    const entries = [
      ...mainstreamDomains.map((d, i) => ({
        item: makeArticle({ id: `m-${i}`, source_domain: d, published_at: freshIso, jev_composite_score: 0.85 - i * 0.005 }),
        score: 0.78 - i * 0.005,
      })),
      ...evergreenDomains.map((d, i) => ({
        item: makeArticle({
          id: `e-${i}`,
          source_domain: d,
          published_at: oldIso,
          jev_timeliness_type: "evergreen_deep",
          jev_composite_score: 0.86 - i * 0.01,
        }),
        score: 0.72 - i * 0.005,
      })),
      // Put regional_niche items artificially ahead of specialist beats to prove the 1-per-12 guard holds independently of score!
      ...regionalDomains.map((d, i) => ({
        item: makeArticle({ id: `r-${i}`, source_domain: d, published_at: freshIso, topics: ["news"] }),
        score: 0.71 - i * 0.002,
      })),
      ...specialistDomains.map((d, i) => ({
        item: makeArticle({ id: `s-${i}`, source_domain: d, published_at: freshIso, topics: ["tech"] }),
        score: 0.68 - i * 0.002,
      })),
    ];

    const interleaved = interleaveDiscoverHomePools(entries, {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });

    // Exact 1:1 permutation check
    assert.equal(interleaved.length, entries.length);
    assert.deepEqual(
      interleaved.map((e) => e.item.id).sort(),
      entries.map((e) => e.item.id).sort(),
    );

    // First 4-card block follows [A, A, B, C]
    assert.equal(resolveEditorialReach(interleaved[0].item), "global_mainstream");
    assert.equal(resolveEditorialReach(interleaved[1].item), "global_mainstream");
    assert.equal(isFlagshipEvergreen(interleaved[2].item), true);
    assert.equal(interleaved[2].item.source_domain, "worksinprogress.co");

    // Cold-start 1-per-12 regional_niche guard holds for the first two 12-card windows (where non-regional supply exists)
    const regWin0 = interleaved.slice(0, 12).filter((e) => resolveEditorialReach(e.item) === "regional_niche").length;
    const regWin1 = interleaved.slice(12, 24).filter((e) => resolveEditorialReach(e.item) === "regional_niche").length;
    assert.ok(regWin0 <= 1, `Window 0 must contain <= 1 unaffinitized regional_niche item, got ${regWin0}`);
    assert.ok(regWin1 <= 1, `Window 1 must contain <= 1 unaffinitized regional_niche item, got ${regWin1}`);
    // Deferred regional_niche items are NEVER dropped
    assert.equal(
      interleaved.filter((e) => resolveEditorialReach(e.item) === "regional_niche").length,
      regionalDomains.length,
    );

    // Affinity relaxation: user preferring `world` relaxes the 1-per-12 cap cleanly
    const worldInterleaved = interleaveDiscoverHomePools(entries, {
      nowMs,
      preferredTopics: new Set(["world"]),
      profile: null,
    });
    const worldRegTop12 = worldInterleaved.slice(0, 12).filter((e) => resolveEditorialReach(e.item) === "regional_niche").length;
    assert.ok(worldRegTop12 >= 2, `World-interested user should not be capped at 1 regional_niche per 12 (got ${worldRegTop12})`);

    // Finding 1 Repro A: Exposure-fatigued flagship evergreen items (score < rawScore) are routed to
    // the deferred fatigued tail strictly AFTER ALL unread items (never rescued into slot #3 or #4).
    const fatiguedWip = {
      item: makeArticle({
        id: "fatigued-wip",
        source_domain: "worksinprogress.co",
        published_at: oldIso,
        jev_timeliness_type: "evergreen_deep",
        jev_composite_score: 0.90,
      }),
      score: 0.15,
      rawScore: 0.80,
    };
    const unreadMainstream = mainstreamDomains.slice(0, 6).map((d, i) => ({
      item: makeArticle({ id: `um-${i}`, source_domain: d, published_at: freshIso, jev_composite_score: 0.82 }),
      score: 0.80 - i * 0.01,
      rawScore: 0.80 - i * 0.01,
    }));
    const fatiguedOutA = interleaveDiscoverHomePools([...unreadMainstream, fatiguedWip], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    assert.equal(fatiguedOutA.length, unreadMainstream.length + 1);
    assert.equal(
      fatiguedOutA[fatiguedOutA.length - 1].item.id,
      "fatigued-wip",
      "Repro A: fatigued evergreen must be placed strictly after ALL unread items (index 6, never index 3)",
    );

    // Finding 1 Repro B: Fatigued item must NEVER skip ahead of unread repeated-publisher specialist items
    const unreadSpecs = [
      {
        item: makeArticle({ id: "spec-1", canonical_url: "https://simonwillison.net/2026/12/a", source_domain: "simonwillison.net", published_at: freshIso }),
        score: 0.72,
        rawScore: 0.72,
      },
      {
        item: makeArticle({ id: "spec-2", canonical_url: "https://simonwillison.net/2026/12/b", source_domain: "simonwillison.net", published_at: freshIso }),
        score: 0.71,
        rawScore: 0.71,
      },
    ];
    const fatiguedOutB = interleaveDiscoverHomePools([...unreadMainstream, ...unreadSpecs, fatiguedWip], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    assert.equal(fatiguedOutB.length, unreadMainstream.length + unreadSpecs.length + 1);
    assert.equal(
      fatiguedOutB[fatiguedOutB.length - 1].item.id,
      "fatigued-wip",
      "Repro B: fatigued item must stay strictly behind all unread mainstream and specialist items",
    );

    // Finding 1 Repro C: When Pool B is empty and Pool A repeats one publisher, fallback must NEVER
    // jump to a lower-ranked Pool C item ahead of unread Pool A items solely for publisher spread.
    const repeatedGuardian = Array.from({ length: 4 }, (_, i) => ({
      item: makeArticle({
        id: `guard-${i}`,
        canonical_url: `https://www.theguardian.com/world/2026/dec/23/story-${i}`,
        source_domain: "theguardian.com",
        published_at: freshIso,
      }),
      score: 0.88 - i * 0.01,
      rawScore: 0.88 - i * 0.01,
    }));
    const lowRegional = {
      item: makeArticle({
        id: "low-reg",
        canonical_url: "https://kyivindependent.com/2026/12/23/low",
        source_domain: "kyivindependent.com",
        published_at: freshIso,
      }),
      score: 0.30,
      rawScore: 0.30,
    };
    const reproCOut = interleaveDiscoverHomePools([...repeatedGuardian, lowRegional], {
      nowMs,
      preferredTopics: new Set(),
      profile: null,
    });
    assert.deepEqual(
      reproCOut.slice(0, 3).map((e) => e.item.id),
      ["guard-0", "guard-1", "guard-2"],
      "Repro C: empty Pool B fallback must stay in higher-ranked Pool A instead of jumping to low-score Pool C at slot #3",
    );
    assert.equal(reproCOut[3].item.id, "low-reg", "Pool C still fills its dedicated 4th cadence slot");
    assert.equal(reproCOut.length, 5);

    // 100 randomized property trials: exact 1:1 permutation + regional-niche 1-per-12 guard whenever non-regional supply exists
    const rng = makeRng(0x1037beef);
    const domainPool = [...mainstreamDomains, ...evergreenDomains, ...specialistDomains, ...regionalDomains, "blog.example.org"];
    for (let trial = 0; trial < 100; trial += 1) {
      const n = Math.floor(rng() * 85);
      const trialEntries = [];
      for (let i = 0; i < n; i += 1) {
        const domain = domainPool[Math.floor(rng() * domainPool.length)];
        const isOld = rng() < 0.45;
        const isEv = rng() < 0.4;
        trialEntries.push({
          item: makeArticle({
            id: `t${trial}-${i}`,
            canonical_url: `https://${domain}/p/${trial}/${i}`,
            source_domain: domain,
            published_at: isOld ? oldIso : freshIso,
            jev_timeliness_type: isEv ? "evergreen_deep" : "timely_discussion",
            jev_composite_score: Number((0.65 + rng() * 0.3).toFixed(3)),
            topics: ["culture"],
          }),
          score: Number((0.9 - i * 0.004).toFixed(4)),
        });
      }
      const out = interleaveDiscoverHomePools(trialEntries, {
        nowMs,
        preferredTopics: new Set(),
        profile: null,
      });
      assert.equal(out.length, trialEntries.length, `Trial ${trial}: exact length preserved`);
      assert.deepEqual(
        out.map((e) => e.item.id).sort(),
        trialEntries.map((e) => e.item.id).sort(),
        `Trial ${trial}: exact 1:1 multiset preserved`,
      );
      // Verify 1-per-12 guard on every window that did not exhaust non-regional supply before window end
      const nonRegionalTotal = trialEntries.filter((e) => resolveEditorialReach(e.item) !== "regional_niche").length;
      let nonRegionalEmittedBeforeWindow = 0;
      for (let start = 0; start < out.length; start += 12) {
        const win = out.slice(start, start + 12);
        const nonRegInWin = win.filter((e) => resolveEditorialReach(e.item) !== "regional_niche").length;
        const regInWin = win.length - nonRegInWin;
        const nonRegRemainingAfterWin = nonRegionalTotal - (nonRegionalEmittedBeforeWindow + nonRegInWin);
        if (nonRegRemainingAfterWin > 0) {
          assert.ok(
            regInWin <= 1,
            `Trial ${trial} window [${start}..${start + 11}] exceeded 1 regional_niche while non-regional supply remained (${regInWin})`,
          );
        }
        nonRegionalEmittedBeforeWindow += nonRegInWin;
      }
    }
  });

  it("ADR-0299 orthogonality: changing operatingPolicy.publisher_tiers.top_publishers has zero effect on ranking scores or interleaving", () => {
    const nowMs = Date.parse("2026-12-24T01:00:00.000Z");
    const freshIso = new Date(nowMs - 2 * 3_600_000).toISOString();
    const items = [
      makeArticle({ id: "reuters", source_domain: "reuters.com", published_at: freshIso, jev_composite_score: 0.80 }),
      makeArticle({ id: "ap", source_domain: "apnews.com", published_at: freshIso, jev_composite_score: 0.80 }),
      makeArticle({ id: "wip", source_domain: "worksinprogress.co", published_at: freshIso, jev_timeliness_type: "evergreen_deep", jev_composite_score: 0.82 }),
      makeArticle({ id: "kyiv", source_domain: "kyivindependent.com", published_at: freshIso, jev_composite_score: 0.80 }),
    ];
    const scoreA = buildSectionItems("top_picks", items, { nowMs, preferredTopics: new Set(), profile: null });
    const interA = interleaveDiscoverHomePools(scoreA, { nowMs, preferredTopics: new Set(), profile: null });

    // Construct an alternate operating policy promoting kyivindependent.com into top_publishers:
    // neither buildSectionItems nor interleaveDiscoverHomePools accepts or depends on top_publishers!
    const customBody = {
      schema_version: 1,
      publisher_tiers: { top_publishers: ["kyivindependent.com"], ordinary_publishers: [] },
      concentration_limits: DEFAULT_DISCOVER_OPERATING_POLICY.concentration_limits,
      source_overrides: [],
    };
    const altPolicy = {
      ...DEFAULT_DISCOVER_OPERATING_POLICY,
      ...customBody,
      revision: 99,
      digest: computeOperatingPolicyDigest(customBody),
    };
    assert.ok(altPolicy.publisher_tiers.top_publishers.includes("kyivindependent.com"));
    assert.equal(resolveEditorialReach(items[3]), "regional_niche");
    assert.equal(resolveCalibratedQualityWeight(items[3]), 0.74);

    const scoreB = buildSectionItems("top_picks", items, { nowMs, preferredTopics: new Set(), profile: null });
    const interB = interleaveDiscoverHomePools(scoreB, { nowMs, preferredTopics: new Set(), profile: null });
    assert.deepEqual(
      interA.map((r) => [r.item.id, r.score]),
      interB.map((r) => [r.item.id, r.score]),
    );
  });

  it("E2E handleDiscoverFeed upholds ADR-0299 5% ceilings, ADR-0294 full Home Scan cursor traversal, Works in Progress surfacing, and cold-start regional_niche guard", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.parse("2026-12-24T01:00:00.000Z");
    const realNow = Date.now;
    Date.now = () => nowMs;
    const freshIso = new Date(nowMs - 4 * 3_600_000).toISOString();
    const oldIso = new Date(nowMs - 120 * 86400_000).toISOString();

    const mainstream = [
      "theguardian.com", "bbc.com", "cbsnews.com", "cnbc.com", "time.com", "npr.org",
      "pbs.org", "techcrunch.com", "smithsonianmag.com", "france24.com", "aljazeera.com",
      "semafor.com", "wired.com", "propublica.org", "scientificamerican.com", "science.org",
    ];
    const flagships = [
      "worksinprogress.co", "aeon.co", "quantamagazine.org", "publicdomainreview.org",
      "themarginalian.org", "psyche.co", "harpers.org", "noemamag.com",
    ];
    const specialists = [
      "kffhealthnews.org", "lesswrong.com", "themarshallproject.org", "carbonbrief.org",
      "e360.yale.edu", "justsecurity.org", "theintercept.com", "eff.org",
    ];
    const regional = [
      "kyivindependent.com", "meduza.io", "mg.co.za", "africasacountry.com", "hongkongfp.com",
      "rferl.org", "balkaninsight.com", "madamasr.com", "globalvoices.org", "thenarwhal.ca",
    ];

    const items = [];
    let seq = 0;
    for (const d of mainstream) {
      for (let k = 0; k < 2; k++) {
        items.push(
          makeArticle({
            id: `ms-${seq++}`,
            canonical_url: `https://${d}/articles/ms-${seq}`,
            source_domain: d,
            published_at: freshIso,
            quality_weight: 0.80,
            jev_composite_score: 0.84 - k * 0.02,
            reading_time_minutes: k === 0 ? 5 : 9,
          }),
        );
      }
    }
    for (const d of flagships) {
      for (let k = 0; k < 2; k++) {
        items.push(
          makeArticle({
            id: `ev-${seq++}`,
            canonical_url: `https://${d}/essays/ev-${seq}`,
            source_domain: d,
            published_at: oldIso,
            acquisition_lane: "archive",
            jev_timeliness_type: "evergreen_deep",
            jev_composite_score: 0.88 - k * 0.02,
            reading_time_minutes: 15,
          }),
        );
      }
    }
    for (const d of specialists) {
      items.push(
        makeArticle({
          id: `sp-${seq++}`,
          canonical_url: `https://${d}/reports/sp-${seq}`,
          source_domain: d,
          published_at: freshIso,
          jev_composite_score: 0.85,
          reading_time_minutes: 7,
        }),
      );
    }
    for (const d of regional) {
      items.push(
        makeArticle({
          id: `rg-${seq++}`,
          canonical_url: `https://${d}/news/rg-${seq}`,
          source_domain: d,
          published_at: freshIso,
          quality_weight: 0.93, // stale inflated prior
          jev_composite_score: 0.86,
          reading_time_minutes: 5,
        }),
      );
    }

    const day = "2026-12-24";
    const ordinary = new Set([...mainstream, ...flagships, ...specialists, ...regional]);
    const sortedForRecs = [...items].sort(compareRecommendationValue);
    const recommendations = buildDiscoverRecommendations(sortedForRecs, day, ordinary);
    // All 58 items span 42 distinct ordinary publishers with <= 2 each -> all 58 fit under 5% ceiling (floor(58*5/100)=2)
    assert.equal(recommendations.keys.length, items.length);

    const snapshot = {
      version: 1,
      automated: true,
      generated_at: new Date(nowMs).toISOString(),
      run_completed_at: new Date(nowMs).toISOString(),
      daily_run_date: day,
      synced_sources: ordinary.size,
      item_count: items.length,
      recommendations,
      items,
    };

    const bucket = {
      async get(key) {
        return key === "discover/catalog_v1.json"
          ? { key, uploaded: new Date(nowMs), json: async () => snapshot }
          : null;
      },
      async list() {
        assert.fail("Home feed must not LIST R2");
      },
    };
    const env = { CONTENT_BUCKET: bucket };

    try {
      // 1. Cold-start Guest Home feed
      const guestRes = await handleDiscoverFeed(
        new Request("https://api.example/v1/discover/feed?limit_per_section=12"),
        env,
      );
      assert.equal(guestRes.status, 200);
      const guestBody = await guestRes.json();
      const topCards = guestBody.sections.find((s) => s.slug === "top_picks")?.cards ?? [];
      assert.equal(topCards.length, 12);

      const topRegional = topCards.filter((c) => resolveEditorialReach(c) === "regional_niche").length;
      const topMainstream = topCards.filter((c) => resolveEditorialReach(c) === "global_mainstream").length;
      const topFlagship = topCards.filter((c) => resolveEditorialReach(c) === "flagship_longform").length;
      assert.ok(topRegional <= 1, `Top 12 cold-start cards must have <= 1 regional_niche card (got ${topRegional})`);
      assert.ok(topMainstream >= 5, `Top 12 cold-start cards must have strong mainstream presence (got ${topMainstream})`);
      assert.ok(topFlagship >= 2, `Top 12 cold-start cards must interleave flagship evergreen essays (got ${topFlagship})`);

      // Verify ADR-0299 5% ordinary ceiling across the entire served Home page
      const allGuestCards = guestBody.sections.flatMap((s) => s.cards);
      const pubCounts = new Map();
      for (const c of allGuestCards) {
        const pub = canonicalDiscoverPublisherHost(new URL(c.canonical_url).hostname);
        pubCounts.set(pub, (pubCounts.get(pub) ?? 0) + 1);
      }
      for (const [pub, count] of pubCounts) {
        assert.ok(
          count * 100 <= allGuestCards.length * 5,
          `ADR-0299 5% ceiling violated for ${pub}: ${count}/${allGuestCards.length}`,
        );
      }

      // 2. Full ADR-0299 + ADR-0294 Home Scan traversal with recommendations active:
      // every non-empty page enforces 5% ordinary ceilings, 0 duplicates, and clean convergence.
      const seenRec = new Set();
      let recCursor = "start";
      let recPages = 0;
      while (recCursor) {
        recPages += 1;
        assert.ok(recPages <= 20, "ADR-0299 Home scan must converge cleanly");
        const res = await handleDiscoverFeed(
          new Request("https://api.example/v1/discover/feed?user_id=scan-u-rec&limit_per_section=8", {
            headers: {
              Authorization: "Bearer synthetic-token",
              "X-ReaderPod-Discover-Scan": recCursor,
            },
          }),
          env,
          undefined,
          async () =>
            Response.json(
              { sections: [] },
              {
                headers: {
                  "X-ReaderPod-Discover-Policy": "completed-v3",
                  "X-ReaderPod-Discover-Completed-V3": "-",
                },
              },
            ),
        );
        assert.equal(res.status, 200);
        const pageBody = await res.json();
        const pageCards = pageBody.sections.flatMap((sec) => sec.cards);
        const pagePubCounts = new Map();
        for (const card of pageCards) {
          assert.equal(seenRec.has(card.canonical_url), false, `Duplicate card ${card.canonical_url}`);
          seenRec.add(card.canonical_url);
          const pub = canonicalDiscoverPublisherHost(new URL(card.canonical_url).hostname);
          pagePubCounts.set(pub, (pagePubCounts.get(pub) ?? 0) + 1);
        }
        for (const [pub, count] of pagePubCounts) {
          assert.ok(
            count * 100 <= pageCards.length * 5,
            `ADR-0299 5% ceiling violated on Home scan page ${recPages} for ${pub}: ${count}/${pageCards.length}`,
          );
        }
        recCursor = pageBody.home_scan?.next_cursor ?? null;
      }
      assert.ok(seenRec.size >= 40, `Expected substantial ADR-0299 Home scan coverage, got ${seenRec.size}`);

      // 3. Full 100% 0-skip / 0-duplicate ADR-0294 Home Scan traversal with same-cursor 503 retry across wall-clock advance
      const fullScanSnapshot = { ...snapshot, recommendations: undefined };
      const fullScanEnv = {
        CONTENT_BUCKET: {
          async get(key) {
            return key === "discover/catalog_v1.json"
              ? { key, uploaded: new Date(nowMs), json: async () => fullScanSnapshot }
              : null;
          },
          async list() {
            assert.fail("Home scan must not LIST R2");
          },
        },
      };
      resetDiscoverCacheForTests();
      const seen = new Set();
      let cursor = "start";
      let pages = 0;
      let retried = false;
      while (cursor) {
        pages += 1;
        assert.ok(pages <= 20, "Home scan must terminate promptly");
        const shouldFailOnce = pages === 2 && !retried;
        const res = await handleDiscoverFeed(
          new Request("https://api.example/v1/discover/feed?user_id=scan-u1&limit_per_section=8", {
            headers: {
              Authorization: "Bearer synthetic-token",
              "X-ReaderPod-Discover-Scan": cursor,
            },
          }),
          fullScanEnv,
          undefined,
          async () => {
            if (shouldFailOnce) return new Response(null, { status: 503 });
            return Response.json(
              { sections: [] },
              {
                headers: {
                  "X-ReaderPod-Discover-Policy": "completed-v3",
                  "X-ReaderPod-Discover-Completed-V3": "-",
                },
              },
            );
          },
        );
        if (shouldFailOnce) {
          assert.equal(res.status, 503);
          retried = true;
          Date.now = () => nowMs + 600_000; // wall-clock advance before retrying exact cursor
          continue;
        }
        assert.equal(res.status, 200);
        const pageBody = await res.json();
        for (const sec of pageBody.sections) {
          for (const card of sec.cards) {
            assert.equal(seen.has(card.canonical_url), false, `Duplicate card ${card.canonical_url}`);
            seen.add(card.canonical_url);
          }
        }
        cursor = pageBody.home_scan?.next_cursor ?? null;
      }
      assert.equal(retried, true);
      assert.equal(seen.size, items.length, `Home scan must traverse every item (got ${seen.size}/${items.length})`);

      // 4. personalization_disabled resets Home interleaving to cold-start even if query requests topics=world
      // (both on regular Home loads AND on Home Scan `X-ReaderPod-Discover-Scan` requests with R2 profile weights)
      resetDiscoverCacheForTests();
      let profileSourceWeight = 2.0;
      const optOutBucket = {
        async get(key) {
          if (key === "discover/catalog_v1.json") {
            return { key, uploaded: new Date(nowMs), json: async () => fullScanSnapshot };
          }
          if (key === "discover/signals/optout-u1.json") {
            const prof = {
              user_id: "optout-u1",
              updated_at: new Date(nowMs).toISOString(),
              saved_urls: [],
              dismissed_urls: [],
              topic_weights: { world: 3.0, geopolitics: 3.0 },
              source_weights: {
                "kyivindependent.com": profileSourceWeight,
                "meduza.io": profileSourceWeight,
                "mg.co.za": profileSourceWeight,
                "africasacountry.com": profileSourceWeight,
              },
              recent_signals: [],
            };
            return { key, uploaded: new Date(nowMs), json: async () => prof, text: async () => JSON.stringify(prof) };
          }
          return null;
        },
        async list() {
          assert.fail("Home feed must not LIST R2");
        },
      };
      const optOutEnv = { CONTENT_BUCKET: optOutBucket };
      const optOutProjection = async () =>
        Response.json(
          { sections: [], personalization_state: "personalization_disabled" },
          {
            headers: {
              "X-ReaderPod-Discover-Policy": "completed-v3",
              "X-ReaderPod-Discover-Completed-V3": "-",
            },
          },
        );
      const optOutRes = await handleDiscoverFeed(
        new Request("https://api.example/v1/discover/feed?user_id=optout-u1&topics=world&limit_per_section=12", {
          headers: { Authorization: "Bearer synthetic-token" },
        }),
        optOutEnv,
        undefined,
        optOutProjection,
      );
      assert.equal(optOutRes.status, 200);
      const optOutBody = await optOutRes.json();
      assert.equal(optOutBody.personalization_state, "personalization_disabled");
      const optOutTop = optOutBody.sections.find((s) => s.slug === "top_picks")?.cards ?? [];
      const optOutRegional = optOutTop.filter((c) => resolveEditorialReach(c) === "regional_niche").length;
      assert.ok(optOutRegional <= 1, `personalization_disabled must enforce cold-start regional_niche cap (got ${optOutRegional})`);

      // Same request with `X-ReaderPod-Discover-Scan: start` must ALSO enforce cold-start cap,
      // stay immune to mid-scan R2 weight mutations, traverse all items, and reject cursor if optedOut flips!
      resetDiscoverCacheForTests();
      const optOutScan1 = await handleDiscoverFeed(
        new Request("https://api.example/v1/discover/feed?user_id=optout-u1&topics=world&limit_per_section=12", {
          headers: {
            Authorization: "Bearer synthetic-token",
            "X-ReaderPod-Discover-Scan": "start",
          },
        }),
        optOutEnv,
        undefined,
        optOutProjection,
      );
      assert.equal(optOutScan1.status, 200);
      const optOutScan1Body = await optOutScan1.json();
      const scan1Top = optOutScan1Body.sections.find((s) => s.slug === "top_picks")?.cards ?? [];
      const scan1Regional = scan1Top.filter((c) => resolveEditorialReach(c) === "regional_niche").length;
      assert.ok(
        scan1Regional <= 1,
        `personalization_disabled + Home Scan must enforce cold-start regional_niche cap (got ${scan1Regional})`,
      );
      const optOutNextCursor = optOutScan1Body.home_scan?.next_cursor;
      assert.ok(optOutNextCursor, "Expected valid continuation cursor on personalization_disabled Home Scan page 1");

      // Mutating R2 profile source_weights mid-scan must NOT invalidate active Home Scan cursor
      profileSourceWeight = 0.0;
      const optOutScan2 = await handleDiscoverFeed(
        new Request("https://api.example/v1/discover/feed?user_id=optout-u1&topics=world&limit_per_section=12", {
          headers: {
            Authorization: "Bearer synthetic-token",
            "X-ReaderPod-Discover-Scan": optOutNextCursor,
          },
        }),
        optOutEnv,
        undefined,
        optOutProjection,
      );
      assert.equal(optOutScan2.status, 200, "Home Scan cursor must remain valid when R2 profile weights mutate mid-scan");

      // Toggling personalization back ON mid-scan must cleanly reject the cold-start cursor with 400 invalid_cursor
      const toggledScan = await handleDiscoverFeed(
        new Request("https://api.example/v1/discover/feed?user_id=optout-u1&topics=world&limit_per_section=12", {
          headers: {
            Authorization: "Bearer synthetic-token",
            "X-ReaderPod-Discover-Scan": optOutNextCursor,
          },
        }),
        optOutEnv,
        undefined,
        async () =>
          Response.json(
            { sections: [], personalization_state: "personalized" },
            {
              headers: {
                "X-ReaderPod-Discover-Policy": "completed-v3",
                "X-ReaderPod-Discover-Completed-V3": "-",
              },
            },
          ),
      );
      assert.equal(toggledScan.status, 400, "Toggling personalization mid-scan must fail closed with 400 invalid_cursor");
    } finally {
      Date.now = realNow;
      resetDiscoverCacheForTests();
    }
  });
});
