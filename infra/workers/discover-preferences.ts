// An owner mutation is not a ranking hint. No R2 mirror, fallback or synthetic
// acknowledgement. The authority serializes commands against a reset epoch.
import { readBoundedBytes } from "./bounded-body";
import { sha256HexSync } from "./markdown-content";

export const preferencePath = "/v1/discover/preferences/commands-v1";
export const preferenceWitness = "X-ReaderPod-Preference-Proof-V1";
const policy = "owner-preferences-v1";
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const operation = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const revision = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
const headers = { "Cache-Control": "private, no-store", Vary: "Authorization" };
const reject = (status = 503, code = "preference_commands_unavailable") =>
  Response.json({code}, {status, headers});
const conflicts = new Set(["preference_command_conflict","preference_epoch_changed","preference_revision_changed",
  "preference_target_unavailable","preference_undo_changed"]);

type RecordValue = Record<string, unknown>;
function dictionary(value: unknown): value is RecordValue {
  return !!value && typeof value === "object" && !Array.isArray(value);
}
function validIntent(value: RecordValue): boolean {
  const c = value.command;
  if (Object.keys(value).length !== 4 || !dictionary(c) || typeof value.command_id !== "string" || !operation.test(value.command_id) ||
      typeof value.expected_reset_epoch !== "string" || !uuid.test(value.expected_reset_epoch) || !revision(value.expected_revision)) return false;
  if (c.action === "reset") return Object.keys(c).length === 2 &&
    (c.scope === "all" || c.scope === "dismissals" || c.scope === "history");
  if (typeof c.url_sha256 !== "string" || !/^[a-f0-9]{64}$/.test(c.url_sha256)) return false;
  if (c.action === "undo_hide") return Object.keys(c).length === 3 &&
    typeof c.hide_command_id === "string" && operation.test(c.hide_command_id);
  return c.action === "hide" && Object.keys(c).length === 2;
}
async function boundedJSON(response: Response) {
  const bytes = await readBoundedBytes(response,4097,5000);
  if (bytes.length > 4096) throw new Error("invalid_body");
  const raw = new TextDecoder("utf-8",{fatal:true,ignoreBOM:true}).decode(bytes);
  const decoded: unknown = JSON.parse(raw);
  if (!dictionary(decoded)) throw new Error("invalid_body");
  return {raw, decoded};
}

async function proof(secret: string, subject: string, method: string, raw: string) {
  const seconds = String(Math.floor(Date.now() / 1000));
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret),
    { name:"HMAC",hash:"SHA-256" }, false, ["sign"]);
  const message = ["readerpod-preference-command-v1", method, preferencePath, subject,
    seconds, sha256HexSync(raw)].join("\n");
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(message));
  return seconds + "." + Array.from(new Uint8Array(signature), b => b.toString(16).padStart(2,"0")).join("");
}

export async function preferenceCommand(
  request: Request, actor: string | undefined, secret: string | undefined,
  fetchPrivate: (req: Request) => Promise<Response | null>,
): Promise<Response> {
  const url = new URL(request.url);
  if (!actor || !/^[\x21-\x7e]{1,128}$/.test(actor)) return reject(401,"preference_access_denied");
  if (!secret) return reject();
  if (url.pathname !== preferencePath || url.search || !["POST","GET"].includes(request.method)) {
    return reject(400,"preference_invalid_command");
  }
  let intent: RecordValue | undefined;
  let body = "";
  if (request.method === "POST") {
    try {
      const parsed = await boundedJSON(new Response(request.body));
      if (!validIntent(parsed.decoded)) return reject(422,"preference_invalid_command");
      intent = parsed.decoded;
      body = parsed.raw;
    } catch { return reject(422,"preference_invalid_command"); }
  }
  try {
    // Only a verified session reaches this point. Mint a fresh request: no
    // caller header aliases or unrelated cookies cross the trust boundary.
    const internal = new Headers({
      "X-Worker-Secret": secret, "X-ReaderPod-Api-User-Id": actor,
      [preferenceWitness]: await proof(secret, actor, request.method, body),
    });
    if (body) internal.set("Content-Type","application/json");
    const res = await fetchPrivate(new Request(url, {
      method:request.method, headers:internal, body:body || undefined, redirect:"manual",
    }));
    if (!res) return reject();
    if (res.status === 401 || res.status === 403) return reject(res.status,"preference_access_denied");
    if (![200,409,422].includes(res.status)) return reject();
    if (!/\bprivate\b/i.test(res.headers.get("Cache-Control") || "") ||
        !/\bno-store\b/i.test(res.headers.get("Cache-Control") || "") ||
        !res.headers.get("Vary")?.split(",").some(v => v.trim().toLowerCase() === "authorization")) return reject();
    const {decoded:d} = await boundedJSON(res);
    if (intent && res.status === 409 && typeof d.code === "string" && conflicts.has(d.code)) return reject(409,d.code);
    if (intent && res.status === 422 && d.code === "preference_invalid_command") return reject(422,d.code);
    if (res.status !== 200 || d.policy !== policy) return reject();
    if (!intent) {
      if (!revision(d.revision) || typeof d.reset_epoch !== "string" || !uuid.test(d.reset_epoch)) return reject();
      return Response.json({policy,revision:d.revision,reset_epoch:d.reset_epoch},{headers});
    }
    const {command_id,outcome,applied_revision,applied_reset_epoch,current_revision,current_reset_epoch} = d;
    if (command_id !== intent.command_id || (outcome !== "applied" && outcome !== "replayed") ||
        !revision(applied_revision) || !revision(current_revision) || current_revision < applied_revision ||
        applied_revision !== Number(intent.expected_revision) + 1 ||
        typeof current_reset_epoch !== "string" || !uuid.test(current_reset_epoch) ||
        typeof applied_reset_epoch !== "string" || !uuid.test(applied_reset_epoch) ||
        (((intent.command as RecordValue).action === "reset") === (applied_reset_epoch === intent.expected_reset_epoch)) ||
        (outcome === "applied" && current_revision !== applied_revision) ||
        (current_revision === applied_revision && current_reset_epoch !== applied_reset_epoch)) return reject();
    return Response.json({policy,command_id,outcome,applied_revision,applied_reset_epoch,
      current_revision,current_reset_epoch},{headers});
  } catch { return reject(); }
}
