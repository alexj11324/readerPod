# ReaderPod

**ReaderPod** is a Matter-first global content discovery, cross-language reading, and AI audio reading application built for native **iOS and iPadOS** with a **Cloudflare-first Python/Django + PostgreSQL** backend.

- **Product Positioning**: [Issue #1 — ReaderPod Epic](https://github.com/alexj11324/readerPod/issues/1)
  - Core loop: Matter-style content discovery & aggregation + Original / Full Translation / Paragraph-by-Paragraph Bilingual reading (`en` -> `zh-Hans` launch pair, language-agnostic architecture) + Original & Translated AI TTS + Grounded AI Co-Reader.
  - Native Apple experience (SwiftUI default, selective UIKit/WebKit/TextKit, restrained Liquid Glass) across a single shared Swift project for iPhone and iPad. macOS is deferred to a post-MVP spec; Android/Windows/Linux/standalone Web readers are non-goals.
  - EPUB e-book support is a P1 supplement and does not block the article-first P0 MVP.
- **Engineering Governance**: [Issue #2 — Spec Kit SDD & Architecture Governance](https://github.com/alexj11324/readerPod/issues/2)

---

## Key Governance & Planning Entrypoints

| Document | Purpose |
| :--- | :--- |
| [Focused iOS feedback](docs/testing/ios-focused.md) | Select local tests, compile before a single approved simulator boot, preserve final gates |
| [AGENTS.md](AGENTS.md) | Runtime workflow, agent skill syntax, feature startup, lightweight track & quality gates |
| [.specify/memory/constitution.md](.specify/memory/constitution.md) | Binding project constitution (`v1.0.0`) |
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
