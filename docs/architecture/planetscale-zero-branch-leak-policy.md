# Zero PlanetScale Branch Leak Policy (FinOps & Database Governance)

**Status:** Binding Policy  
**Applies to:** All GitHub Actions workflows, repository scripts, human engineers, and coding agents working on `readerPod`  
**Target PlanetScale Environment:** Organization `alexjiang20232024`, PostgreSQL database `readerpod` (`gcp-us-east4`), production branch `main`

---

## 1. Why This Policy Exists

Unlike serverless MySQL/Vitess tiers with free sleeping branches, **PlanetScale for Postgres bills EVERY branch as its own dedicated compute cluster** (prorated to the millisecond, starting at ~$5/mo for `PS-5` single-node or ~$15/mo for HA).

Creating temporary branches in CI, PR previews, or agent experiments without airtight teardown guarantees can quickly leak hundreds of billed clusters and generate unexpected $200+ invoices.

---

## 2. Binding Rules

1. **Default = 0 Extra PlanetScale Branches in CI & Agents**
   - Production `readerpod` maintains **1 branch (`main`)** only.
   - Neither GitHub Actions workflows nor AI coding agents may create PlanetScale branches or databases during normal development, testing, or deployment.

2. **Rehearse Migrations at $0.00 via Ephemeral Local Docker Postgres 16**
   - To test Django migrations against production schema parity before merging or deploying, run:
     ```bash
     bash scripts/rehearse-migrations-local-pg.sh
     ```
   - This harness reads **only** schema DDL (`pscale branch schema`) and applied `django_migrations` metadata (`pscale sql --role reader`) — zero user data and zero PlanetScale branches — loads them into an ephemeral local `pgvector/pgvector:pg16` Docker container with `trap cleanup EXIT`, runs `manage.py migrate --noinput` + migration parity checks (`ensure_db_migrations --check` / `migrate --check`), and auto-destroys the container on exit.
   - Pull Request CI (`.github/workflows/backend-ci.yml`) similarly uses an ephemeral GitHub Actions `pgvector/pgvector:pg16` service container.

3. **CI & Script Ban Enforced Automatically (Rule 10)**
   - `scripts/ci-governance-guard.sh` (**Rule 10**) permanently bans `pscale branch create`, `pscale database create`, and `pscale db create` across `.github/workflows/**` and `scripts/**`.
   - Any rare, explicitly human-approved automation MUST carry an inline or preceding-line comment `# planetscale-branch-approved: <Change-ID & reason>` linking to a documented change request and cleanup owner. Silent creation fails CI immediately.

4. **Keep `allow_data_branching: false` Locked**
   - `readerpod` keeps `allow_data_branching: false` so accidental data-clone branches cannot be triggered silently. Do not enable data branching without an approved ADR and FinOps review.

5. **Continuous Read-Only Branch Inventory Audit**
   - Run the 100% read-only FinOps audit script periodically and after any database maintenance:
     ```bash
     bash scripts/audit-planetscale-branches.sh
     ```
   - Exits **non-zero (`1`)** if any database in org `alexjiang20232024` has more than `MAX_ALLOWED_BRANCHES` (default `1`), immediately alerting on leaked or forgotten dev branches.

---

## 3. Exception & Emergency Teardown Protocol

If a human-approved production incident or major Postgres upgrade ever requires a temporary PlanetScale branch:

1. Obtain explicit human approval with a named Change ID, owner, cluster SKU, and maximum TTL (<= 24 hours).
2. Annotate any scripted invocation with `# planetscale-branch-approved: <Change-ID & reason>`.
3. Delete the temporary branch immediately upon completion (`pscale branch delete <db> <branch> --org alexjiang20232024`).
4. Verify zero leaked branches remain by running `bash scripts/audit-planetscale-branches.sh` and confirming `PASS` (exit `0`).

> **Note on `AGENTS.md` sync:** Once open PR #61 (`AGENTS.md`) merges, add a one-line cross-reference under D7 pointing directly to this policy document (`docs/architecture/planetscale-zero-branch-leak-policy.md`).
