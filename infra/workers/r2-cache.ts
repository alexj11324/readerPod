export async function sha256Hex(input: string): Promise<string> {
  const bytes = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

export function normalizeCacheText(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

export function scheduleR2Write(
  ctx: Pick<ExecutionContext, "waitUntil"> | undefined,
  writePromise: Promise<unknown>
): Promise<void> {
  const safe = writePromise.catch(() => undefined).then(() => undefined);
  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(safe);
    return Promise.resolve();
  }
  return safe;
}

/**
 * Returns true when a caller marks content as Zone B/C private so Edge handlers
 * bypass shared Zone A R2 caches (`cache/*`) and emit `Cache-Control: private, no-store`.
 */
export function isPrivateVisibilityZone(
  visibilityZone?: unknown,
  privacyZone?: unknown
): boolean {
  for (const candidate of [visibilityZone, privacyZone]) {
    if (typeof candidate !== "string") continue;
    const normalized = candidate.trim().toLowerCase();
    if (normalized === "private" || normalized === "zone_b" || normalized === "zone_c") {
      return true;
    }
  }
  return false;
}
