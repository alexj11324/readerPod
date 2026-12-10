# Architecture Decision Records (ADRs)

ReaderPod records significant architectural, infrastructure, storage, vendor, and governance decisions as immutable, version-controlled ADRs.

## Naming & GitHub Issue Binding Policy (Binding)

To eliminate multi-branch / multi-agent numbering collisions (following Kubernetes KEP / Rust RFC discipline):

1. **Every new ADR MUST bind 1:1 to a GitHub Issue** (labeled `adr`):
   - Filename format: `ADR-<4-digit-issue-number>-<kebab-slug>.md` (e.g., `ADR-0013-ploy-marketing-site-cloudflare-worker-proxy.md` for Issue `#13`).
   - Header MUST contain `- **Related Issue**: `#<issue-number>`` matching the filename number.
2. **Frozen Legacy Baseline (`0001`–`0006`)**: Pre-existing ADRs already merged into `main` keep their historical filenames to preserve existing cross-references. Never add new `000x-*.md` files.
3. **CI Enforcement**: `scripts/adr-governance-check.sh` runs in `.github/workflows/sdd-governance-check.yml` on every PR and blocks duplicate prefixes, missing Issue links, or unregistered ADRs.

## Status Lifecycle
- **Proposed**: Under evaluation; requires spike/prototype or cost/SKU verification before becoming binding.
- **Accepted**: Verified and binding across all specs and implementations.
- **Superseded**: Replaced by a newer ADR (link to replacement).

## ADR Index

| ID | Issue | Status | Title |
|---|---|---|---|
| `0001` | `#1`, `#2` | Proposed | [Cloudflare-First Django & PostgreSQL Deployment Topology](0001-cloudflare-django-postgresql-topology.md) |
| `0002` | `#2` | Accepted | [Adopt GitHub Spec Kit (`v1.4.8`) for Spec-Driven Development](0002-spec-kit-sdd-adoption.md) |
| `0003` | `#1` | Accepted | [iOS Local Persistence (GRDB.swift), Auth (Clerk), Monetization (RevenueCat) & Observability (PostHog)](0003-ios-local-storage-auth-and-observability.md) |
| `0004` | `#1` | Accepted | [Backend API (Django Ninja), PlanetScale Postgres, CF Email Sending & CF AI Gateway](0004-planetscale-postgres-django-ninja-and-cf-gateway.md) |
| `0005` | `#1` | Accepted | [Multi-Source Content Acquisition, Parsing Routing & Transcript-First Pipeline](0005-multi-source-content-acquisition-and-transcript-routing.md) |
| `0006` | `#5`–`#9` | Accepted | [Unified AI/Media Provider Cost Governance, Free-First Routing & Privacy-Scoped Caching](0006-ai-provider-cost-governance-and-routing.md) |
| `ADR-0011` | `#11` | Accepted | [Discover V2 Free-First Content Supply, Extraction Waterfall, TypeSafe Jev Decisions & Paywall Allowlist Policy](ADR-0011-content-supply-extraction-waterfall-and-blocklist.md) |
| `ADR-0012` | `#12` | Accepted | [Author & Publisher Registry, 4-Class Image Separation, and Edge Enrichment Pipeline](ADR-0012-author-publisher-registry-and-enrichment.md) |
| `ADR-0013` | `#13` | Accepted | [Ploy Marketing Site & Cloudflare Worker Same-Domain Reverse Proxy (`getreaderpod.app`)](ADR-0013-ploy-marketing-site-cloudflare-worker-proxy.md) |
| `ADR-0014` | `#14` | Accepted | [Zone A Discover R2 Shared Caching & Official Media Pass-Through — No AI Pre-Warming](ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md) |
| `ADR-0015` | `#15` | Accepted | [iOS 26 Native Liquid Glass HIG & 4-Layer Programmatic UI/Scroll Anti-Regression System](ADR-0015-ios26-native-hig-and-four-layer-anti-regression.md) |
| `ADR-0019` | `#19` | Accepted | [Unified Defuddle HTML Extraction & Single Source of Truth (SSOT) Import Pipeline](ADR-0019-unified-defuddle-extraction-and-ssot.md) |
| `ADR-0020` | `#20` | Accepted | [Author Registry V2 — Two-Layer Acquisition (RSSHub + Firecrawl Cloud) & Persistent Multi-Author Registry](ADR-0020-author-registry-rsshub-firecrawl.md) |
| `ADR-0021` | `#21` | Accepted | [Publisher Brand Registry V2 — Permanent Cloudflare R2 Store, Two-Path Acquisition & Deterministic Firecrawl Enrichment](ADR-0021-publisher-brand-registry-r2-and-firecrawl.md) |
| `ADR-0031` | `#31` | Accepted | [Native First / OSS Second Governance & Apple Official Diagnostic Gates](ADR-0031-native-first-oss-second-and-apple-gates.md) |
| `ADR-0033` | `#33` | Accepted | [Markdown-First Authoritative Content Architecture, Conformance Contract & Phased Migration](ADR-0033-markdown-first-content-architecture.md) |
| `ADR-0038` | `#38` | Accepted | [Feed & Newsletter Ingestion Standardization (Content G — PostalMime, Feedsmith & Markdown-First Integration)](ADR-0038-feed-and-newsletter-ingestion-standardization.md) |
| `ADR-0047` | `#47` | Accepted | [Native TextKit 2 Highlights, Exact UTF-16 Anchors, and `UIFindInteraction`](ADR-0047-native-textkit2-highlights-and-uifindinteraction.md) |
| `ADR-0049` | `#49`, `#30` | Accepted | [Feed & Reader Reliability, Unified Async ImageIO Media Pipeline, and Production Observability](ADR-0049-feed-reader-reliability-image-pipeline-and-observability.md) |
| `ADR-0050` | `#50` | Accepted | [Mature EPUB/ZIP Extraction, PDFKit + On-Device Vision OCR, and Local HTML Alignment](ADR-0050-mature-epub-zip-and-pdfkit-vision-ocr.md) |
| `ADR-0051` | `#51` | Accepted | [Core Spotlight Local Article Indexing, Privacy Boundaries & System Dictionary Verification](ADR-0051-core-spotlight-local-indexing-and-privacy.md) |
| `ADR-0107` | `#107` | Accepted | [Vercel AI SDK Structured Output Through Cloudflare AI Gateway](ADR-0107-vercel-ai-sdk-cloudflare-ai-gateway-migration.md) |
