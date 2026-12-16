import type { DiscoverReclaim } from "./discover-exposure";

// One issued cohort, not a reader-history store. The opaque continuation
// remembers only returned cards and definitive negatives over two adjacent cohorts.
export const HOME_FRONTIER_START = "start.lossless";
const digit = "[a-f0-9]";
const token = new RegExp("^home\\.2\\.(" + digit + "{64})\\.(" + digit + "{48})\\.(-|(?:" +
  digit + "{32}){1,19})(?:\\.(" + digit + "{56}(?:" + digit + "{8}){0,20}(?:~" + digit +
  "{40})?))?\\.(" + digit + "{64})$");
const encoder = new TextEncoder();
const bit = (n: number) => 1n << BigInt(n);

export const isHomeFrontierRequest = (value: string | null) =>
  value === HOME_FRONTIER_START || !!value?.startsWith("home.2.");

export type HomeWorkCursor = {
  lease: string;
  revision:number;
  start:number;
  examinedThrough:number;
  carry:number[];
  reclaim?:DiscoverReclaim | null;
};

function workText(work?: HomeWorkCursor | null) {
  if (!work) return "-";
  const cell = (n:number) => n.toString(16).padStart(8,"0");
  const resume = work.reclaim;
  return work.lease.replaceAll("-","") +
    [work.revision,work.start,work.examinedThrough,...work.carry].map(cell).join("") +
    (resume ? "~"+cell(resume.start)+cell(resume.end)+resume.settled : "");
}
function readWork(raw:string): HomeWorkCursor | null {
  if (raw === "-") return null;
  const [head,probe] = raw.split("~");
  const [revision,start,examinedThrough,...carry] = head.slice(32).match(/.{8}/g)!.map(v => Number.parseInt(v,16));
  if (revision < 1 || start > examinedThrough ||
      carry.some((position,i,all) => position < start || (i > 0 && position <= all[i-1]))) return null;
  const id = head.slice(0,32);
  const reclaim = probe ? {start:Number.parseInt(probe.slice(0,8),16),end:Number.parseInt(probe.slice(8,16),16),
    settled:probe.slice(16)} : null;
  if (reclaim && (reclaim.start < start || reclaim.end > examinedThrough || reclaim.end <= reclaim.start ||
      Math.floor(reclaim.start / 96) !== Math.floor((reclaim.end - 1) / 96))) return null;
  return {lease:id.slice(0,8)+"-"+id.slice(8,12)+"-"+id.slice(12,16)+"-"+
    id.slice(16,20)+"-"+id.slice(20),revision,start,examinedThrough,carry,reclaim};
}

export interface HomeFrontierPosition {
  anchor: string | null;
  offered: bigint;
  precedingPublishers: string[];
  proof: string | null;
  work: HomeWorkCursor | null;
}

export function readHomeFrontier(value: string): HomeFrontierPosition | null {
  if (value === HOME_FRONTIER_START) return {anchor:null, offered:0n, precedingPublishers:[], proof:null, work:null};
  const found = token.exec(value);
  if (!found) return null;
  const work = found[4] ? readWork(found[4]) : null;
  if (found[4] && !work) return null;
  return {anchor:found[1], offered:BigInt("0x" + found[2]),
    precedingPublishers:found[3].match(/.{32}/g) ?? [], proof:found[5], work};
}

export const homeFrontierOffered = (mask: bigint, position: number) => (mask & bit(position)) !== 0n;
export const offerHomeFrontierPosition = (mask: bigint, position: number) => mask | bit(position);

// Shift past whole cohorts only after every offer/definitive negative is
// accounted for. Keep every seen bit in the still-active lookahead cohort.
export function advanceHomeFrontier(mask: bigint, positions: number, cohort: number) {
  let shift = 0;
  while (shift < positions) {
    const width = Math.min(cohort, positions - shift);
    const full = bit(width) - 1n;
    if (((mask >> BigInt(shift)) & full) !== full) break;
    shift += width;
  }
  return {shift, offered: mask >> BigInt(shift)};
}

export async function bindHomeFrontier(current: HomeFrontierPosition, secret: string, scope: string) {
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), {name:"HMAC",hash:"SHA-256"}, false, ["sign", "verify"]);
  const hex = (mask:bigint) => mask.toString(16).padStart(48,"0");
  const prior = (publishers: string[]) => publishers.join("") || "-";
  const message = (anchor: string, offered: bigint, disabled: boolean, publishers: string[], work?: HomeWorkCursor | null) => encoder.encode(
    "readerpod-home-frontier-v2:" + scope + ":" + anchor + ":" + hex(offered) + ":" + Number(disabled) + ":" + prior(publishers) + (work ? ":" + workText(work) : ""),
  );
  let previous: boolean | undefined;
  if (current.anchor && current.proof) {
    const bytes = Uint8Array.from(current.proof.match(/../g)!, x => Number.parseInt(x,16));
    const [on, off] = await Promise.all([false,true].map(disabled =>
      crypto.subtle.verify("HMAC",key,bytes,message(current.anchor!,current.offered,disabled,current.precedingPublishers,current.work)),
    ));
    if (!on && !off) return null;
    previous = off;
  }
  return {
    previous,
    async next(anchor: string, offered: bigint, disabled: boolean, publishers: string[], work?: HomeWorkCursor | null) {
      const proof = new Uint8Array(await crypto.subtle.sign("HMAC", key, message(anchor,offered,disabled,publishers,work)));
      return "home.2." + anchor + "." + hex(offered) + "." + prior(publishers) + (work ? "." + workText(work) : "") + "." +
        [...proof].map(byte => byte.toString(16).padStart(2,"0")).join("");
    },
  };
}
