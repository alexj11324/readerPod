/**
 * Discover 3-Stage Ranking Funnel, Editorial Reach Calibration & Evergreen Interleaving
 * (ADR-1037 / FR-024).
 *
 * Design invariants:
 * - ADR-0299: Editorial reach and calibrated quality weights are source-directory attributes
 *   completely independent of `operatingPolicy.publisher_tiers.top_publishers` and exposure
 *   ceilings. Zero score boosts, minimum quotas, or reserved allocations are tied to
 *   `top_publishers` or excluded publishers.
 * - ADR-0294: `interleaveDiscoverHomePools` is a pure, deterministic 1:1 permutation of its
 *   input (zero dropped items, zero duplicated items, zero synthetic padding) so single-pager
 *   Home Scan (`home.1.*`) cursors stay deterministic and traverse 100% of inventory.
 * - ADR-0014: Pure deterministic edge computation with zero background AI calls.
 * - ADR-0301: Never touches or reads `discover_owner_paywall.json`.
 */

import { canonicalDiscoverPublisherHost } from "./discover-exposure";
import { isArchive } from "./public-reading";
import type { DiscoverCatalogArticle, UserSignalProfile } from "./discover";

export type EditorialReach =
  | "global_mainstream"
  | "flagship_longform"
  | "specialist_beat"
  | "regional_niche";

export interface CalibratedSourceEditorialProfile {
  readonly qualityWeight: number;
  readonly editorialReach: EditorialReach;
}

export const EDITORIAL_REACH_MULTIPLIERS: Readonly<Record<EditorialReach, number>> = {
  global_mainstream: 1.0,
  flagship_longform: 1.0,
  specialist_beat: 0.94,
  regional_niche: 0.78,
};

export const EFFECTIVE_QUALITY_JEV_WEIGHT = 0.58;
export const EFFECTIVE_QUALITY_SOURCE_WEIGHT = 0.42;

export const FLAGSHIP_EVERGREEN_MIN_QUALITY_WEIGHT = 0.92;
export const FLAGSHIP_EVERGREEN_MIN_JEV_SCORE = 0.72;
export const FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR = 0.60;
export const STANDARD_EVERGREEN_FRESHNESS_FLOOR = 0.35;

export const REGIONAL_NICHE_WINDOW_SIZE = 12;
export const REGIONAL_NICHE_COLD_START_MAX_PER_WINDOW = 1;

const ARCHIVE_WINDOW_MS = 7 * 86400_000;
const PUBLISHER_SPREAD_BLOCK_SIZE = 20;

const RANKING_HOST_ALIASES: Readonly<Record<string, string>> = {
  "make-it.cnbc.com": "cnbc.com",
  "markets.businessinsider.com": "businessinsider.com",
  "uk.businessinsider.com": "businessinsider.com",
  "projects.propublica.org": "propublica.org",
  "science.nasa.gov": "nasa.gov",
  "news.bbc.com": "bbc.com",
  "world.time.com": "time.com",
  "money.cnn.com": "cnn.com",
  "english.aljazeera.net": "aljazeera.com",
  "aljazeera.net": "aljazeera.com",
  "edition.theguardian.com": "theguardian.com",
  "blog.theparisreview.org": "theparisreview.org",
  "blog.pragmaticengineer.com": "newsletter.pragmaticengineer.com",
  "en.meduza.io": "meduza.io",
  "mongabay.com": "news.mongabay.com",
};

const p = (qualityWeight: number, editorialReach: EditorialReach): CalibratedSourceEditorialProfile => ({
  qualityWeight,
  editorialReach,
});

/**
 * Single-source normalized host calibration registry covering `CURATED_DISCOVER_SOURCES`,
 * `PUBLISHER_FEEDS`, `PUBLICATION_INDEXES`, live `current.json`, and major Django/index domains.
 *
 * Applied at ranking and recommendation time so BOTH freshly captured items AND carried-forward
 * items in R2 `discover/publication/v1/current.json` immediately receive calibrated weights
 * and editorial reach without waiting for a recrawl.
 */
export const CALIBRATED_DOMAIN_EDITORIAL_PROFILES: Readonly<Record<string, CalibratedSourceEditorialProfile>> = {
  // --- Global Mainstream (0.90 - 0.96) ---
  "aljazeera.com": p(0.93, "global_mainstream"),
  "apnews.com": p(0.95, "global_mainstream"),
  "arstechnica.com": p(0.93, "global_mainstream"),
  "asia.nikkei.com": p(0.91, "global_mainstream"),
  "axios.com": p(0.92, "global_mainstream"),
  "barrons.com": p(0.92, "global_mainstream"),
  "bbc.com": p(0.95, "global_mainstream"),
  "bloomberg.com": p(0.95, "global_mainstream"),
  "businessinsider.com": p(0.90, "global_mainstream"),
  "caixinglobal.com": p(0.90, "global_mainstream"),
  "cbsnews.com": p(0.93, "global_mainstream"),
  "cnbc.com": p(0.93, "global_mainstream"),
  "cnn.com": p(0.92, "global_mainstream"),
  "dw.com": p(0.92, "global_mainstream"),
  "economist.com": p(0.96, "global_mainstream"),
  "fastcompany.com": p(0.91, "global_mainstream"),
  "forbes.com": p(0.90, "global_mainstream"),
  "foreignaffairs.com": p(0.94, "global_mainstream"),
  "foreignpolicy.com": p(0.92, "global_mainstream"),
  "fortune.com": p(0.91, "global_mainstream"),
  "france24.com": p(0.92, "global_mainstream"),
  "ft.com": p(0.95, "global_mainstream"),
  "hbr.org": p(0.93, "global_mainstream"),
  "inc.com": p(0.90, "global_mainstream"),
  "latimes.com": p(0.91, "global_mainstream"),
  "marketwatch.com": p(0.90, "global_mainstream"),
  "nasa.gov": p(0.92, "global_mainstream"),
  "nationalgeographic.com": p(0.93, "global_mainstream"),
  "nature.com": p(0.96, "global_mainstream"),
  "newrepublic.com": p(0.91, "global_mainstream"),
  "newscientist.com": p(0.92, "global_mainstream"),
  "newstatesman.com": p(0.91, "global_mainstream"),
  "newyorker.com": p(0.96, "global_mainstream"),
  "npr.org": p(0.94, "global_mainstream"),
  "nymag.com": p(0.92, "global_mainstream"),
  "nytimes.com": p(0.96, "global_mainstream"),
  "pbs.org": p(0.94, "global_mainstream"),
  "podcasts.apple.com": p(0.90, "global_mainstream"),
  "politico.com": p(0.92, "global_mainstream"),
  "project-syndicate.org": p(0.91, "global_mainstream"),
  "propublica.org": p(0.95, "global_mainstream"),
  "reuters.com": p(0.95, "global_mainstream"),
  "science.org": p(0.95, "global_mainstream"),
  "scientificamerican.com": p(0.94, "global_mainstream"),
  "scmp.com": p(0.90, "global_mainstream"),
  "semafor.com": p(0.92, "global_mainstream"),
  "smithsonianmag.com": p(0.93, "global_mainstream"),
  "statnews.com": p(0.92, "global_mainstream"),
  "techcrunch.com": p(0.92, "global_mainstream"),
  "technologyreview.com": p(0.95, "global_mainstream"),
  "theatlantic.com": p(0.96, "global_mainstream"),
  "theconversation.com": p(0.91, "global_mainstream"),
  "theglobeandmail.com": p(0.91, "global_mainstream"),
  "theguardian.com": p(0.96, "global_mainstream"),
  "thehindu.com": p(0.90, "global_mainstream"),
  "theinformation.com": p(0.93, "global_mainstream"),
  "theverge.com": p(0.92, "global_mainstream"),
  "time.com": p(0.93, "global_mainstream"),
  "vanityfair.com": p(0.92, "global_mainstream"),
  "variety.com": p(0.91, "global_mainstream"),
  "venturebeat.com": p(0.90, "global_mainstream"),
  "vox.com": p(0.90, "global_mainstream"),
  "washingtonpost.com": p(0.94, "global_mainstream"),
  "wired.com": p(0.94, "global_mainstream"),
  "wsj.com": p(0.95, "global_mainstream"),

  // --- Flagship Longform (0.92 - 0.99) ---
  "acoup.blog": p(0.92, "flagship_longform"),
  "aeon.co": p(0.98, "flagship_longform"),
  "aldaily.com": p(0.94, "flagship_longform"),
  "asimov.press": p(0.96, "flagship_longform"),
  "asteriskmag.com": p(0.95, "flagship_longform"),
  "construction-physics.com": p(0.95, "flagship_longform"),
  "daily.jstor.org": p(0.93, "flagship_longform"),
  "experimental-history.com": p(0.93, "flagship_longform"),
  "guernicamag.com": p(0.92, "flagship_longform"),
  "gwern.net": p(0.94, "flagship_longform"),
  "harpers.org": p(0.96, "flagship_longform"),
  "hedgehogreview.com": p(0.93, "flagship_longform"),
  "knowablemagazine.org": p(0.94, "flagship_longform"),
  "longreads.com": p(0.95, "flagship_longform"),
  "lrb.co.uk": p(0.96, "flagship_longform"),
  "nautil.us": p(0.93, "flagship_longform"),
  "noemamag.com": p(0.96, "flagship_longform"),
  "nplusonemag.com": p(0.93, "flagship_longform"),
  "nybooks.com": p(0.96, "flagship_longform"),
  "ourworldindata.org": p(0.94, "flagship_longform"),
  "palladiummag.com": p(0.92, "flagship_longform"),
  "paulgraham.com": p(0.97, "flagship_longform"),
  "psyche.co": p(0.93, "flagship_longform"),
  "publicdomainreview.org": p(0.95, "flagship_longform"),
  "pudding.cool": p(0.94, "flagship_longform"),
  "quantamagazine.org": p(0.99, "flagship_longform"),
  "rootsofprogress.org": p(0.95, "flagship_longform"),
  "slatestarcodex.com": p(0.94, "flagship_longform"),
  "stratechery.com": p(0.96, "flagship_longform"),
  "sundaylongread.com": p(0.92, "flagship_longform"),
  "theamericanscholar.org": p(0.94, "flagship_longform"),
  "thebaffler.com": p(0.93, "flagship_longform"),
  "thebrowser.com": p(0.93, "flagship_longform"),
  "thedriftmag.com": p(0.92, "flagship_longform"),
  "themarginalian.org": p(0.95, "flagship_longform"),
  "thenewatlantis.com": p(0.93, "flagship_longform"),
  "theparisreview.org": p(0.96, "flagship_longform"),
  "thepointmag.com": p(0.92, "flagship_longform"),
  "undark.org": p(0.93, "flagship_longform"),
  "waitbutwhy.com": p(0.97, "flagship_longform"),
  "worksinprogress.co": p(0.98, "flagship_longform"),

  // --- Specialist Beat (0.80 - 0.90) ---
  "101cookbooks.com": p(0.81, "specialist_beat"),
  "9to5mac.com": p(0.84, "specialist_beat"),
  "adamtooze.substack.com": p(0.89, "specialist_beat"),
  "afterbabel.com": p(0.87, "specialist_beat"),
  "alyssarosenzweig.ca": p(0.86, "specialist_beat"),
  "andrewskurka.com": p(0.81, "specialist_beat"),
  "ascii.textfiles.com": p(0.83, "specialist_beat"),
  "astralcodexten.com": p(0.90, "specialist_beat"),
  "awfulannouncing.com": p(0.81, "specialist_beat"),
  "bellingcat.com": p(0.89, "specialist_beat"),
  "ben-evans.com": p(0.90, "specialist_beat"),
  "berthub.eu": p(0.86, "specialist_beat"),
  "blog.cryptographyengineering.com": p(0.89, "specialist_beat"),
  "blog.jim-nielsen.com": p(0.84, "specialist_beat"),
  "brandur.org": p(0.88, "specialist_beat"),
  "calnewport.com": p(0.89, "specialist_beat"),
  "carbonbrief.org": p(0.89, "specialist_beat"),
  "centauri-dreams.org": p(0.85, "specialist_beat"),
  "citizenlab.ca": p(0.87, "specialist_beat"),
  "codastory.com": p(0.84, "specialist_beat"),
  "computer.rip": p(0.84, "specialist_beat"),
  "daily.bandcamp.com": p(0.84, "specialist_beat"),
  "danluu.com": p(0.89, "specialist_beat"),
  "daringfireball.net": p(0.87, "specialist_beat"),
  "deansas.org": p(0.80, "specialist_beat"),
  "democracynow.org": p(0.82, "specialist_beat"),
  "dropsitenews.com": p(0.83, "specialist_beat"),
  "e360.yale.edu": p(0.89, "specialist_beat"),
  "ecfr.eu": p(0.84, "specialist_beat"),
  "eff.org": p(0.88, "specialist_beat"),
  "eli.thegreenplace.net": p(0.87, "specialist_beat"),
  "emilesilvis.com": p(0.80, "specialist_beat"),
  "feld.com": p(0.84, "specialist_beat"),
  "fs.blog": p(0.88, "specialist_beat"),
  "grist.org": p(0.86, "specialist_beat"),
  "herbertlui.net": p(0.82, "specialist_beat"),
  "honest-broker.com": p(0.87, "specialist_beat"),
  "interconnected.org": p(0.86, "specialist_beat"),
  "jacobian.org": p(0.85, "specialist_beat"),
  "jeffgeerling.com": p(0.85, "specialist_beat"),
  "jefftk.com": p(0.82, "specialist_beat"),
  "joelonsoftware.com": p(0.89, "specialist_beat"),
  "joshwcomeau.com": p(0.88, "specialist_beat"),
  "justsecurity.org": p(0.87, "specialist_beat"),
  "jvns.ca": p(0.89, "specialist_beat"),
  "kagi.com": p(0.85, "specialist_beat"),
  "kffhealthnews.org": p(0.88, "specialist_beat"),
  "krebsonsecurity.com": p(0.89, "specialist_beat"),
  "latent.space": p(0.87, "specialist_beat"),
  "lemire.me": p(0.87, "specialist_beat"),
  "lennysnewsletter.com": p(0.87, "specialist_beat"),
  "lesswrong.com": p(0.88, "specialist_beat"),
  "lethain.com": p(0.87, "specialist_beat"),
  "lilianweng.github.io": p(0.90, "specialist_beat"),
  "lobste.rs": p(0.87, "specialist_beat"),
  "marginalrevolution.com": p(0.88, "specialist_beat"),
  "martinfowler.com": p(0.90, "specialist_beat"),
  "mediagazer.com": p(0.86, "specialist_beat"),
  "medium.com": p(0.84, "specialist_beat"),
  "mtlynch.io": p(0.85, "specialist_beat"),
  "mubi.com": p(0.86, "specialist_beat"),
  "nateshivar.com": p(0.80, "specialist_beat"),
  "news.ycombinator.com": p(0.88, "specialist_beat"),
  "newsletter.pragmaticengineer.com": p(0.90, "specialist_beat"),
  "noahpinion.blog": p(0.88, "specialist_beat"),
  "opendemocracy.net": p(0.82, "specialist_beat"),
  "pluralistic.net": p(0.86, "specialist_beat"),
  "post.substack.com": p(0.85, "specialist_beat"),
  "practical.engineering": p(0.86, "specialist_beat"),
  "research.swtch.com": p(0.89, "specialist_beat"),
  "responsiblestatecraft.org": p(0.84, "specialist_beat"),
  "restofworld.org": p(0.89, "specialist_beat"),
  "robert-twentyman.co.uk": p(0.80, "specialist_beat"),
  "schneier.com": p(0.88, "specialist_beat"),
  "sciencebasedmedicine.org": p(0.85, "specialist_beat"),
  "seangoedecke.com": p(0.85, "specialist_beat"),
  "securityweek.com": p(0.84, "specialist_beat"),
  "simonwillison.net": p(0.90, "specialist_beat"),
  "sinocism.com": p(0.87, "specialist_beat"),
  "slowboring.com": p(0.87, "specialist_beat"),
  "smittenkitchen.com": p(0.82, "specialist_beat"),
  "steveblank.com": p(0.86, "specialist_beat"),
  "tatako.com": p(0.80, "specialist_beat"),
  "techmeme.com": p(0.88, "specialist_beat"),
  "thebulwark.com": p(0.85, "specialist_beat"),
  "theconvivialsociety.substack.com": p(0.85, "specialist_beat"),
  "thediff.co": p(0.89, "specialist_beat"),
  "theintercept.com": p(0.86, "specialist_beat"),
  "themarkup.org": p(0.89, "specialist_beat"),
  "themarshallproject.org": p(0.89, "specialist_beat"),
  "theoo.dev": p(0.82, "specialist_beat"),
  "thisiscolossal.com": p(0.85, "specialist_beat"),
  "thomasrigby.com": p(0.80, "specialist_beat"),
  "tonsky.me": p(0.87, "specialist_beat"),
  "tuios.dev": p(0.82, "specialist_beat"),
  "universetoday.com": p(0.85, "specialist_beat"),
  "vitalik.ca": p(0.87, "specialist_beat"),
  "volts.wtf": p(0.87, "specialist_beat"),
  "web3isgoinggreat.com": p(0.85, "specialist_beat"),
  "xworkmind.com": p(0.84, "specialist_beat"),
  "yaleclimateconnections.org": p(0.86, "specialist_beat"),

  // --- Regional / Niche (0.68 - 0.76) ---
  "news.mongabay.com": p(0.76, "regional_niche"),
  "thenewhumanitarian.org": p(0.75, "regional_niche"),
  "meduza.io": p(0.74, "regional_niche"),
  "kyivindependent.com": p(0.74, "regional_niche"),
  "thenarwhal.ca": p(0.74, "regional_niche"),
  "africasacountry.com": p(0.74, "regional_niche"),
  "eurozine.com": p(0.74, "regional_niche"),
  "dialogue.earth": p(0.74, "regional_niche"),
  "betakit.com": p(0.74, "regional_niche"),
  "mg.co.za": p(0.73, "regional_niche"),
  "themoscowtimes.com": p(0.73, "regional_niche"),
  "rferl.org": p(0.73, "regional_niche"),
  "balkaninsight.com": p(0.73, "regional_niche"),
  "hongkongfp.com": p(0.73, "regional_niche"),
  "aspistrategist.org.au": p(0.73, "regional_niche"),
  "madamasr.com": p(0.73, "regional_niche"),
  "cleanenergywire.org": p(0.73, "regional_niche"),
  "thequietus.com": p(0.72, "regional_niche"),
  "globalvoices.org": p(0.72, "regional_niche"),
  "vittlesmagazine.com": p(0.72, "regional_niche"),
  "twocoatsofpaint.com": p(0.70, "regional_niche"),
  "aquariumdrunkard.com": p(0.70, "regional_niche"),
  "3ammagazine.com": p(0.70, "regional_niche"),
  "angrymetalguy.com": p(0.68, "regional_niche"),
};

const RANKING_HOST_CACHE_MAX = 4096;
const RANKING_HOST_MAX_INPUT_LEN = 512;
const rankingHostCache = new Map<string, string>();

export function normalizeRankingHost(rawHost: string | null | undefined): string {
  if (!rawHost || typeof rawHost !== "string") return "";
  if (rawHost.length <= RANKING_HOST_MAX_INPUT_LEN) {
    const cached = rankingHostCache.get(rawHost);
    if (cached !== undefined) return cached;
  }
  const canonical = canonicalDiscoverPublisherHost(rawHost);
  const resolved = !canonical
    ? ""
    : Object.hasOwn(RANKING_HOST_ALIASES, canonical)
      ? RANKING_HOST_ALIASES[canonical]
      : canonical;
  if (rawHost.length <= RANKING_HOST_MAX_INPUT_LEN) {
    if (rankingHostCache.size >= RANKING_HOST_CACHE_MAX) rankingHostCache.clear();
    rankingHostCache.set(rawHost, resolved);
  }
  return resolved;
}

export function resolveRankingItemHost(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain">,
): string {
  if (typeof item.canonical_url === "string" && item.canonical_url.trim()) {
    try {
      const parsed = new URL(item.canonical_url.trim());
      if (parsed.hostname && parsed.hostname.includes(".")) {
        const normalized = normalizeRankingHost(parsed.hostname);
        if (normalized) return normalized;
      }
    } catch {
      // Fall through to source_domain
    }
  }
  return normalizeRankingHost(item.source_domain);
}

export function lookupCalibratedEditorialProfile(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain">,
): CalibratedSourceEditorialProfile | null {
  const host = resolveRankingItemHost(item);
  if (host && Object.hasOwn(CALIBRATED_DOMAIN_EDITORIAL_PROFILES, host)) {
    return CALIBRATED_DOMAIN_EDITORIAL_PROFILES[host];
  }
  return null;
}

export interface PrecomputedRankingItemSignals {
  rankingHost: string;
  calibratedQualityWeight: number;
  editorialReach: EditorialReach;
  flagshipEvergreen: boolean;
}

export function precomputeRankingItemSignals(
  item: Pick<
    DiscoverCatalogArticle,
    | "canonical_url"
    | "source_domain"
    | "quality_weight"
    | "content_kind"
    | "jev_assessed"
    | "jev_triage_action"
    | "jev_timeliness_type"
    | "jev_composite_score"
  >,
): PrecomputedRankingItemSignals {
  const rankingHost = resolveRankingItemHost(item);
  const calibrated =
    rankingHost && Object.hasOwn(CALIBRATED_DOMAIN_EDITORIAL_PROFILES, rankingHost)
      ? CALIBRATED_DOMAIN_EDITORIAL_PROFILES[rankingHost]
      : null;
  let calibratedQualityWeight: number;
  if (calibrated) {
    calibratedQualityWeight = calibrated.qualityWeight;
  } else {
    const fallback =
      typeof item.quality_weight === "number" && Number.isFinite(item.quality_weight)
        ? item.quality_weight
        : 0.80;
    calibratedQualityWeight = Math.max(0, Math.min(1.0, fallback));
  }
  const editorialReach: EditorialReach = calibrated
    ? calibrated.editorialReach
    : item.content_kind === "podcast_episode"
      ? "global_mainstream"
      : "specialist_beat";
  const flagshipEvergreen =
    isJevVerifiedForRanking(item) &&
    item.jev_triage_action !== "downrank" &&
    item.jev_triage_action !== "suppress_from_discover" &&
    item.jev_triage_action !== "uncertain" &&
    item.jev_timeliness_type === "evergreen_deep" &&
    item.jev_composite_score! >= FLAGSHIP_EVERGREEN_MIN_JEV_SCORE &&
    calibratedQualityWeight >= FLAGSHIP_EVERGREEN_MIN_QUALITY_WEIGHT &&
    editorialReach !== "regional_niche";
  return {
    rankingHost,
    calibratedQualityWeight,
    editorialReach,
    flagshipEvergreen,
  };
}

export function resolveCalibratedQualityWeight(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain" | "quality_weight">,
): number {
  const calibrated = lookupCalibratedEditorialProfile(item);
  if (calibrated) return calibrated.qualityWeight;
  // Preserve exact caller-supplied quality_weight (including 0 in freshness-only property tests).
  const fallback =
    typeof item.quality_weight === "number" && Number.isFinite(item.quality_weight)
      ? item.quality_weight
      : 0.80;
  return Math.max(0, Math.min(1.0, fallback));
}

export function resolveEditorialReach(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain" | "content_kind">,
): EditorialReach {
  const calibrated = lookupCalibratedEditorialProfile(item);
  if (calibrated) return calibrated.editorialReach;
  if (item.content_kind === "podcast_episode") return "global_mainstream";
  return "specialist_beat";
}

export function isJevVerifiedForRanking(
  item: Pick<DiscoverCatalogArticle, "jev_assessed" | "jev_composite_score" | "jev_triage_action">,
): boolean {
  return (
    item.jev_assessed === true &&
    typeof item.jev_composite_score === "number" &&
    Number.isFinite(item.jev_composite_score) &&
    item.jev_triage_action !== "unassessed"
  );
}

export function isFlagshipEvergreen(
  item: Pick<
    DiscoverCatalogArticle,
    | "canonical_url"
    | "source_domain"
    | "quality_weight"
    | "content_kind"
    | "jev_assessed"
    | "jev_triage_action"
    | "jev_timeliness_type"
    | "jev_composite_score"
  >,
): boolean {
  if (!isJevVerifiedForRanking(item)) return false;
  if (
    item.jev_triage_action === "downrank" ||
    item.jev_triage_action === "suppress_from_discover" ||
    item.jev_triage_action === "uncertain"
  ) {
    return false;
  }
  if (item.jev_timeliness_type !== "evergreen_deep") return false;
  if (item.jev_composite_score! < FLAGSHIP_EVERGREEN_MIN_JEV_SCORE) return false;
  const calibratedQw = resolveCalibratedQualityWeight(item);
  if (calibratedQw < FLAGSHIP_EVERGREEN_MIN_QUALITY_WEIGHT) return false;
  return resolveEditorialReach(item) !== "regional_niche";
}

export function buildPositiveSourceHostSet(profile: UserSignalProfile | null): ReadonlySet<string> | null {
  const weights = profile?.source_weights;
  if (!weights) return null;
  const set = new Set<string>();
  for (const [key, value] of Object.entries(weights)) {
    if (value > 0) {
      const normalized = normalizeRankingHost(key);
      if (normalized) set.add(normalized);
    }
  }
  return set;
}

function hasPositiveSourceAffinity(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain">,
  profile: UserSignalProfile | null,
  precomputedHost?: string,
  precomputedPositiveSourceHosts?: ReadonlySet<string> | null,
): boolean {
  const weights = profile?.source_weights;
  if (!weights) return false;
  const rawDomain = (item.source_domain || "").trim().toLowerCase();
  if (rawDomain && (weights[rawDomain] ?? 0) > 0) return true;
  const normalizedHost = precomputedHost !== undefined ? precomputedHost : resolveRankingItemHost(item);
  if (!normalizedHost) return false;
  if ((weights[normalizedHost] ?? 0) > 0) return true;
  if (precomputedPositiveSourceHosts !== undefined) {
    return precomputedPositiveSourceHosts !== null && precomputedPositiveSourceHosts.has(normalizedHost);
  }
  for (const [key, value] of Object.entries(weights)) {
    if (value > 0 && normalizeRankingHost(key) === normalizedHost) return true;
  }
  return false;
}

export function hasPositiveUserAffinityForItem(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain" | "topics">,
  reach: EditorialReach,
  preferredTopics: ReadonlySet<string>,
  profile: UserSignalProfile | null,
  precomputedHost?: string,
  precomputedPositiveSourceHosts?: ReadonlySet<string> | null,
): boolean {
  if (hasPositiveSourceAffinity(item, profile, precomputedHost, precomputedPositiveSourceHosts)) return true;

  const topicWeights = profile?.topic_weights;
  const hasTopicPreference = (topic: string): boolean => {
    const normalized = topic.trim().toLowerCase();
    if (!normalized) return false;
    return preferredTopics.has(normalized) || (topicWeights?.[normalized] ?? 0) > 0;
  };

  if (Array.isArray(item.topics)) {
    for (const topic of item.topics) {
      if (hasTopicPreference(topic)) return true;
    }
  }

  if (reach === "regional_niche") {
    if (hasTopicPreference("world") || hasTopicPreference("geopolitics")) {
      return true;
    }
  }

  return false;
}

export function computeEditorialReachMultiplier(
  item: Pick<DiscoverCatalogArticle, "canonical_url" | "source_domain" | "topics">,
  reach: EditorialReach,
  preferredTopics: ReadonlySet<string>,
  profile: UserSignalProfile | null,
  precomputedHost?: string,
  precomputedPositiveSourceHosts?: ReadonlySet<string> | null,
): number {
  if (reach === "global_mainstream" || reach === "flagship_longform") {
    return 1.0;
  }
  if (hasPositiveUserAffinityForItem(item, reach, preferredTopics, profile, precomputedHost, precomputedPositiveSourceHosts)) {
    return 1.0;
  }
  return EDITORIAL_REACH_MULTIPLIERS[reach];
}

export function recommendationValueScore(
  item: Pick<
    DiscoverCatalogArticle,
    | "canonical_url"
    | "source_domain"
    | "quality_weight"
    | "content_kind"
    | "jev_assessed"
    | "jev_triage_action"
    | "jev_composite_score"
  >,
): number {
  const calibratedQw = resolveCalibratedQualityWeight(item);
  const reach = resolveEditorialReach(item);
  const reachMultiplier = EDITORIAL_REACH_MULTIPLIERS[reach];
  // Match scoreArticleHybridDetailed: unassessed candidates use the conservative scaled prior
  // `calibratedQw * 0.72` directly so they never invert above Jev-verified articles.
  const effectiveQuality = isJevVerifiedForRanking(item)
    ? item.jev_composite_score! * EFFECTIVE_QUALITY_JEV_WEIGHT + calibratedQw * EFFECTIVE_QUALITY_SOURCE_WEIGHT
    : calibratedQw * 0.72;
  const downrankFactor =
    item.jev_triage_action === "downrank"
      ? 0.45
      : item.jev_triage_action === "uncertain"
        ? 0.82
        : 1.0;
  return Number((effectiveQuality * reachMultiplier * downrankFactor).toFixed(6));
}

/**
 * Recommendation ranking comparator wired into `daily-reading.ts` (replacing `compareValue`).
 *
 * Keeps stale non-evergreen news (`isArchive(item) && !isFlagshipEvergreen(item)`) behind fresh
 * items while allowing flagship `evergreen_deep` essays (*Works in Progress*, *Aeon*, *Quanta*,
 * etc.) to compete on calibrated quality and reach alongside fresh articles instead of being
 * hard-dumped behind 500+ regional wires.
 */
export function compareRecommendationValue(
  a: DiscoverCatalogArticle,
  b: DiscoverCatalogArticle,
): number {
  const aStaleNonEvergreen = isArchive(a) && !isFlagshipEvergreen(a);
  const bStaleNonEvergreen = isArchive(b) && !isFlagshipEvergreen(b);
  if (aStaleNonEvergreen !== bStaleNonEvergreen) {
    return Number(aStaleNonEvergreen) - Number(bStaleNonEvergreen);
  }
  const scoreDiff = recommendationValueScore(b) - recommendationValueScore(a);
  if (scoreDiff !== 0) return scoreDiff;
  return a.canonical_url.localeCompare(b.canonical_url);
}

function isArchiveAt(item: DiscoverCatalogArticle, nowMs: number): boolean {
  if (item.acquisition_lane === "priority" || item.acquisition_lane === "archive") return true;
  const publication = Date.parse(item.published_at || item.discovered_at || "");
  return Number.isFinite(publication) && nowMs - publication >= ARCHIVE_WINDOW_MS;
}

export type DiscoverHomePool = "fresh_mainstream" | "evergreen_flagship" | "personalized_and_specialist";

export interface HomeInterleaveOptions {
  nowMs: number;
  preferredTopics: ReadonlySet<string>;
  profile: UserSignalProfile | null;
  windowSize?: number;
  maxRegionalNichePerWindow?: number;
  resolveItemSignals?: (
    item: DiscoverCatalogArticle,
  ) => PrecomputedRankingItemSignals & { rawPublishedOrDiscoveredMs?: number };
}

interface PoolItem<T> {
  entry: T;
  inputIndex: number;
  publisher: string;
  guardedRegionalNiche: boolean;
  consumed: boolean;
}

interface PoolState<T> {
  items: PoolItem<T>[];
  head: number;
  remaining: number;
  byPublisher: Map<string, { indices: number[]; cursor: number }>;
  publishersInOrder: string[];
}

function createPoolState<T>(): PoolState<T> {
  return {
    items: [],
    head: 0,
    remaining: 0,
    byPublisher: new Map(),
    publishersInOrder: [],
  };
}

function pushPoolItem<T>(pool: PoolState<T>, item: PoolItem<T>): void {
  const idx = pool.items.length;
  pool.items.push(item);
  pool.remaining += 1;
  let pubBucket = pool.byPublisher.get(item.publisher);
  if (!pubBucket) {
    pubBucket = { indices: [], cursor: 0 };
    pool.byPublisher.set(item.publisher, pubBucket);
    pool.publishersInOrder.push(item.publisher);
  }
  pubBucket.indices.push(idx);
}

function advancePoolHead<T>(pool: PoolState<T>): void {
  while (pool.head < pool.items.length && pool.items[pool.head].consumed) {
    pool.head += 1;
  }
}

function nextPublisherIndex<T>(
  pool: PoolState<T>,
  bucket: { indices: number[]; cursor: number },
  allowGuardedRegional: boolean,
): number {
  while (bucket.cursor < bucket.indices.length && pool.items[bucket.indices[bucket.cursor]].consumed) {
    bucket.cursor += 1;
  }
  if (bucket.cursor >= bucket.indices.length) return -1;
  if (allowGuardedRegional) return bucket.indices[bucket.cursor];
  for (let i = bucket.cursor; i < bucket.indices.length; i += 1) {
    const idx = bucket.indices[i];
    const candidate = pool.items[idx];
    if (!candidate.consumed && !candidate.guardedRegionalNiche) return idx;
  }
  return -1;
}

function peekPoolCandidate<T>(
  pool: PoolState<T>,
  allowGuardedRegional: boolean,
  usedPublishersInBlock: ReadonlySet<string>,
  preferFreshPublisher: boolean,
): { pool: PoolState<T>; localIdx: number; item: PoolItem<T> } | null {
  if (pool.remaining === 0) return null;
  advancePoolHead(pool);
  if (pool.head >= pool.items.length) return null;

  const headItem = pool.items[pool.head];
  const headAllowedRegional = allowGuardedRegional || !headItem.guardedRegionalNiche;
  const headFreshPublisher = !preferFreshPublisher || !usedPublishersInBlock.has(headItem.publisher);
  if (headAllowedRegional && headFreshPublisher) {
    return { pool, localIdx: pool.head, item: headItem };
  }

  let bestIdx = -1;
  for (let i = 0; i < pool.publishersInOrder.length; i += 1) {
    const pub = pool.publishersInOrder[i];
    if (preferFreshPublisher && usedPublishersInBlock.has(pub)) continue;
    const bucket = pool.byPublisher.get(pub)!;
    const candidateIdx = nextPublisherIndex(pool, bucket, allowGuardedRegional);
    if (candidateIdx !== -1 && (bestIdx === -1 || candidateIdx < bestIdx)) {
      bestIdx = candidateIdx;
    }
  }

  if (bestIdx === -1) return null;
  return { pool, localIdx: bestIdx, item: pool.items[bestIdx] };
}

function consumePoolCandidate<T>(candidate: { pool: PoolState<T>; localIdx: number; item: PoolItem<T> }): PoolItem<T> {
  candidate.item.consumed = true;
  candidate.pool.remaining -= 1;
  if (candidate.localIdx === candidate.pool.head) {
    advancePoolHead(candidate.pool);
  }
  return candidate.item;
}

const ALL_POOLS: readonly DiscoverHomePool[] = [
  "fresh_mainstream",
  "evergreen_flagship",
  "personalized_and_specialist",
];

const STANDARD_CADENCE: readonly DiscoverHomePool[] = [
  "fresh_mainstream",
  "fresh_mainstream",
  "evergreen_flagship",
  "personalized_and_specialist",
];

const EVERGREEN_LEAD_BLOCK0_CADENCE: readonly DiscoverHomePool[] = [
  "evergreen_flagship",
  "fresh_mainstream",
  "fresh_mainstream",
  "personalized_and_specialist",
];

/**
 * Stage 3 deterministic 3-pool Home interleaver (ADR-1037 / FR-024).
 *
 * Guarantees:
 * - Pure deterministic 1:1 permutation (`output.length === entries.length`, exact item set).
 * - Repeating 4-card cadence `[fresh_mainstream, fresh_mainstream, evergreen_flagship, personalized_and_specialist]`
 *   (opening block 0 with `[evergreen_flagship, fresh_mainstream, fresh_mainstream, personalized_and_specialist]`
 *   only when an unguarded flagship evergreen legitimately won `#1` overall in Stage 2).
 * - Graceful highest-ranked fallback across remaining pools when a cadence pool empties (zero
 *   forced padding, preserving Stage 2 exposure-fatigue rotation when Pool A is absent).
 * - Uniform per-20-card publisher spread (independent of `operatingPolicy.publisher_tiers.top_publishers`)
 *   so downstream ADR-0299 `discoverWindows` does not collapse Pool B into a single publisher.
 * - Cold-start regional-niche diversity guard: at most `maxRegionalNichePerWindow` (default 1)
 *   unaffinitized `regional_niche` item per `windowSize` (default 12) window, deferring excess
 *   items to later windows and never dropping them.
 */
export function interleaveDiscoverHomePools<
  T extends { item: DiscoverCatalogArticle; score?: number; rawScore?: number },
>(
  entries: readonly T[],
  options: HomeInterleaveOptions,
): T[] {
  if (entries.length <= 1) return [...entries];

  const windowSize = Math.max(1, options.windowSize ?? REGIONAL_NICHE_WINDOW_SIZE);
  const maxRegionalNichePerWindow = Math.max(
    0,
    options.maxRegionalNichePerWindow ?? REGIONAL_NICHE_COLD_START_MAX_PER_WINDOW,
  );

  const pools: Record<DiscoverHomePool, PoolState<T>> = {
    fresh_mainstream: createPoolState<T>(),
    evergreen_flagship: createPoolState<T>(),
    personalized_and_specialist: createPoolState<T>(),
  };
  // Exposure-fatigued items (seen/opened/saved, score < rawScore) are routed to a dedicated
  // deferred tail emitted strictly AFTER all non-fatigued items so Pool B/C cadence slots
  // never rescue a fatigued article ahead of unread items.
  const fatiguedTail = createPoolState<T>();

  let firstActivePool: DiscoverHomePool | null = null;
  let firstActiveGuarded = false;
  let activeCount = 0;

  const positiveSourceHosts = buildPositiveSourceHostSet(options.profile);
  for (let inputIndex = 0; inputIndex < entries.length; inputIndex += 1) {
    const entry = entries[inputIndex];
    const item = entry.item;
    const signals = options.resolveItemSignals?.(item);
    const reach = signals ? signals.editorialReach : resolveEditorialReach(item);
    const rankingHost = signals ? signals.rankingHost : resolveRankingItemHost(item);
    const hasAffinity = hasPositiveUserAffinityForItem(
      item,
      reach,
      options.preferredTopics,
      options.profile,
      rankingHost,
      positiveSourceHosts,
    );
    const flagshipEvergreen = signals ? signals.flagshipEvergreen : isFlagshipEvergreen(item);
    const archive =
      item.acquisition_lane === "priority" || item.acquisition_lane === "archive"
        ? true
        : signals?.rawPublishedOrDiscoveredMs !== undefined
          ? Number.isFinite(signals.rawPublishedOrDiscoveredMs) &&
            options.nowMs - signals.rawPublishedOrDiscoveredMs >= ARCHIVE_WINDOW_MS
          : isArchiveAt(item, options.nowMs);
    const publisher = rankingHost || (item.source_domain || "").toLowerCase();
    const guardedRegionalNiche = reach === "regional_niche" && !hasAffinity;
    const isExposureFatigued =
      typeof entry.score === "number" &&
      typeof entry.rawScore === "number" &&
      entry.score < entry.rawScore;

    if (isExposureFatigued) {
      pushPoolItem(fatiguedTail, {
        entry,
        inputIndex,
        publisher,
        guardedRegionalNiche,
        consumed: false,
      });
      continue;
    }

    const poolName: DiscoverHomePool = flagshipEvergreen
      ? "evergreen_flagship"
      : !archive && (reach === "global_mainstream" || reach === "flagship_longform")
        ? "fresh_mainstream"
        : "personalized_and_specialist";

    if (firstActivePool === null) {
      firstActivePool = poolName;
      firstActiveGuarded = guardedRegionalNiche;
    }
    activeCount += 1;

    pushPoolItem(pools[poolName], {
      entry,
      inputIndex,
      publisher,
      guardedRegionalNiche,
      consumed: false,
    });
  }

  const pickBestFallback = (
    excludePool: DiscoverHomePool,
    allowGuardedRegional: boolean,
  ) => {
    let best: { pool: PoolState<T>; localIdx: number; item: PoolItem<T> } | null = null;
    for (const poolName of ALL_POOLS) {
      if (poolName === excludePool) continue;
      const cand = peekPoolCandidate(pools[poolName], allowGuardedRegional, new Set(), false);
      if (cand && (!best || cand.item.inputIndex < best.item.inputIndex)) {
        best = cand;
      }
    }
    return best;
  };

  const selectForSlot = (
    desiredPool: DiscoverHomePool,
    allowGuardedRegional: boolean,
    usedPublishersInBlock: ReadonlySet<string>,
  ): PoolItem<T> | null => {
    const directFresh = peekPoolCandidate(pools[desiredPool], allowGuardedRegional, usedPublishersInBlock, true);
    if (directFresh) return consumePoolCandidate(directFresh);

    const directAny = peekPoolCandidate(pools[desiredPool], allowGuardedRegional, usedPublishersInBlock, false);
    if (directAny) return consumePoolCandidate(directAny);

    // Fallback selects the strictly highest-ranked remaining pool first (never jumping from
    // unread Pool A to a lower-ranked Pool C item solely for publisher spread), then applies
    // uniform publisher spread within that winning pool if available.
    const fallbackBest = pickBestFallback(desiredPool, allowGuardedRegional);
    if (!fallbackBest) return null;
    const withinWinningFresh = peekPoolCandidate(
      fallbackBest.pool,
      allowGuardedRegional,
      usedPublishersInBlock,
      true,
    );
    return consumePoolCandidate(withinWinningFresh ?? fallbackBest);
  };

  const output: T[] = [];
  const usedPublishersInBlock = new Set<string>();
  let regionalNicheInWindow = 0;
  const openWithEvergreen = firstActivePool === "evergreen_flagship" && !firstActiveGuarded;

  while (output.length < activeCount) {
    const pos = output.length;
    if (pos % windowSize === 0) {
      regionalNicheInWindow = 0;
    }
    if (pos % PUBLISHER_SPREAD_BLOCK_SIZE === 0) {
      usedPublishersInBlock.clear();
    }

    const cadence = pos < 4 && openWithEvergreen ? EVERGREEN_LEAD_BLOCK0_CADENCE : STANDARD_CADENCE;
    const desiredPool = cadence[pos % cadence.length];
    const allowGuardedRegionalNow = regionalNicheInWindow < maxRegionalNichePerWindow;

    let chosen = selectForSlot(desiredPool, allowGuardedRegionalNow, usedPublishersInBlock);
    if (!chosen && !allowGuardedRegionalNow) {
      // Only cold-start regional_niche items remain across active pools; never drop items.
      chosen = selectForSlot(desiredPool, true, usedPublishersInBlock);
    }

    if (!chosen) break;
    output.push(chosen.entry);
    if (chosen.publisher) usedPublishersInBlock.add(chosen.publisher);
    if (chosen.guardedRegionalNiche) regionalNicheInWindow += 1;
  }

  // Emit deferred exposure-fatigued tail strictly after all unread items in exact Stage 2 order
  // while continuing the cold-start 1-per-12 regional_niche guard whenever non-regional fatigued
  // items remain.
  while (fatiguedTail.remaining > 0) {
    const pos = output.length;
    if (pos % windowSize === 0) {
      regionalNicheInWindow = 0;
    }
    const allowGuardedRegionalNow = regionalNicheInWindow < maxRegionalNichePerWindow;
    const nextFatigued =
      peekPoolCandidate(fatiguedTail, allowGuardedRegionalNow, usedPublishersInBlock, false) ??
      peekPoolCandidate(fatiguedTail, true, usedPublishersInBlock, false);
    if (!nextFatigued) break;
    const chosen = consumePoolCandidate(nextFatigued);
    output.push(chosen.entry);
    if (chosen.guardedRegionalNiche) regionalNicheInWindow += 1;
  }

  return output;
}
