"""Verify actual Xcode output matches all twelve immutable observed pins."""
import json
import re
import sys
import subprocess
from pathlib import Path

lock, log, local, checkouts = map(Path, sys.argv[1:])


def normalize(url):
    return url.removesuffix(".git").lower()


pins = json.loads(lock.read_text())["pins"]
expected = {normalize(pin["location"]): pin["state"]["version"] for pin in pins}
assert len(expected) == 12, "Expected twelve external pins"
blocks = log.read_text().split("Resolved source packages:\n")[1:]
assert blocks, "Actual Xcode resolved graph missing"
for block in blocks:
    actual = {}
    local_found = False
    for row in block.splitlines():
        if not row.strip():
            if actual:
                break
            continue
        match = re.fullmatch(r"  [^:]+: (https://[^ ]+) @ ([^ ]+)", row)
        if match:
            url = normalize(match[1])
            assert url not in actual, "Duplicate dependency"
            actual[url] = match[2]
        elif row == f"  ReaderPodCore: {local}":
            assert not local_found, "Duplicate local package"
            local_found = True
        else:
            raise AssertionError(f"Unexpected graph line: {row}")
    assert local_found and actual == expected, "Actual graph differs from reviewed stock-CI graph"
print(f"Resolved dependencies verified: {len(expected)} remote + ReaderPodCore, {len(blocks)} graph block(s)")
for pin in sorted(pins, key=lambda pin: pin["identity"]):
    candidates = [p for p in checkouts.iterdir() if p.name.lower() == pin["identity"]]
    assert len(candidates) == 1, f"Checkout missing/ambiguous: {pin['identity']}"
    actual_revision = subprocess.check_output(
        ["git", "-C", str(candidates[0]), "rev-parse", "HEAD"], text=True
    ).strip()
    assert actual_revision == pin["state"]["revision"], f"Revision mismatch: {pin['identity']}"
    print(f"  {pin['identity']} @ {pin['state']['version']} {actual_revision}")
