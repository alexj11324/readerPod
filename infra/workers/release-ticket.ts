type TicketEnv = {
  RELEASE_VERIFY_HOST?: string;
  RELEASE_VERIFY_PUBLIC_KEY?: string;
  RELEASE_VERIFY_EXPIRES_AT?: string;
  RELEASE_VERIFY_PHASE?: string;
  RELEASE_VERIFY_DJANGO_SOURCE?: string;
  RELEASE_VERSION?: { id: string };
  RELEASE_EXPECTED_DJANGO_ARTIFACT?: string;
};
const path = "/v1/ops/release-ready";
const hex = (s: string, length: number) => s.length === length && /^[0-9a-f]+$/.test(s);
const epoch = (s: string) => /^\d{10}$/.test(s) ? Number(s) : NaN;
function bytes(raw: string): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(raw.length / 2);
  for (let i = 0; i < out.length; i += 1) out[i] = Number.parseInt(raw.slice(i * 2, i * 2 + 2), 16);
  return out;
}
export type ReleasePurpose = "proof" | "ready" | "native-proof";

export function releasePurpose(request: Request): ReleasePurpose | undefined {
  const value = request.headers.get("X-ReaderPod-Release-Purpose");
  if (value === null) return "proof";
  if (value === "ready" || value === "native-proof") return value;
  return undefined;
}

export async function verifiesReleaseTicket(request: Request, env: TicketEnv, now = Math.floor(Date.now() / 1000)): Promise<boolean> {
  const url = new URL(request.url);
  const purpose = releasePurpose(request);
  const nonce = url.searchParams.get("nonce") ?? "";
  const phase = env.RELEASE_VERIFY_PHASE ?? "";
  const source = env.RELEASE_VERIFY_DJANGO_SOURCE ?? "";
  const artifact = env.RELEASE_EXPECTED_DJANGO_ARTIFACT ?? "";
  const version = env.RELEASE_VERSION?.id ?? "";
  const publicKey = env.RELEASE_VERIFY_PUBLIC_KEY ?? "";
  const hardEnd = epoch(env.RELEASE_VERIFY_EXPIRES_AT ?? "");
  const raw = request.headers.get("X-ReaderPod-Release-Ticket") ?? "";
  const [issuedRaw, untilRaw, signature, extra] = raw.split(".");
  const issued = epoch(issuedRaw ?? ""), until = epoch(untilRaw ?? "");
  if (request.method !== "GET" || url.protocol !== "https:" || url.host !== env.RELEASE_VERIFY_HOST ||
      url.pathname !== path || [...url.searchParams].length !== 1 || !hex(nonce, 32) ||
      !purpose || (phase !== "W0-D" && phase !== "W-D") || (purpose !== "proof" && phase !== "W-D") ||
      !hex(source, 40) || !hex(artifact, 64) ||
      !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(version) || !hex(publicKey, 64) ||
      !Number.isSafeInteger(now) || !Number.isFinite(hardEnd) || hardEnd <= now || hardEnd - now > 1800 ||
      extra !== undefined || !hex(signature ?? "", 128) || !Number.isFinite(issued) || !Number.isFinite(until) ||
      issued > now + 2 || now >= until || until <= issued || until - issued > 45 || until > hardEnd) return false;
  const domain = purpose === "proof" ? "readerpod-release-ticket-v1" : `readerpod-release-${purpose}-ticket-v1`;
  const body = [domain, "GET", url.host, path, phase, source, artifact, version, nonce, issuedRaw, untilRaw].join("\n");
  try {
    const key = await crypto.subtle.importKey("raw", bytes(publicKey), "Ed25519", false, ["verify"]);
    return await crypto.subtle.verify("Ed25519", key, bytes(signature), new TextEncoder().encode(body));
  } catch {
    return false;
  }
}
