import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  DEFAULT_PAYWALL_ALLOWLIST_DOMAINS,
  KNOWN_PAYWALLED_DOMAINS,
} from "../extract.ts";
import {
  BLOCKED_RSSHUB_NAMESPACES,
  RSSHUB_NAMESPACE_ORIGIN_MAP,
  RSSHUB_RAW_R2_CACHE_PREFIX,
} from "../rsshub-route.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WORKERS_DIR = path.resolve(__dirname, "..");
const REPO_ROOT = path.resolve(__dirname, "../../..");

function readText(relPath) {
  return fs.readFileSync(path.join(REPO_ROOT, relPath), "utf8");
}

function extractPythonStringSet(source, constantName) {
  const re = new RegExp(`${constantName}[^=]*=\\s*frozenset\\(\\s*\\{([\\s\\S]*?)\\}\\s*\\)`);
  const match = re.exec(source);
  assert.ok(match, `Could not locate ${constantName} in Python policy`);
  const items = [];
  const strRe = /"([^"]+)"/g;
  let m;
  while ((m = strRe.exec(match[1])) !== null) {
    items.push(m[1]);
  }
  return items.sort();
}

function extractSwiftStringSet(source, constantName) {
  const re = new RegExp(`${constantName}[^=]*=\\s*\\[([\\s\\S]*?)\\]`);
  const match = re.exec(source);
  assert.ok(match, `Could not locate ${constantName} in Swift source`);
  const items = [];
  const strRe = /"([^"]+)"/g;
  let m;
  while ((m = strRe.exec(match[1])) !== null) {
    items.push(m[1]);
  }
  return items.sort();
}

function extractStringDict(source, constantName, openDelim, closeDelim) {
  const re = new RegExp(`${constantName}[^=]*=\\s*\\${openDelim}([\\s\\S]*?)\\${closeDelim}`);
  const match = re.exec(source);
  assert.ok(match, `Could not locate ${constantName}`);
  const out = {};
  const pairRe = /"([^"]+)"\s*:\s*"([^"]+)"/g;
  let m;
  while ((m = pairRe.exec(match[1])) !== null) {
    out[m[1]] = m[2];
  }
  return out;
}

describe("Worker Anti-Hardcoding & SSOT Architecture Guards (AGENTS.md D9)", () => {
  it("extract.ts contains ZERO CSS-class banner whitelists or social-only domain blacklists", () => {
    const src = readText("infra/workers/extract.ts");
    assert.equal(
      /\bHERO_CONTAINER_RE\b/.test(src),
      false,
      "extract.ts must not use CSS-class banner whitelists (HERO_CONTAINER_RE); use DOM-presence signal findEditorialHeroInDom"
    );
    assert.equal(
      /\bhasExplicitHeroImageInDom\b/.test(src),
      false,
      "extract.ts must not revive legacy CSS-class hero whitelist hasExplicitHeroImageInDom"
    );
    assert.equal(
      /\bSOCIAL_ONLY_CARD_DOMAINS\b/.test(src),
      false,
      "extract.ts must not hardcode SOCIAL_ONLY_CARD_DOMAINS; use DOM-presence + URL structural signals"
    );
    assert.equal(
      /\bisSocialOnlyCardHost\b/.test(src),
      false,
      "extract.ts must not branch on hardcoded social-only card hosts"
    );
  });

  it("authors.ts contains ZERO hardcoded newspaper/magazine multi-author lists", () => {
    const src = readText("infra/workers/authors.ts");
    assert.equal(
      /\bMULTI_AUTHOR_HOSTS\b/.test(src),
      false,
      "authors.ts must not maintain a hardcoded MULTI_AUTHOR_HOSTS publication list; use signal-driven classifySiteAsMultiAuthor"
    );
    const bannedEditorialDomains = [
      '"theguardian.com"',
      '"nytimes.com"',
      '"theatlantic.com"',
      '"newyorker.com"',
      '"economist.com"',
      '"aeon.co"',
      '"quantamagazine.org"',
      '"noemamag.com"',
      '"washingtonpost.com"',
      '"bbc.co.uk"',
    ];
    const matched = bannedEditorialDomains.filter((d) => src.includes(d));
    assert.deepEqual(
      matched,
      [],
      `authors.ts must not hardcode editorial publication domains (${matched.join(", ")}); classify dynamically via signals`
    );
  });

  it("discover.ts contains ZERO single-publisher CDN hacks or parallel LINK_AGGREGATOR_SLUGS sets", () => {
    const src = readText("infra/workers/discover.ts");
    assert.equal(
      src.includes('"/longreads.com/"'),
      false,
      "discover.ts must unwrap Jetpack Photon proxies generically rather than hardcoding longreads.com"
    );
    assert.equal(
      /\bLINK_AGGREGATOR_SLUGS\b/.test(src),
      false,
      "discover.ts must declare isLinkAggregator on DiscoverSourceDef instead of a parallel slug Set"
    );
  });

  it("Paywall compliance policy stays 100% in sync between Django policy.py and Edge Worker extract.ts", () => {
    const pyPolicy = readText("backend/apps/extraction/policy.py");
    const pyKnownPaywalled = extractPythonStringSet(pyPolicy, "KNOWN_PAYWALLED_DOMAINS");
    const pyDefaultAllowlist = extractPythonStringSet(pyPolicy, "DEFAULT_PAYWALL_ALLOWLIST_DOMAINS");

    assert.deepEqual(
      [...KNOWN_PAYWALLED_DOMAINS].sort(),
      pyKnownPaywalled,
      "KNOWN_PAYWALLED_DOMAINS drifted between infra/workers/extract.ts and backend/apps/extraction/policy.py"
    );
    assert.deepEqual(
      [...DEFAULT_PAYWALL_ALLOWLIST_DOMAINS].sort(),
      pyDefaultAllowlist,
      "DEFAULT_PAYWALL_ALLOWLIST_DOMAINS drifted between infra/workers/extract.ts and backend/apps/extraction/policy.py"
    );
  });

  it("one protected main publish follows the existing Backend CI suites", () => {
    const wf = readText(".github/workflows/backend-ci.yml");
    const publish = wf.split("\n  publish-backend:")[1];
    assert.ok(publish, "Backend CI must contain one production publish job");
    assert.match(wf, /needs: \[changes, worker-guard, backend-test\]/);
    assert.match(publish, /needs: \[changes, backend-ci-gate\]/);
    assert.match(publish, /github\.event_name == 'push' && github\.ref == 'refs\/heads\/main'/);
    assert.match(publish, /^    environment: production$/m);
    assert.match(publish, /^      group: deploy-cloudflare-production$/m);
    assert.match(publish, /wrangler@4\.173\.1/);
    assert.equal((publish.match(/wrangler" deploy --config wrangler\.jsonc/g) ?? []).length, 1);
    assert.doesNotMatch(publish, /synthetic-canary|\/v1\/health|workflow_dispatch|release_ticket/);
    for (const required of [
      "scripts/extraction-regression-gate.sh", "scripts/ai-eval-gate.mjs",
      "scripts/contract-check.sh", "scripts/django-migration-safety-guard.py",
      "ruff check .", "pytest -q",
    ]) assert.ok(wf.includes(required), "Existing CI must still run " + required);

    const pkg = JSON.parse(readText("infra/package.json"));
    assert.ok(
      typeof pkg.scripts?.deploy === "string" && pkg.scripts.deploy.includes('process.env.CI !== "true"'),
      "infra/package.json deploy script must fail closed outside CI"
    );

    const backendCi = readText(".github/workflows/backend-ci.yml");
    assert.ok(backendCi.includes("name: Backend CI Gate"), "backend-ci.yml must expose always-reporting Backend CI Gate");
    const iosCi = readText(".github/workflows/ios-ci.yml");
    assert.ok(iosCi.includes("name: iOS Core & Build Gate"), "ios-ci.yml must expose always-reporting iOS Core & Build Gate");
    const mergify = readText(".mergify.yml");
    assert.ok(mergify.includes("queue_rules:"), ".mergify.yml must define queue_rules for Mergify Merge Queue");
    assert.ok(mergify.includes("check-success = Backend CI Gate"), ".mergify.yml must gate merges on Backend CI Gate");
    assert.ok(mergify.includes("check-success = iOS Core & Build Gate"), ".mergify.yml must gate merges on iOS Core & Build Gate");
  });

  it("Content G (Issue #38): ZERO hand-rolled regex XML feed parsers or hand-rolled MIME parsers in Workers", () => {
    const feedConsumers = [
      "infra/workers/author-rsshub.ts",
      "infra/workers/discover.ts",
      "infra/workers/authors.ts",
      "infra/workers/url-resolver.ts",
    ];
    for (const relPath of feedConsumers) {
      const src = readText(relPath);
      assert.equal(
        /\/<item\\b|\/<item>|\/<entry\\b|itemRegex\s*=\s*\/<item|entryRegex\s*=\s*\/<entry/.test(src),
        false,
        `${relPath} must use canonical feed-parser.ts (feedsmith) instead of regex XML parsing`
      );
      assert.ok(
        src.includes('from "./feed-parser"'),
        `${relPath} must import parseCanonicalFeed from ./feed-parser`
      );
    }
    assert.equal(
      /\/<item\\b|\/<item>|\/<entry\\b|itemRegex\s*=\s*\/<item|entryRegex\s*=\s*\/<entry/.test(
        readText("infra/workers/extract.ts")
      ),
      false,
      "infra/workers/extract.ts must not use regex XML feed parsing"
    );

    const integrationsSrc = readText("infra/workers/integrations.ts");
    assert.equal(
      /\bfunction\s+parseRawMimeEmail\b|\bfunction\s+parseMimeHeadersAndBody\b|\bfunction\s+decodeQuotedPrintableToBytes\b/.test(
        integrationsSrc
      ),
      false,
      "integrations.ts must use PostalMime via newsletter-parser.ts instead of hand-rolled MIME parsing"
    );
    assert.ok(
      integrationsSrc.includes('from "./newsletter-parser"'),
      "integrations.ts must delegate newsletter MIME & normalization to ./newsletter-parser"
    );
  });

  it("SSOT shared/feed-directory-v1.json satisfies strict multi-language schema, zero fabricated counts, and valid URLs", () => {
    const rawText = readText("shared/feed-directory-v1.json");
    assert.equal(
      rawText.includes("sparkles"),
      false,
      "shared/feed-directory-v1.json must contain ZERO \"sparkles\" icons or references"
    );

    const raw = JSON.parse(rawText);
    assert.equal(raw.contract_version, 1);
    assert.ok(Array.isArray(raw.items), "items must be an array");
    assert.ok(
      raw.items.length >= 150 && raw.items.length <= 200,
      `Expected 150-200 curated items in shared/feed-directory-v1.json, got ${raw.items.length}`
    );
    assert.ok(Array.isArray(raw.route_builders), "route_builders must be an array");
    assert.ok(
      raw.route_builders.length >= 6 && raw.route_builders.length <= 8,
      `Expected 6-8 route_builders, got ${raw.route_builders.length}`
    );

    const allowedKinds = new Set(["feed", "writer", "newsletter", "podcast", "video", "channel"]);
    const allowedTransports = new Set(["direct_rss", "rsshub"]);
    const allowedOriginSources = new Set([
      "hn_popular_blogs",
      "chinese_indie_blogs_isc",
      "awesome_rss_cc0",
      "kagi_smallweb",
      "apple_podcasts_top",
      "rsshub",
      "editorial",
    ]);
    const seenIds = new Set();
    const seenFeedUrls = new Set();
    const seenFallbackFeedUrls = new Set();
    const seenCategories = new Set();
    const langCounts = new Map();

    for (const item of raw.items) {
      assert.equal(typeof item.id, "string");
      assert.ok(item.id.length > 0 && !seenIds.has(item.id), `Duplicate or empty id: ${item.id}`);
      seenIds.add(item.id);

      assert.equal(typeof item.title, "string");
      assert.ok(item.title.trim().length > 0, `Empty title on ${item.id}`);
      assert.equal(typeof item.subtitle, "string");
      assert.ok(item.subtitle.trim().length > 0, `Empty subtitle on ${item.id}`);

      assert.equal(typeof item.feed_url, "string");
      assert.ok(!seenFeedUrls.has(item.feed_url.toLowerCase()), `Duplicate feed_url: ${item.feed_url}`);
      seenFeedUrls.add(item.feed_url.toLowerCase());

      assert.ok(allowedTransports.has(item.transport), `Invalid transport on ${item.id}: ${item.transport}`);
      if (item.transport === "rsshub") {
        assert.match(item.feed_url, /^rsshub:\/\/[a-z0-9][a-z0-9_-]{0,48}\/[^\s#<>]+$/i);
      } else {
        assert.match(item.feed_url, /^https?:\/\//i);
      }
      if (item.fallback_feed_url !== null && item.fallback_feed_url !== undefined) {
        assert.match(item.fallback_feed_url, /^https?:\/\//i, `Invalid fallback_feed_url on ${item.id}`);
        const fbLower = item.fallback_feed_url.toLowerCase();
        assert.ok(
          !seenFallbackFeedUrls.has(fbLower),
          `Duplicate non-null fallback_feed_url: ${item.fallback_feed_url}`
        );
        seenFallbackFeedUrls.add(fbLower);
      }
      assert.match(item.site_url, /^https?:\/\//i, `site_url must be http(s) on ${item.id}`);
      assert.equal(typeof item.site_domain, "string");
      assert.ok(item.site_domain.includes("."), `site_domain must be a domain on ${item.id}`);
      assert.equal(typeof item.language, "string");
      assert.ok(item.language.length >= 2, `Invalid language on ${item.id}`);
      langCounts.set(item.language, (langCounts.get(item.language) || 0) + 1);
      assert.ok(Array.isArray(item.categories) && item.categories.length > 0, `Missing categories on ${item.id}`);
      assert.equal(
        item.categories.includes("trending"),
        false,
        `Legacy "trending" category must be replaced with "popular" on ${item.id}`
      );
      for (const cat of item.categories) {
        seenCategories.add(cat);
      }
      assert.ok(allowedKinds.has(item.source_kind), `Invalid source_kind on ${item.id}: ${item.source_kind}`);
      assert.equal(typeof item.featured_rank, "number");
      assert.ok(Number.isInteger(item.featured_rank) && item.featured_rank >= 1);
      assert.equal(item.subscriber_count, null, `subscriber_count MUST always be null (no fabricated counts): ${item.id}`);
      if (item.origin_source !== undefined) {
        assert.ok(
          allowedOriginSources.has(item.origin_source),
          `Unexpected origin_source on ${item.id}: ${item.origin_source}`
        );
      }
    }

    for (const fbUrl of seenFallbackFeedUrls) {
      assert.equal(
        seenFeedUrls.has(fbUrl),
        false,
        `fallback_feed_url collides with another item's feed_url: ${fbUrl}`
      );
    }

    assert.ok(seenCategories.has("popular"), 'shared/feed-directory-v1.json must include "popular" category');
    assert.ok(seenCategories.has("podcasts"), 'shared/feed-directory-v1.json must include "podcasts" category');

    for (const requiredLang of ["en", "zh-Hans", "zh-Hant", "ja", "ko", "es", "fr", "de", "pt", "ru", "ar"]) {
      assert.ok((langCounts.get(requiredLang) || 0) >= 4, `Expected >=4 feeds for language ${requiredLang}`);
    }

    const sspai = raw.items.find((i) => i.id === "sspai-index");
    assert.ok(sspai, "shared/feed-directory-v1.json must include sspai-index");
    assert.equal(sspai.feed_url, "rsshub://sspai/index");
    assert.equal(sspai.fallback_feed_url, "https://sspai.com/feed");
    assert.ok(sspai.featured_rank > 1, "sspai-index must not be artificially pinned at featured_rank 1");

    const seenBuilderIds = new Set();
    for (const builder of raw.route_builders) {
      assert.ok(builder.id && !seenBuilderIds.has(builder.id), `Duplicate builder id: ${builder.id}`);
      seenBuilderIds.add(builder.id);
      assert.equal(builder.icon.includes("sparkles"), false, `Builder ${builder.id} must not use sparkles icon`);
      assert.ok(builder.route_template.includes("{input}"), `route_template must contain {input}: ${builder.id}`);
      assert.ok(Array.isArray(builder.languages) && builder.languages.length > 0);
    }

    assert.ok(Array.isArray(raw.starter_packs), "starter_packs must be an array");
    assert.ok(
      raw.starter_packs.length >= 6 && raw.starter_packs.length <= 8,
      `Expected 6-8 starter_packs, got ${raw.starter_packs.length}`
    );
    const seenPackIds = new Set();
    for (const pack of raw.starter_packs) {
      assert.ok(pack.id && !seenPackIds.has(pack.id), `Duplicate starter pack id: ${pack.id}`);
      seenPackIds.add(pack.id);
      assert.equal(pack.icon.includes("sparkles"), false, `Starter pack ${pack.id} must not use sparkles icon`);
      assert.equal(pack.accent_token.includes("#"), false, `Starter pack ${pack.id} must use semantic accent_token`);
      assert.ok(Array.isArray(pack.item_ids) && pack.item_ids.length > 0);
      for (const itemId of pack.item_ids) {
        assert.ok(seenIds.has(itemId), `Starter pack ${pack.id} references unknown item_id: ${itemId}`);
      }
    }

    // If iOS bundled fallback exists in the tree, ensure exact JSON parity.
    const iosResourcePath = path.join(REPO_ROOT, "ios/Apps/ReaderPodApp/Resources/feed-directory-v1.json");
    if (fs.existsSync(iosResourcePath)) {
      const iosRaw = JSON.parse(fs.readFileSync(iosResourcePath, "utf8"));
      assert.deepEqual(
        iosRaw,
        raw,
        "ios/Apps/ReaderPodApp/Resources/feed-directory-v1.json must stay in exact sync with shared/feed-directory-v1.json"
      );
    }
  });

  it("RSSHub blocked namespaces, origin maps, R2 prefix, and anti-hardcoding invariants stay 100% synced across TS, Python, and Swift", () => {
    const pyFeedUrl = readText("backend/apps/ingestion/feed_url.py");
    const swiftValidator = readText("ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FeedURLValidator.swift");

    // 1. Exact 7-entry blocked namespace parity across TS, Python, and Swift
    const tsBlocked = [...BLOCKED_RSSHUB_NAMESPACES].sort();
    const pyBlocked = extractPythonStringSet(pyFeedUrl, "_BLOCKED_RSSHUB_NAMESPACES");
    const swiftBlocked = extractSwiftStringSet(swiftValidator, "blockedRssHubNamespaces");
    assert.deepEqual(
      tsBlocked,
      ["__internal", "api", "favicon.ico", "healthz", "internal", "metrics", "robots.txt"],
      "TS BLOCKED_RSSHUB_NAMESPACES must contain the exact 7 canonical blocked namespaces"
    );
    assert.deepEqual(
      pyBlocked,
      tsBlocked,
      "Python _BLOCKED_RSSHUB_NAMESPACES drifted from TS BLOCKED_RSSHUB_NAMESPACES"
    );
    assert.deepEqual(
      swiftBlocked,
      tsBlocked,
      "Swift blockedRssHubNamespaces drifted from TS BLOCKED_RSSHUB_NAMESPACES"
    );

    // 2. Exact 3-way namespace origin map parity (keys + normalized host domains)
    const tsDomains = Object.fromEntries(
      Object.entries(RSSHUB_NAMESPACE_ORIGIN_MAP)
        .sort(([a], [b]) => a.localeCompare(b))
        .map(([ns, entry]) => [ns, entry.siteDomain])
    );
    const pyRawUrls = extractStringDict(pyFeedUrl, "RSSHUB_NAMESPACE_SITE_URLS", "{", "}");
    const pyDomains = Object.fromEntries(
      Object.entries(pyRawUrls)
        .sort(([a], [b]) => a.localeCompare(b))
        .map(([ns, url]) => [ns, new URL(url).hostname.toLowerCase().replace(/^www\./, "")])
    );
    const swiftRawDomains = extractStringDict(swiftValidator, "rssHubNamespaceDomains", "[", "]");
    const swiftDomains = Object.fromEntries(
      Object.entries(swiftRawDomains).sort(([a], [b]) => a.localeCompare(b))
    );
    assert.deepEqual(
      pyDomains,
      tsDomains,
      "Python RSSHUB_NAMESPACE_SITE_URLS drifted from TS RSSHUB_NAMESPACE_ORIGIN_MAP"
    );
    assert.deepEqual(
      swiftDomains,
      tsDomains,
      "Swift rssHubNamespaceDomains drifted from TS RSSHUB_NAMESPACE_ORIGIN_MAP"
    );
    assert.equal(tsDomains.nasa, "apod.nasa.gov");
    assert.equal(tsDomains.bsky, "bsky.app");

    // 3. R2 raw RSSHub XML cache prefix parity & zero duplicated sha256Hex in feed-fetch / rss-ingestion
    assert.ok(
      pyFeedUrl.includes(`RSSHUB_RAW_R2_CACHE_PREFIX = "${RSSHUB_RAW_R2_CACHE_PREFIX}"`),
      "Python RSSHUB_RAW_R2_CACHE_PREFIX drifted from TS rsshub-route.ts"
    );
    assert.equal(
      /\basync\s+function\s+sha256Hex\b/.test(readText("infra/workers/feed-fetch.ts")),
      false,
      "feed-fetch.ts must import sha256Hex from ./rsshub-route instead of duplicating it"
    );
    assert.equal(
      /\basync\s+function\s+sha256Hex\b/.test(readText("infra/workflows/rss-ingestion.ts")),
      false,
      "rss-ingestion.ts must import sha256Hex from ../workers/rsshub-route instead of duplicating it"
    );

    // 4. feed-directory.ts & directory-sync.ts must serve strictly live dynamic snapshots (ZERO static feed-directory-v1.json serving, ZERO fabricated domains, ZERO dead /api/routes, ZERO artificial rank penalties)
    const feedDirSrc = readText("infra/workers/feed-directory.ts");
    const dirSyncSrc = readText("infra/workers/directory-sync.ts");
    assert.equal(
      /`https:\/\/\$\{[^}]+\}\.com\/`/.test(feedDirSrc),
      false,
      "feed-directory.ts must fail closed with empty site_url rather than fabricating https://${ns}.com/"
    );
    assert.equal(
      feedDirSrc.includes("feed-directory-v1.json"),
      false,
      "feed-directory.ts must NOT import or serve static shared/feed-directory-v1.json"
    );
    assert.equal(
      dirSyncSrc.includes("feed-directory-v1.json"),
      false,
      "directory-sync.ts must NOT import or serve static shared/feed-directory-v1.json"
    );
    assert.equal(
      dirSyncSrc.includes('"/api/routes"'),
      false,
      "directory-sync.ts must use real RSSHub endpoints (/api/category/popular, /api/namespace), never dead /api/routes"
    );
    assert.equal(
      /6\s*\+\s*chartRank|20\s*\+\s*items\.length/.test(feedDirSrc) || /6\s*\+\s*chartRank|20\s*\+\s*items\.length/.test(dirSyncSrc),
      false,
      "Dynamic directory scoring must not apply artificial 6 + chartRank or 20 + i penalties"
    );

    // 4b. shared/feed-directory-config.json must remain strictly pure-structural (ZERO items, ZERO item_ids, ZERO sparkles, compliant licenses only)
    const dirConfigRaw = readText("shared/feed-directory-config.json");
    assert.equal(dirConfigRaw.includes("sparkles"), false, "shared/feed-directory-config.json must not contain sparkles");
    assert.equal(dirConfigRaw.includes('"item_ids"'), false, "shared/feed-directory-config.json must contain ZERO hardcoded item_ids");
    const dirConfig = JSON.parse(dirConfigRaw);
    assert.equal("items" in dirConfig, false, "shared/feed-directory-config.json must contain ZERO hardcoded publication items");
    assert.equal(dirConfig.route_builders.length, 8);
    assert.equal(dirConfig.starter_pack_recipes.length, 6);
    const allowedLicenses = new Set(["official_api", "MIT", "CC0-1.0"]);
    for (const src of dirConfig.authoritative_sources_manifest) {
      assert.ok(allowedLicenses.has(src.license), `Non-compliant license '${src.license}' on ${src.id}`);
    }

    // 5. iOS anti-hardcoding & dead interactive glass cleanup guards
    const fixedImgSrc = readText("ios/Apps/ReaderPodApp/DesignSystem/FixedAspectImage.swift");
    assert.equal(
      /mmbiz\.qpic\.cn|qpic\.cn/.test(fixedImgSrc),
      false,
      "FixedAspectImage.swift must not hardcode CDN hotlink Referer branches (D9)"
    );
    const glassSrc = readText("ios/Apps/ReaderPodApp/DesignSystem/LiquidGlassModifiers.swift");
    assert.equal(
      /readerPodGlassInteractiveTab|readerPodGlassSurface/.test(glassSrc),
      false,
      "LiquidGlassModifiers.swift must not retain dead interactive glass modifiers"
    );
  });
});
