# ADR 0002: Adopt GitHub Spec Kit (`v1.4.8`) for Spec-Driven Development

- **Status**: Accepted
- **Date**: 2026-12-06
- **Related Issue / Spec**: `#2`
- **Owners**: Engineering Governance

## Context
ReaderPod brings article discovery, cross-language reading, and audio narration into a personal library (`#1`). Without formal specification and architecture governance, coding agents risk generating fragmented UI surfaces, incompatible data models, or unverified technology lock-in.

## Decision
Adopt the official **GitHub Spec Kit** (`https://github.com/github/spec-kit`) pinned to stable release **`v1.4.8`** (released `2026-12-04`, commit `4ffb98d96e958f51492544e31a6edeee2f029cfd`) as ReaderPod's engineering workflow tool.

- **Scope Boundary**: Spec Kit is strictly a **development-time engineering toolkit**, NOT a runtime dependency of the ReaderPod Apple app or Django backend.
- **License**: MIT License (compatible with ReaderPod).
- **CLI Runtime Dependencies**: Python `>=3.11` (managed via `uv` / `uvx`), `typer>=0.24.0`, `click>=8.2.1`, `rich`, `readchar`, `pyyaml>=6.0`, `packaging>=23.0`, `pathspec>=0.12.0`, `json5>=0.13.0`, `mcp>=2.2.0,<3.0.0`, `pydantic>=2.13.0,<3.0.0`, `lark>=1.3.1,<2.0.0`.
- **Official Agent Integration**: `agy` (Antigravity) with `sh` scripts, generating `.agents/skills/speckit-*` (compatible with Antigravity and Agent Skills-aware coding agents) and `.specify/` shared templates/scripts/memory.
- **Reproducible Initialization Command**:
  ```bash
  uvx --from git+https://github.com/github/spec-kit.git@v1.4.8 \
    specify init --here --force --non-interactive --integration agy --script sh
  ```

## Upgrade Procedure
1. Review release notes and changelog at `https://github.com/github/spec-kit/releases`.
2. Create a dedicated chore branch (e.g., `chore/upgrade-spec-kit-vX.Y.Z`).
3. Run the pinned target version:
   ```bash
   uvx --from git+https://github.com/github/spec-kit.git@vX.Y.Z specify integration upgrade agy
   ```
4. Verify `.specify/memory/constitution.md`, `specs/`, and custom docs are preserved and `specify integration status` reports `OK`.
5. Update the pinned version in [the development guide](../development.md), `AGENTS.md`, and this ADR (or supersede if workflow semantics change).

## Consequences
- **Positive**: Reproducible, vendor-official SDD workflow (`constitution -> specify -> clarify -> plan -> checklist -> tasks -> analyze -> implement -> converge`), zero third-party fork risk, native agent skill integration.
- **Trade-offs**: Adds a lightweight spec/plan/task authoring step before feature coding; mitigated by defining an explicit lightweight track in `AGENTS.md` for pure docs and isolated bug fixes.
