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
  const re = new RegExp(`${constantName}[^=]*=\\s*frozenset\\(\\s*(?:\\{([\\s\\S]*?)\\})?\\s*\\)`);
  const match = re.exec(source);
  assert.ok(match, `Could not locate ${constantName} in Python policy`);
  const items = [];
  const strRe = /"([^"]+)"/g;
  let m;
  while ((m = strRe.exec(match[1] || "")) !== null) {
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
    const hydrationSrc = readText("infra/workers/author-hydration.ts");
    const hydrationMatched = [
      ...bannedEditorialDomains,
      '"technologyreview.com"',
      '"wired.com"',
      '"vox.com"',
      '"theverge.com"',
      '"onenav"',
      "team-module-item",
      "thumbor",
      "imgix",
      "cloudinary",
    ].filter((d) => hydrationSrc.includes(d));
    assert.deepEqual(
      hydrationMatched,
      [],
      `author-hydration.ts must not hardcode editorial publication domains (${hydrationMatched.join(", ")}); infer strictly from generic web signals`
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
      [],
      "Legacy shadow KNOWN_PAYWALLED_DOMAINS must stay empty (sole Discover exclusion authority is discover_owner_paywall.json)"
    );
    assert.deepEqual(
      [...DEFAULT_PAYWALL_ALLOWLIST_DOMAINS].sort(),
      [],
      "Legacy DEFAULT_PAYWALL_ALLOWLIST_DOMAINS must stay empty"
    );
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
    const ownerProjection = JSON.parse(readText("backend/apps/discovery/discover_owner_paywall.json"));
    assert.equal(ownerProjection.version, 1);
    assert.ok(Array.isArray(ownerProjection.domains) && ownerProjection.domains.length > 0);
    assert.ok(
      readText("infra/workers/discover-owner-paywall.ts").includes("discover_owner_paywall.json"),
      "Worker owner paywall must project directly from backend/apps/discovery/discover_owner_paywall.json"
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

  it("D9 zero-hardcoding guard: legacy feed-directory-v1.json is permanently removed and shared/iOS feed-directory-config.json stay pure-structural and synced", () => {
    // 1. Legacy hardcoded publication directory files MUST NEVER reappear anywhere in shared/ or ios/.
    assert.equal(
      fs.existsSync(path.join(REPO_ROOT, "shared/feed-directory-v1.json")),
      false,
      "Legacy hardcoded shared/feed-directory-v1.json is permanently forbidden (AGENTS.md D9)"
    );
    assert.equal(
      fs.existsSync(path.join(REPO_ROOT, "ios/Apps/ReaderPodApp/Resources/feed-directory-v1.json")),
      false,
      "Legacy bundled ios/Apps/ReaderPodApp/Resources/feed-directory-v1.json is permanently forbidden (AGENTS.md D9)"
    );

    // 2. Validate shared/feed-directory-config.json is strictly pure-structural (ZERO hardcoded publications/writers/item_ids/sparkles)
    const rawText = readText("shared/feed-directory-config.json");
    assert.equal(
      rawText.includes("sparkles"),
      false,
      'shared/feed-directory-config.json must contain ZERO "sparkles" icons or references'
    );
    assert.equal(
      rawText.includes('"item_ids"'),
      false,
      'shared/feed-directory-config.json must contain ZERO hardcoded "item_ids"'
    );
    assert.equal(
      rawText.includes('"feed_url"'),
      false,
      'shared/feed-directory-config.json must contain ZERO hardcoded "feed_url" entries'
    );

    const raw = JSON.parse(rawText);
    assert.equal(raw.schema_version, 1);
    assert.equal(raw.contract_version, 1);
    assert.equal("items" in raw, false, "shared/feed-directory-config.json must contain ZERO hardcoded items");
    assert.equal("writers" in raw, false, "shared/feed-directory-config.json must contain ZERO hardcoded writers");
    assert.equal("starter_packs" in raw, false, "shared/feed-directory-config.json must contain starter_pack_recipes, not static starter_packs");

    assert.ok(Array.isArray(raw.route_builders), "route_builders must be an array");
    assert.ok(
      raw.route_builders.length >= 6 && raw.route_builders.length <= 8,
      `Expected 6-8 route_builders, got ${raw.route_builders.length}`
    );
    const seenBuilderIds = new Set();
    for (const builder of raw.route_builders) {
      assert.ok(builder.id && !seenBuilderIds.has(builder.id), `Duplicate builder id: ${builder.id}`);
      seenBuilderIds.add(builder.id);
      assert.equal(builder.icon.includes("sparkles"), false, `Builder ${builder.id} must not use sparkles icon`);
      assert.ok(builder.route_template.includes("{input}"), `route_template must contain {input}: ${builder.id}`);
      assert.ok(Array.isArray(builder.languages) && builder.languages.length > 0);
    }

    // 3. Starter Packs are retired ("直接下掉 Starter Pack · 宁缺毋滥"); starter_pack_recipes must stay [] for D6 wire compatibility
    assert.ok(Array.isArray(raw.starter_pack_recipes), "starter_pack_recipes must be an array");
    assert.equal(
      raw.starter_pack_recipes.length,
      0,
      "starter_pack_recipes must be empty [] now that Starter Packs are retired"
    );

    // 4. Validate authoritative_sources_manifest uses only compliant licenses and excludes Kagi Small Web / RSSHub dumps
    assert.ok(
      Array.isArray(raw.authoritative_sources_manifest) && raw.authoritative_sources_manifest.length >= 10,
      "authoritative_sources_manifest must declare authoritative upstream sources"
    );
    const allowedLicenses = new Set(["official_api", "MIT", "CC0-1.0"]);
    for (const source of raw.authoritative_sources_manifest) {
      assert.ok(allowedLicenses.has(source.license), `Non-compliant license '${source.license}' on ${source.id}`);
      assert.notEqual(source.id, "kagi_smallweb_atom", "kagi_smallweb_atom firehose must stay excluded from manifest");
      assert.notEqual(source.id, "rsshub_container_popular", "rsshub_container_popular dump must stay excluded from manifest");
    }

    // 5. Validate iOS bundled structural config exists, has ZERO hardcoded publications, and stays synced on route_builders
    const iosConfigPath = path.join(REPO_ROOT, "ios/Apps/ReaderPodApp/Resources/feed-directory-config.json");
    assert.ok(fs.existsSync(iosConfigPath), "ios/Apps/ReaderPodApp/Resources/feed-directory-config.json must exist");
    const iosConfigRaw = fs.readFileSync(iosConfigPath, "utf8");
    assert.equal(iosConfigRaw.includes("sparkles"), false, "iOS feed-directory-config.json must not contain sparkles");
    assert.equal(iosConfigRaw.includes('"item_ids"'), false, "iOS feed-directory-config.json must not contain item_ids");
    assert.equal(iosConfigRaw.includes('"feed_url"'), false, "iOS feed-directory-config.json must not contain feed_url");
    const iosConfig = JSON.parse(iosConfigRaw);
    assert.equal("items" in iosConfig, false, "iOS feed-directory-config.json must not contain items");
    assert.equal("writers" in iosConfig, false, "iOS feed-directory-config.json must not contain writers");
    assert.equal("starter_packs" in iosConfig, false, "iOS feed-directory-config.json must not contain starter_packs");
    assert.deepEqual(
      iosConfig.route_builders,
      raw.route_builders,
      "ios/Apps/ReaderPodApp/Resources/feed-directory-config.json route_builders must stay in exact sync with shared/feed-directory-config.json"
    );

    // 6. Forbid reintroducing hardcoded iOS writer/author/fallback catalogs
    const feedDirServiceSrc = readText("ios/Apps/ReaderPodApp/Services/FeedDirectoryService.swift");
    const subscriptionsViewSrc = readText("ios/Apps/ReaderPodApp/Features/Subscriptions/SubscriptionsView.swift");
    const authorDirSrc = readText("ios/Apps/ReaderPodApp/Services/AuthorDirectory.swift");
    assert.equal(
      /bundledFallbackDirectory|bundledFallbackStarterPacks|feed-directory-v1/.test(feedDirServiceSrc),
      false,
      "FeedDirectoryService.swift must never reintroduce bundled static fallback catalogs"
    );
    assert.equal(
      /\bDiscoverWritersCatalog\b/.test(subscriptionsViewSrc),
      false,
      "SubscriptionsView.swift must never reintroduce hardcoded DiscoverWritersCatalog"
    );
    assert.equal(
      /\b(?:let|var)\s+curatedSeeds\b|curatedSeedProfile/.test(authorDirSrc),
      false,
      "AuthorDirectory.swift must never reintroduce hardcoded curatedSeeds"
    );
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
    assert.equal(dirConfig.starter_pack_recipes.length, 0);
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

    // 6. Workers must never store raw cross-request Promise instances in module-level Maps/Sets/vars
    // (causes `This promise was created by a request that has since ended` 500/502 under compatibility_date 2026-12-01),
    // AND `single-flight.ts` must never store foreign Promise resolve/reject or subscriber callbacks in shared state.
    const workerTsFiles = fs
      .readdirSync(WORKERS_DIR)
      .filter((name) => name.endsWith(".ts") && name !== "single-flight.ts");
    const rawPromiseStoreViolations = [];
    for (const fileName of workerTsFiles) {
      const fileSrc = fs.readFileSync(path.join(WORKERS_DIR, fileName), "utf8");
      if (
        /^(?:export\s+)?(?:const|let|var)\s+\w+[^\n=]*=\s*new\s+(?:Map|WeakMap|Set)\s*<[^\n>]*\bPromise\b/m.test(fileSrc) ||
        /^(?:export\s+)?(?:const|let|var)\s+\w+\s*:\s*Promise\s*</m.test(fileSrc) ||
        /\binFlightSwr\s*:\s*Promise\s*</.test(fileSrc)
      ) {
        rawPromiseStoreViolations.push(fileName);
      }
    }
    assert.deepEqual(
      rawPromiseStoreViolations,
      [],
      `Workers must coordinate cross-request work via single-flight.ts instead of storing raw Promises (${rawPromiseStoreViolations.join(", ")})`
    );
    const singleFlightSrc = readText("infra/workers/single-flight.ts");
    assert.equal(
      /\bsubscribers\s*:|\bwake\s*:|\bfail\s*:|new\s+(?:Map|WeakMap|Set)\s*<[^\n>]*\bPromise\b/.test(singleFlightSrc),
      false,
      "single-flight.ts must keep coordinator maps free of foreign callbacks and Promises so Promises only settle inside their creating request context"
    );
  });
});
