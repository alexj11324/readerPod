# ADR-0012: Author & Publisher Registry, 4-Class Image Separation, and Edge Enrichment Pipeline

- **Status**: Accepted
- **Date**: 2026-12-08
- **Related Issue**: `#12`
- **Related Spec**: `#1`, `specs/ROADMAP.md`
- **Owners**: Edge Gateway (`infra/workers/authors.ts`, `infra/workers/extract.ts`) & Backend Registry

## Context

ReaderPod is a Matter-first reading and discovery product where users follow individual writers across personal blogs, Substack/Ghost newsletters, and multi-author publications. Treating all images on a webpage interchangeably causes severe UX and legal defects:
- Multi-author publication logos (`nytimes.com`, `theatlantic.com`, etc.) masquerading as human author portraits.
- Social-card `og:image` banners or favicons leaking into author avatars or fabricated into article headers.
- Duplicate or noisy inline images (author bios, QR codes, 1×1 tracking pixels) cluttering reader prose.
- Missing license/attribution metadata for Wikipedia / Wikimedia Commons portraits and silent degradation when feeds, avatars, or covers fail to resolve.

## Constitution & Constraint Check

- **Matter-first & native iOS/iPadOS scope**: Serves structured author/publisher/cover metadata to native SwiftUI clients without cross-platform UI frameworks.
- **Cloudflare-first / Zero AWS**: Enrichment runs at the Cloudflare Edge Worker (`readerpod-edge-gateway`), caches cacheable portraits in Cloudflare R2 (`CONTENT_BUCKET`), and persists canonical registry metadata in PostgreSQL (PlanetScale Postgres). Zero AWS services.
- **Three-zone privacy & copyright isolation**: Only public Zone A author/publisher/article metadata is enriched and cached in R2; Zone B/C private or paywalled assets are never scraped, cached cross-user, or leaked into public discovery.

## Decision

### 1. Strict 4-Class Image Separation

Every image extracted or resolved in ReaderPod belongs to exactly one of four mutually exclusive classes:

| Image Class | Entity Scope | Authoritative Sources (Priority Order) | Forbidden Fallbacks | Caching & License Policy | Rendering Surface |
| --- | --- | --- | --- | --- | --- |
| **Author Avatar** | Individual `Person` | 1. Schema.org `Person` / `ProfilePage` `image`<br>2. IndieWeb `rel="me"` & `sameAs` (GitHub, Mastodon, X)<br>3. Personal-site portrait `<img>` hints<br>4. Wikipedia / Wikimedia Commons portrait (with license + attribution)<br>5. Verified personal-site `og:image` / `unavatar` / `apple-touch-icon` (personal sites only) | **NEVER** use multi-author publication logos, article hero images, or generic favicons as a human portrait | Cache in R2 (`authors/<hash>.jpg`) **only** when `avatar_license` permits (`first_party`, `cc0`, `public_domain`, `cc_by`, `cc_by_sa`); preserve `avatar_attribution` | Circular author avatar in profiles, bylines, and following lists |
| **Publisher Logo** | `Organization` / Publication | 1. Schema.org `Organization` / `publisher.logo`<br>2. Publication `apple-touch-icon` / manifest icon | **NEVER** substitute into an individual human author's avatar slot | First-party mark cached per publisher domain; never redistributed as a person portrait | Source badges, publication headers, multi-author mastheads |
| **Cover Image** | Article Hero / Lead Banner | 1. Explicit structural DOM hero (`<header>`, `.hero`, `.cover`, `.featured`) matching `og:image`<br>2. First extracted article `<img>` matching `og:image` / `twitter:image` | **NEVER** fabricate an in-article cover from a hidden social-only `og:image` card; **NEVER** reuse as author avatar | Referenced via canonical article URL; deduplicated against inline images | Article reader hero banner & rich feed card thumbnail |
| **Inline Images** | Article Body Figures | Cleaned DOM `<img>` / `<figure>` inside Readability/article root (promoting `data-src`/`srcset`) | **NEVER** include Cover Image duplicate, author avatars, QR codes, emojis, SVGs, or `<48px` tracking pixels | Referenced in extracted `blocks[]` (`block_type: "image"`) | In-flow reader prose with `<figcaption>` / `alt` caption |

### 2. Matter-Inspired Profile Builder & Enrichment Pipeline

```text
Discovery ──▶ Entity Resolution ──▶ Asset Resolver ──▶ Persistence & R2 Cache ──▶ CDN / API Reuse
```

1. **Discovery**: Fetch personal homepage (`https://<domain>/`, `www.` fallback) and optional article URL at Cloudflare Edge. Discover RSS/Atom/JSON Feeds (`<link rel="alternate">` + common feed paths), falling back to HTML article-index extraction and Google News RSS search.
2. **Entity Resolution**:
   - **Schema.org `Person` / `ProfilePage` FIRST** (before heuristics): extract canonical `name`, `description`/`bio`, `image`, `url`, and `sameAs[]` links connecting personal sites, publisher author pages, social profiles (GitHub, Mastodon, X), and Wikipedia/Wikidata.
   - **Multi-author publication guard**: Known multi-author domains (`nytimes.com`, `theatlantic.com`, `medium.com` apex, etc.) are short-circuited with `is_personal_site: false` and `avatar_url: null`.
   - **Same-name disambiguation**: Cross-check caller author hints, JSON-LD `Person` entries, and Wikipedia summary/disambiguation responses; emit `author_identity_conflict` when conflicting identities or Wikipedia disambiguation pages are detected.
3. **Asset Resolver (License & Attribution Check)**:
   - Resolve `avatar_url`, `avatar_source`, `avatar_license`, and `avatar_attribution`.
   - For Wikipedia/Wikimedia Commons portraits, query Wikimedia `imageinfo` (`extmetadata`) to record exact license (`cc0`, `public_domain`, `cc_by`, `cc_by_sa`, `unknown`) and attribution string.
4. **PostgreSQL Metadata + Cloudflare R2 Cacheable Assets**:
   - Canonical author/publisher records (name, bio, `same_as[]`, feed URL, attribution, license) belong in PostgreSQL.
   - Cacheable avatar binaries (`first_party`, CC, public domain) are written asynchronously (`ctx.waitUntil`) to Cloudflare R2 under deterministic key `authors/<sha256_24>.jpg` when `CONTENT_BUCKET` is bound. Platform-hosted avatars (`platform_profile`) and unknown-license assets are not mirrored into R2.
5. **CDN / API Reuse**:
   - `/v1/authors/resolve` caches JSON responses in Cloudflare `caches.default` for 7 days (`CACHE_TTL_SECONDS = 604800`), returning backward-compatible fields (`avatar_source`, `avatar_license`, `avatar_attribution`, `same_as`, `bio`).

### 3. Server-Side PostHog Observability (7 Backend Events)

All edge worker observability events are emitted non-blocking via `capturePostHogEvent(env, event, properties, ctx)` (`ctx.waitUntil`, gracefully no-op when `POSTHOG_PROJECT_TOKEN` is unset):

| Event Name | Emitter | Trigger Condition | Key Properties |
| --- | --- | --- | --- |
| `author_discovery_failed` | `authors.ts` | Both homepage and article HTML fetches fail (timeout, HTTP error, non-HTML) | `domain`, `article_url`, `author_hint` |
| `author_avatar_missing` | `authors.ts` | Personal-site enrichment completes with `avatar_url === null` | `domain`, `display_name`, `same_as_count` |
| `author_avatar_fetch_failed` | `authors.ts` | An explicit avatar candidate lookup/HEAD check or R2 mirror fetch fails | `domain`, `stage`, `candidate_url` |
| `author_identity_conflict` | `authors.ts` | Multiple distinct JSON-LD `Person` names, hint-vs-JSON-LD mismatch, or Wikipedia disambiguation page | `domain`, `reason`, `author_hint`, `resolved_name`, `candidates` |
| `author_feed_fetch_failed` | `authors.ts` | No RSS/Atom/JSON feed found via `<link rel="alternate">` or common feed paths | `domain`, `fallback_articles_count` |
| `publisher_logo_missing` | `authors.ts` | Multi-author publication without resolved logo, or site missing both JSON-LD `Organization`/`publisher.logo` and `apple-touch-icon` | `domain`, `is_multi_author` |
| `article_cover_missing` | `extract.ts` | Web article extraction yields neither `hero_image_url` nor a promoted `cover` block | `domain`, `url`, `has_inline_images`, `block_count` |

## Consequences

- **Positive**: Eliminates logo-as-avatar and fabricated-cover bugs, provides legal/attribution compliance for Wikimedia Commons portraits, and surfaces real-time failure rates per domain in PostHog.
- **Trade-offs**: Wikimedia `extmetadata` adds one bounded subrequest (`<= 3s`) only on cache misses that fall through to Wikipedia portraits; R2 mirroring is strictly async via `ctx.waitUntil` so p95 response latency is unaffected.
- **Exit / Migration Path**: Because `AuthorResolvePayload` additions are strictly additive and R2 caching is gated on `env.CONTENT_BUCKET`, the Worker degrades cleanly in local dev and can swap persistence targets without breaking iOS clients.
