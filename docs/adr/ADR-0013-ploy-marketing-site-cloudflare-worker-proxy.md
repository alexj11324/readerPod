# ADR-0013: Ploy Marketing Site & Cloudflare Worker Same-Domain Reverse Proxy (`getreaderpod.app`)

- **Status**: Accepted
- **Date**: 2026-12-08
- **Related Issue**: `#13`
- **Owners**: Edge Infrastructure (`infra/workers/ploy-proxy.ts`, `infra/workers/index.ts`, `infra/wrangler.jsonc`)

## Context

`getreaderpod.app` serves both the public marketing & App Store legal website (`/`, `/privacy`, `/terms`, `/support`) and live production iOS API / OAuth endpoints (`/v1/*`, including Gmail OAuth callback `https://getreaderpod.app/v1/integrations/gmail/callback`), plus Cloudflare Email Sending (`founder@`, `support@`, `legal@`, Kindle delivery). Pointing the apex DNS directly to Ploy would break live iOS APIs and OAuth callbacks.

## Decision

1. **Keep DNS, SSL, Email Sending, and Apex Routing on Cloudflare**: `readerpod-edge-gateway` remains the single ingress for `getreaderpod.app`.
2. **Strict Backend Prefix Isolation**: Paths matching `/v1`, `/v1/*`, `/admin`, `/admin/*`, `/health`, and `/.well-known/*` NEVER proxy to Ploy.
3. **Follow Ploy Official Reverse-Proxy Best Practices (`infra/workers/ploy-proxy.ts`)**:
   - Serve versioned `/privacy`, `/terms`, and `/support` directly. Proxy the other non-reserved routes (pages, `/_ploy_static/*`, `/_ploy/*`, `/_p/*`, `/robots.txt`, `/llms.txt`, `/sitemap*.xml`, and future marketing pages/forms) to the deploy environment's `PLOY_SITE_ORIGIN`, an HTTPS origin without a path. Use Ploy's assigned project origin, never a Ploy-connected custom domain.
   - **Strip the `Origin` request header** when proxying to `*.ploy.build` so Ploy's analytics & visitor-enrichment beacons are not rejected for origin mismatch.
   - Forward `CF-Connecting-IP` as `X-Forwarded-For` / `X-Real-IP` and `X-Forwarded-Host: getreaderpod.app`; strip upstream `Domain=ploy.build` `Set-Cookie` headers.
   - Rewrite configured upstream host references in HTML, XML sitemaps, `robots.txt`, `llms.txt`, and `Location` redirects to `getreaderpod.app`.
   - **Built-in Website Fallback**: If the binding is missing or invalid, do not connect to an upstream. If Ploy fails (`>= 500` or > 8s timeout) or isn't configured, serve the built-in home page; routes that require an upstream return unavailable. The versioned legal pages do not depend on an upstream.

## Consequences

- Zero DNS changes, zero iOS API / OAuth downtime, and Ploy marketing edits go live on `getreaderpod.app` immediately on Publish.
- Permanent unit test guard in `infra/workers/__tests__/ploy-proxy.test.mjs` locks reserved-path isolation, `Origin` stripping, host rewriting, and 502 fallback.
