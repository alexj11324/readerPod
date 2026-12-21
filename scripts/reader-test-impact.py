#!/usr/bin/env python3
"""Preflight for ReaderPod's Swift tests. Selection only changes the order of feedback."""

import argparse
import collections
import json
import os
import re
import subprocess
import sys
import tempfile
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = "ios/Tests/"
CORE = "ios/Packages/ReaderPodCore/Tests/"
UI = "ios/UITests/"
BASELINES = APP + "__Snapshots__/"
# Both Swift Testing and XCTest appear in the app target.
SUITE = re.compile(r"^(?:[\w@()]+[ \t]+)*(?:class|struct|extension)\s+(\w+Tests)\b", re.MULTILINE | re.ASCII)
METHOD = re.compile(r"^(    |)(?:@\w+[^\n]*?\s+)?func\s+([A-Za-z_]\w*)\s*\(", re.ASCII)
DECL = re.compile(
    r"^(?P<indent> {0,4})(?:[\w@()]+[ \t]+)*"
    r"(?:(?P<kind>func|let|var|struct|class|enum|actor|protocol|extension|typealias)\s+(?P<name>[A-Za-z_]\w*)\b"
    r"|init[?!]?(?=\s*[<(]))",
    re.MULTILINE | re.ASCII,
)
CHECK = re.compile(r"(?:\bXCT(?:Assert\w*|Unwrap)|#(?:expect|require))\s*\(")
IGNORED = re.compile(
    r'//[^\n]*|/\*.*?\*/|(?P<raw>#+)(?:""".*?"""|"[^\n]*?")(?P=raw)|""".*?"""|"(?:\\.|[^"\\\n])*"',
    re.DOTALL,
)
CHECK_PARTS = re.compile(IGNORED.pattern + r"|\s+", IGNORED.flags)
BRACES = re.compile(r"[{}]")
UNARY = {
    "XCTAssert",
    "XCTAssertTrue",
    "XCTAssertFalse",
    "XCTAssertNil",
    "XCTAssertNotNil",
    "XCTAssertNoThrow",
    "XCTAssertThrowsError",
    "XCTUnwrap",
    "#expect",
    "#require",
}
BINARY = {
    "XCTAssertEqual",
    "XCTAssertNotEqual",
    "XCTAssertIdentical",
    "XCTAssertNotIdentical",
    "XCTAssertGreaterThan",
    "XCTAssertGreaterThanOrEqual",
    "XCTAssertLessThan",
    "XCTAssertLessThanOrEqual",
}


def git(*args, root=ROOT):
    return subprocess.check_output(["git", *args], cwd=root).decode("utf-8")


def pr_base(head_sha, root=ROOT):
    # The event may still name the base from when the PR opened. The checkout
    # contains GitHub's trial merge with the base actually used by these tests.
    _, *parents = git("rev-list", "--parents", "-1", "HEAD", root=root).split()
    if len(parents) != 2 or parents[1] != head_sha:
        raise ValueError("Expected GitHub's trial merge for the current PR head.")
    return parents[0]


def source_at(path, revision, root):
    if not revision:
        file = root / path
        return file.read_text() if file.is_file() else ""
    return git("show", f"{revision}:{path}", root=root)


def file_list(revision, root):
    args = (
        ("ls-tree", "-r", "--name-only", "-z", revision)
        if revision
        else ("ls-files", "-co", "--exclude-standard", "-z")
    )
    return set(git(*args, "--", "ios", root=root).split("\0")) - {""}


def declarations(source):
    """Compare complete member regions, including edits inside a computed property."""
    members = collections.defaultdict(list)
    matches = list(DECL.finditer(source))
    owner = None
    for index, match in enumerate(matches):
        if not match["indent"] and match["kind"] in {"struct", "class", "enum", "actor", "extension"}:
            owner = match["name"]
        # A call to SavedNote(...) does not spell "init". Attribute changes in
        # initializers to the type, never to the last field declared above it.
        symbol = match["name"] or owner
        if symbol:
            stop = matches[index + 1].start() if index + 1 < len(matches) else len(source)
            members[symbol].append(source[match.start() : stop].strip())
    return members


def expectation(name, args):
    if (name in {"XCTAssert", "XCTAssertTrue", "#expect", "#require"} and args[0] == "true") or (
        name == "XCTAssertFalse" and args[0] == "false"
    ):
        return None
    # Only a literal in a known diagnostic position is safe to discard. For
    # example, in XCTAssertEqual(text, "a b", "hint") only "hint" is optional.
    if name in UNARY or name in BINARY:
        message = 1 if name in UNARY else 2
        if name in BINARY and len(args) > 2 and args[2].startswith("accuracy:"):
            message += 1
        # Pair<A, B>.label can look like two arguments. In ambiguous
        # cases keep the entire expression, especially an expected string.
        if (
            message < len(args)
            and args[message].startswith(('"', "#"))
            and IGNORED.fullmatch(args[message])
            and not any(
                "<" in value and ">" in "".join(args[i + 1 : message])
                for i, value in enumerate(args[:message])
            )
        ):
            del args[message]
    return name + "(" + ",".join(args) + ")"


def checks(method, *, direct_only=False):
    # Keep strings in comparisons. Ignore parentheses in them and comments, so
    # a multiline comparison moved to a new line is still the same assertion.
    stripped = IGNORED.sub(lambda m: " " * len(m[0]) if m[0].startswith("/") else "s" * len(m[0]), method)
    result = collections.Counter()
    for start in CHECK.finditer(stripped):
        if direct_only:
            # A conditional branch or loop can execute zero times. Checks in
            # its body still count for replacement review, just not this hint.
            prefix = stripped[:start.start()]
            if prefix.count("{") - prefix.count("}") != 1:
                continue
        level = 1
        boundaries = [start.end() - 1]
        for i in range(start.end(), len(stripped)):
            level += (stripped[i] in "([{") - (stripped[i] in ")]}")
            if level == 1 and stripped[i] == ",":
                boundaries.append(i)
            if level == 0:
                # Whitespace in an expected article is reader content. Only drop
                # comments and spacing outside Swift literals.
                boundaries.append(i)
                args = [
                    CHECK_PARTS.sub(
                        lambda part: "" if part[0].isspace() or part[0].startswith("/") else part[0],
                        method[boundaries[index] + 1 : right],
                    )
                    for index, right in enumerate(boundaries[1:])
                ]
                expr = expectation(start[0][:-1].rstrip(), args)
                if expr:
                    result[expr] += 1
                break
    return result


def review_ui_wait(method):
    """Flag common ways a UI action can be skipped even after an unrelated check."""
    code = IGNORED.sub(" ", method)
    wait = r"\.\s*waitForExistence\s*\("
    if not re.search(wait, code):
        return False
    required = checks(method, direct_only=True)
    if not required:
        return True
    # A failed wait yields false. A skipped branch or discarded result can hide
    # missing controls. A fallback, helper or later assertion may still be valid.
    if re.search(r"(?:\bif\s+|\b_\s*=\s*)[\w.]+\s*" + wait, code):
        return True
    for flag in re.findall(r"\b(?:let|var)\s+(\w+)\s*(?::\s*Bool\s*)?=\s*[\w.]+\s*" + wait, code):
        if re.search(rf"\bif\s+{re.escape(flag)}\b", code) and not any(
            f"{name}({flag})" in required for name in ("XCTAssert", "XCTAssertTrue", "#expect", "#require")
        ):
            return True
    return False


def test_bodies(source):
    # Swift Testing also accepts free functions and attributes spanning multiple
    # lines. Ignore fake scopes in titles and comments while preserving offsets.
    masked = IGNORED.sub(lambda match: re.sub(r"[^\n]", " ", match[0]), source)
    current = None
    offset = 0
    attribute = None
    for line in masked.splitlines(keepends=True):
        if match := SUITE.match(line):
            current = match[1]
        elif line.startswith("}"):
            current = None
        if re.match(r"^ {0,4}(?:@\w+\s+)*@Test\b", line):
            attribute = offset
        if method := METHOD.match(line):
            indent, name = method.groups()
            suite = current if indent else None
            if attribute is not None or (suite and name.startswith("test")):
                selector = f"{suite}/{name}" if suite else name
                level = 0
                for brace in BRACES.finditer(masked, offset + method.end()):
                    level += 1 if brace[0] == "{" else -1
                    if level == 0:
                        # A new @Test argument exercises new behavior even with an unchanged body.
                        start = offset if attribute is None else attribute
                        yield selector, source[start : brace.end()]
                        break
            attribute = None
        offset += len(line)


def tests_reading_files(source, inputs):
    """Match file arguments used by structural checks, ignoring incidental text."""
    if not inputs or ("loadAppSource" not in source and "appendingPathComponent" not in source):
        return set()

    # Keep only string literals naming an input in this diff. Examples in
    # comments, strings containing code and files with the same basename
    # in another folder must not select a test.
    def path_or_mask(match):
        literal = match[0]
        if literal.startswith('"') and literal[1:-1].removeprefix("ios/") in inputs:
            return literal
        return " " if literal.startswith("/") else '""'

    masked = IGNORED.sub(path_or_mask, source)
    binding = r'\blet\s+(\w+)(?:\s*:\s*String)?\s*=\s*"[^"]+"'
    constants = set(re.findall(r"\bstatic\s+" + binding, masked))
    reader = re.compile(
        r"\b(?:loadAppSource\s*\(\s*relativePath\s*:|appendingPathComponent\s*\()"
        r'\s*(?:"([^"]+)"|(?:Self\.)?(\w+))\s*[,)]'
    )
    selected = set()
    for case, method in test_bodies(masked):
        names = constants.union(re.findall(binding, method))
        if any(literal or name in names for literal, name in reader.findall(method)):
            selected.add(case)
    return selected


def changed_symbols(before, after):
    old, new = declarations(before), declarations(after)
    return {name for name in old.keys() | new.keys() if old.get(name) != new.get(name)}


def retired_spacing_condition(assertion):
    # The slider and optical adjustment measure different quantities. Comparing
    # them directly failed when line height was calibrated for the actual font.
    compact = re.sub(r"(?:CGFloat|Double|Int)\(([\w.]+)\)", r"\1", assertion)
    optical = r"(?:\w+\.)*opticalChineseLineSpacing"
    slider = r"(?:\w+\.)*lineSpacing"
    for lhs, rhs in [(optical, slider), (slider, optical)]:
        if re.match(rf"XCTAssert(?:GreaterThan|LessThan|Equal)\w*\({lhs},{rhs}[,)]", compact):
            return True
        if re.match(rf"(?:#expect|#require|XCTAssert(?:True|False)?)\({lhs}(?:[><]=?|==){rhs}[,)]", compact):
            return True
    return False


def skip_count(code):
    pattern = r"\bXCTSkip(?:If|Unless)?\b|@(?:Test|Suite)\s*\([^)]*\.disabled\b"
    return len(re.findall(pattern, IGNORED.sub("", code)))


def inspect_changes(base, head="", root=ROOT, *, on_source_check=None, on_ui_wait=None, on_ui_test=None):
    previous, current = file_list(base, root), file_list(head, root)
    changed = (
        set(
            git(
                "diff",
                "--name-only",
                "--no-renames",
                "-z",
                base,
                *([head] if head else []),
                "--",
                "ios",
                root=root,
            ).split("\0")
        )
        | (current - previous)
    ) - {""}
    symbols = set()
    ui_ids = set()
    owners = collections.defaultdict(set)
    for path in sorted(changed):
        if path.endswith(".swift") and not path.startswith((APP, CORE, UI)):
            old = source_at(path, base, root) if path in previous else ""
            new = source_at(path, head, root) if path in current else ""
            if on_ui_test:
                # UI tests usually reference accessibility identifiers, not Swift declarations.
                # Include the old spelling too so deleting or renaming a button selects its test.
                for value in re.findall(r"\.accessibilityIdentifier\s*(?:\(|=)\s*(.+)", old + "\n" + new):
                    # Both branches of a conditional can name controls. Keep the prefix of an interpolated ID.
                    for literal in re.findall(r'"[^"\n]+"', value):
                        key = literal.partition(r"\(")[0]
                        if key != '"':
                            ui_ids.add(key)
            names = changed_symbols(old, new)
            symbols.update(names)
            types = set(
                re.findall(
                    r"^(?:[\w@()]+[ \t]+)*(?:class|struct|enum|extension|protocol) +(\w+)",
                    old + "\n" + new,
                    re.MULTILINE,
                )
            )
            for name in names:
                owners[name].update(types)

    # Shared UI assertions can live in a different file from their callers.
    ui_helpers = set()
    if on_ui_test:
        for path in current | previous:
            if not (path.startswith(UI) and path.endswith(".swift") and (ui_ids or path in changed)):
                continue
            source = source_at(path, head, root) if path in current else ""
            if path in changed:
                before = source_at(path, base, root) if path in previous else ""
                ui_helpers.update(name for name in changed_symbols(before, source) if not name.startswith("test"))
            if ui_ids:
                for name, bodies in declarations(source).items():
                    if any(key in body for body in bodies for key in ui_ids):
                        ui_helpers.add(name)

    inputs = {p.removeprefix("ios/") for p in changed if not p.startswith((APP, CORE, UI))}
    swift_inputs = {
        p.removeprefix("ios/") for p in current if p.endswith(".swift") and not p.startswith((APP, CORE, UI))
    }
    focused, package, errors = {}, set(), []
    old_checks, new_checks = {}, {}
    for path in sorted(previous | current):
        if not (path.startswith((APP, CORE, UI)) and path.endswith(".swift")):
            continue
        helpers = ui_helpers if path.startswith(UI) else set()
        if not inputs and not helpers and path not in changed:
            continue
        before = source_at(path, base, root) if path in previous and path in changed else ""
        previous_methods = dict(test_bodies(before))
        for case, method in previous_methods.items():
            old_checks[case] = checks(method)
        if path not in current:
            continue
        source = source_at(path, head, root)
        if path in changed and skip_count(source) > skip_count(before):
            errors.append(f"{path} introduces a skipped check. Keep the regression executable.")
        readers = tests_reading_files(source, inputs)
        if not (symbols or readers or helpers or path in changed):
            continue
        structural = (
            tests_reading_files(source, swift_inputs) if on_source_check and path in changed else set()
        )
        for case, method in test_bodies(source):
            code = IGNORED.sub(" ", method)
            references = set(re.findall(r"\b\w+\b", code))
            # Single words like .zero and .body are shared by many unrelated
            # framework types. Require type context for such references.
            hits = {s for s in symbols & references if not s.islower() or references & owners[s]}
            matches = len(hits) + int(case in readers) + int(not helpers.isdisjoint(references))
            edited = path in changed and previous_methods.get(case) != method
            if edited and case in structural:
                on_source_check(case)
            if not matches and path not in changed:
                continue
            assertions = checks(method)
            if edited and path.startswith(UI) and on_ui_wait and review_ui_wait(method):
                on_ui_wait(case)
            if path in changed:
                new_checks[case] = assertions
            if any(retired_spacing_condition(expr) for expr in assertions):
                errors.append(
                    f"{case} compares the slider directly with optical spacing. "
                    "Check rendered line height, clipping or how the setting responds instead."
                )
            if not (matches or edited):
                continue
            # Existing dependencies get the first simulator slots. A large
            # batch of new cases must not push an old regression out of view.
            if path.startswith(APP) and "XCTSkip" not in code:
                new = edited and case not in previous_methods
                selector = case
                if re.search(r"@Test\b", code):
                    # Xcode silently ignores Swift Testing filters without the argument labels, even ().
                    params = re.search(r"\bfunc\s+\w+\s*\(([^)]*)", code)[1]
                    labels = re.findall(r"(?:^|,)\s*(\w+)(?:\s+\w+)?\s*:", params)
                    selector += "(" + "".join(label + ":" for label in labels) + ")"
                elif not re.search(r"func test\w+\(\)", code):
                    continue
                focused[selector] = (new, -matches, case)
            if path.startswith(UI) and on_ui_test and re.search(r"func test\w+\(\)", method):
                # RuntimeAPI.xctestplan excludes the separate performance suite.
                if not case.startswith("ReaderPodPerformanceUITests/"):
                    on_ui_test(case)
            if path.startswith(CORE):
                package.add(case)
    removed = {case for case, old in old_checks.items() if case not in new_checks or old - new_checks[case]}
    added = {case for case, new in new_checks.items() if new - old_checks.get(case, collections.Counter())}
    images = sorted(p for p in changed if p.startswith(BASELINES) and p.lower().endswith(".png"))
    if removed and not added:
        errors.append(
            "Existing checks were removed without a replacement assertion. Restore coverage for "
            + ", ".join(sorted(removed))
        )
    ranked = sorted(focused, key=focused.__getitem__)
    return ranked, sorted(package), removed, added, images, errors


def review_evidence(body, removed, added, images):
    errors = []
    body = re.sub(r"<!--.*?-->", "", body, flags=re.DOTALL)
    if (removed or images) and not re.search(r"(?mi)^[-* ]*Reader impact[ \t]*[-—:][ \t]*\S.+$", body):
        errors.append("Describe the before and after behavior on a 'Reader impact — …' line in the PR.")
    # A new assertion elsewhere in a large PR must not silently excuse the
    # deletion of a different regression. Make moves explicit for reviewers.
    selector = r"(\w+(?:/\w+)?)"
    replacements = re.findall(
        rf"(?mi)^[-* ]*Regression check[ \t]*[-—:][ \t]*`?{selector}`?"
        rf"(?:[ \t]*(?:->|→)[ \t]*`?{selector}`?)?[ \t]*\r?$",
        body,
    )
    missing = removed - {old for old, new in replacements if (new or old) in added}
    if missing:
        errors.append(
            "Add 'Regression check — Suite/test' for each changed test or "
            "'Regression check — old -> new' for a move. Missing: "
            + ", ".join(sorted(missing))
            + ". New assertions occur in "
            + ", ".join(sorted(added))
        )
    if images:
        pictures = []
        for field in ("Before", "After"):
            match = re.search(rf"(?mi)^[-* ]*{field}[ \t]*[-—:][ \t]*(.+)$", body)
            reference = match and re.search(
                r"https://[^\s<>()[\]]+|[^\s<>()[\]]+\.png\b", match[1], re.IGNORECASE
            )
            if not reference:
                errors.append(f"Include the {field.lower()} screenshot on a '{field} — …' line in the PR.")
            else:
                pictures.append(reference[0].split("#", 1)[0].removeprefix("./"))
        if len(pictures) == 2 and pictures[0] == pictures[1]:
            errors.append("Use distinct screenshots for the previous and proposed appearance.")
    return errors


def ios_service_tests(root=ROOT):
    # Include direct paths, relative URLs and path.join(..., "ios", "Apps", ...).
    # A request fixture with platform: "ios" alone does not depend on the client.
    ios_path = re.compile(r"""(?<![\w-])ios/|['"]ios['"]\s*,\s*['"](?:Apps|Packages|Config|Tests|UITests)\b""")
    infra = root / "infra"
    return sorted(
        str(path.relative_to(infra))
        for path in (infra / "workers/__tests__").glob("*.test.mjs")
        if ios_path.search(path.read_text(encoding="utf-8"))
    )


def booted_destination():
    inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "booted", "-j"]))
    candidates = [
        device["udid"]
        for runtime, devices in inventory["devices"].items()
        if runtime.startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
        for device in devices
        if device.get("isAvailable") and device.get("state") == "Booted" and device.get("udid")
    ]
    if len(candidates) != 1:
        raise ValueError("Open one iOS simulator or select the intended one with --destination.")
    return "platform=iOS Simulator,id=" + candidates[0]


def verify_package_results(directory, expected):
    # SwiftPM can return success when a filter matches nothing. Swift Testing
    # and XCTest may write separate reports next to the requested path.
    passed = set()
    for report in directory.glob("*.xml"):
        for case in ET.parse(report).iter("testcase"):
            if any(case.find(tag) is not None for tag in ("failure", "error", "skipped")):
                continue
            module, _, suite = case.get("classname", "").partition(".")
            if module != "ReaderPodCoreTests":
                continue
            name = case.get("name", "").partition("(")[0]
            passed.add(f"{suite}/{name}" if suite else name)
    missing = sorted(set(expected) - passed)
    if missing:
        raise ValueError("Missing passing Swift package results for " + ", ".join(missing))


def run_local(app, core, ui, destination):
    if not (app or core or ui):
        raise ValueError("No direct test matched. No tests ran. Check indirect dependencies and use the full suite.")
    if (app or ui) and not destination:
        destination = booted_destination()
    if core:
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory) / "tests.xml"
            subprocess.run(
                [
                    "swift", "test", "--package-path", "ios/Packages/ReaderPodCore",
                    "--sanitize=thread", "--force-resolved-versions",
                    "--filter", "|".join(map(re.escape, core)), "--xunit-output", str(report),
                ],
                cwd=ROOT, check=True,
            )
            verify_package_results(report.parent, core)
            print("Verified Swift package tests:", *core, sep="\n  ", flush=True)
    if not (app or ui):
        return

    # One build and one destination for both targets. The wrapper reserves the
    # simulator and keeps DerivedData in this worktree, including failed results.
    result = ROOT / "DerivedData" / "TestResults" / f"ReaderImpact-{uuid.uuid4().hex}.xcresult"
    print(f"Local Xcode results: {result}", flush=True)
    subprocess.run(
        [
            "scripts/readerpod-xcodebuild.sh", "-scheme", "ReaderPodApp", "-configuration", "Debug",
            "-destination", destination, "-testPlan", "RuntimeAPI", "-resultBundlePath", str(result), "test",
            *["-only-testing:ReaderPodAppTests/" + name for name in app],
            *["-only-testing:ReaderPodUITests/" + name for name in ui],
        ],
        cwd=ROOT, check=True,
    )
    outcomes = subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(result)]
    )
    for tests, flags in ((app, []), (ui, ["--ui"])):
        if tests:
            subprocess.run(
                [sys.executable, "scripts/verify-focused-tests.py", *flags, *tests],
                cwd=ROOT, input=outcomes, check=True,
            )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--base", default="origin/main", help="Compare with the common ancestor of this revision."
    )
    parser.add_argument("--head", default="", help="Inspect a commit instead of the local tree.")
    parser.add_argument(
        "--pr", action="store_true", help="Check reader impact and replacement evidence in PR_BODY."
    )
    runner = parser.add_mutually_exclusive_group()
    runner.add_argument("--local", action="store_true", help="Use the only booted iOS simulator for app and UI tests.")
    runner.add_argument("--destination", help="Run affected tests on a specific Xcode destination.")
    runner.add_argument("--github-output", type=Path)
    runner.add_argument(
        "--pr-base-for", metavar="HEAD_SHA", help="Print the base of this GitHub PR checkout."
    )
    runner.add_argument(
        "--service-tests", action="store_true", help="Run Worker tests referencing iOS files in this checkout."
    )
    args = parser.parse_args()
    if args.service_tests:
        if args.head:
            parser.error("--service-tests runs the checked-out tree only")
        files = ios_service_tests()
        if not files:
            parser.error("No Worker tests referencing iOS files found. Check the scan and test locations.")
        print("Worker tests referencing iOS files", *files, sep="\n  ", flush=True)
        return subprocess.run(
            ["node", "--import", "./workers/__tests__/ts-loader.mjs", "--test", *files], cwd=ROOT / "infra"
        ).returncode
    if args.pr_base_for:
        try:
            print(pr_base(args.pr_base_for))
        except ValueError as exc:
            parser.error(str(exc))
        return 0
    local = args.local or args.destination is not None
    if local and args.head:
        parser.error("--local and --destination run the checked-out tree only")
    base = git("merge-base", args.base, args.head or "HEAD").strip()
    structural = set()
    ui_waits = set()
    ui = set()
    app, core, removed, added, images, errors = inspect_changes(
        base, args.head, on_source_check=structural.add, on_ui_wait=ui_waits.add, on_ui_test=ui.add
    )
    prefix = "::warning::" if args.pr else "Review: "
    if ui_waits:
        print(
            prefix + "These edited UI tests may skip an action or ignore a wait result. "
            "Check that a missing control or skipped action fails the test. " + ", ".join(sorted(ui_waits))
        )
    if structural:
        print(
            prefix + "These edited tests read Swift source. Review whether they enforce an architecture rule "
            "and check reader-visible behavior separately. " + ", ".join(sorted(structural))
        )
    for category, selectors in [
        ("App", app),
        ("Package", core),
        ("UI", sorted(ui)),
        ("Changed expectations", sorted(removed)),
        ("New expectations", sorted(added)),
        ("Snapshots", images),
    ]:
        if selectors:
            print(category, *selectors, sep="\n  ", flush=True)
    if args.pr and not os.getenv("GITHUB_HEAD_REF", "").startswith("mergify/merge-queue/"):
        errors.extend(review_evidence(os.getenv("PR_BODY", ""), removed, added, images))
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    if args.github_output:
        # The early hosted check runs XCTest only. The full app job runs both frameworks.
        app = [case for case in app if re.fullmatch(r"\w+/test\w+", case)]
        if (
            not app
            and git(
                "diff",
                "--name-only",
                base,
                args.head or "HEAD",
                "--",
                "scripts/reader-test-impact.py",
                "scripts/verify-focused-tests.py",
                ".github/workflows/ios-ci.yml",
            ).strip()
        ):
            # Exercise the selector and diagnostics wiring on changes to the gate itself.
            app = ["ReaderPodSnapshotTests/testMixedScriptAppearancePreservesCharactersAndUsesLegibleSizes"]
        # Bound the extra simulator work. The required complete suite still runs.
        with args.github_output.open("a") as output:
            print("focused=" + " ".join(app[:8]), file=output)
    if local:
        try:
            run_local(app, core, sorted(ui), args.destination)
        except (OSError, ValueError, ET.ParseError, subprocess.CalledProcessError) as error:
            print(f"Local checks failed: {error}", file=sys.stderr)
            return 1
    if not (app or core or ui):
        print("No direct Swift test reference found. Full suites still apply.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
