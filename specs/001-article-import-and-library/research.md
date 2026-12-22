# Phase 0 Research: Article Import & Unified Reading Library

**Feature**: `001-article-import-and-library` | **Date**: 2026-12-06 | **Spec**: [spec.md](spec.md)

This document captures technical candidates requiring empirical verification before implementation locks them in. Per the [ReaderPod Constitution](../../.specify/memory/constitution.md) (Principle VI), **unverified candidates MUST NOT be hardcoded as final selections** until validated via spike and ADR.

## 1. HTML Article Extraction: Mozilla Readability vs. Defuddle

| Criterion | Mozilla Readability (`@mozilla/readability`) | Defuddle (`kepano/defuddle`) |
| :--- | :--- | :--- |
| **License** | Apache-2.0 (permissive, compatible) | MIT (permissive, compatible) |
| **Strengths** | Battle-tested across Firefox Reader View; wide ecosystem; strong edge-case handling on news/blogs | Modern clean output; preserves code blocks, footnotes, math, and clean Markdown/HTML structure well on modern essays/Substacks |
| **Runtime Fit** | JS/TS (runs cleanly in Cloudflare Workers or Node sidecar inside Container) | JS/TS (runs cleanly in Cloudflare Workers or Node sidecar inside Container) |
| **Unknowns to Spike** | Exact fidelity on modern JS-rendered/Substack/technical blogs; deterministic paragraph splitting into `locator_id` blocks | Maintenance velocity, edge-case resilience on legacy news sites, image URL resolution |

**Spike Action**: Run both parsers against the same 20 real, publicly accessible English long-form articles (Substack, Paul Graham, Stratechery public posts, technical blogs, news long-reads) and score structural fidelity (headings, blockquotes, links, code blocks, images) and failure rate. Record final choice in a dedicated ADR (`ADR 0003`).

## 2. Apple Client Local Persistence: Local-Only Realm Swift vs. SwiftData vs. GRDB/SQLite

| Criterion | Local-Only Realm Swift | SwiftData (Apple Native) | GRDB / SQLite (FTS5) |
| :--- | :--- | :--- | :--- |
| **License & Maintenance** | Apache-2.0; MUST verify actively maintained local-only Swift SDK after MongoDB Device Sync deprecation | First-party Apple framework (zero third-party dependency) | MIT; mature, battle-tested Swift SQLite wrapper with native FTS5 full-text search |
| **Offline & FTS** | Fast reactive queries; full-text search support must be verified for English + CJK (`zh-Hans`) | Native SwiftUI integration; weaker custom FTS5 / CJK tokenization control | Native SQLite FTS5 with custom tokenizers for English + CJK; predictable migrations |
| **Share Extension Sharing** | Requires App Group container coordination | Requires App Group container coordination | WAL mode works cleanly across App Group containers (App + Share Extension) |

**Spike Action**: Prototype App Group shared storage (Main App + Share Extension offline save queue) and English + Simplified Chinese full-text search on iOS/iPadOS simulator. Record final choice in an ADR before Phase 2 client implementation.

## 3. Cloudflare + Django + PostgreSQL Topology (Linked to ADR 0001)

Per [ADR 0001](../../docs/adr/0001-cloudflare-django-postgresql-topology.md):
- **Django ORM + PostgreSQL** runs in a standard Python runtime (**Cloudflare Containers** fronted by a Cloudflare Worker edge gateway), NOT `django-cf` on D1/SQLite.
- **Managed PostgreSQL** MUST be a non-AWS provider (evaluate Neon, Supabase, Crunchy Bridge, Aiven for latency from CF Containers, pooling, backups, `pgvector` readiness, and post-credit pricing).
- **Async RSS & Extraction Jobs** run via **Cloudflare Queues + Workflows + Cron Triggers** (no always-on polling daemon; explicit idempotency keys, retries, and DLQ).
- **Object Storage**: **Cloudflare R2** with strict prefix isolation (`public-catalog/` for Zone A, `private/<user_id>/` for Zone C).

**Spike Action**: Complete the ADR 0001 verification checklist (cold start latency, PG transaction/pool latency, Queue/Workflow retry + DLQ, R2 isolation, exact SKU & credit coverage, and post-credit monthly cost model) before promoting ADR 0001 to `Accepted`.

## 4. Canonical `locator_id` Stability Rules

- Normalize extracted HTML into an ordered JSON array of typed `ContentBlock` items (`heading`, `paragraph`, `blockquote`, `list_item`, `code`, `image`).
- Compute `locator_id = "blk_v1_" + zero_padded_index + "_" + sha256(normalized_plain_text)[:8]`.
- Store `content_version` (integer) on `CanonicalArticle`. Keep the first successful edition without routine rechecks. For a reviewed administrative correction, increment the version and preserve previous snapshots and annotation anchors under the [stored article lifecycle](contracts/stored-article-lifecycle.md).
