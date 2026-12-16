import { readingDigest } from "./public-reading";
import { publisherHost } from "./rss-only";

const POLICY = "recommendation-exposure-v1";
export const DISCOVER_EXPOSURE_PROOF = "X-ReaderPod-Discover-Exposure-Proof";
const BLOCK = 20;
const TAG = /^[a-f0-9]{32}$/;

type PublisherCard = {
  canonical_url?: unknown;
  url?: unknown;
  source_domain?: unknown;
  content_kind?: unknown;
};

const workURL = (card: PublisherCard) => typeof card.canonical_url === "string" ? card.canonical_url
  : typeof card.url === "string" ? card.url : "";

function publisherDomain(card: PublisherCard, url = workURL(card)) {
  const origin = publisherHost(url);
  const source = typeof card.source_domain === "string" ? publisherHost(card.source_domain.trim()) : "";
  // The current authority supplied the card and source descriptor. Do not
  // count the collection feed, click wrapper or an unknown platform as a
  // distinct known publisher. Unknowns share a conservative budget.
  return card.content_kind !== "podcast_episode" && source.length <= 253 &&
    /^(?:[a-z0-9-]+\.)+[a-z0-9-]+$/.test(source) &&
    (origin === source || origin.endsWith("." + source)) ? source : "";
}

export function discoverPublisher(card: PublisherCard) {
  const url = workURL(card);
  const domain = publisherDomain(card, url);
  return {
    domain,
    key: readingDigest("discover-publisher:" + (domain || "unknown")).slice(0,32),
    work: url ? readingDigest("discover-exposure-work:" + url).slice(0,32) : "",
  };
}

export type DiscoverReclaim = {start:number; end:number; settled:string};
export type DiscoverScanProgress = {
  revision: number;
  examined_through: number;
  remaining: number;
  finished: boolean;
  reclaim: DiscoverReclaim | null;
  carry: number[];
};
export type DiscoverScanWork = {
  lease: string;
  scope: string;
  operation: string;
  revision: number;
  current_count: number;
  start: number;
  examined_through: number;
  checked: number[];
  denied: number[];
  approved: {ordinal:number; publisher:string; work:string}[];
  reclaim_start?: number;
  // Same order as the final eligible card proposal, not raw rank order.
  cardOrdinals: number[];
};
export type DiscoverExposureResult = { selected: number[]; tail: string[]; scan?: DiscoverScanProgress };
export type DiscoverExposurePort = (
  cards: PublisherCard[], preceding: string[], now?: number, scan?: DiscoverScanWork, signal?:AbortSignal,
) => Promise<DiscoverExposureResult | null>;

// The existing private recording transport supplies both service auth and
// exact mounted Django pairing. This signature only proves the dedicated
// final-output variant, so a generic forwarded user call cannot spend budget.
export function finalDiscoverExposurePort(
  secret: string,
  subject: string,
  send: (body: string, proof: string, signal?:AbortSignal) => Promise<Response | null>,
): DiscoverExposurePort {
  return async (cards, preceding, now = Date.now(), work, signal) => {
    if (signal?.aborted || !secret || !subject || cards.length > 96 || preceding.length >= BLOCK || preceding.some(tag => !TAG.test(tag))) return null;
    if (cards.length < BLOCK && !work) return {selected:[],tail:preceding};
    const items = cards.map(discoverPublisher);
    if (items.some(item => !item.work) || new Set(items.map(item => item.work)).size !== items.length) return null;
    const cardOrdinals = work?.cardOrdinals;
    const scan = work ? (({cardOrdinals: _unused, ...fields}) => fields)(work) : undefined;
    if (work && (!cardOrdinals || cardOrdinals.length !== cards.length ||
        new Set(cardOrdinals).size !== cardOrdinals.length)) return null;
    if (work && cardOrdinals) {
      const offers = new Map(work.approved.map(row => [row.ordinal,row]));
      if (offers.size !== work.approved.length || items.some(({work,domain},i) => {
        const offer = offers.get(cardOrdinals[i]);
        return !offer || offer.work !== work || offer.publisher !== domain;
      })) return null;
    }
    const text = new TextEncoder();
    const body = JSON.stringify({
      protocol: POLICY,
      day: new Date(now).toISOString().slice(0,10),
      subject,
      sent_at: Math.floor(now/1000),
      preceding,
      // A scan already carries each verified candidate once. Reference
      // the proposed final order by ordinals to keep this batch bounded.
      cards: work ? [] : items.map(item=>({work:item.work,publisher:item.domain})),
      ...(work ? {scan:{...scan,card_ordinals:cardOrdinals}} : {}),
    });
    const window = readingDigest(body);
    try {
      const key = await crypto.subtle.importKey("raw",text.encode(secret),{name:"HMAC",hash:"SHA-256"},false,["sign"]);
      const sig = new Uint8Array(await crypto.subtle.sign(
        "HMAC",key,text.encode("readerpod:recommendation-exposure-v1\n" + window),
      ));
      const proof = Array.from(sig,b => b.toString(16).padStart(2, "0")).join("");
      if (signal?.aborted) return null;
      const response = await send(body, proof, signal);
      if (response?.status !== 200 || !response.headers.get("Cache-Control")?.toLowerCase().includes("no-store")) return null;
      const receipt = await response.json() as Partial<DiscoverExposureResult> & { protocol?:string; window?:string };
      if (receipt.protocol !== POLICY || receipt.window !== window || !Array.isArray(receipt.selected) ||
          (receipt.selected.length > 0 && receipt.selected.length < BLOCK) || receipt.selected.length > cards.length ||
          receipt.selected.some((p,i,all) => !Number.isInteger(p) || p < 0 || p >= cards.length ||
            (i > 0 && p <= all[i-1])) ||
          !Array.isArray(receipt.tail) || receipt.tail.length >= BLOCK) return null;
      const expected = [...preceding,...receipt.selected.map(pos => items[pos].key)].slice(-(BLOCK-1));
      if (receipt.tail.length !== expected.length || receipt.tail.some((tag,i) => tag !== expected[i])) return null;
      if (!work && receipt.scan) return null;
      const progress = receipt.scan;
      if (work && (!progress || progress.revision !== work.revision + 1 ||
          progress.examined_through !== work.examined_through ||
          !Number.isSafeInteger(progress.remaining) || progress.remaining < 0 ||
          progress.remaining > work.current_count - work.start || typeof progress.finished !== "boolean" ||
          (progress.reclaim !== null && (!progress.reclaim ||
            !Number.isSafeInteger(progress.reclaim.start) || !Number.isSafeInteger(progress.reclaim.end) ||
            progress.reclaim.start < work.start || progress.reclaim.end > work.current_count ||
            progress.reclaim.end <= progress.reclaim.start ||
            Math.floor(progress.reclaim.start / 96) !== Math.floor((progress.reclaim.end - 1) / 96) ||
            !/^[0-9a-f]{24}$/.test(progress.reclaim.settled) || progress.finished)) ||
          !Array.isArray(progress.carry) ||
          progress.carry.length > BLOCK ||
          progress.carry.some((p,i,all) => !Number.isSafeInteger(p) || p < work.start ||
            p >= work.current_count || (i > 0 && p <= all[i-1])))) return null;
      return {selected:receipt.selected,tail:receipt.tail, ...(progress ? {scan:progress} : {})};
    } catch {
      return null;
    }
  };
}

export async function limitFinalDiscoverSections<C extends PublisherCard, S extends { cards:C[] }>(
  sections: S[], previous: string[], limit: DiscoverExposurePort,
) {
  const result = await limit(sections.flatMap(section => section.cards), previous);
  if (!result) return {state:"unavailable"} as const;
  if (!result.selected.length) return result.scan
    ? {state:"insufficient_diversity",scan:result.scan} as const
    : {state:"insufficient_diversity"} as const;
  const allowed = new Set(result.selected);
  let ordinal = 0;
  return {
    state:"current",
    tail:result.tail,
    scan:result.scan,
    sections:sections.map(section => ({...section,cards:section.cards.filter(() => allowed.has(ordinal++))})),
  } as const;
}

// The same ranked pool is traversed once by Home. A publisher-heavy window
// can otherwise leave enough already-qualified alternatives just past its IO
// boundary, where the consumer cannot reach them without losing unshown rows.
// Only when a full window is undersupplied, group offers into publisher
// rounds. A round keeps original rank and never appends or removes an item.
// This affects bounded retrieval only, not the final ceiling or admission.
export function widenRecommendationOffers<T>(
  ranked: T[], width: number, card: (row: T) => PublisherCard,
): T[] {
  if (ranked.length <= width) return ranked;
  const domains = ranked.map(row => publisherDomain(card(row)));
  if (new Set(domains).size < BLOCK) return ranked;
  const crowded = domains.some((_domain, i) =>
    i % width === 0 && i + width < domains.length && new Set(domains.slice(i, i + width)).size < BLOCK,
  );
  if (!crowded) return ranked;
  const seen = new Map<string, number>();
  const byRound: T[][] = [];
  for (const [i, row] of ranked.entries()) {
    const domain = domains[i];
    const round = seen.get(domain) ?? 0;
    (byRound[round] ??= []).push(row);
    seen.set(domain, round + 1);
  }
  return byRound.flat();
}


/** An impossibility proof over already-ranked identities, not an authority grant. */
export function mayFormPublisherCohort<T>(ranked:T[],card:(row:T)=>PublisherCard) {
  const domains=new Set<string>();
  let namedTopWorks=0;
  for(const row of ranked){
    const domain=publisherDomain(card(row));
    domains.add(domain);
    if(domain==="reuters.com") namedTopWorks++;
    if(domains.size + Number(namedTopWorks >= 2) >= BLOCK) return true;
  }
  return false;
}
