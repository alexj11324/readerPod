#!/usr/bin/env bash
set -euo pipefail

# ReaderPod Gate B: Instruments (xctrace) Performance Gate & Schema Validator (Issue #30)
#
# Modes:
#   --mode=live       : Verifies macOS + Xcode xctrace templates + connected physical iOS device
#                       (NEVER accepts Simulator or Linux as physical-device PASS; exits 2 = BLOCKED).
#   --mode=evaluate   : Strictly validates an xctrace XML export or benchmark JSON against
#                       docs/governance/performance-budgets.json (fails closed on missing/malformed schema).
#   --mode=self-test  : Runs deterministic positive baseline + 5 injected performance regression /
#                       malformed-schema fixtures to prove this gate genuinely blocks regressions.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUDGETS_FILE="${REPO_ROOT}/docs/governance/performance-budgets.json"
MODE="live"
INPUT_FILE=""
OUT_REPORT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode=*) MODE="${1#*=}"; shift ;;
    --mode) MODE="${2:-}"; shift 2 ;;
    --budgets=*) BUDGETS_FILE="${1#*=}"; shift ;;
    --budgets) BUDGETS_FILE="${2:-}"; shift 2 ;;
    --input=*) INPUT_FILE="${1#*=}"; shift ;;
    --input) INPUT_FILE="${2:-}"; shift 2 ;;
    --report=*) OUT_REPORT="${1#*=}"; shift ;;
    --report) OUT_REPORT="${2:-}"; shift 2 ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

COMMIT_SHA="$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo "unknown")"

emit_blocked() {
  local reason="$1"
  local platform
  platform="$(uname -s 2>/dev/null || echo "unknown")"
  local report
  report="$(python3 - "$reason" "$platform" "$COMMIT_SHA" "$BUDGETS_FILE" <<'PY'
import json, sys
print(json.dumps({
    "status": "BLOCKED",
    "reason": sys.argv[1],
    "host_platform": sys.argv[2],
    "commit_sha": sys.argv[3],
    "budgets_file": sys.argv[4],
    "physical_device_verified": False,
    "note": "Physical iOS Release profiling cannot be faked on Linux or Simulator."
}, indent=2))
PY
)"
  echo "${report}"
  if [[ -n "${OUT_REPORT}" ]]; then
    printf '%s\n' "${report}" > "${OUT_REPORT}"
  fi
  exit 2
}

evaluate_metrics_file() {
  local input_path="$1"
  local budgets_path="$2"
  local commit_sha="$3"
  python3 - "$input_path" "$budgets_path" "$commit_sha" <<'PY'
import json
import math
import os
import sys
import xml.etree.ElementTree as ET

input_path, budgets_path, commit_sha = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.isfile(input_path):
    print(json.dumps({"status": "FAIL", "reason": f"Input file missing: {input_path}"}))
    sys.exit(1)

# Default physical-device Release budgets aligned 1:1 with docs/governance/performance-budgets.json (Issue #30)
DEFAULT_LIMITS = {
    "cold_launch_ms": {"hard_fail": 1200.0, "unit": "ms", "min_samples": 5},
    "scroll_hitch_time_ratio_ms_per_s": {"hard_fail": 10.0, "unit": "ms/s", "min_samples": 5},
    "navigation_hitch_time_ratio_ms_per_s": {"hard_fail": 10.0, "unit": "ms/s", "min_samples": 5},
    "main_thread_hang_max_ms": {"hard_fail": 250.0, "unit": "ms", "min_samples": 5},
    "main_thread_sync_disk_io_count_during_scroll": {"hard_fail": 0.0, "unit": "ops", "min_samples": 5},
    "swiftui_long_view_body_updates_count": {"hard_fail": 3.0, "unit": "count", "min_samples": 5},
    "peak_memory_mb": {"hard_fail": 350.0, "unit": "MB", "min_samples": 5},
    "memory_post_pop_retention_mb": {"hard_fail": 25.0, "unit": "MB", "min_samples": 5},
    "feed_detail_open_duplicate_requests": {"hard_fail": 1.0, "unit": "count", "min_samples": 3},
    "reader_open_p95_ms": {"hard_fail": 1500.0, "unit": "ms", "min_samples": 5},
}

budgets = dict(DEFAULT_LIMITS)
if os.path.isfile(budgets_path):
    with open(budgets_path, encoding="utf-8") as fh:
        doc = json.load(fh)
    # Support PR #55 environments.physical_device_release_gate.metrics schema cleanly
    phys_metrics = (
        ((doc.get("environments") or {}).get("physical_device_release_gate") or {}).get("metrics") or {}
    )
    for k, v in phys_metrics.items():
        if isinstance(v, dict) and "hard_fail" in v:
            budgets[k] = {
                "hard_fail": float(v["hard_fail"]),
                "unit": str(v.get("unit", "")),
                "min_samples": int(v.get("min_samples", 5)),
            }
    # Also support flat budgets map if custom budgets file passed
    for k, v in (doc.get("budgets") or {}).items():
        if isinstance(v, dict):
            lim = v.get("hard_fail", v.get("hard_fail_above", v.get("hard_fail_p95_max")))
            if lim is not None:
                budgets[k] = {
                    "hard_fail": float(lim),
                    "unit": str(v.get("unit", "")),
                    "min_samples": int(v.get("min_samples", 5)),
                }

def parse_input(path):
    raw = open(path, encoding="utf-8").read().strip()
    if not raw:
        raise ValueError("Empty input artifact")
    if path.endswith(".xml") or raw.startswith("<"):
        try:
            root = ET.fromstring(raw)
        except ET.ParseError as exc:
            raise ValueError(f"Malformed xctrace XML schema: {exc}") from exc
        if root.tag != "trace-query-result":
            raise ValueError(f"Invalid xctrace XML root tag '{root.tag}' (expected 'trace-query-result')")
        node = root.find("node")
        if node is None:
            raise ValueError("xctrace XML missing <node> table container")
        schema = node.find("schema")
        if schema is None:
            raise ValueError("xctrace XML missing <schema> definition")
        metrics = {}
        meta = {
            "device": root.attrib.get("device", ""),
            "os_version": root.attrib.get("os-version", ""),
            "build_configuration": root.attrib.get("build-configuration", ""),
            "sanitizers_enabled": root.attrib.get("sanitizers-enabled", "false").lower() == "true",
        }
        rows = node.findall("row")
        if not rows:
            raise ValueError("xctrace XML contains zero <row> entries")
        for row in rows:
            key = (row.attrib.get("metric") or "").strip()
            val_str = (row.attrib.get("value") or "").strip()
            unit = (row.attrib.get("unit") or "").strip()
            samples_str = (row.attrib.get("samples") or "").strip()
            if not key or not val_str:
                raise ValueError("xctrace XML <row> missing required metric/value attributes")
            try:
                val = float(val_str)
            except ValueError as exc:
                raise ValueError(f"Non-numeric value '{val_str}' for metric '{key}'") from exc
            if not math.isfinite(val):
                raise ValueError(f"Non-finite value for metric '{key}'")
            entry = {"value": val, "unit": unit}
            if samples_str:
                entry["samples"] = int(samples_str)
            metrics[key] = entry
        return meta, metrics
    else:
        data = json.loads(raw)
        if not isinstance(data, dict) or not isinstance(data.get("metrics"), dict):
            raise ValueError("Benchmark JSON must contain a 'metrics' object")
        meta = data.get("metadata") or {}
        metrics = {}
        for k, v in data["metrics"].items():
            if isinstance(v, (int, float)):
                metrics[k] = {"value": float(v), "samples": int(meta.get("iterations", 5)), "unit": ""}
            elif isinstance(v, dict) and isinstance(v.get("value"), (int, float)):
                metrics[k] = {
                    "value": float(v["value"]),
                    "samples": int(v.get("samples", 5)),
                    "unit": str(v.get("unit", "")),
                }
            else:
                raise ValueError(f"Invalid metric payload for '{k}'")
        return meta, metrics

try:
    meta, metrics = parse_input(input_path)
except Exception as exc:
    print(json.dumps({
        "status": "FAIL",
        "reason": str(exc),
        "commit_sha": commit_sha,
        "schema_valid": False
    }, indent=2))
    sys.exit(1)

violations = []

if meta.get("sanitizers_enabled") is True:
    violations.append("Sanitizers MUST be disabled during performance gate runs.")
if meta.get("build_configuration") and meta.get("build_configuration") != "Release":
    violations.append(f"Build configuration '{meta['build_configuration']}' != 'Release'.")
if "simulator" in str(meta.get("device", "")).lower():
    violations.append("Simulator traces cannot satisfy physical-device performance sign-off.")

required_keys = [
    "scroll_hitch_time_ratio_ms_per_s",
    "main_thread_hang_max_ms",
    "main_thread_sync_disk_io_count_during_scroll",
    "swiftui_long_view_body_updates_count",
    "peak_memory_mb",
    "feed_detail_open_duplicate_requests",
]
for rk in required_keys:
    if rk not in metrics:
        violations.append(f"Missing required metric '{rk}' in xctrace export.")

checked = {}
for metric_name, rule in budgets.items():
    if metric_name not in metrics:
        continue
    val = metrics[metric_name]["value"]
    unit = metrics[metric_name].get("unit", "")
    samples = metrics[metric_name].get("samples", rule["min_samples"])
    limit = float(rule["hard_fail"])
    expected_unit = rule.get("unit", "")

    status = "PASS"
    if "hitch" in metric_name and unit in ("%", "percent", "fps", "frames"):
        status = "FAIL"
        violations.append(f"{metric_name}: forbidden unit '{unit}' (must use ms/s, never Organizer %)")
    elif unit and expected_unit and unit != expected_unit:
        status = "FAIL"
        violations.append(f"{metric_name}: unit mismatch '{unit}' != '{expected_unit}'")
    elif samples < int(rule["min_samples"]):
        status = "INSUFFICIENT_SAMPLES"
        violations.append(f"{metric_name}: sample count {samples} < required {rule['min_samples']}")
    elif val > limit:
        status = "FAIL"
        violations.append(f"{metric_name}={val} exceeds hard limit {limit} ({expected_unit})")

    checked[metric_name] = {
        "value": val,
        "limit": limit,
        "unit": expected_unit,
        "samples": samples,
        "status": status,
    }

result = {
    "status": "PASS" if not violations else "FAIL",
    "schema_valid": True,
    "commit_sha": commit_sha,
    "metadata": meta,
    "checked_metrics": checked,
    "violations": violations,
}
print(json.dumps(result, indent=2))
sys.exit(0 if not violations else 1)
PY
}

if [[ "${MODE}" == "self-test" ]]; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT

  cat > "${TMP_DIR}/baseline-pass.xml" <<'XML'
<trace-query-result device="iPhone 16 Pro" os-version="18.5" build-configuration="Release" sanitizers-enabled="false">
  <node>
    <schema name="readerpod-perf-summary"/>
    <row metric="cold_launch_ms" value="480" unit="ms" samples="5"/>
    <row metric="scroll_hitch_time_ratio_ms_per_s" value="2.4" unit="ms/s" samples="5"/>
    <row metric="navigation_hitch_time_ratio_ms_per_s" value="3.1" unit="ms/s" samples="5"/>
    <row metric="main_thread_hang_max_ms" value="42" unit="ms" samples="5"/>
    <row metric="main_thread_sync_disk_io_count_during_scroll" value="0" unit="ops" samples="5"/>
    <row metric="swiftui_long_view_body_updates_count" value="1" unit="count" samples="5"/>
    <row metric="peak_memory_mb" value="162.5" unit="MB" samples="5"/>
    <row metric="memory_post_pop_retention_mb" value="8.0" unit="MB" samples="5"/>
    <row metric="feed_detail_open_duplicate_requests" value="1" unit="count" samples="5"/>
    <row metric="reader_open_p95_ms" value="220" unit="ms" samples="10"/>
  </node>
</trace-query-result>
XML

  echo "==> [self-test 1/7] Clean Release baseline must PASS..."
  evaluate_metrics_file "${TMP_DIR}/baseline-pass.xml" "${BUDGETS_FILE}" "${COMMIT_SHA}" >/dev/null

  expect_fail() {
    local label="$1"
    local file="$2"
    echo "==> [self-test] Injected failure '${label}' must FAIL (exit != 0)..."
    if evaluate_metrics_file "${file}" "${BUDGETS_FILE}" "${COMMIT_SHA}" >/dev/null 2>&1; then
      echo "ERROR: Expected '${label}' to FAIL but it exited 0!" >&2
      exit 1
    fi
  }

  sed 's/metric="main_thread_sync_disk_io_count_during_scroll" value="0"/metric="main_thread_sync_disk_io_count_during_scroll" value="4"/' \
    "${TMP_DIR}/baseline-pass.xml" > "${TMP_DIR}/reg-sync-io.xml"
  expect_fail "2/7 sync_disk_io_on_main_thread" "${TMP_DIR}/reg-sync-io.xml"

  sed 's/metric="swiftui_long_view_body_updates_count" value="1"/metric="swiftui_long_view_body_updates_count" value="14"/' \
    "${TMP_DIR}/baseline-pass.xml" > "${TMP_DIR}/reg-body-invalidation.xml"
  expect_fail "3/7 swiftui_root_body_invalidation" "${TMP_DIR}/reg-body-invalidation.xml"

  sed 's/metric="peak_memory_mb" value="162.5"/metric="peak_memory_mb" value="410.0"/' \
    "${TMP_DIR}/baseline-pass.xml" > "${TMP_DIR}/reg-memory-growth.xml"
  expect_fail "4/7 memory_growth_regression" "${TMP_DIR}/reg-memory-growth.xml"

  sed 's/metric="feed_detail_open_duplicate_requests" value="1"/metric="feed_detail_open_duplicate_requests" value="2"/' \
    "${TMP_DIR}/baseline-pass.xml" > "${TMP_DIR}/reg-dup-network.xml"
  expect_fail "5/7 duplicate_feed_network_requests" "${TMP_DIR}/reg-dup-network.xml"

  sed 's/metric="scroll_hitch_time_ratio_ms_per_s" value="2.4" unit="ms\/s"/metric="scroll_hitch_time_ratio_ms_per_s" value="2.4" unit="%"/' \
    "${TMP_DIR}/baseline-pass.xml" > "${TMP_DIR}/reg-bad-unit.xml"
  expect_fail "6/7 forbidden_percent_hitch_unit" "${TMP_DIR}/reg-bad-unit.xml"

  echo "<not-xctrace><empty/></not-xctrace>" > "${TMP_DIR}/malformed.xml"
  expect_fail "7/7 malformed_xctrace_schema" "${TMP_DIR}/malformed.xml"

  echo "PASS: xctrace-perf-gate self-test verified (1 baseline PASS + 6 injected regressions/schema errors FAIL)."
  exit 0
fi

if [[ "${MODE}" == "evaluate" ]]; then
  if [[ -z "${INPUT_FILE}" ]]; then
    echo "ERROR: --mode=evaluate requires --input <xctrace.xml|summary.json>" >&2
    exit 1
  fi
  if [[ -n "${OUT_REPORT}" ]]; then
    evaluate_metrics_file "${INPUT_FILE}" "${BUDGETS_FILE}" "${COMMIT_SHA}" | tee "${OUT_REPORT}"
  else
    evaluate_metrics_file "${INPUT_FILE}" "${BUDGETS_FILE}" "${COMMIT_SHA}"
  fi
  exit $?
fi

# Live capture mode — fail-closed BLOCKED when physical macOS/Xcode/iOS device is unavailable.
if [[ "$(uname -s)" != "Darwin" ]]; then
  emit_blocked "Host OS is $(uname -s); Instruments xctrace physical-device profiling requires macOS + Xcode + tethered iOS device."
fi

if ! command -v xcrun >/dev/null 2>&1 || ! xcrun xctrace version >/dev/null 2>&1; then
  emit_blocked "xcrun xctrace is unavailable on this macOS host."
fi

TEMPLATES_OUT="$(xcrun xctrace list templates 2>/dev/null || true)"
for required_tpl in "Time Profiler" "Animation Hitches" "SwiftUI" "Allocations" "File Activity" "Network"; do
  if ! printf '%s\n' "${TEMPLATES_OUT}" | grep -Fq "${required_tpl}"; then
    emit_blocked "Required Instruments template '${required_tpl}' missing from xcrun xctrace list templates."
  fi
done

DEVICES_OUT="$(xcrun xctrace list devices 2>/dev/null || true)"
PHYSICAL_DEVICE="$(printf '%s\n' "${DEVICES_OUT}" | awk '/^== Devices ==/{flag=1;next}/^== Simulators ==/{flag=0}flag' | grep -E 'iPhone|iPad' | grep -v 'Simulator' | head -n 1 || true)"
if [[ -z "${PHYSICAL_DEVICE}" ]]; then
  emit_blocked "No physical iPhone/iPad device connected to xcrun xctrace list devices (Simulator cannot substitute for physical device sign-off)."
fi

echo "Physical device detected: ${PHYSICAL_DEVICE}"
echo "All 6 required Instruments templates verified. Run Release build with ReleasePerformance.xctestplan and pass exported XML to --mode=evaluate."
exit 0
