import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  DEFAULT_PAYWALL_ALLOWLIST_DOMAINS,
  KNOWN_PAYWALLED_DOMAINS,
} from "../extract.ts";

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
});
