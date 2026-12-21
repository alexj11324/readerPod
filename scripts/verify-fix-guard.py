#!/usr/bin/env python3
"""Check for regression evidence on a product fix, leaving its adequacy to review."""

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIX = re.compile(r"^\s*(?:(?:fix|bugfix|hotfix)(?:\([^)]+\))?!?\s*[:：]|修复|修正|修補)", re.IGNORECASE)
PRODUCT = re.compile(
    r"^(?:ios/(?:Apps|Packages/[^/]+/Sources)/.+\.(?:swift|js|metal)"
    r"|backend/(?:apps|readerpod)/.+\.py|infra/workers/.+\.(?:ts|js|mjs))$"
)
TEST = re.compile(
    r"(?:/(?:tests|Tests|UITests|__tests__)/.*\.(?:swift|py|mjs|js|ts|sh|rb)"
    r"|/(?:tests|test_[^/]+)\.py|\.(?:test|spec)\.(?:mjs|js|ts)"
    r"|^scripts/(?:[^/]+-guard|verify-apple-gates)\.(?:py|sh))$"
)
FIXTURE = re.compile(
    r"(?:^evals/.*\.jsonl?|/(?:tests|Tests|__tests__)/fixtures/.+\.(?:json|xml|html|txt)"
    r"|^ios/Tests/__Snapshots__/.+\.png)$"
)
REFERENCE = re.compile(r"(?mi)^[ \t]*[-*]?[ \t]*Existing guard[ \t]*[—:][ \t]*([^#\s]+)#([^\r\n]+)$")


def substantive(line):
    code = line.strip()
    return bool(
        code
        and not code.startswith(("//", "/*", "*"))
        and (not code.startswith("#") or code.startswith(("#expect(", "#require(")))
    )


def test_file(path):
    return path.startswith(("ios/", "backend/", "infra/", "scripts/")) and TEST.search(path)


def names_check(path, label, source):
    # A call site, a prefix of a renamed method and a comment don't identify a test.
    name = re.escape(label)
    text = "\n".join(line for line in source.splitlines() if substantive(line))
    if path.endswith(".swift"):
        return re.search(rf'\bfunc\s+{name}\s*\(|@Test\s*\(\s*"{name}"', text)
    if path.endswith(".py") and not path.endswith("-guard.py"):
        return label.startswith("test") and re.search(rf"\bdef\s+{name}\s*\(", text)
    if path.endswith((".js", ".mjs", ".ts")):
        return re.search(rf"""\b(?:it|test)\s*\(\s*(["'`]){name}\1""", text)
    return re.search(rf"(?<!\w){name}(?!\w)", text)


def check(root, base, head, title, body):
    """Compare committed trees. On a PR, base is the first parent of GitHub's trial merge."""
    if not FIX.match(title):
        return None

    def git(*args):
        return subprocess.check_output(["git", "--literal-pathspecs", *args], cwd=root).decode(
            errors="replace"
        )

    diff = ("diff", "--no-ext-diff", "--no-textconv", "--no-renames")
    changed = git(*diff, "--name-only", "-z", base, head).split("\0")
    if not any(PRODUCT.match(p) and "/migrations/" not in p and not test_file(p) for p in changed):
        return None

    # Only regular files in the revision under review can provide evidence.
    files = set()
    for entry in git("ls-tree", "-rz", head).split("\0"):
        if entry.startswith("100"):
            files.add(entry.partition("\t")[2])
    tests = []
    for path in files.intersection(changed):
        if (
            path.startswith(("ios/", "backend/", "infra/", "evals/"))
            and FIXTURE.search(path)
            and int(git("cat-file", "-s", f"{head}:{path}"))
        ):
            return None
        if test_file(path):
            tests.append(path)
    if tests:
        patch = git(*diff, "-U0", base, head, "--", *tests)
        if any(
            line.startswith("+") and not line.startswith("+++ ") and substantive(line[1:])
            for line in patch.splitlines()
        ):
            return None

    # A fix can restore behavior that an existing test already requires. Avoid
    # forcing a duplicate check or a cosmetic edit to the original test.
    visible = re.sub(r"<!--.*?-->", "", body, flags=re.DOTALL)
    for path, label in REFERENCE.findall(visible):
        label = label.strip()
        if not label or path not in files or not test_file(path):
            continue
        if names_check(path, label, git("show", f"{head}:{path}")):
            return None
    return (
        "Product fix has no changed regression check. Add a test, fixture or guard. "
        "To reuse a check, include 'Existing guard — path/to/test#testName' in the PR, "
        "using a test name or title present in that file. See docs/testing/historical-properties.md."
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--title", default=os.environ.get("PR_TITLE", ""))
    args = parser.parse_args()
    if not args.title.strip():
        parser.error("Set PR_TITLE or pass --title.")
    base = subprocess.check_output(["git", "merge-base", args.base, args.head], cwd=ROOT, text=True).strip()
    error = check(ROOT, base, args.head, args.title, os.environ.get("PR_BODY", ""))
    if error:
        sys.exit(error)


if __name__ == "__main__":
    main()
