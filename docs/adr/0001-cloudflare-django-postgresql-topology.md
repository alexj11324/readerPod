# ADR 0001: Cloudflare-First Django & PostgreSQL Deployment Topology

- **Status**: Proposed (Verification Required)
- **Date**: 2026-12-06
- **Related Issue / Spec**: `#1`, `#2`, `specs/001-article-import-and-library/`
- **Owners**: Backend & Infrastructure (`backend/`, `infra/`)

## Context
ReaderPod adopts Matter's proven native-client + Python/Django + PostgreSQL backend baseline (`#1`), while deploying on **Cloudflare** (leveraging existing Cloudflare credits) and explicitly prohibiting AWS services (EC2, ECS, Lambda, S3, RDS, ElastiCache).

Cloudflare supports Python Workers for Django, but Cloudflare's own documentation recommends a standard Python runtime (such as Cloudflare Containers) for full Django ORM + PostgreSQL workloads. Using D1/SQLite-backed Durable Objects (`django-cf`) introduces ORM and transaction limitations that conflict with ReaderPod's relational and consistency requirements. Furthermore, Cloudflare Hyperdrive is a PostgreSQL connection proxy, not a managed PostgreSQL database.

## Decided Direction vs. Unverified Candidates
- **Decided (Non-Negotiable)**:
  - Zero AWS infrastructure; Cloudflare-first cloud topology.
  - Python + Django REST backend with full relational transactions and Django async safety checks intact.
  - PostgreSQL as the primary relational database (`pgvector` evaluated as needed).
  - Cloudflare R2 for content and audio object storage with strict public/private prefix isolation.
  - Event-driven / on-demand execution via Cloudflare Queues, Workflows, and Cron Triggers (no always-on polling bots).
- **Unverified Candidates (Must Be Validated Before `Accepted`)**:
  - **Django Runtime**: Cloudflare Containers fronted by Cloudflare Workers edge gateway (verify cold-start/hibernation latency, concurrency limits, memory/CPU SKU).
  - **Managed PostgreSQL Host**: Non-AWS managed PostgreSQL provider (e.g., Neon, Supabase, Crunchy Bridge, Aiven) — verify cross-network latency from Cloudflare Containers, connection pooling, backups, `pgvector` support, and pricing.
  - **Hyperdrive Scope**: Only for applicable Workers direct-read paths if needed; Django Containers use standard pooled PostgreSQL connections.
  - **Async Task Execution**: Cloudflare Queues + Workflows + Cron Triggers for RSS ingestion, article extraction, segmented translation, and TTS synthesis — verify durability, retries, dead-letter queues (DLQ), idempotency, and timeout ceilings. If Cloudflare native primitives cannot satisfy a specific workload, document evidence and the minimal alternative before deciding.

## Options Considered
1. **Cloudflare Workers (edge gateway) + Cloudflare Containers (Django + standard PG connection) + Non-AWS Managed PostgreSQL + R2 + Queues/Workflows/Cron**
   - *Pros*: Full Django ORM, migrations, and ACID transactions; on-demand container scaling/hibernation; native R2/Queues/Workflows integration; zero AWS.
   - *Cons*: Requires verifying CF Containers SKU, cold start latency, egress/cross-cloud PG latency, and credit coverage.
2. **Python Workers + `django-cf` (D1/SQLite Durable Objects)**
   - *Rejected*: Documented ORM/transaction limitations; would force warping relational models or disabling Django safety checks.
3. **AWS ECS/Lambda + RDS + S3 + Celery/Redis**
   - *Rejected*: Violates Constitution Principle VI (Zero AWS policy and no parallel cloud infrastructure).

## Provisional Decision
Proceed with **Option 1** as the target deployment architecture for P0 design and spike verification. Do NOT activate paid external services without review, and do NOT assume Cloudflare credits are permanent or cover every SKU.

## Verification Plan & Acceptance Criteria (Required to Promote to `Accepted`)
Before deploying P0 production traffic, execute a minimal verification prototype and record measured evidence for:
1. **On-Demand Container Behavior**: Measure CF Containers cold-start latency, warm p50/p95 API latency, idle hibernation behavior, and concurrent request limits running Django + PostgreSQL queries.
2. **PostgreSQL Connectivity & Transactions**: Verify Django migrations, `ATOMIC_REQUESTS` / `transaction.atomic()`, connection pooling, and round-trip latency between CF Containers and the candidate non-AWS managed PostgreSQL host.
3. **Async Durability (Queues / Workflows / Cron)**: Verify at-least-once delivery with idempotency keys, exponential retry, dead-letter queue inspection, and Cron Trigger scheduling without always-on polling workers.
4. **R2 Security & Lifecycle**: Verify Zone A (public catalog) vs. Zone C (private user full text/audio) access isolation, signed URL expiration, and lifecycle retention/deletion rules.
5. **SKU, Credit Applicability & Post-Credit Cost Model**: Confirm exact Cloudflare SKUs (Workers, Containers, R2, Queues, Workflows, KV), verify which SKUs are eligible for existing Cloudflare credits, and document projected monthly run-rate at 100 / 1,000 / 10,000 active users **after credits expire**.

## Consequences
- **Positive**: Keeps Django and PostgreSQL clean and idiomatic while staying 100% Cloudflare-first and event-driven.
- **Risks**: Cross-cloud latency to external managed PostgreSQL and CF Containers cold-start latency must be measured early so they do not degrade Discover or Reader UX.
- **Exit Path**: Standard Django container image + standard PostgreSQL + S3-compatible R2 API preserves portability if any single hosting component fails verification.
