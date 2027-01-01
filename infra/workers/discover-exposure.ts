import { canonicalizeUrl } from "./article-identity";
import {
  DEFAULT_DISCOVER_OPERATING_POLICY,
  MAX_INDEPENDENT_DAILY_CAP,
  type DiscoverOperatingPolicy,
} from "./discover-operating-policy";

export type ExposureCard = { canonical_url?: unknown; url?: unknown; content_kind?: unknown };
type Origin = { domain: string; sourceCategory?: string; isLinkAggregator?: boolean };
type Choice<T> = { card: T; key: string; publisher: string; ceiling: number; independent: boolean };
export type DiscoverRecommendations = {
  day: string;
  keys: string[];
  // Keep slots already issued even if their work becomes non-recommendable.
  independent: Record<string, string[]>;
  // Optional recorded cap when a hot-updated non-default cap was active during issuance.
  independent_daily_cap?: number;
};

const ALIASES: Readonly<Record<string, string>> = {
  "bbc.co.uk": "bbc.com",
  "news.bbc.co.uk": "bbc.com",
  "bbci.co.uk": "bbc.com",
  "edition.cnn.com": "cnn.com",
  "amp.cnn.com": "cnn.com",
  "m.medium.com": "medium.com",
  "twitter.com": "x.com",
  "vitalik.eth.limo": "vitalik.ca",
};
const SHARED_HOSTING_ROOTS = new Set([
  "substack.com", "medium.com", "github.io", "wordpress.com", "blogspot.com",
  "ghost.io", "beehiiv.com", "notion.site", "pages.dev", "vercel.app",
  "netlify.app", "feedburner.com",
]);
const SECOND_LEVEL_TLDS = new Set(["co", "com", "org", "net", "gov", "edu", "ac", "ne", "or"]);
const PLATFORM_NON_WRITER_SEGMENTS = new Set([
  "i", "p", "tag", "publication", "home", "inbox", "explore", "search", "notes", "about",
]);
const isBarePublicSuffix = (host: string) => {
  const labels = host.split(".");
  return labels.length < 2 || (labels.length === 2 && labels[1].length === 2 && SECOND_LEVEL_TLDS.has(labels[0]));
};
const HOST_KEY_CACHE_MAX = 4096;
const HOST_KEY_MAX_INPUT_LEN = 512;
const hostKeyCache = new Map<string, string>();

function hostKey(rawHost: string): string {
  const trimmed = rawHost.trim().toLowerCase();
  if (trimmed.length <= HOST_KEY_MAX_INPUT_LEN) {
    const cached = hostKeyCache.get(trimmed);
    if (cached !== undefined) return cached;
  }
  let host = trimmed.replace(/\.$/, "");
  while (true) {
    if (Object.hasOwn(ALIASES, host)) {
      host = ALIASES[host];
      continue;
    }
    const match = /^(www|m|mobile|amp|feeds)\.(.+)$/.exec(host);
    if (!match) break;
    const [, prefix, rest] = match;
    if (isBarePublicSuffix(rest)) break;
    if (prefix !== "www" && SHARED_HOSTING_ROOTS.has(rest)) break;
    host = rest;
  }
  const resolved = Object.hasOwn(ALIASES, host) ? ALIASES[host] : host;
  if (trimmed.length <= HOST_KEY_MAX_INPUT_LEN) {
    if (hostKeyCache.size >= HOST_KEY_CACHE_MAX) hostKeyCache.clear();
    hostKeyCache.set(trimmed, resolved);
  }
  return resolved;
}
const publisherHost = (host: string) => {
  const normalized = hostKey(host);
  return normalized.endsWith(".reuters.com") ? "reuters.com" : normalized;
};

export function canonicalDiscoverPublisherHost(rawHost: string): string {
  return publisherHost(rawHost);
}

const policyTopPublishersCache = new WeakMap<DiscoverOperatingPolicy, ReadonlySet<string>>();

function policyTopPublishers(policy: DiscoverOperatingPolicy): ReadonlySet<string> {
  let cached = policyTopPublishersCache.get(policy);
  if (!cached) {
    cached = new Set(policy.publisher_tiers.top_publishers.map(domain => publisherHost(hostKey(domain))));
    policyTopPublishersCache.set(policy, cached);
  }
  return cached;
}

function policyOrdinaryPublishers(
  ordinaryPublishers: ReadonlySet<string>,
  policy: DiscoverOperatingPolicy,
): ReadonlySet<string> {
  if (!policy.publisher_tiers.ordinary_publishers.length) return ordinaryPublishers;
  return new Set([
    ...ordinaryPublishers,
    ...policy.publisher_tiers.ordinary_publishers.map(domain => publisherHost(hostKey(domain))),
  ]);
}

const EXPOSURE_URL_CACHE_MAX = 8192;
const normalizedExposureUrlCache = new Map<string, Readonly<{ key: string; host: string; pathname: string }> | null>();

function parseNormalizedExposureUrl(card: ExposureCard): { key: string; host: string; pathname: string } | null {
  const raw = typeof card.canonical_url === "string" && card.canonical_url.trim()
    ? card.canonical_url
    : card.url;
  if (typeof raw !== "string") return null;
  if (raw.length <= 2048) {
    const cached = normalizedExposureUrlCache.get(raw);
    if (cached !== undefined) return cached;
  }
  const canonical = canonicalizeUrl(raw);
  if (!canonical) {
    if (raw.length <= 2048) {
      if (normalizedExposureUrlCache.size >= EXPOSURE_URL_CACHE_MAX) normalizedExposureUrlCache.clear();
      normalizedExposureUrlCache.set(raw, null);
    }
    return null;
  }
  const url = new URL(canonical);
  if (!url.hostname.includes(".") || url.username || url.password) {
    if (raw.length <= 2048) {
      if (normalizedExposureUrlCache.size >= EXPOSURE_URL_CACHE_MAX) normalizedExposureUrlCache.clear();
      normalizedExposureUrlCache.set(raw, null);
    }
    return null;
  }
  // Known equivalent article hosts (not a guessed roll-up of shared hosting).
  const host = publisherHost(url.hostname);
  url.hostname = host;
  const parsed = Object.freeze({ key: url.href, host, pathname: url.pathname });
  if (raw.length <= 2048) {
    if (normalizedExposureUrlCache.size >= EXPOSURE_URL_CACHE_MAX) normalizedExposureUrlCache.clear();
    normalizedExposureUrlCache.set(raw, parsed);
  }
  return parsed;
}

export function discoverExposureKey(card: ExposureCard): string | null {
  return parseNormalizedExposureUrl(card)?.key ?? null;
}

function chooseIdentity<T extends ExposureCard>(
  card: T,
  ordinaryPublishers: ReadonlySet<string>,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
  topPublishers: ReadonlySet<string> = policyTopPublishers(policy),
): Choice<T> | null {
  const parsed = parseNormalizedExposureUrl(card);
  if (!parsed) return null;
  const { key, host, pathname } = parsed;
  let publisher = host;
  const first = pathname.split("/")[1]?.toLowerCase();
  if (host.endsWith(".medium.com")) {
    const sub = host.slice(0, -".medium.com".length);
    if (/^[a-z0-9][a-z0-9-]{0,62}$/.test(sub) && !["cdn", "miro", "help", "policy"].includes(sub)) {
      publisher = "medium.com/@" + sub;
    }
  } else if (host === "substack.com" && first) {
    const handle = first.startsWith("@") ? first.slice(1) : "";
    if (/^[a-z0-9][a-z0-9-]{0,62}$/.test(handle)) {
      publisher = handle + ".substack.com";
    } else if (/^@[a-z0-9_][a-z0-9_.-]{1,64}$/.test(first)) {
      publisher = host + "/" + first;
    }
  } else if ((host === "medium.com" || host === "x.com") && first) {
    // A hosting platform or curation transport is not the editorial entity.
    const writer = /^[a-z0-9_][a-z0-9_-]{1,64}$/.test(first) || /^@[a-z0-9_][a-z0-9_.-]{1,64}$/.test(first);
    if (writer && !PLATFORM_NON_WRITER_SEGMENTS.has(first)) {
      publisher = host + "/" + (host === "x.com" ? first.replace(/^@/, "") : first);
    }
  }
  if (card.content_kind === "podcast_episode" && host === "podcasts.apple.com") {
    const show = pathname.match(/\/id(\d+)(?:\/|$)/)?.[1];
    if (show) publisher = host + "/" + show;
  }
  const isTop = topPublishers.has(publisher);
  const ceiling = isTop
    ? policy.concentration_limits.top_publisher_ceiling_pct
    : policy.concentration_limits.normal_publisher_ceiling_pct;
  return {
    card, key, publisher, ceiling,
    independent: !isTop && card.content_kind !== "podcast_episode" && !ordinaryPublishers.has(publisher),
  };
}

export function discoverExposureIdentity(
  card: ExposureCard,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): { key: string; publisher: string; ceiling: number } | null {
  const choice = chooseIdentity(card, new Set(), policy);
  return choice ? { key: choice.key, publisher: choice.publisher, ceiling: choice.ceiling } : null;
}

export function discoverExposurePublisher(
  card: ExposureCard,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): { publisher: string; ceiling: number } | null {
  const choice = chooseIdentity(card, new Set(), policy);
  return choice ? { publisher: choice.publisher, ceiling: choice.ceiling } : null;
}

export function ordinaryRecommendationPublishers(
  sources: readonly Origin[],
  additionalHosts: Iterable<string> = [],
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): ReadonlySet<string> {
  return new Set([
    ...sources.filter(s => s.sourceCategory === "traditional_media" && !s.isLinkAggregator).map(s => s.domain),
    ...additionalHosts,
    ...policy.publisher_tiers.ordinary_publishers,
  ].map(domain => publisherHost(hostKey(domain))));
}

function publisherChoices<T extends ExposureCard>(
  cards: readonly T[],
  ordinary: ReadonlySet<string>,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
) {
  const topPublishers = policyTopPublishers(policy);
  const effectiveOrdinary = policyOrdinaryPublishers(ordinary, policy);
  const unique = new Map<string, Choice<T>>();
  for (const card of cards) {
    const choice = chooseIdentity(card, effectiveOrdinary, policy, topPublishers);
    if (choice && !unique.has(choice.key)) unique.set(choice.key, choice);
  }
  return [...unique.values()];
}

// For a target N only min(supply, floor(N*ceiling/100)) works from each
// publisher can contribute. This sum is monotone in N: reducing an
// infeasible target to that sum cannot skip any feasible larger output.
function select<T>(ranked: readonly Choice<T>[]) {
  const groups = new Map<string, { supply: number; ceiling: number }>();
  for (const { publisher, ceiling } of ranked) {
    const group = groups.get(publisher);
    if (group) group.supply++;
    else groups.set(publisher, { supply: 1, ceiling });
  }
  let finalSize = ranked.length;
  while (finalSize) {
    let feasible = 0;
    for (const { supply, ceiling } of groups.values()) {
      feasible += Math.min(supply, Math.floor(finalSize * ceiling / 100));
    }
    if (feasible === finalSize) break;
    finalSize = feasible;
  }
  if (!finalSize) return [];
  const used = new Map<string, number>();
  return ranked.filter(({ publisher, ceiling }) => {
    const next = (used.get(publisher) ?? 0) + 1;
    if (next * 100 > finalSize * ceiling) return false;
    used.set(publisher, next);
    return true;
  });
}

function issuance(
  prior: DiscoverRecommendations | undefined,
  day: string,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
) {
  if (prior && !/^\d{4}-\d{2}-\d{2}$/.test(prior.day)) throw new Error("invalid_discover_recommendations");
  if (!prior || prior.day < day) return new Map<string, Set<string>>();
  if (prior.day !== day || !prior.independent || typeof prior.independent !== "object" ||
      Array.isArray(prior.independent)) throw new Error("invalid_discover_recommendations");
  let priorCap = policy.concentration_limits.independent_daily_cap;
  if (prior.independent_daily_cap !== undefined) {
    if (
      typeof prior.independent_daily_cap !== "number" ||
      !Number.isSafeInteger(prior.independent_daily_cap) ||
      prior.independent_daily_cap < 1 ||
      prior.independent_daily_cap > MAX_INDEPENDENT_DAILY_CAP
    ) {
      throw new Error("invalid_discover_recommendations");
    }
    priorCap = Math.max(priorCap, prior.independent_daily_cap);
  }
  const out = new Map<string, Set<string>>();
  for (const [publisher, ids] of Object.entries(prior.independent)) {
    if (!Array.isArray(ids) || ids.length > priorCap || new Set(ids).size !== ids.length ||
        ids.some(id => {
          if (typeof id !== "string") return true;
          const choice = chooseIdentity({ canonical_url: id }, new Set(), policy);
          return !choice || choice.key !== id || choice.publisher !== publisher;
        })) {
      throw new Error("invalid_discover_recommendations");
    }
    out.set(publisher, new Set(ids));
  }
  return out;
}

export function buildDiscoverRecommendations(
  cards: readonly ExposureCard[],
  day: string,
  ordinary: ReadonlySet<string>,
  prior?: DiscoverRecommendations,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): DiscoverRecommendations {
  const independentCap = policy.concentration_limits.independent_daily_cap;
  const issued = issuance(prior, day, policy);
  const tentative = new Map<string, Set<string>>();
  const selectedPrior = new Map<string, number>();
  const candidates = publisherChoices(cards, ordinary, policy).map(row =>
    issued.has(row.publisher) ? { ...row, independent: true } : row,
  ).filter(row => {
    if (!row.independent) return true;
    const priorKeys = issued.get(row.publisher);
    if (priorKeys?.has(row.key)) {
      const kept = selectedPrior.get(row.publisher) ?? 0;
      if (kept >= independentCap) return false;
      selectedPrior.set(row.publisher, kept + 1);
      return true;
    }
    const newKeys = tentative.get(row.publisher) ?? new Set<string>();
    if (newKeys.size + (priorKeys?.size ?? 0) >= independentCap) return false;
    newKeys.add(row.key);
    tentative.set(row.publisher, newKeys);
    return true;
  });
  const final = select(candidates);
  for (const { publisher, key, independent } of final) {
    if (!independent) continue;
    const keys = issued.get(publisher) ?? new Set<string>();
    keys.add(key);
    issued.set(publisher, keys);
  }
  const maxIssuedLength = Math.max(0, ...[...issued.values()].map(keys => keys.size));
  const effectiveRecordedCap = Math.max(
    independentCap,
    prior?.day === day && typeof prior.independent_daily_cap === "number" ? prior.independent_daily_cap : 0,
    maxIssuedLength,
  );
  const base: DiscoverRecommendations = {
    day,
    keys: final.map(row => row.key),
    independent: Object.fromEntries([...issued].map(([publisher, keys]) => [publisher, [...keys]])),
  };
  if (effectiveRecordedCap !== DEFAULT_DISCOVER_OPERATING_POLICY.concentration_limits.independent_daily_cap) {
    base.independent_daily_cap = effectiveRecordedCap;
  }
  return base;
}

/** No new admissions: reader rights/seen filters and the retraction path can only narrow the list. */
export function finalDiscoverRecommendations<T extends ExposureCard>(
  cards: readonly T[],
  keys?: ReadonlySet<string>,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): T[] {
  const eligible = publisherChoices(cards, new Set(), policy).filter(row => !keys || keys.has(row.key));
  return select(eligible).map(row => row.card);
}

export const DISCOVER_PUBLICATION_CYCLE_START_HOUR_UTC = 5;
export const DISCOVER_PUBLICATION_INDEPENDENT_GRACE_MS = 30 * 3600_000;

type RecommendationGate = { state: "legacy" } | { state: "invalid" } | {
  state: "published"; day: string; keys: Set<string>; independent: Set<string>; publishedAtMs?: number;
};

export function readDiscoverRecommendationGate(
  release: { daily_run_date?: string; recommendations?: DiscoverRecommendations; generated_at?: string; run_completed_at?: string },
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): RecommendationGate {
  if (!Object.hasOwn(release, "recommendations") || release.recommendations === undefined) return { state: "legacy" };
  const record = release.recommendations;
  if (!record || !/^\d{4}-\d{2}-\d{2}$/.test(record.day) || record.day !== release.daily_run_date ||
      !Array.isArray(record.keys) || record.keys.some(key => typeof key !== "string" || !key) ||
      new Set(record.keys).size !== record.keys.length) return { state: "invalid" };
  try {
    const independent = new Set([...issuance(record, record.day, policy).values()].flatMap(group => [...group]));
    const rawPublishedAt = Date.parse(release.generated_at || release.run_completed_at || "");
    const publishedAtMs = Number.isFinite(rawPublishedAt) ? rawPublishedAt : undefined;
    return {
      state: "published",
      day: record.day,
      keys: new Set(record.keys),
      independent,
      ...(publishedAtMs !== undefined ? { publishedAtMs } : {}),
    };
  } catch {
    return { state: "invalid" };
  }
}

export function liveRecommendationKeys(
  gate: RecommendationGate,
  dayOrNow: string | number | Date = Date.now(),
) {
  if (gate.state !== "published") return undefined;
  if (typeof dayOrNow === "string" && /^\d{4}-\d{2}-\d{2}$/.test(dayOrNow)) {
    if (gate.day === dayOrNow) return gate.keys;
    if (gate.day > dayOrNow) return new Set<string>();
    // Explicit calendar-day comparison: an old slate must not issue independent
    // articles on a newer calendar day after the cycle boundary.
    return new Set([...gate.keys].filter(key => !gate.independent.has(key)));
  }
  const nowMs =
    dayOrNow instanceof Date
      ? dayOrNow.getTime()
      : typeof dayOrNow === "number"
        ? dayOrNow
        : Date.parse(dayOrNow);
  if (!Number.isFinite(nowMs)) return new Set<string>();
  const calendarDay = new Date(nowMs).toISOString().slice(0, 10);
  if (gate.day === calendarDay) return gate.keys;
  if (gate.day > calendarDay) return new Set<string>();
  // Daily publication starts at 05:00 UTC. Between 00:00 UTC and the next
  // publication cycle, yesterday's publication is still the active cycle —
  // never strip 100% of independent-writer slots at midnight before publish runs.
  const cycleDay = new Date(nowMs - DISCOVER_PUBLICATION_CYCLE_START_HOUR_UTC * 3600_000)
    .toISOString()
    .slice(0, 10);
  if (gate.day === cycleDay) return gate.keys;
  if (
    gate.publishedAtMs !== undefined &&
    nowMs >= gate.publishedAtMs &&
    nowMs - gate.publishedAtMs < DISCOVER_PUBLICATION_INDEPENDENT_GRACE_MS
  ) {
    return gate.keys;
  }
  return new Set([...gate.keys].filter(key => !gate.independent.has(key)));
}
