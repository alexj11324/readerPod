# ReaderPod

[![LINUX DO](https://img.shields.io/badge/LINUX-DO-FFB003.svg)](https://linux.do/)

**ReaderPod** is a Matter-first **personal reading & knowledge library** built for native **iOS and iPadOS** with a **Cloudflare-first Python/Django + PostgreSQL** backend.

- **Product Positioning**: [Issue #1 — ReaderPod Epic](https://github.com/alexj11324/readerPod/issues/1)
  - **Layer 1 — Personal Reading & Knowledge Library (`Discover · Feeds · Queue · Search`)**:
    1. **Discover** — Curated global long-form recommendations and editorial discovery.
    2. **Feeds** — Unified subscription stream for RSS feeds, newsletters, and followed writers (with integrated subscription/source management).
    3. **Queue & Personal Library** — Durable personal reading & knowledge library anchored by **`Queue`** (collecting articles, PDFs, X posts/threads, WeChat, YouTube, and podcasts from any app including iOS Share Sheet and URL import) alongside `Notebook` (highlights & notes) and `Archive` for offline reading, annotation, and archiving.
    4. **Search** — Native standalone search across Discover, Feeds, Queue, Archive, PDFs, and Notebook (highlights & notes).
  - **Layer 2 — Built-in In-Reader Superpowers (Inside Content Detail)**:
    - Cross-language reading (`en` -> `zh-Hans` launch pair, language-agnostic architecture: Original / Full Translation / Paragraph-by-Paragraph Bilingual), Original & Translated AI TTS audio, and **Folio** (our grounded AI reading companion with verifiable citations).
  - Native Apple experience (SwiftUI default, selective UIKit/WebKit/TextKit, restrained Liquid Glass) across a single shared Swift project for iPhone and iPad. macOS is deferred to a post-MVP spec; Android/Windows/Linux/standalone Web readers are non-goals.
  - Native DRM-free PDF import and reading is supported in the iOS Library; EPUB e-book support remains a P1 supplement (`007`) and does not block the article-first P0 MVP.
- **Engineering Governance**: [Issue #2 — Spec Kit SDD & Architecture Governance](https://github.com/alexj11324/readerPod/issues/2)

---

## Key Governance & Planning Entrypoints

| Document | Purpose |
| :--- | :--- |
| [AGENTS.md](AGENTS.md) | Runtime workflow, agent skill syntax, feature startup, lightweight track & quality gates |
| [.specify/memory/constitution.md](.specify/memory/constitution.md) | Binding project constitution (`v1.2.0`) |
| [docs/architecture/governance.md](docs/architecture/governance.md) | Module ownership, decided baseline vs. candidates, contracts, migrations, privacy zones |
| [docs/adr/README.md](docs/adr/README.md) | Architecture Decision Records (`ADR 0001` Cloudflare/Django/PG topology, `ADR 0002` Spec Kit) |
| [specs/ROADMAP.md](specs/ROADMAP.md) | Breakdown of Issue #1 into 7 independently verifiable P0/P1 specs (`001`–`007`) |
| [specs/001-article-import-and-library/](specs/001-article-import-and-library/spec.md) | End-to-end P0 SDD walkthrough (`spec`, `plan`, `research`, `data-model`, `contracts`, `checklist`, `tasks`, `analysis-report`, `verification-plan`) |

---

## Spec-Driven Development (GitHub Spec Kit)

ReaderPod uses the official **GitHub Spec Kit** (`https://github.com/github/spec-kit`) strictly as an engineering development tool (never as a runtime dependency).

- **Pinned Version**: `v1.4.8` (commit `4ffb98d96e958f51492544e31a6edeee2f029cfd`, released `2026-12-04`)
- **License**: MIT
- **CLI Dependencies**: Python `>=3.11` (via `uv` / `uvx`), `typer>=0.24.0`, `click>=8.2.1`, `rich`, `readchar`, `pyyaml>=6.0`, `packaging>=23.0`, `pathspec>=0.12.0`, `json5>=0.13.0`, `mcp>=2.2.0,<3.0.0`, `pydantic>=2.13.0,<3.0.0`, `lark>=1.3.1,<2.0.0`.
- **Official Integration**: `agy` (Antigravity / `.agents/skills/speckit-*`) with `sh` scripts.

### Reproducible Initialization Command

To reproduce the exact Spec Kit initialization on a fresh checkout or verify integration status:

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
4. Update the pinned version in `README.md`, `AGENTS.md`, and `docs/adr/0002-spec-kit-sdd-adoption.md`.

### Standard Feature Lifecycle

Inside your coding agent (using native skill syntax, **not** shell commands):

```text
/speckit-constitution -> /speckit-specify -> /speckit-clarify -> /speckit-plan
  -> /speckit-checklist -> /speckit-tasks -> /speckit-analyze
  -> /speckit-implement -> /speckit-converge
```

For pure documentation edits or isolated small bug fixes that do not change contracts, schemas, or user-facing workflows, see the **Lightweight Track** in [AGENTS.md](AGENTS.md#5-lightweight-track-docs--small-fixes).

---

## License

See [LICENSE](LICENSE).
