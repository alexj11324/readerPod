#!/usr/bin/env python3
"""Check that historical regressions remain traceable without freezing test wording."""

import argparse
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SNAPSHOT = "56aad3dbbc5d3fd67be3645709c41b54c2a7e3a4"
# The follow-up table stops at the last change reviewed. Later work can
# extend the inventory without rewriting the original counts.
REVIEW_END = "948d3eb70018b5f5f00050212de5b3f32b72f8c2"
INDEX = "historical-properties.md"
TABLES = (INDEX, "author-history.md", "discovery-history.md", "app-history.md")
FIX = re.compile(r"^\s*(?:[-*]\s*)?(?:fix\b|修复|修正|修補)", re.IGNORECASE)
NOTE = re.compile(
    r"\[`([a-f0-9]{7})`\]\(https://github.com/alexj11324/readerPod/commit/([a-f0-9]{40})\) (.+)"
)
REFERENCE = re.compile(r"\[`([^`]+)`\]\(\.\./\.\./([^)]+)\)")


def snapshot():
    log = subprocess.check_output(["git", "log", "--format=%H%x1f%b%x1e", SNAPSHOT], cwd=ROOT, text=True)
    result = {}
    for entry in log.split("\x1e"):
        if not entry.strip():
            continue
        sha, body = entry.strip("\n").split("\x1f", 1)
        if sha[:7] in result:
            raise ValueError(f"Ambiguous historical abbreviation {sha[:7]}")
        result[sha[:7]] = (
            sha,
            sum(bool(FIX.match(line)) for line in body.splitlines()),
        )
    return result


def reviewed_changes():
    subjects = subprocess.check_output(
        ["git", "log", "--format=%s", "--first-parent", f"{SNAPSHOT}..{REVIEW_END}"], cwd=ROOT, text=True
    )
    # The initial author, readiness and transcript fixes are already part
    # of the original snapshot. Their checks are listed alongside later work.
    return {"717", "722", "723"} | set(re.findall(r"\(#(\d+)\)$", subjects, re.MULTILINE))


def fix_ids(field, commits):
    for group in field.split("<br>"):
        match = NOTE.fullmatch(group.strip())
        if not match:
            raise ValueError(f"Malformed commit or fix range {group}")
        short, sha, numbers = match.groups()
        if short not in commits or commits[short][0] != sha:
            raise ValueError(f"Wrong commit link for {short}")
        for part in numbers.split(","):
            span = re.fullmatch(r"(\d+)(?:[–-](\d+))?", part.strip())
            if not span:
                raise ValueError(f"Malformed fix range {part}")
            first = int(span[1])
            last = int(span[2] or first)
            if not 1 <= first <= last <= commits[short][1]:
                raise ValueError(f"Invalid fix range {short} {part}")
            for number in range(first, last + 1):
                yield f"{short}.{number}"


def check_counts(index, counts, errors):
    """Compare declared totals with actual rows. Never freeze the split between types."""
    reported = Counter()
    for key, count in re.findall(r"^\|\s*([PGRTFCD])\s*\|\s*(\d+)\s*\|", index, re.MULTILINE):
        reported[key] += 1
        if int(count) != counts[INDEX][key]:
            errors.append(f"{INDEX} reports {count} commits for {key}, found {counts[INDEX][key]}")
    total = sum((counts[table] for table in TABLES[1:]), Counter())
    for line in index.splitlines():
        fields = [value.strip(" *") for value in line.strip().strip("|").split("|")]
        if len(fields) != 6:
            continue
        match = re.search(r"\]\(([^)]+)\)", fields[0])
        if match and match[1] in TABLES[1:]:
            table = match[1]
            observed = counts[table]
        elif fields[0].lower() == "total":
            table, observed = "total", total
        else:
            continue
        reported[table] += 1
        expected = [str(observed[key]) for key in "PRGT"] + [str(sum(observed.values()))]
        if fields[1:] != expected:
            errors.append(f"Update the {table} fix counts in {INDEX} to {', '.join(expected)}")

    for section in [*counts[INDEX], *TABLES[1:], "total"]:
        if reported[section] != 1:
            errors.append(f"{INDEX} needs one summary for {section}, found {reported[section]}")


def check_path(path):
    """Check the kind of evidence, leaving the behavior to the actual test run."""
    if path.parts[:2] == (".github", "workflows"):
        return path.suffix in {".yml", ".yaml"}
    if path.suffix not in {".py", ".swift", ".sh", ".rb", ".mjs", ".js", ".ts"}:
        return False
    return (
        path.parts[0] == "scripts"
        or bool(set(path.parts[:-1]) & {"tests", "Tests", "UITests", "__tests__"})
        or path.name == "tests.py"
        or path.name.startswith("test_")
        or path.stem.endswith((".test", ".spec", "Tests"))
    )


def audit(root, commits, required_reviews=()):
    expected = set(commits)
    for short, (_, count) in commits.items():
        expected.update(f"{short}.{number}" for number in range(1, count + 1))
    seen = Counter()
    reviews = set()
    counts = {name: Counter() for name in TABLES}
    index = ""
    files = {}
    errors, warnings = [], []
    for name in TABLES:
        path = root / "docs" / "testing" / name
        if not path.is_file():
            errors.append(f"Missing {name}")
            continue
        body = path.read_text(encoding="utf-8")
        if name == INDEX:
            index = body
        for line_no, line in enumerate(body.splitlines(), 1):
            row = re.match(r"^\|\s*([PGRTFCD])\s*\|([^|]+)\|", line)
            location = f"{name}:{line_no}"
            references = REFERENCE.findall(line)
            if name == INDEX and re.match(r"^\|\s*\[#", line):
                pr = re.match(r"^\|\s*\[#(\d+)\]\(https://github.com/alexj11324/readerPod/pull/\1\)", line)
                if not pr or pr[1] in reviews or not references:
                    errors.append(f"{location} needs a unique matching PR link and a check")
                else:
                    reviews.add(pr[1])
            if row and not (name == INDEX and row[2].strip().isdigit()):
                if (name != INDEX or row[1] in "PGRT") and not references:
                    errors.append(f"{location} needs a link to an executable check")
                if name == INDEX:
                    ids = re.findall(r"`([a-f0-9]{7})`", row[2])
                else:
                    if row[1] not in "PGRT":
                        errors.append(f"{location} unknown fix type {row[1]}")
                    try:
                        ids = list(fix_ids(row[2], commits))
                    except ValueError as exc:
                        errors.append(f"{location} {exc}")
                        continue
                seen.update(ids)
                counts[name][row[1]] += len(ids)
            for label, relative in references:
                target = (root / relative).resolve()
                if not target.is_relative_to(root) or not target.is_file():
                    errors.append(f"{location} replace missing test link {relative}")
                    continue
                if not check_path(target.relative_to(root)):
                    errors.append(
                        f"{location} link to test code, a verification script or a workflow in place of {relative}"
                    )
                    continue
                if target not in files:
                    files[target] = target.read_text(encoding="utf-8")
                if not files[target].strip():
                    errors.append(f"{location} replace empty test file {relative}")
                elif label not in files[target]:
                    warnings.append(f"{location} check the search text '{label}' in {relative}")
    for number in sorted(set(required_reviews) - reviews):
        errors.append(f"{INDEX} is missing reviewed PR #{number} and its check")
    check_counts(index, counts, errors)
    for key in sorted(expected | seen.keys()):
        if seen[key] != int(key in expected):
            errors.append(f"{key} appears {seen[key]} times, expected {int(key in expected)}")
    return errors, warnings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--strict-labels",
        action="store_true",
        help="Also check every test search phrase.",
    )
    args = parser.parse_args()
    try:
        commits = snapshot()
        reviews = reviewed_changes()
    except subprocess.CalledProcessError:
        sys.exit("The audit needs the Git history of the documented snapshot. Use a full checkout.")
    errors, warnings = audit(ROOT, commits, reviews)
    if warnings and not args.strict_labels:
        print(f"::warning::{len(warnings)} historical test references need review. Check for renamed tests.")
    for warning in warnings:
        print(f"Warning: {warning}", file=sys.stderr)
    for error in errors:
        print(error, file=sys.stderr)
    notes = sum(count for _, count in commits.values())
    print(
        f"Checked {len(commits)} commits, {notes} fix notes and {len(reviews)} reviewed PRs. "
        f"{len(errors)} errors, {len(warnings)} warnings."
    )
    return int(bool(errors or (args.strict_labels and warnings)))


if __name__ == "__main__":
    sys.exit(main())
