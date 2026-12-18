# ReaderPod development guide

[中文首页](../README.md) · [English overview](../README.en.md)

ReaderPod has a shared Swift project for iPhone and iPad, a Django backend with PostgreSQL, and a Cloudflare gateway. The [product roadmap](../specs/ROADMAP.md) tracks delivery separately from the features available in each release.

| Area | Start here |
| --- | --- |
| Apple apps | [Project and packages](../ios/) · [Xcode worktrees and build cache](architecture/xcode-worktree-cache.md) |
| Backend | [Django apps](../backend/apps/) · [Worker entry point](../infra/workers/index.ts) |
| Product | [Product scope](https://github.com/alexj11324/readerPod/issues/1) · [Navigation and identity](architecture/readerpod-ia-and-sitemap.md) |
| Engineering | [Engineering governance](https://github.com/alexj11324/readerPod/issues/2) · [Contributor instructions](../AGENTS.md) |

## Key Governance & Planning Entrypoints

| Document | Purpose |
| :--- | :--- |
| [AGENTS.md](../AGENTS.md) | Runtime workflow, agent skill syntax, feature startup, lightweight track & quality gates |
| [.specify/memory/constitution.md](../.specify/memory/constitution.md) | Binding project constitution (`v1.2.1`) |
| [docs/architecture/governance.md](architecture/governance.md) | Module ownership, decided baseline vs. candidates, contracts, migrations, privacy zones |
| [docs/adr/README.md](adr/README.md) | Architecture Decision Records (`ADR 0001` Cloudflare/Django/PG topology, `ADR 0002` Spec Kit) |
| [specs/ROADMAP.md](../specs/ROADMAP.md) | Breakdown of Issue #1 into 7 independently verifiable P0/P1 specs (`001`–`007`) |
| [specs/001-article-import-and-library/](../specs/001-article-import-and-library/spec.md) | End-to-end P0 SDD walkthrough (`spec`, `plan`, `research`, `data-model`, `contracts`, `checklist`, `tasks`, `analysis-report`, `verification-plan`) |

---

## Spec-Driven Development (GitHub Spec Kit)

ReaderPod uses the official **GitHub Spec Kit** (`https://github.com/github/spec-kit`) strictly as an engineering development tool (never as a runtime dependency).

- **Pinned Version**: `v1.4.8` (commit `4ffb98d96e958f51492544e31a6edeee2f029cfd`, released `2026-12-04`)
- **License**: MIT
- **CLI Dependencies**: Python `>=3.11` (via `uv` / `uvx`), `typer>=0.24.0`, `click>=8.2.1`, `rich`, `readchar`, `pyyaml>=6.0`, `packaging>=23.0`, `pathspec>=0.12.0`, `json5>=0.13.0`, `mcp>=2.2.0,<3.0.0`, `pydantic>=2.13.0,<3.0.0`, `lark>=1.3.1,<2.0.0`.
- **Official Integration**: `agy` (Antigravity / `.agents/skills/speckit-*`) with `sh` scripts.

### Reproducible Initialization Command

The repository already includes the Spec Kit files. Use the initialization command only in a fresh checkout when reproducing the setup. The status command checks the existing integration.

```bash
# Reproducible initialization (non-interactive)
uvx --from git+https://github.com/github/spec-kit.git@v1.4.8 \
  specify init --here --force --non-interactive --integration agy --script sh

# Verify integration integrity
uvx --from git+https://github.com/github/spec-kit.git@v1.4.8 \
  specify integration status
```

### Upgrading Spec Kit

1. Review release notes at `https://github.com/github/spec-kit/releases`.
2. On a dedicated chore branch, upgrade with the target version tag:
   ```bash
   uvx --from git+https://github.com/github/spec-kit.git@vX.Y.Z \
     specify integration upgrade agy
   ```
3. Confirm `.specify/memory/constitution.md` and `specs/` remain intact and `specify integration status` reports `OK`.
4. Update the pinned version in `docs/development.md`, `AGENTS.md`, and `docs/adr/0002-spec-kit-sdd-adoption.md`.

### Standard Feature Lifecycle

Inside your coding agent (using native skill syntax, **not** shell commands):

```text
/speckit-constitution -> /speckit-specify -> /speckit-clarify -> /speckit-plan
  -> /speckit-checklist -> /speckit-tasks -> /speckit-analyze
  -> /speckit-implement -> /speckit-converge
```

For pure documentation edits or isolated small bug fixes that do not change contracts, schemas, or user-facing workflows, see the **Lightweight Track** in [AGENTS.md](../AGENTS.md#5-lightweight-track-docs--small-fixes).
