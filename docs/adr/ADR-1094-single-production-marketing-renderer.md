# ADR-1094: One production marketing template and atomic release

- **Related Issue**: `#1094`
- Status: Proposed for #1094, 2026-12-31
- Supersedes ADR-0013's production Ploy HTML rendering/publish ownership; preserves its apex ingress, DNS/email and backend prefix isolation.
- Source provenance: authorized official ReaderPod Ploy Git checkout `83fc91332da8c9d85e02703a3a657157c7cf20f2`, tree `2e5373c5470fca15df77d1973f0c848e7dec08d6`, previously published 2026-12-31 04:49 UTC. The site and public assets are the owner's existing marketing design, not a third-party template. Preserve the source checkout and its lock as provenance, and existing attribution/license. The imported Ploy Astro dependency tree failed the high/critical vulnerability audit; retire its build-only integration rather than waive the gate. The current frozen Bun lock uses the existing ReaderPod Web Vite/React build pattern and original branded public components; no runtime SSR service or new resource. No private pages, provider secrets, generated environment files or unrelated platform integration are imported.

## Decision

The user explicitly selected the unified production release workflow. The ReaderPod repository becomes the sole production marketing source and protected release owner. Ploy remains a design preview; its publish/sync does not update the production apex. Adopt the actual Ploy Layout, SiteNav, SiteFooter, UI typography/container/button and global token source, with native homepage components and public assets from the pinned source. There is no independently authored second page shell, CSS palette, header or footer. The SEO registry owns editorial content and metadata only, consumed at build time. A single static site build generates homepage, every registered SEO page and legal/support variants; Worker asset binding serves only manifest-owned paths. Home and SEO share the same build identity. CI rejects stale/mixed artifacts and newly introduced alternative shell/style owners. The legal membership flag remains evaluated using the current Worker policy, selecting two prebuilt canonical variants; internal variant files are not public URLs.

Use Worker-first static assets (`MARKETING_ASSETS`, `run_worker_first:true`, no SPA fallback), exact public path and emitted asset manifest. Backend `/v1`, `/admin`, `/health`, `/.well-known`, private app and OAuth remain under existing authority. Keep `/membership` current exact flag behavior. No generic Ploy HTML proxy or distinct fallback renderer for root/registered/unknown routes. Preserve necessary legacy provider analytics/form/asset compatibility only where actually used, without broader auth, cookies or IP forwarding. No dynamic fetching/DB/R2/secret in editorial rendering. No new subscription: Cloudflare Static Assets have no additional storage fee; existing Worker-first invocations retain normal pricing and limits (25MiB per file, 20k/100k files free/paid). Build validates capacity. Preserve prior observed assets for cached pages via narrowly scoped existing compatibility if needed; no Ploy page fallback. No DNS or production edits outside normal protected release.

## Alternatives

Manual CSS copy or two separately published pages can drift and are rejected. Runtime fetch of Ploy template would add external I/O and failure. A shared Ploy artifact pipeline also requires atomic publishing and independent access/credentials, not chosen. Existing Ploy editing is useful for design exploration but not production owner.

## Rollback

Restore last approved paired Worker+static assets through existing protected release. Do not alter DNS, production secrets, Ploy publish, auth, billing or backend data. Validate static/version bindings, all page contracts, source fidelity, no route collisions and actual desktop/mobile before a fresh independent review. Deployment/CI/live behavior reported separately.
