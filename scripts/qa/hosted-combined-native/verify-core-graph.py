"""Verify actual SwiftPM workspace checkout states against reviewed Core pins."""
import json
import subprocess
import sys
from pathlib import Path

original, resolved, checkouts = map(Path, sys.argv[1:])
def pins(path):
    return {p["identity"]: p for p in json.loads(path.read_text())["pins"]}
expected_all = pins(original)
actual_all = pins(resolved)
identities = {"grdb.swift", "swift-cmark", "swift-markdown"}
assert set(actual_all) in (identities, set(expected_all)), "Unexpected lock graph"
for identity, pin in actual_all.items():
    assert pin == expected_all[identity], f"Changed lock pin: {identity}"
state = json.loads((checkouts.parent / "workspace-state.json").read_text())["object"]["dependencies"]
assert {d["packageRef"]["identity"] for d in state} == identities and len(state) == 3
for dep in state:
    identity = dep["packageRef"]["identity"]
    pin = expected_all[identity]
    assert dep["packageRef"]["location"].removesuffix(".git").lower() == pin["location"].removesuffix(".git").lower()
    assert dep["state"]["name"] == "sourceControlCheckout"
    assert dep["state"]["checkoutState"] == pin["state"], f"Version/revision drift: {identity}"
    subpath = dep["subpath"]
    assert Path(subpath).name == subpath
    actual_revision = subprocess.check_output(["git", "-C", str(checkouts / subpath), "rev-parse", "HEAD"], text=True).strip()
    assert actual_revision == pin["state"]["revision"], f"Actual checkout drift: {identity}"
    print(f"Core {identity} @ {pin['state']['version']} {actual_revision}")
