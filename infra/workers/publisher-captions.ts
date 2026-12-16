/** Reviewed publisher references only. No user URL, redirects, scraped links,
 * model fallbacks or inferred absence. The queue carries only an article UUID.
 */
import { z } from "zod";
import { readBoundedBytes } from "./bounded-body";
import { parseCanonicalFeed } from "./feed-parser";
import { validateSafePublicHttpUrl } from "./url-safety";

export interface PublisherCaptionMessage { kind: "publisher_captions"; articleId: string }
type Service = (path: string, fields: Record<string, unknown>, signal: AbortSignal) => Promise<Response>;
type Outcome = "stored" | "reused" | "unverified" | "unsupported" | "invalid" | "unavailable" | "changed" | "denied" | "repair_required";
const digest = z.string().regex(/^[a-f0-9]{64}$/);
const publicUrl = z.string().max(2048).refine(raw => {
  const parsed = validateSafePublicHttpUrl(raw);
  return parsed.ok && parsed.url.protocol === "https:" && !parsed.url.port
    && !/[?#\\\s]/.test(raw) && parsed.url.href === raw;
});
const planSchema = z.object({
  status: z.literal("plan"), edition: digest, canonical_url: publicUrl,
  guid: z.string().min(1).max(2048), media_sha256: digest, feed_url: publicUrl,
  tracks: z.array(z.object({
    url: publicUrl, language: z.string().min(2).max(16), mime: z.enum(["text/vtt","application/x-subrip"]),
  }).strict()).min(1).max(8),
}).strict();
const resultSchema = z.object({
  status: z.enum(["stored", "reused", "changed", "invalid", "denied", "unavailable", "repair_required"]),
}).strict();
const FEED_TYPES = ["application/rss+xml", "application/xml", "text/xml"];
const MAX_TRACK = 1024 * 1024;
const MAX_FEED = 4 * MAX_TRACK;
const mime = (value?: string | null) => value?.split(";", 1)[0].trim().toLowerCase() ?? "";

async function sha256(text: string) {
  const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(bytes)].map(b => b.toString(16).padStart(2,"0")).join("");
}

export async function ingestPublisherCaptions(articleId: string, service: Service): Promise<{ status: Outcome }> {
  if (!z.uuid().safeParse(articleId).success) return { status: "invalid" };
  const deadline = Date.now() + 20_000;
  const budget = new AbortController();
  const timer = setTimeout(() => budget.abort(), deadline - Date.now());
  const remaining = () => {
    if (Date.now() >= deadline || budget.signal.aborted) throw new Error("publisher_deadline");
    return deadline - Date.now();
  };
  async function rpc(step: "plan" | "commit", fields: Record<string, unknown> = {}) {
    remaining();
    const response = await service("/v1/internal/publisher-captions/" + step,
      { article_id: articleId, ...fields }, budget.signal);
    if (!response.ok || response.redirected || mime(response.headers.get("Content-Type")) !== "application/json") {
      await response.body?.cancel().catch(() => {});
      throw new Error("publisher_service_unavailable");
    }
    const bytes = await readBoundedBytes(response, 65537, remaining());
    if (bytes.length > 65536) throw new Error("publisher_service_invalid");
    return JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(bytes)) as unknown;
  }
  async function read(url: string, types: string[], limit: number): Promise<{ text: string } | { status: Outcome }> {
    remaining();
    // Both URLs originate in the reviewed plan, never from arbitrary feed text.
    const response = await fetch(url, {
      signal: budget.signal, redirect: "error", headers: { Accept: types.join(", ") },
    });
    const reject = (status: Outcome) => {
      response.body?.cancel().catch(() => {});
      return { status };
    };
    if (response.redirected || (response.url && response.url !== url) ||
        (response.status >= 300 && response.status < 400)) return reject("denied");
    if (response.status === 401 || response.status === 403) return reject("denied");
    if (response.status !== 200) return reject("unavailable");
    if (!types.includes(mime(response.headers.get("Content-Type")))) return reject("unsupported");
    if (Number(response.headers.get("Content-Length")) > limit) return reject("invalid");
    const bytes = await readBoundedBytes(response, limit + 1, remaining());
    if (!bytes.length || bytes.length > limit) return { status: "invalid" };
    try {
      // Preserve a UTF-8 BOM and newline bytes for verification by the server.
      return { text: new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes) };
    } catch { return { status: "invalid" }; }
  }
  try {
    const raw = await rpc("plan");
    const terminal = resultSchema.safeParse(raw);
    if (terminal.success) return terminal.data.status === "stored" ? { status: "invalid" } : terminal.data;
    const plan = planSchema.parse(raw);
    const feed = await read(plan.feed_url, FEED_TYPES, MAX_FEED);
    if ("status" in feed) return feed;
    const parsed = parseCanonicalFeed(feed.text, plan.feed_url, { maxEntries: 1000 });
    if (!parsed || parsed.format !== "rss" || parsed.entries.length >= 1000) return { status: "unverified" };
    const matches = parsed.entries.filter(row => row.guid === plan.guid);
    const episode = matches[0];
    if (matches.length !== 1 || episode.url !== plan.canonical_url || !episode.podcast?.audio_url ||
        await sha256(episode.podcast.audio_url) !== plan.media_sha256) return { status: "changed" };
    const refs = episode.podcast.transcripts;
    if (!refs?.length) return { status: "unverified" };
    const tried = new Set<string>();
    let last: Outcome = "unsupported";
    let transient = false;
    for (const ref of refs) {
      const type = mime(ref.type);
      if (type !== "text/vtt" && type !== "application/x-subrip") continue;
      const track = plan.tracks.find(t => t.url === ref.url && t.mime === type
        && t.language.toLowerCase() === ref.language?.toLowerCase());
      if (!track) {
        if (!tried.size) last = "denied";
        continue;
      }
      if (tried.has(track.url)) continue;
      tried.add(track.url);
      const body = await read(track.url, [track.mime], MAX_TRACK).catch(() => ({ status: "unavailable" as const }));
      if ("status" in body) {
        last = body.status;
        transient ||= last === "unavailable";
        continue;
      }
      const result = resultSchema.parse(await rpc("commit", {
        ...track, edition: plan.edition, media_sha256: plan.media_sha256, caption: body.text,
      }));
      if (result.status !== "invalid") return result;
      last = "invalid";
    }
    return { status: transient ? "unavailable" : last };
  } catch {
    // An interrupted commit may already have succeeded. A queue retry first
    // checks the stored verified track before doing any publisher fetch.
    return { status: "unavailable" };
  } finally { clearTimeout(timer); }
}
