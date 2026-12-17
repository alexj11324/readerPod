import { AsyncLocalStorage } from "node:async_hooks";
import { readBoundedBytes } from "./bounded-body";

const DOMAIN = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/;

export function validateOwnerPaywallProjection(value: unknown): ReadonlySet<string> {
  if (!value || typeof value !== "object" || Object.keys(value).sort().join(",") !== "domains,version" ||
      !("version" in value) || value.version !== 1 || !("domains" in value) || !Array.isArray(value.domains)) {
    throw new Error("invalid_discover_owner_paywall_projection");
  }
  const domains: unknown[] = value.domains;
  if (domains.some(domain => typeof domain !== "string" || domain.length > 253 ||
      domain !== domain.trim() || !DOMAIN.test(domain)) || new Set(domains).size !== domains.length) {
    throw new Error("invalid_discover_owner_paywall_domains");
  }
  return new Set(domains as string[]);
}

export type WithOwnerPaywall = <T>(operation: () => Promise<T>) => Promise<T>;

export type OwnerPaywallSnapshot = {
  revision: number;
  domains: ReadonlySet<string>;
};

export const OWNER_PAYWALL_INTERNAL_PATH = "/v1/discover/owner-paywall-snapshot";
const requestPolicy = new AsyncLocalStorage<OwnerPaywallSnapshot | null>();

export function ownerPaywallSnapshot(): OwnerPaywallSnapshot | null {
  return requestPolicy.getStore() ?? null;
}

export function withOwnerPaywallSnapshot<T>(snapshot: OwnerPaywallSnapshot | null, operation: () => T): T {
  return requestPolicy.run(snapshot, operation);
}

export async function readOwnerPaywallSnapshot(
  fetchSnapshot: () => Promise<Response | null>,
): Promise<OwnerPaywallSnapshot | null> {
  let deadline: ReturnType<typeof setTimeout> | undefined;
  try {
    const response = await Promise.race([
      fetchSnapshot(),
      new Promise<null>(resolve => { deadline = setTimeout(() => resolve(null), 1_500); }),
    ]);
    if (response?.status !== 200 || !response.headers.get("Cache-Control")?.includes("no-store")) return null;
    const bytes = await readBoundedBytes(response, 65_537, 1_000);
    if (bytes.length > 65_536) return null;
    const value: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    if (!value || typeof value !== "object" || Object.keys(value).sort().join(",") !== "domains,revision" ||
        !("revision" in value) || typeof value.revision !== "number" ||
        !Number.isSafeInteger(value.revision) || value.revision < 1 || !("domains" in value)) return null;
    const domains = validateOwnerPaywallProjection({ version: 1, domains: value.domains });
    if ([...domains].reduce((bytes, domain) => bytes + domain.length + 4, 0) > 64_000) return null;
    return { revision: value.revision, domains };
  } catch {
    return null;
  } finally {
    if (deadline !== undefined) clearTimeout(deadline);
  }
}

const noDomains: ReadonlySet<string> = new Set();
export function configuredOwnerPaywallDomains(): ReadonlySet<string> {
  return ownerPaywallSnapshot()?.domains ?? noDomains;
}

export function discoverOwnerPaywallHeld(host: string, policy: ReadonlySet<string> = configuredOwnerPaywallDomains()): boolean {
  const normalized = host.trim().toLowerCase().replace(/\.$/, "");
  if (!normalized) return false;
  for (const domain of policy) {
    if (normalized === domain || normalized.endsWith("." + domain)) return true;
  }
  return false;
}

export function discoverOwnerPaywallUrl(url: string, policy: ReadonlySet<string> = configuredOwnerPaywallDomains()): boolean {
  try { return discoverOwnerPaywallHeld(new URL(url).hostname, policy); } catch { return false; }
}

export function firstOwnerPaywallDomain(): string | null {
  return [...configuredOwnerPaywallDomains()].sort()[0] ?? null;
}
