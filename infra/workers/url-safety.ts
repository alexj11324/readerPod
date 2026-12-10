// ---------------------------------------------------------------------------
// Security & SSRF Guards (IPv4, IPv6, obfuscated literals, internal hosts)
// ---------------------------------------------------------------------------

function parseIpv4Octets(host: string): [number, number, number, number] | null {
  // Standard dotted quad
  const quad = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (quad) {
    const nums = [Number(quad[1]), Number(quad[2]), Number(quad[3]), Number(quad[4])];
    if (nums.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)) {
      return [nums[0], nums[1], nums[2], nums[3]];
    }
    return null;
  }

  // Single 32-bit decimal or hex integer (e.g. 2130706433 or 0x7f000001)
  if (/^\d+$/.test(host) || /^0x[0-9a-f]+$/i.test(host)) {
    const val = host.startsWith("0x") || host.startsWith("0X") ? Number.parseInt(host, 16) : Number(host);
    if (Number.isInteger(val) && val >= 0 && val <= 0xffffffff) {
      return [(val >>> 24) & 255, (val >>> 16) & 255, (val >>> 8) & 255, val & 255];
    }
  }

  // Octal/hex dotted quad (e.g. 0177.0.0.1)
  const parts = host.split(".");
  if (parts.length === 4 && parts.every((p) => /^(0x[0-9a-f]+|0[0-7]+|\d+)$/i.test(p))) {
    const nums = parts.map((p) => {
      if (/^0x/i.test(p)) return Number.parseInt(p, 16);
      if (p.length > 1 && p.startsWith("0")) return Number.parseInt(p, 8);
      return Number(p);
    });
    if (nums.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)) {
      return [nums[0], nums[1], nums[2], nums[3]];
    }
  }

  return null;
}

function isDisallowedIpv4(octets: [number, number, number, number]): boolean {
  const [a, b] = octets;
  if (a === 0) return true; // 0.0.0.0/8 (this network)
  if (a === 10) return true; // 10.0.0.0/8 (RFC1918)
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 (CGNAT)
  if (a === 127) return true; // 127.0.0.0/8 (loopback)
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 (link-local / cloud metadata)
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 (RFC1918)
  if (a === 192 && b === 168) return true; // 192.168.0.0/16 (RFC1918)
  if (a === 192 && b === 0) return true; // 192.0.0.0/24 & 192.0.2.0/24
  if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15 (benchmarking)
  if (a >= 224) return true; // multicast & reserved (224.0.0.0/4, 240.0.0.0/4)
  return false;
}

function isDisallowedIpv6(rawHost: string): boolean {
  const host = rawHost.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host.includes(":")) return false;
  if (host === "::" || host === "::1" || host === "0:0:0:0:0:0:0:1" || host === "0:0:0:0:0:0:0:0") {
    return true;
  }
  // Strip zone index if present (e.g. fe80::1%eth0)
  const noZone = host.split("%")[0];
  // IPv4-mapped IPv6 in dotted form (::ffff:127.0.0.1)
  const v4MappedDotted = noZone.match(/^::ffff:(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$/i);
  if (v4MappedDotted) {
    const octets = parseIpv4Octets(v4MappedDotted[1]);
    return octets ? isDisallowedIpv4(octets) : true;
  }
  // IPv4-mapped IPv6 in hex form (::ffff:7f00:1 or ::ffff:a9fe:a9fe)
  const v4MappedHex = noZone.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/i);
  if (v4MappedHex) {
    const hi = Number.parseInt(v4MappedHex[1], 16);
    const lo = Number.parseInt(v4MappedHex[2], 16);
    const octets: [number, number, number, number] = [
      (hi >>> 8) & 255,
      hi & 255,
      (lo >>> 8) & 255,
      lo & 255,
    ];
    return isDisallowedIpv4(octets);
  }
  // ULA (fc00::/7), link-local (fe80::/10), multicast (ff00::/8)
  const firstGroup = noZone.split(":")[0];
  if (firstGroup) {
    const val = Number.parseInt(firstGroup, 16);
    if (!Number.isNaN(val)) {
      if ((val & 0xfe00) === 0xfc00) return true; // fc00::/7
      if ((val & 0xffc0) === 0xfe80) return true; // fe80::/10
      if ((val & 0xff00) === 0xff00) return true; // ff00::/8
    }
  }
  return false;
}

export function isPrivateOrBlockedHost(hostname: string): boolean {
  const host = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "").replace(/\.+$/, "");
  if (!host) return true;
  if (
    host === "localhost" ||
    host === "localhost.localdomain" ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal") ||
    host === "metadata.google.internal" ||
    host === "metadata.goog" ||
    host === "metadata" ||
    host === "instance-data"
  ) {
    return true;
  }
  if (isDisallowedIpv6(host)) {
    return true;
  }
  const octets = parseIpv4Octets(host);
  if (octets && isDisallowedIpv4(octets)) {
    return true;
  }
  return false;
}

export function validateSafePublicHttpUrl(
  rawUrl: string,
  baseUrl?: string
): { ok: true; url: URL } | { ok: false; reason: string } {
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    return { ok: false, reason: "empty_url" };
  }
  let parsed: URL;
  try {
    parsed = baseUrl ? new URL(trimmed, baseUrl) : new URL(trimmed);
  } catch {
    return { ok: false, reason: "invalid_url" };
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return { ok: false, reason: `disallowed_scheme_${parsed.protocol.replace(/:$/, "")}` };
  }
  if (parsed.username || parsed.password) {
    return { ok: false, reason: "embedded_credentials_disallowed" };
  }
  if (isPrivateOrBlockedHost(parsed.hostname)) {
    return { ok: false, reason: "private_or_blocked_host" };
  }
  return { ok: true, url: parsed };
}

