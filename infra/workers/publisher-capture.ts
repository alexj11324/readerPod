/**
 * Sealed publisher intake — private protocol draft, not a Worker binding.
 * The caller provides positive, current enrollment and a per-source pair
 * of CAS objects. No issuer, storage adapter or automatic runner is wired.
 */
import type { DiscoverEnv, DiscoverSourceDef } from "./discover";
import { sha256HexSync as hash } from "./markdown-content";
import {
  observeNext, planPublisherPoll, publisherObserver,
  type ObservationGrant, type Pending, type Receipt,
} from "./publisher-observations";

type Key = "capture" | "position";
type ObjectVersion = { etag: string; data: Uint8Array; size: number };

// The stable partition is the enrolled source UUID, never the URL or slug.
// null means genuinely absent (read) or generation conflict (write).
// Unsupported ranges, throttling and missing authority are exceptions.
export interface CapturePartition {
  readonly sourceID: string;
  read(key: Key, offset: number, length: number): Promise<ObjectVersion | null>;
  compareAndPut(key: Key, etag: string | null, body: Uint8Array): Promise<boolean>;
}

type Admission = () => Promise<ObservationGrant | null>;
type Envelope = {
  version: 1; serial: number; edition: string; throughDay: string;
  manifest: Pending["manifest"]; lengths: number[];
};
type Position = { serial: number; edition: string; next: number };
type Head = {
  etag: string; cursor: string | null; start: number; record: Envelope; next: number;
};
const MAX_HEADER = 1_048_576;
const PREFIX = 4 + 64;
const MAX_PAGE = 512_000;
const MAX_CURSOR = 512;
const utf = new TextEncoder();
const decode = (b: Uint8Array) => new TextDecoder("utf-8", { fatal: true }).decode(b);
const validDay = (s: string) => /^\d{4}-\d{2}-\d{2}$/.test(s) &&
  new Date(s).toISOString().slice(0, 10) === s;
function check(ok: unknown): asserts ok {
  if (!ok) throw new Error("publisher_custody_unverified");
}

function frame(body: object, pages: Uint8Array[] = []) {
  const json = JSON.stringify(body);
  const header = utf.encode(json);
  check(header.length > 0 && header.length <= MAX_HEADER);
  const result = new Uint8Array(PREFIX + header.length + pages.reduce((n, b) => n + b.length, 0));
  new DataView(result.buffer).setUint32(0, header.length);
  result.set(utf.encode(hash(json)), 4);
  result.set(header, PREFIX);
  let offset = PREFIX + header.length;
  for (const page of pages) {
    result.set(page, offset);
    offset += page.length;
  }
  return result;
}

async function header<T>(store: CapturePartition, key: Key) {
  const first = await store.read(key, 0, key === "position" ? MAX_CURSOR : 4096);
  if (!first) return null;
  check(first.etag && first.data.length >= PREFIX && first.size >= first.data.length);
  const size = new DataView(first.data.buffer, first.data.byteOffset, 4).getUint32(0);
  const start = PREFIX + size;
  check(size > 0 && size <= MAX_HEADER && start <= first.size &&
    (key !== "position" || (start === first.size && start <= MAX_CURSOR)));
  const version = start <= first.data.length ? first : await store.read(key, 0, start);
  check(version && version.etag === first.etag && version.size === first.size && version.data.length >= start);
  const raw = decode(version.data.subarray(PREFIX, start));
  check(hash(raw) === decode(first.data.subarray(4, PREFIX)));
  return { etag: first.etag, size: first.size, start, body: JSON.parse(raw) as T };
}

// Capture is the single atomic commit of immutable bytes and their index.
// Position is a bounded, independent CAS record. A new capture cannot replace
// one with uncommitted pages. A stale position never promotes a later edition.
async function readHead(store: CapturePartition): Promise<Head | null> {
  const capture = await header<Envelope>(store, "capture");
  const cursor = await header<Position>(store, "position");
  if (!capture) {
    check(!cursor);
    return null;
  }
  const { body: record, etag, start, size } = capture;
  const { serial, edition, manifest: m, lengths } = record;
  check(record.version === 1 && Number.isSafeInteger(serial) && serial > 0 && validDay(record.throughDay) &&
    /^[a-f0-9]{64}$/.test(edition) && Array.isArray(lengths) && lengths.length > 0 &&
    m.hashes.length === lengths.length && lengths.every(n => Number.isSafeInteger(n) && n > 0 && n <= MAX_PAGE) &&
    size === start + lengths.reduce((sum, n) => sum + n, 0));
  const mark = cursor?.body;
  check(mark ? (mark.serial === serial || mark.serial === serial - 1) : serial === 1);
  const next = mark?.serial === serial ? mark.next : 0;
  check(Number.isSafeInteger(next) && next >= 0 && next <= lengths.length &&
    (mark?.serial !== serial || (next > 0 && mark.edition === edition)));
  return { etag, cursor: cursor?.etag ?? null, start, record, next };
}

export function draftPublisherIntake(env: DiscoverEnv, source: DiscoverSourceDef,
  store: CapturePartition, authorize: Admission) {
  async function permitted(pending?: Pending) {
    const grant = await authorize();
    check(grant && grant.scope.source_id === store.sourceID);
    planPublisherPoll(env, source, grant, pending);
    return grant;
  }

  async function read() {
    await permitted();
    const head = await readHead(store);
    let pending: Pending | undefined;
    let receipt: Receipt | undefined;
    if (head) {
      const { edition, manifest } = head.record;
      if (head.next < manifest.hashes.length) {
        pending = { edition, manifest, page: head.next };
      } else if (manifest.complete) {
        receipt = { coverage: "publisher-metadata-v1", edition, manifest, received: manifest.count };
      }
    }
    const grant = await permitted(pending);
    return { grant, current: head?.record.serial ?? 0, pending, receipt, head };
  }

  const poll = publisherObserver(env, {
    async load(requested) {
      check(requested.feedUrl === source.feedUrl && requested.domain === source.domain &&
        requested.slug === source.slug);
      return read();
    },
    async stage(expected, pending, chunks, dailyKey, day) {
      const { head, current, pending: prior } = await read();
      if (prior || expected !== current) return "conflict";
      check(validDay(day) && dailyKey === hash(JSON.stringify(["publisher-sample-v1", store.sourceID, day])) &&
        Number.isSafeInteger(current + 1) && pending.page === 0 && chunks.length > 0 &&
        chunks.length === pending.manifest.hashes.length);
      const pages = chunks.map((raw, index) => {
        const bytes = utf.encode(raw);
        check(bytes.length > 0 && bytes.length <= MAX_PAGE && hash(raw) === pending.manifest.hashes[index]);
        return bytes;
      });
      const reserve = !head || day > head.record.throughDay;
      const record: Envelope = { version: 1, serial: current + 1,
        edition: pending.edition, manifest: pending.manifest, throughDay: reserve ? day : head.record.throughDay,
        lengths: pages.map(p => p.length) };
      const body = frame(record, pages);
      await permitted(pending);
      if (!await store.compareAndPut("capture", head?.etag ?? null, body)) return "conflict";
      await permitted(pending);
      return reserve ? "sample" : "metadata_only";
    },
  });

  // One isolated call handles one page. No internal retry or polling loop.
  // The ingest side must re-prove membership inside its own transaction.
  async function advance(ingest: Parameters<typeof observeNext>[5]) {
    const { head, pending } = await read();
    if (!head || !pending) return "idle" as const;
    const { serial, edition, lengths } = head.record;
    const begin = head.start + lengths.slice(0, head.next).reduce((sum, n) => sum + n, 0);
    const slice = await store.read("capture", begin, lengths[head.next]);
    check(slice && slice.etag === head.etag && slice.data.length === lengths[head.next]);
    const raw = decode(slice.data);
    const grant = await permitted(pending);
    const result = await observeNext(env, source, grant, pending, raw, ingest);
    await permitted(pending);
    const position: Position = { serial, edition, next: head.next + 1 };
    if (!await store.compareAndPut("position", head.cursor, frame(position))) {
      throw new Error("publisher_position_race");
    }
    return result.kind;
  }
  return { poll, advance };
}
