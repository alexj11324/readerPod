"""Exact release-custody guards under isolated synthetic transports only."""

import re
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import readerpod_current_capability as c
from readerpod_release_custody import unique_json


def denied(call):
    try:
        call()
    except (RuntimeError, ValueError):
        return
    raise AssertionError("unsafe current-capability evidence was accepted")


config = unique_json((Path(__file__).parent.parent / "infra/wrangler.jsonc").read_bytes())
stock = deepcopy(config)
stock["triggers"]["crons"] = [c.QUARTER_HOUR]
render = deepcopy(config)
c.check_config(stock, render)
assert render == stock
denied(lambda: c.check_config(stock, {**config, "compatibility_flags": []}))
denied(lambda: c.check_config(stock, {**config, "triggers": {"crons": []}}))
# Initial addition/rename/config drift still cannot cross the literal fence.
old_config = deepcopy(stock)
old_config.pop("assets")
denied(lambda: c.check_config(old_config, stock))
denied(lambda: c.check_config(stock, old_config))
bad_config=deepcopy(stock)
bad_config["assets"]["binding"]="OTHER"
denied(lambda: c.check_config(bad_config,bad_config))
bad_config=deepcopy(stock)
bad_config["assets"]["run_worker_first"]=1
denied(lambda: c.check_config(bad_config,bad_config))
denied(lambda: unique_json('{"cron":false,"cron":true}'))

gate = SimpleNamespace(WORKER="fixture-worker")
with patch.object(gate, "cf", create=True, return_value=[{"cron": c.QUARTER_HOUR}, {"cron": "0 5 * * *"}]):
    denied(lambda: c.schedules_unchanged(gate))
with patch.object(gate, "cf", create=True, return_value=[{"cron": c.QUARTER_HOUR}, {"cron": c.QUARTER_HOUR}]):
    denied(lambda: c.schedules_unchanged(gate))

version = "11111111-1111-4111-8111-111111111111"
metadata = {"id": version,"resources": {"bindings": [
    {"name": "D", "type": "durable_object_namespace", "class_name": "DjangoBackendContainer", "namespace_id": "fixture"},
    {"name": "SECRET", "type": "secret_text", "text": "do not include in evidence"},
]}}
with patch.object(gate, "gate", SimpleNamespace(VERSION=re.compile(r"[a-f0-9-]{36}")), create=True), \
     patch.object(gate, "cf", return_value=metadata, create=True) as get:
    assert c.binding_inventory(gate,version) == {
        "D": ("durable_object_namespace", {"class_name": "DjangoBackendContainer", "namespace_id": "fixture"}),
        "SECRET": ("secret_text", {}),
    }
    get.assert_called_once_with("GET", f"/workers/scripts/fixture-worker/versions/{version}")
    with patch.dict(metadata["resources"]["bindings"][0], {"namespace_id": ""}):
        denied(lambda: c.binding_inventory(gate,version))

    # Only the official assets binding discriminator with the exact declared
    # name is supported. No plaintext aliases, extra fields, duplicates or
    # absent asset inventory can satisfy a same-config protected cut.
    asset = {"name": "MARKETING_ASSETS", "type": "assets"}
    rows = metadata["resources"]["bindings"]
    rows.append(asset)
    expected = c.binding_inventory(gate, version, assets_declared=True)
    assert expected["MARKETING_ASSETS"] == ("assets", {})
    assert c.binding_inventory(gate, version, assets_declared=True) == expected
    denied(lambda: c.binding_inventory(gate, version))
    for bad in [
        {"name": "OTHER", "type": "assets"},
        {"name": "MARKETING_ASSETS", "type": "plain_text"},
        {**asset, "unexpected": "synthetic"},
    ]:
        rows[-1] = bad
        denied(lambda: c.binding_inventory(gate, version, assets_declared=True))
    rows[-1] = asset
    rows.append(asset.copy())
    denied(lambda: c.binding_inventory(gate, version, assets_declared=True))
    rows.pop()
    rows.pop()
    denied(lambda: c.binding_inventory(gate, version, assets_declared=True))

print("current-capability replay passed: cron/binding shape and denied drift; no writes")
