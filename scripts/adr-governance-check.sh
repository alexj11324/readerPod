#!/usr/bin/env bash
set -euo pipefail

# Programmatic ADR Governance Gate:
# 1. Enforces unique numeric IDs across docs/adr/ (zero numbering collisions).
# 2. Allows frozen legacy baseline 0001..0006 merged on main; requires all new ADRs to
#    use GitHub Issue-bound naming: ADR-<4-digit-issue-number>-<kebab-slug>.md.
# 3. Verifies every ADR-NNNN-*.md declares `- **Related Issue**: \`#N\`` matching NNNN.
# 4. Verifies every ADR file is registered in docs/adr/README.md.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADR_DIR="${ROOT_DIR}/docs/adr"
README_FILE="${ADR_DIR}/README.md"

python3 - "$ADR_DIR" "$README_FILE" <<'PYEOF'
import os
import re
import sys

adr_dir = sys.argv[1]
readme_file = sys.argv[2]

LEGACY_FROZEN = {
    "0001-cloudflare-django-postgresql-topology.md",
    "0002-spec-kit-sdd-adoption.md",
    "0003-ios-local-storage-auth-and-observability.md",
    "0004-planetscale-postgres-django-ninja-and-cf-gateway.md",
    "0005-multi-source-content-acquisition-and-transcript-routing.md",
    "0006-ai-provider-cost-governance-and-routing.md",
}

readme_src = open(readme_file, encoding="utf-8").read()
adr_pattern = re.compile(r"^ADR-(\d{4})-[a-z0-9]+(?:-[a-z0-9]+)*\.md$")
legacy_pattern = re.compile(r"^(\d{4})-[a-z0-9-]+\.md$")

seen_ids = {}
violations = 0

def err(path, msg):
    global violations
    violations += 1
    print(f"::error file=docs/adr/{path}::{msg}")

files = sorted(f for f in os.listdir(adr_dir) if f.endswith(".md") and f not in ("README.md", "0000-template.md"))

for fname in files:
    full_path = os.path.join(adr_dir, fname)
    if fname in LEGACY_FROZEN:
        num = int(legacy_pattern.match(fname).group(1))
        if num in seen_ids:
            err(fname, f"Duplicate ADR numeric ID {num} (conflicts with {seen_ids[num]}).")
        seen_ids[num] = fname
    else:
        m = adr_pattern.match(fname)
        if not m:
            err(
                fname,
                "New ADRs MUST use GitHub Issue-bound naming: ADR-<4-digit-issue-number>-<kebab-slug>.md (never reuse sequential 000x-*)."
            )
            continue
        num = int(m.group(1))
        if num in seen_ids:
            err(fname, f"Duplicate ADR numeric ID {num} (conflicts with {seen_ids[num]}).")
        seen_ids[num] = fname

        content = open(full_path, encoding="utf-8").read()
        issue_re = re.compile(rf"\*\*Related Issue\*\*\s*:\s*`?#{num}\b")
        if not issue_re.search(content):
            err(fname, f"ADR header must bind directly to GitHub Issue #{num} via '- **Related Issue**: `#{num}`'.")

    if fname not in readme_src:
        err(fname, "ADR file is missing from docs/adr/README.md index table.")

print(f"ADR Governance Check inspected {len(files)} ADR files.")
if violations > 0:
    print(f"FAILED: {violations} ADR governance violation(s) found.")
    sys.exit(1)

print("PASS: 0 ADR numbering collisions, all new ADRs bound 1:1 to GitHub Issues and indexed.")
PYEOF
