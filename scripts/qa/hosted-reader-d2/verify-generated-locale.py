"""Read the actual generated Xcode TestPlan FormatVersion 2 run file."""
import hashlib
import json
import plistlib
import sys
from pathlib import Path

products, receipt = map(Path, sys.argv[1:])
candidates = list(products.glob("*.xctestrun"))
assert len(candidates) == 1, "Expected exactly one generated test run"
run = candidates[0]
assert run.is_file() and not run.is_symlink(), "Not a normal generated run file"
raw = run.read_bytes()
data = plistlib.loads(raw)
assert data["__xctestrun_metadata__"]["FormatVersion"] == 2
assert data["TestPlan"]["Name"] == "RuntimeAPI"
configs = data["TestConfigurations"]
assert len(configs) == 1
config = configs[0]
assert config["Name"] == "RuntimeAPI-FailOnIssue"
assert config.get("IsEnabled", True)
targets = config["TestTargets"]
assert len(targets) == 2
assert {target["BlueprintName"] for target in targets} == {
    "ReaderPodAppTests", "ReaderPodUITests"
}
result = []
for target in targets:
    assert target["TestLanguage"] == "zh-Hans"
    assert target["TestRegion"] == "CN"
    result.append({
        "target": target["BlueprintName"],
        "language": target["TestLanguage"],
        "region": target["TestRegion"],
    })
receipt.write_text(json.dumps({
    "sha256": hashlib.sha256(raw).hexdigest(),
    "plan": data["TestPlan"]["Name"],
    "configuration": config["Name"],
    "targets": result,
}, indent=2) + "\n")
print(run.resolve())
