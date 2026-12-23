import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  SHARED_MULTI_TENANT_HOSTS,
  VERIFIED_PUBLISHER_HOST_ALIASES,
  articleRedirect,
  canonicalPublisherHost,
  firstPartyArticle,
  hasSameArticlePathContinuity,
  hostMatchesPublisher,
  isNonArticleSectionPath,
  publicArticleUrl,
} from "../article-address.ts";
import { reviewedArticle } from "../public-reading.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

test("firstPartyArticle accepts verified publisher host aliases and safe first-party subdomains while rejecting shared multi-tenant hosts", () => {
  const allowed = [
    ["https://www.bbc.co.uk/news/articles/c123456", "bbc.com"],
    ["https://news.bbc.co.uk/news/articles/c123456", "bbc.com"],
    ["https://www.bbc.com/news/articles/c123456", "bbc.co.uk"],
    ["https://edition.cnn.com/2026/12/23/world/story/index.html", "cnn.com"],
    ["https://amp.cnn.com/2026/12/23/world/story/index.html", "cnn.com"],
    ["https://uk.reuters.com/world/uk/energy-report-2026-12-23/", "reuters.com"],
    ["https://ca.reuters.com/business/markets-report-2026-12-23/", "reuters.com"],
    ["https://vitalik.eth.limo/general/2026/12/23/essay.html", "vitalik.ca"],
    ["https://vitalik.ca/general/2026/12/23/essay.html", "vitalik.eth.limo"],
    ["https://science.nasa.gov/missions/europa-clipper/", "nasa.gov"],
    ["https://projects.propublica.org/housing-data/", "propublica.org"],
    ["https://markets.businessinsider.com/news/stocks/market-shift-2026-12", "businessinsider.com"],
    ["https://make-it.cnbc.com/2026/12/23/career-trends.html", "cnbc.com"],
  ];
  for (const [url, domain] of allowed) {
    assert.equal(firstPartyArticle(url, domain), true, `${url} should match ${domain}`);
  }

  const denied = [
    ["https://alice.substack.com/p/essay", "substack.com"],
    ["https://alice.medium.com/deep-dive-123", "medium.com"],
    ["https://alice.github.io/posts/essay", "github.io"],
    ["https://alice.wordpress.com/2026/12/23/essay/", "wordpress.com"],
    ["https://alice.blogspot.com/2026/12/essay.html", "blogspot.com"],
    ["https://alice.ghost.io/essay/", "ghost.io"],
    ["https://alice.beehiiv.com/p/essay", "beehiiv.com"],
    ["https://alice.notion.site/essay-123", "notion.site"],
    ["https://alice.pages.dev/essay", "pages.dev"],
    ["https://alice.vercel.app/essay", "vercel.app"],
    ["https://alice.netlify.app/essay", "netlify.app"],
    ["https://feeds.feedburner.com/example/feed", "feedburner.com"],
    ["https://evil-nasa.gov/missions/1", "nasa.gov"],
    ["https://nasa.gov.evil.example/missions/1", "nasa.gov"],
    ["https://www.bbc.co.uk/news/articles/c123", "co.uk"],
    ["https://www.nytimes.com/2026/12/23/world/story.html", "reuters.com"],
  ];
  for (const [url, domain] of denied) {
    assert.equal(firstPartyArticle(url, domain), false, `${url} must NOT match ${domain}`);
  }
  assert.equal(canonicalPublisherHost("https://www.bbc.co.uk/news/articles/c1"), "bbc.com");
  assert.equal(hostMatchesPublisher("edition.cnn.com", "cnn.com"), true);
  assert.equal(hostMatchesPublisher("alice.medium.com", "medium.com"), false);
});

test("publicArticleUrl and reviewedArticle allow valid UTF-8 percent-encoding and block malformed or smuggled encodings", () => {
  const validUtf8 = [
    ["https://www.science.org/content/article/sj%C3%B6gren-syndrome", "science.org"],
    ["https://www.dw.com/en/m%C3%BCller-energy-costs-%E2%82%AC50/a-71234567", "dw.com"],
    ["https://www.eurozine.com/%D0%BF%D1%80%D0%B8%D0%B2%D0%B5%D1%82-world/", "eurozine.com"],
  ];
  for (const [url, domain] of validUtf8) {
    assert.equal(publicArticleUrl(url), true, url);
    assert.equal(firstPartyArticle(url, domain), true, url);
  }
  assert.equal(reviewedArticle("https://www.science.org/content/article/sj%C3%B6gren-syndrome"), true);
  assert.equal(reviewedArticle("https://www.dw.com/en/m%C3%BCller-energy-costs-%E2%82%AC50/a-71234567"), true);

  const unsafeEncoded = [
    "https://www.dw.com/en/bad%GG/a-123",
    "https://www.dw.com/en/bad%2fadmin/a-123",
    "https://www.dw.com/en/bad%5cadmin/a-123",
    "https://www.dw.com/en/bad%00/a-123",
    "https://www.dw.com/en/bad%252f/a-123",
    "https://www.dw.com/en/%2e%2e/secret/a-123",
    "https://www.dw.com/en/invalid%C3/a-123",
    "https://www.dw.com/%61pi/secret/a-123",
    "https://www.science.org/content/article/bad%252fslug",
    "https://www.science.org/%6cogin/article",
  ];
  for (const url of unsafeEncoded) {
    assert.equal(publicArticleUrl(url), false, url);
    assert.equal(reviewedArticle(url), false, url);
  }
});

test("articleRedirect allows verified host-alias and single same-host canonical permalink 301/308 redirects while blocking unsafe hops", () => {
  // Verified host-alias redirects (bbc.co.uk <-> bbc.com, edition.cnn.com <-> www.cnn.com)
  const bbcUk = new URL("https://www.bbc.co.uk/news/articles/c12345");
  const bbcCom = "https://www.bbc.com/news/articles/c12345";
  assert.equal(articleRedirect(bbcUk, bbcUk, 301, bbcCom, "bbc.com")?.href, bbcCom);
  assert.equal(articleRedirect(bbcUk, bbcUk, 308, bbcCom + "/", "bbc.com")?.href, bbcCom + "/");
  // Second host change blocked
  assert.equal(articleRedirect(bbcUk, new URL(bbcCom), 301, bbcUk.href, "bbc.com"), null);

  const cnnEd = new URL("https://edition.cnn.com/2026/12/23/world/story/index.html");
  const cnnWww = "https://www.cnn.com/2026/12/23/world/story/index.html";
  assert.equal(articleRedirect(cnnEd, cnnEd, 301, cnnWww, "cnn.com")?.href, cnnWww);

  // Single safe same-publisher-host HTTPS 301/308 canonical permalink redirect (Marginalian 301s)
  const margOld = new URL("https://www.themarginalian.org/2026/12/23/old-slug");
  const margNew = "https://www.themarginalian.org/2026/12/23/canonical-slug/";
  assert.equal(articleRedirect(margOld, margOld, 301, margNew, "themarginalian.org")?.href, margNew);
  assert.equal(
    articleRedirect(margOld, margOld, 308, "/2026/12/23/canonical-slug/", "themarginalian.org")?.href,
    margNew,
  );
  // Second path change blocked
  assert.equal(
    articleRedirect(margOld, new URL(margNew), 301, "https://www.themarginalian.org/2026/12/23/third-slug/", "themarginalian.org"),
    null,
  );

  // Reject unsafe redirects: cross-domain, HTTP, protocol-relative, homepage, login/subscribe/subscription/register/paywall/section, 302, arbitrary subdomain
  for (const [location, status] of [
    ["https://evil.example/2026/12/23/canonical-slug/", 301],
    ["http://www.themarginalian.org/2026/12/23/canonical-slug/", 301],
    ["//evil.example/2026/12/23/canonical-slug/", 301],
    ["https://www.themarginalian.org/", 301],
    ["/", 301],
    ["https://www.themarginalian.org/login", 301],
    ["https://www.themarginalian.org/subscribe/plans", 301],
    ["https://www.themarginalian.org/subscription", 301],
    ["https://www.themarginalian.org/register", 301],
    ["https://www.themarginalian.org/paywall", 301],
    ["https://www.themarginalian.org/section/books", 301],
    ["https://www.themarginalian.org/2026/12/23/canonical-slug/?token=abc", 301],
    ["https://www.themarginalian.org/2026/12/23/canonical-slug/", 302],
    ["https://other.themarginalian.org/2026/12/23/old-slug", 301],
  ]) {
    assert.equal(articleRedirect(margOld, margOld, status, location, "themarginalian.org"), null, `${status} ${location}`);
  }

  // Finding 3 (#41): subscription/register/paywall/pricing/checkout/join paths and unrelated-article redirects are blocked.
  const nytArticle = new URL("https://www.nytimes.com/2026/12/23/world/climate-report.html");
  for (const badPath of [
    "https://www.nytimes.com/subscription",
    "https://www.nytimes.com/subscription/all-access",
    "https://www.nytimes.com/subscriptions",
    "https://www.nytimes.com/register",
    "https://www.nytimes.com/paywall",
    "https://www.nytimes.com/pricing",
    "https://www.nytimes.com/checkout",
    "https://www.nytimes.com/join",
  ]) {
    assert.equal(publicArticleUrl(badPath), false, badPath);
    assert.equal(articleRedirect(nytArticle, nytArticle, 301, badPath, "nytimes.com"), null, badPath);
  }
  assert.equal(
    articleRedirect(nytArticle, nytArticle, 301, "https://www.nytimes.com/section/world", "nytimes.com"),
    null,
  );
  assert.equal(
    articleRedirect(
      nytArticle,
      nytArticle,
      301,
      "https://www.nytimes.com/2026/12/23/world/completely-different-story.html",
      "nytimes.com",
    ),
    null,
  );

  // Finding 2 (#47): multi-segment /section/... subsections and 1-segment section collapses are rejected,
  // while dated/numeric collection article paths (NPR /sections/<name>/20YY/MM/DD/<id>/<slug>) remain valid.
  const nytBiz = new URL("https://www.nytimes.com/2026/05/01/business/economy-tariffs-report.html");
  for (const badSection of [
    "https://www.nytimes.com/section/business/economy",
    "https://www.nytimes.com/sections/business/economy",
    "https://www.nytimes.com/topic/business/economy",
    "https://www.nytimes.com/category/business/economy",
    "https://www.nytimes.com/economy",
  ]) {
    assert.equal(articleRedirect(nytBiz, nytBiz, 301, badSection, "nytimes.com"), null, badSection);
  }
  const econStory = new URL("https://www.economist.com/finance-and-economics/2026/05/01/global-markets-turmoil");
  assert.equal(articleRedirect(econStory, econStory, 301, "https://www.economist.com/markets", "economist.com"), null);
  const guardianStory = new URL("https://www.theguardian.com/environment/2026/may/01/climate-policy-shift");
  assert.equal(articleRedirect(guardianStory, guardianStory, 301, "https://www.theguardian.com/climate", "theguardian.com"), null);

  // Preserve NPR dated/numeric /sections/<name>/20YY/MM/DD/<id>/<slug> canonical redirect
  const nprStory = new URL("https://www.npr.org/sections/health-shots/2026/05/01/123456789/vaccine-trial-results");
  const nprUpdated = "https://www.npr.org/sections/health-shots/2026/05/01/123456789/vaccine-trial-results-updated";
  assert.equal(articleRedirect(nprStory, nprStory, 301, nprUpdated, "npr.org")?.href, nprUpdated);

  // Finding 4 (#51): reject strict-prefix multi-segment parent-section collapses & direct disallowed section checks
  const midEastStory = new URL("https://www.example.com/world/middle-east/2026/05/01/middle-east-diplomacy");
  assert.equal(
    hasSameArticlePathContinuity("/world/middle-east", "/world/middle-east/2026/05/01/middle-east-diplomacy"),
    false,
  );
  assert.equal(
    articleRedirect(midEastStory, midEastStory, 301, "https://www.example.com/world/middle-east", "example.com"),
    null,
  );
  for (const disallowed of ["/subscription", "/register", "/paywall", "/pricing", "/checkout", "/join"]) {
    assert.equal(isNonArticleSectionPath(disallowed), true, disallowed);
  }
});

test("reviewedArticle covers verified open and major outlets while excluding owner-paywall and restricted paths", () => {
  const accepted = [
    "https://www.bbc.co.uk/news/articles/c123456",
    "https://www.bbc.com/sport/football/articles/c98765",
    "https://www.reuters.com/world/us/trade-policy-shift-2026-12-23/",
    "https://uk.reuters.com/business/energy/grid-expansion-2026-12-23/",
    "https://apnews.com/article/climate-accord-summit-a1b2c3d4",
    "https://www.npr.org/2026/12/23/123456789/ocean-science-study",
    "https://www.npr.org/nx-s1-5123456/public-radio-report",
    "https://www.pbs.org/newshour/politics/congress-budget-vote",
    "https://www.cbsnews.com/news/global-supply-chain-outlook/",
    "https://edition.cnn.com/2026/12/23/world/climate-summit/index.html",
    "https://www.axios.com/2026/12/23/ai-regulation-framework",
    "https://www.politico.com/news/2026/12/23/senate-energy-bill-00123456",
    "https://www.propublica.org/article/local-housing-investigation",
    "https://projects.propublica.org/water-quality-tracker/",
    "https://www.dw.com/en/european-rail-network/a-71234567",
    "https://www.france24.com/en/europe/20261223-european-summit-report",
    "https://www.semafor.com/article/12/23/2026/global-media-trends",
    "https://www.nature.com/articles/d41586-026-04123-4",
    "https://www.science.org/content/article/quantum-error-correction",
    "https://arstechnica.com/science/2026/12/fusion-milestone-explained/",
    "https://www.theverge.com/2026/12/23/24321000/open-hardware-standards",
    "https://www.technologyreview.com/2026/12/23/1109999/battery-chemistry-breakthrough/",
    "https://e360.yale.edu/features/forest-restoration-ecology",
    "https://www.bellingcat.com/news/2026/12/23/open-source-verification/",
    "https://theintercept.com/2026/12/23/public-records-investigation/",
    "https://www.nytimes.com/2026/12/23/science/deep-sea-discovery.html",
    "https://www.bloomberg.com/news/articles/2026-12-23/central-bank-outlook",
    "https://www.theatlantic.com/science/archive/2026/12/memory-research/681234/",
    "https://www.newyorker.com/magazine/2026/12/23/the-architecture-of-cities",
    "https://www.economist.com/finance-and-economics/2026/12/23/global-trade-flows",
    "https://www.wired.com/story/open-source-chips-future/",
    "https://www.forbes.com/sites/reporter/2026/12/23/semiconductor-supply/",
    "https://fortune.com/2026/12/23/energy-grid-investment/",
    "https://fortune.com/article/ai-work-outlook/",
    "https://www.fastcompany.com/91234567/sustainable-packaging-design",
    "https://www.businessinsider.com/cloud-infrastructure-spending-2026-12",
    "https://markets.businessinsider.com/news/stocks/bond-yields-outlook-2026-12",
    "https://www.scientificamerican.com/article/exoplanet-atmosphere-data/",
    "https://www.vanityfair.com/news/story/hollywood-studio-economics",
    "https://nymag.com/intelligencer/article/2026/12/urban-transit-funding.html",
    "https://foreignpolicy.com/2026/12/23/maritime-trade-corridors/",
    "https://www.scmp.com/economy/article/3291234/asian-manufacturing-outlook",
    "https://asia.nikkei.com/Economy/Trade/regional-trade-agreement",
    "https://www.latimes.com/california/story/2026-12-23/water-conservation-plan",
    "https://www.theglobeandmail.com/business/article-clean-energy-exports/",
    "https://www.project-syndicate.org/commentary/global-macro-policy-2026-12",
    "https://www.thehindu.com/news/international/summit-agreement/article69012345.ece",
    "https://www.newstatesman.com/world/2026/12/european-industrial-strategy",
    "https://www.marketwatch.com/story/treasury-market-outlook-2026",
    "https://www.inc.com/reporter/small-business-growth-outlook.html",
    "https://www.newscientist.com/article/2461234-arctic-ice-study/",
    "https://www.barrons.com/articles/industrial-stocks-outlook-12345",
    "https://www.caixinglobal.com/2026-12-23/ev-battery-exports-102212345.html",
  ];
  for (const url of accepted) {
    assert.equal(reviewedArticle(url), true, `Expected reviewedArticle(${url}) === true`);
  }

  const rejected = [
    "https://www.ft.com/content/12345678-1234-1234-1234-1234567890ab",
    "https://www.wsj.com/articles/market-story-12345",
    "https://www.washingtonpost.com/business/2026/12/23/economy-report/",
    "http://www.bbc.com/news/articles/c123456",
    "https://www.bbc.com/news/articles/c123456?at_medium=RSS",
    "https://www.bbc.com/news/articles/c123456#top",
    "https://www.nytimes.com/2026/12/23/science/preview/story.html",
    "https://www.wired.com/members/story/foo",
    "https://www.wired.com/subscribe/annual",
    "https://www.reuters.com/world/item",
    "https://apnews.com/article/item",
    "https://fortune.com/article/free",
  ];
  for (const url of rejected) {
    assert.equal(reviewedArticle(url), false, `Expected reviewedArticle(${url}) === false`);
  }
});

test("VERIFIED_PUBLISHER_HOST_ALIASES and SHARED_MULTI_TENANT_HOSTS stay 100% synced between TS and Python", () => {
  const pySrc = fs.readFileSync(
    path.join(REPO_ROOT, "backend/apps/discovery/public_metadata.py"),
    "utf8",
  );
  const aliasBlock = /VERIFIED_PUBLISHER_HOST_ALIASES[^=]*=\s*\{([\s\S]*?)\}/.exec(pySrc);
  assert.ok(aliasBlock, "Could not locate VERIFIED_PUBLISHER_HOST_ALIASES in public_metadata.py");
  const pyAliases = {};
  for (const match of aliasBlock[1].matchAll(/"([^"]+)"\s*:\s*"([^"]+)"/g)) {
    pyAliases[match[1]] = match[2];
  }
  assert.deepEqual(pyAliases, VERIFIED_PUBLISHER_HOST_ALIASES);

  const sharedBlock = /SHARED_MULTI_TENANT_HOSTS[^=]*=\s*frozenset\(\s*\{([\s\S]*?)\}\s*\)/.exec(pySrc);
  assert.ok(sharedBlock, "Could not locate SHARED_MULTI_TENANT_HOSTS in public_metadata.py");
  const pyShared = [...sharedBlock[1].matchAll(/"([^"]+)"/g)].map(m => m[1]).sort();
  assert.deepEqual(pyShared, [...SHARED_MULTI_TENANT_HOSTS].sort());
});
