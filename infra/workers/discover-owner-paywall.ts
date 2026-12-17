import projection from "../../backend/apps/discovery/discover_owner_paywall.json" with { type: "json" };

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

// Build-time projection of the single owner authority, not a second denylist.
const domains = validateOwnerPaywallProjection(projection);
export function discoverOwnerPaywallHeld(host: string, policy: ReadonlySet<string> = domains): boolean {
  const normalized = host.trim().toLowerCase().replace(/\.$/, "");
  if (!normalized) return false;
  for (const domain of policy) {
    if (normalized === domain || normalized.endsWith("." + domain)) return true;
  }
  return false;
}

export function discoverOwnerPaywallUrl(url: string, policy: ReadonlySet<string> = domains): boolean {
  try { return discoverOwnerPaywallHeld(new URL(url).hostname, policy); } catch { return false; }
}

export function firstOwnerPaywallDomain(): string | null {
  return [...domains].sort()[0] ?? null;
}
