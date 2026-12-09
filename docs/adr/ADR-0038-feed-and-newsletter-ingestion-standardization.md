# ADR-0038: Feed & Newsletter Ingestion Standardization (Content G)

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#38` (Epic `#28`, linked with `#33` Content E and `#34` Content F)
- **Supersedes**: Hand-rolled regex XML feed parsers in `infra/workers/{author-rsshub,discover,authors,extract}.ts` and hand-rolled raw MIME parser in `infra/workers/integrations.ts`

## Context

ReaderPod's Content Acquisition layer previously contained:
1. **Four duplicate regex XML feed parsers** across `author-rsshub.ts`, `discover.ts`, `authors.ts` (Google News RSS), and `extract.ts` (Techmeme RSS), which lacked unified namespace handling (`content:encoded`, `dc:*`, `media:*`, `itunes:*`, `podcast:*`), `xml:base` relative URL resolution, RDF 1.0 support, and XXE/DOCTYPE hardening.
2. **A hand-rolled RFC 822 MIME parser** (`parseRawMimeEmail` / `parseMimeHeadersAndBody` / `decodeQuotedPrintableToBytes`) in `integrations.ts` and a plain-text-stripping newsletter block converter that dropped inline `<a href>` links, flattened data tables, leaked raw tracking URLs into visible body text/reading time on plain-text fallbacks, and left `html_content` unsanitized.

As part of the Markdown-first Epic (`#28`), Issue `#38` (Content G) standardizes the **Feed & Newsletter Acquisition Layer** with mature, permissive-license open-source parsers and feeds directly into `#33`'s `markdown_v1` contract and `#34`'s production migration gates.

## Decision

### 1. Mature Open-Source Parsers (Pinned Versions & Licenses)

| Layer | Library | Version | License | Runtime | Role |
|---|---|---|---|---|---|
| Raw RFC 822 MIME & RFC 2047 | [`postal-mime`](https://github.com/postalsys/postal-mime) | `4.2.1` | `MIT-0` | CF Workers V8 (zero Node built-ins) | Official Cloudflare Email Worker MIME parser; replaces all hand-rolled MIME/QP/Base64/RFC2047 code in `integrations.ts` |
| RSS 2.0 / RDF / Atom / JSON Feed (Edge) | [`feedsmith`](https://github.com/macieklamberski/feedsmith) | `3.1.0` | `MIT` | CF Workers V8 (zero dependencies) | Single SSOT parser in `infra/workers/feed-parser.ts`; replaces all 4 duplicate regex XML parsers |
| RSS / Atom (Django fallback) | [`feedparser`](https://github.com/kurtmckee/feedparser) | Existing pin | `BSD-2-Clause` | Python 3.12 | Retained in `backend/apps/ingestion/service.py` with `content:encoded` preference, visible-prose word counting, XXE stripping, and cross-language conformance (`evals/feed-newsletter-conformance.json`) |
| HTML → GFM Markdown | [`defuddle/full`](https://github.com/kepano/defuddle) (`createMarkdownContent`) | `^0.19.13` | `MIT` | CF Workers V8 (via `dom-parser-shim.ts` + `linkedom/worker`) | Reuses `#33` official Markdown converter — zero parallel HTML→Markdown converter |

### 2. Unified Canonical Contracts

- **Feed SSOT (`infra/workers/feed-parser.ts`, `parser_version: "feedsmith_v1"`)**:
  - Parses RSS 2.0, RDF (RSS 1.0), Atom 1.0, and JSON Feed 1.0/1.1 with `xml:base` relative URL resolution, CDATA, namespaces (`content:encoded`, `dc:creator`, `media:*`, `itunes:*`, `podcast:transcript`), enclosures, and explicit `body_completeness` (`full | summary_only | empty`).
  - Strips `<!DOCTYPE` / `<!ENTITY` before parsing and blocks `javascript:`, `data:`, `file:`, and private/loopback/link-local SSRF URLs.
- **Newsletter SSOT (`infra/workers/newsletter-parser.ts`, `parser_version: "content_g_v1"`)**:
  - Unifies Gmail OAuth (`format=full`, zero extra Gmail API requests, skipping `Content-Disposition: attachment` HTML parts) and Cloudflare Email Routing (`PostalMime`) into a single `normalizeNewsletterDocument()` pipeline producing identical `markdown_body`, `content_sha256`, `blocks` (with `block_type: "table"` and clickable `rich_spans`), `original_html_safe`, `quality_status` (`ready | degraded_plain_only | degraded_empty | malformed_mime`), `fallback_reason`, and `visibility_zone: "private"`.
  - **Layout vs. Data Tables**: Signal-driven `isSemanticDataTable()` unwraps email layout tables (`role="presentation"`, single-column/nested wrapper tables) into semantic sections while preserving tabular data tables as GFM pipe tables and structured `table` blocks.
  - **Security & Privacy**: Strips `<script>`, `<style>`, `<iframe>`, `on*` handlers, `javascript:`/`data:` schemes, SSRF localhost links, tracking pixels, and hidden preheaders while preserving legitimate user-triggered subscription confirmation links and their signed query parameters. Strict Zone B/C private isolation (`visibility_zone: "private"`).
  - **Zero Paid Parsing / Zero Background LLM**: Normal RSS and Newsletter ingestion makes zero outbound network fetches, zero Firecrawl calls, and zero LLM calls.
- **Historical Repair Handoff (`#34` Linkage)**:
  - `classifyNewsletterRepairEligibility()` deterministically classifies historical items by `parser_version`, `content_format`, `quality_status`, and available private raw source assets — never guessing by block count and never fabricating links/tables from plain text.

### 3. Architectural References

- **Miniflux / FreshRSS**: Conditional HTTP (`ETag`/`Last-Modified`/`304`), exponential backoff, subscription isolation, and strict feed sanitization.
- **Readwise Reader**: Clean/original newsletter rendering model where `original_html_safe` is a controlled, sanitized fidelity/diagnostic asset rather than a second authoritative body.

## Verification & Permanent Guards

- **Golden Feed & Conformance Tests**: `infra/workers/__tests__/feed-parser.test.mjs`, `evals/feed-newsletter-conformance.json`, and `backend/apps/ingestion/tests/test_rss_ingestion.py`.
- **Golden Newsletter, MIME Parity & Security Tests**: `infra/workers/__tests__/newsletter-parser.test.mjs` and `infra/workers/__tests__/integrations-emulate.test.mjs`.
- **Permanent Anti-Regression CI Guard**: `infra/workers/__tests__/architecture-guard.test.mjs` blocks reintroduction of hand-rolled `<item>`/`<entry>` regex XML parsers or hand-rolled MIME parsers.
