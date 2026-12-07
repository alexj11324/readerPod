# ADR 0004: Backend API (Django + Django Ninja), Database (PlanetScale Postgres), Email (Cloudflare Email Sending) & AI Gateway (Cloudflare AI Gateway)

- **Status**: Accepted
- **Date**: 2026-12-07
- **Deciders**: ReaderPod Product & Engineering
- **Extends**: ADR 0002 (Cloudflare-First Backend Baseline)

## Context

ReaderPod's backend is Python + Django on Cloudflare Containers + Workers with PostgreSQL and zero AWS services. To maximize 2026 developer velocity, type safety, and Cloudflare/PlanetScale startup credit utilization while minimizing redundant SaaS and middleware layers, we need concrete selections for the API framework, managed PostgreSQL host, transactional email, and AI routing layer.

## Decision

1. **API Layer — Django + Django Ninja**:
   - Keep **Django** for ORM, Alembic-free Migrations, and **Django Admin** (curation, RSS source management, parsing regression fixtures).
   - Adopt **Django Ninja** (Pydantic v2, native async views, automatic OpenAPI 3.1 schema generation for Swift client codegen/contract checks) for the REST API layer.
2. **Primary Database — PlanetScale for Postgres**:
   - Use **PlanetScale for Postgres** (GA, natively supporting **`pgvector`** and **`vectorscale`**) via its strategic Cloudflare partnership (eligible for startup credits and compatible with Cloudflare Hyperdrive for applicable Workers paths; standard PostgreSQL connections from Django Containers).
   - **Rejected**: AWS RDS (Zero AWS policy), Neon/Supabase (PlanetScale aligns directly with available Cloudflare startup credits).
3. **Transactional Email — Cloudflare Email Sending**:
   - Use **Cloudflare Email Sending** for system emails (e.g., library CSV import instructions, notifications), rendering minimal HTML templates in Django rather than introducing Resend as an extra SaaS vendor.
4. **AI Routing — Cloudflare AI Gateway (`/compat`) + `openai` Python SDK**:
   - Route all LLM calls through **Cloudflare AI Gateway**'s OpenAI-compatible unified endpoint (`/compat/chat/completions`) for unified logging, caching, rate-limiting, cost visibility, and multi-provider fallback (Gemini / OpenAI / Anthropic / Workers AI).
   - Use the lightweight official `openai` Python SDK pointed at the CF AI Gateway `/compat` base URL inside our narrow `ai_provider` abstraction — **no LiteLLM proxy/library** and **no Vercel AI Gateway**.

## Consequences

- **Positive**: Single cloud billing & credit umbrella (Cloudflare + PlanetScale); type-safe OpenAPI contracts between Django and Swift; zero extra email or LLM proxy dependencies.
- **Trade-offs**: Must verify PlanetScale Postgres connection pooling behavior with Django Containers (idle sleep / cold start) and CF Email Sending domain DNS (`SPF`/`DKIM`/`DMARC`) during Phase 0 setup.
- **Verification**: Validate Django Container -> PlanetScale Postgres migrations + `pgvector` extension, Django Ninja OpenAPI export, and CF AI Gateway `/compat` round-trip in staging/local spike before production rollout.
