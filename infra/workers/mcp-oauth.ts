/**
 * ReaderPod MCP OAuth 2.1 & RFC 9728 Protected Resource Metadata (Spec 009 / ADR-0925)
 *
 * Single source of truth for:
 * - RFC 9728 Protected Resource Metadata (/.well-known/oauth-protected-resource and .../v1/mcp)
 * - Canonical MCP resource URI resolution (never reflecting untrusted Host headers)
 * - RFC 9728 / RFC 6750 WWW-Authenticate challenge header builder
 * - Strict OAuth 2.1 RS256 JWT verification (iss, aud, exp, nbf, valid sub)
 */

import { validateFolioMemoryUserId } from "./folio-memory";
import {
  DEFAULT_MCP_RESOURCE_URL,
  isAllowedClerkIssuer,
  normalizeIssuerUrl,
  resolveCanonicalMcpResourceUrl,
  verifyClerkJWT,
  type IntegrationsEnv,
} from "./integrations";

export { DEFAULT_MCP_RESOURCE_URL, resolveCanonicalMcpResourceUrl };

export const MCP_PROTECTED_RESOURCE_ROOT_PATH = "/.well-known/oauth-protected-resource";
export const MCP_PROTECTED_RESOURCE_SCOPED_PATH = "/.well-known/oauth-protected-resource/v1/mcp";
export const MCP_OAUTH_SCOPES_SUPPORTED = ["openid", "profile", "email"] as const;
export const MCP_RESOURCE_NAME = "ReaderPod MCP Server";
export const MCP_RESOURCE_DOCUMENTATION_URL = "https://getreaderpod.app/support";

export interface McpOAuthEnv
  extends Pick<IntegrationsEnv, "CLERK_ISSUER" | "CLERK_JWKS_URL" | "MCP_RESOURCE_URL"> {}

export interface OAuthProtectedResourceMetadata {
  resource: string;
  authorization_servers: string[];
  bearer_methods_supported: ["header"];
  scopes_supported: string[];
  resource_name: string;
  resource_documentation: string;
}

export type McpOAuthVerificationResult =
  | {
      ok: true;
      sub: string;
      iss?: string;
      aud?: string | string[];
    }
  | {
      ok: false;
      reason: string;
    };

function sanitizeAuthParamValue(raw: string): string {
  return raw.replace(/["\\\r\n]+/g, " ").replace(/\s+/g, " ").trim().slice(0, 200);
}

export function isMcpProtectedResourceMetadataPath(pathname: string): boolean {
  const normalized = pathname.replace(/\/{2,}/g, "/").replace(/\/+$/, "") || "/";
  return (
    normalized === MCP_PROTECTED_RESOURCE_ROOT_PATH ||
    normalized === MCP_PROTECTED_RESOURCE_SCOPED_PATH
  );
}

export function buildMcpResourceMetadataUrl(resourceUrl: string = DEFAULT_MCP_RESOURCE_URL): string {
  let parsed: URL;
  try {
    parsed = new URL(resourceUrl);
  } catch {
    parsed = new URL(DEFAULT_MCP_RESOURCE_URL);
  }
  const cleanPath = parsed.pathname.replace(/\/+$/, "");
  return `${parsed.origin}${MCP_PROTECTED_RESOURCE_ROOT_PATH}${cleanPath}`;
}

export function buildMcpWwwAuthenticateHeader(
  resourceUrl: string = DEFAULT_MCP_RESOURCE_URL,
  options?: { error?: string; errorDescription?: string }
): string {
  const metadataUrl = buildMcpResourceMetadataUrl(resourceUrl);
  const parts: string[] = [];
  if (options?.error) {
    const cleanError = sanitizeAuthParamValue(options.error);
    if (cleanError) {
      parts.push(`error="${cleanError}"`);
    }
  }
  if (options?.errorDescription) {
    const cleanDesc = sanitizeAuthParamValue(options.errorDescription);
    if (cleanDesc) {
      parts.push(`error_description="${cleanDesc}"`);
    }
  }
  parts.push(`resource_metadata="${metadataUrl}"`);
  return `Bearer ${parts.join(", ")}`;
}

export function mcpUnauthorizedResponse(
  env?: Pick<McpOAuthEnv, "MCP_RESOURCE_URL">,
  options?: {
    code?: string;
    message?: string;
    error?: string;
    errorDescription?: string;
  }
): Response {
  const resourceUrl = resolveCanonicalMcpResourceUrl(env);
  const wwwAuthenticate = buildMcpWwwAuthenticateHeader(
    resourceUrl,
    options?.error
      ? {
          error: options.error,
          errorDescription: options.errorDescription,
        }
      : undefined
  );
  return Response.json(
    {
      code: options?.code || "UNAUTHORIZED",
      message: options?.message || "OAuth 2.1 Bearer access token is required for MCP access.",
    },
    {
      status: 401,
      headers: {
        "Cache-Control": "private, no-store",
        Vary: "Authorization",
        "WWW-Authenticate": wwwAuthenticate,
      },
    }
  );
}

export function handleOAuthProtectedResourceMetadata(
  request: Request,
  env: McpOAuthEnv
): Response {
  const method = request.method.toUpperCase();
  if (method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
        "Access-Control-Allow-Headers": "Authorization, Content-Type, Accept",
        "Access-Control-Max-Age": "86400",
        "Cache-Control": "public, max-age=300",
      },
    });
  }

  if (method !== "GET" && method !== "HEAD") {
    return Response.json(
      {
        ok: false,
        code: "METHOD_NOT_ALLOWED",
        message: "Only GET, HEAD, and OPTIONS are supported.",
      },
      {
        status: 405,
        headers: {
          Allow: "GET, HEAD, OPTIONS",
          "Cache-Control": "no-store",
          "Access-Control-Allow-Origin": "*",
        },
      }
    );
  }

  const configuredIssuer = normalizeIssuerUrl(env.CLERK_ISSUER || "");
  if (!configuredIssuer || !isAllowedClerkIssuer(configuredIssuer, configuredIssuer)) {
    return Response.json(
      {
        ok: false,
        code: "OAUTH_NOT_CONFIGURED",
        message: "Authorization server issuer is not configured on this gateway.",
      },
      {
        status: 503,
        headers: {
          "Cache-Control": "no-store",
          "Access-Control-Allow-Origin": "*",
        },
      }
    );
  }

  const metadata: OAuthProtectedResourceMetadata = {
    resource: resolveCanonicalMcpResourceUrl(env),
    authorization_servers: [configuredIssuer],
    bearer_methods_supported: ["header"],
    scopes_supported: [...MCP_OAUTH_SCOPES_SUPPORTED],
    resource_name: MCP_RESOURCE_NAME,
    resource_documentation: MCP_RESOURCE_DOCUMENTATION_URL,
  };

  const headers: Record<string, string> = {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "public, max-age=300",
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
  };

  if (method === "HEAD") {
    return new Response(null, { status: 200, headers });
  }

  return new Response(JSON.stringify(metadata), { status: 200, headers });
}

export async function verifyMcpOAuthJwt(
  token: string,
  env: McpOAuthEnv
): Promise<McpOAuthVerificationResult> {
  const trimmed = token.trim();
  if (!trimmed) {
    return { ok: false, reason: "missing_token" };
  }

  const resourceUrl = resolveCanonicalMcpResourceUrl(env);
  const verified = await verifyClerkJWT(trimmed, env, {
    requiredAudience: resourceUrl,
    requireConfiguredIssuer: true,
  });

  if (!verified.ok || !verified.sub) {
    return { ok: false, reason: verified.reason || "invalid_token" };
  }

  const validUserId = validateFolioMemoryUserId(verified.sub);
  if (!validUserId) {
    return { ok: false, reason: "invalid_sub" };
  }

  return {
    ok: true,
    sub: validUserId,
    iss: verified.iss,
    aud: verified.aud,
  };
}
