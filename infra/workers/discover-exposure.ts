import { canonicalizeUrl } from "./article-identity";

export type ExposureCard = { canonical_url?: unknown; url?: unknown; content_kind?: unknown };
type Origin = { domain: string; sourceCategory?: string; isLinkAggregator?: boolean };
type Choice<T> = { card: T; key: string; publisher: string; ceiling: 5 | 10; independent: boolean };
export type DiscoverRecommendations = {
  day: string;
  keys: string[];
  // Keep slots already issued even if their work becomes non-recommendable.
  independent: Record<string, string[]>;
};

const ALIASES: Readonly<Record<string, string>> = {
  "bbc.co.uk": "bbc.com",
  "news.bbc.co.uk": "bbc.com",
  "bbci.co.uk": "bbc.com",
  "edition.cnn.com": "cnn.com",
  "m.medium.com": "medium.com",
  "twitter.com": "x.com",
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
function hostKey(rawHost: string): string {
  let host = rawHost.trim().toLowerCase().replace(/\.$/, "");
  while (true) {
    if (ALIASES[host]) {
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
  return ALIASES[host] ?? host;
}
const publisherHost = (host: string) => {
  const normalized = hostKey(host);
  return normalized.endsWith(".reuters.com") ? "reuters.com" : normalized;
};

export function discoverExposureKey(card: ExposureCard): string | null {
  const raw = typeof card.canonical_url === "string" && card.canonical_url.trim()
    ? card.canonical_url
    : card.url;
  if (typeof raw !== "string") return null;
  const canonical = canonicalizeUrl(raw);
  if (!canonical) return null;
  const url = new URL(canonical);
  if (!url.hostname.includes(".") || url.username || url.password) return null;
  // Known equivalent article hosts (not a guessed roll-up of shared hosting).
  url.hostname = publisherHost(url.hostname);
  return url.href;
}

function chooseIdentity<T extends ExposureCard>(card: T, ordinaryPublishers: ReadonlySet<string>): Choice<T> | null {
  const key = discoverExposureKey(card);
  if (!key) return null;
  const url = new URL(key);
  const host = publisherHost(url.hostname);
  let publisher = host;
  const first = url.pathname.split("/")[1]?.toLowerCase();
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
    const show = url.pathname.match(/\/id(\d+)(?:\/|$)/)?.[1];
    if (show) publisher = host + "/" + show;
  }
  const ceiling = publisher === "reuters.com" ? 10 : 5;
  return {
    card, key, publisher, ceiling,
    independent: ceiling !== 10 && card.content_kind !== "podcast_episode" && !ordinaryPublishers.has(publisher),
  };
}

export function discoverExposurePublisher(card: ExposureCard): { publisher: string; ceiling: 5 | 10 } | null {
  const choice = chooseIdentity(card, new Set());
  return choice ? { publisher: choice.publisher, ceiling: choice.ceiling } : null;
}

export function ordinaryRecommendationPublishers(
  sources: readonly Origin[], additionalHosts: Iterable<string> = [],
): ReadonlySet<string> {
  return new Set([
    ...sources.filter(s => s.sourceCategory === "traditional_media" && !s.isLinkAggregator).map(s => s.domain),
    ...additionalHosts,
  ].map(domain => publisherHost(hostKey(domain))));
}

function publisherChoices<T extends ExposureCard>(cards: readonly T[], ordinary: ReadonlySet<string>) {
  const unique = new Map<string, Choice<T>>();
  for (const card of cards) {
    const choice = chooseIdentity(card, ordinary);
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

function issuance(prior: DiscoverRecommendations | undefined, day: string) {
  if (prior && !/^\d{4}-\d{2}-\d{2}$/.test(prior.day)) throw new Error("invalid_discover_recommendations");
  if (!prior || prior.day < day) return new Map<string, Set<string>>();
  if (prior.day !== day || !prior.independent || typeof prior.independent !== "object" ||
      Array.isArray(prior.independent)) throw new Error("invalid_discover_recommendations");
  const out = new Map<string, Set<string>>();
  for (const [publisher, ids] of Object.entries(prior.independent)) {
    if (!Array.isArray(ids) || ids.length > 2 || new Set(ids).size !== ids.length ||
        ids.some(id => {
          if (typeof id !== "string") return true;
          const choice = chooseIdentity({ canonical_url: id }, new Set());
          return !choice || choice.key !== id || choice.publisher !== publisher;
        })) {
      throw new Error("invalid_discover_recommendations");
    }
    out.set(publisher, new Set(ids));
  }
  return out;
}

export function buildDiscoverRecommendations(
  cards: readonly ExposureCard[], day: string, ordinary: ReadonlySet<string>, prior?: DiscoverRecommendations,
): DiscoverRecommendations {
  const issued = issuance(prior, day);
  const tentative = new Map<string, Set<string>>();
  const candidates = publisherChoices(cards, ordinary).map(row =>
    issued.has(row.publisher) ? { ...row, independent: true } : row,
  ).filter(row => {
    if (!row.independent) return true;
    const prior = issued.get(row.publisher);
    if (prior?.has(row.key)) return true;
    const newKeys = tentative.get(row.publisher) ?? new Set<string>();
    if (newKeys.size + (prior?.size ?? 0) >= 2) return false;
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
  return { day, keys: final.map(row => row.key),
    independent: Object.fromEntries([...issued].map(([publisher, keys]) => [publisher, [...keys]])) };
}

/** No new admissions: reader rights/seen filters and the retraction path can only narrow the list. */
export function finalDiscoverRecommendations<T extends ExposureCard>(
  cards: readonly T[], keys?: ReadonlySet<string>,
): T[] {
  const eligible = publisherChoices(cards, new Set()).filter(row => !keys || keys.has(row.key));
  return select(eligible).map(row => row.card);
}

type RecommendationGate = { state: "legacy" } | { state: "invalid" } | {
  state: "published"; day: string; keys: Set<string>; independent: Set<string>;
};

export function readDiscoverRecommendationGate(
  release: { daily_run_date?: string; recommendations?: DiscoverRecommendations },
): RecommendationGate {
  if (!Object.hasOwn(release, "recommendations") || release.recommendations === undefined) return { state: "legacy" };
  const record = release.recommendations;
  if (!record || !/^\d{4}-\d{2}-\d{2}$/.test(record.day) || record.day !== release.daily_run_date ||
      !Array.isArray(record.keys) || record.keys.some(key => typeof key !== "string" || !key) ||
      new Set(record.keys).size !== record.keys.length) return { state: "invalid" };
  try {
    const independent = new Set([...issuance(record, record.day).values()].flatMap(group => [...group]));
    return { state: "published", day: record.day, keys: new Set(record.keys), independent };
  } catch {
    return { state: "invalid" };
  }
}

export function liveRecommendationKeys(gate: RecommendationGate, day = new Date().toISOString().slice(0, 10)) {
  if (gate.state !== "published") return undefined;
  if (gate.day === day) return gate.keys;
  if (gate.day > day) return new Set<string>();
  // An old slate must not issue independent articles today before today's
  // release. Otherwise the two old slots plus today's two could reach four.
  return new Set([...gate.keys].filter(key => !gate.independent.has(key)));
}
