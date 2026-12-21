#!/usr/bin/env python3
"""Require one Xcode result per selected test, independent of the console log."""

import json
import sys
from collections import defaultdict


def test_cases(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            yield node
        yield from test_cases(node.get("children", []))


def main(expected, target="ReaderPodAppTests"):
    if not expected:
        sys.exit("::error::No focused tests were supplied.")
    observed = defaultdict(list)
    try:
        for case in test_cases(json.load(sys.stdin)["testNodes"]):
            # XCTest filters omit (). Swift Testing requires the full signature.
            name = case["nodeIdentifier"]
            if name not in expected:
                name = name.removesuffix("()")
            if name not in expected:
                continue
            url = case["nodeIdentifierURL"]
            if not name.endswith("()"):
                url = url.removesuffix("()")
            if not url.endswith(f"/{target}/{name}"):
                raise ValueError(f"unexpected target or identifier for {name}")
            children = case.get("children", [])
            if any(child["nodeType"] == "Repetition" for child in children):
                raise ValueError(f"unexpected repetitions for {name}")
            if name.endswith(":)"):
                arguments = [child["result"] for child in children if child["nodeType"] == "Arguments"]
                if not arguments or any(result != "Passed" for result in arguments):
                    raise ValueError(f"missing or unsuccessful arguments for {name}")
            observed[name].append(case["result"])
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        sys.exit(f"::error::Cannot verify the focused Xcode results: {error}")
    for name in expected:
        if observed[name] != ["Passed"]:
            actual = ", ".join(map(str, observed[name])) or "no result"
            sys.exit(f"::error::Expected one pass for {name} in the focused Xcode results. Got {actual}.")
        print(f"Verified {name} in the Xcode result bundle.")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--ui"]:
        main(sys.argv[2:], target="ReaderPodUITests")
    else:
        main(sys.argv[1:])
