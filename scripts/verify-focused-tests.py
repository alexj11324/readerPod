#!/usr/bin/env python3
"""Require one Xcode result per selected XCTest, independent of the console log."""

import json
import sys
from collections import defaultdict


def test_cases(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            yield node
        yield from test_cases(node.get("children", []))


def main(expected):
    if not expected:
        sys.exit("::error::No focused app tests were supplied.")
    observed = defaultdict(list)
    try:
        for case in test_cases(json.load(sys.stdin)["testNodes"]):
            # Xcode names XCTest methods with (), but -only-testing omits it.
            name = case["nodeIdentifier"].removesuffix("()")
            if name not in expected:
                continue
            url = case["nodeIdentifierURL"].removesuffix("()")
            if not url.endswith(f"/ReaderPodAppTests/{name}"):
                raise ValueError(f"unexpected target or identifier for {name}")
            if any(child["nodeType"] == "Repetition" for child in case.get("children", [])):
                raise ValueError(f"unexpected repetitions for {name}")
            observed[name].append(case["result"])
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        sys.exit(f"::error::Cannot verify the focused Xcode results: {error}")
    for name in expected:
        if observed[name] != ["Passed"]:
            actual = ", ".join(map(str, observed[name])) or "no result"
            sys.exit(f"::error::Expected one pass for {name} in the focused Xcode results. Got {actual}.")
        print(f"Verified {name} in the Xcode result bundle.")


if __name__ == "__main__":
    main(sys.argv[1:])
