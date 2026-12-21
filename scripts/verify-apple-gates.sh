#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# ReaderPod Gate A (Issue #29) — Unified Fail-Closed Apple Diagnostics Gate
# ============================================================================
# Modes:
#   --validate-only               Validate registry JSON, matrix doc, all 7
#                                 .xctestplan files, ios/project.yml Swift 6
#                                 settings, isolated negative fixtures, and CI
#                                 wiring. Works on Linux and macOS.
#   --ci-mode                     Runs --validate-only PLUS fail-closed checks
#                                 for every --require-tool and --require-xcresult.
#   --self-test                   Proves the live repository passes (exit 0),
#                                 then runs 14 isolated synthetic negative
#                                 mutations in a temp sandbox proving every
#                                 gate fails closed (non-zero exit).
#   --require-tool <cmd>          (Repeatable) Fail closed if <cmd> missing on PATH.
#   --require-xcresult <path>     (Repeatable) Fail closed if .xcresult bundle
#                                 missing or invalid.
#   --repo-root <dir>             Override repository root (used by --self-test).
#   --json-report <path>          Write structured JSON evidence report.
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

MODE="validate"
SELF_TEST=0
CI_MODE=0
JSON_REPORT=""
REQUIRED_TOOLS=()
REQUIRED_XCRESULTS=()
REQUIRED_RUNTIME_LOGS=()

usage() {
  cat <<'EOF'
Usage: scripts/verify-apple-gates.sh [options]

Options:
  --validate-only                  Validate Apple diagnostics registry, Test Plans, project.yml, fixtures & CI wiring
  --ci-mode                        Strict CI mode: runs validation + enforces --require-tool, --require-xcresult, and --require-clean-runtime-log
  --self-test                      Run live validation + 14 isolated negative-mutation failure proofs
  --require-tool <name>            Fail closed if tool is missing from PATH (repeatable; enforced in --ci-mode)
  --require-xcresult <path>        Fail closed if .xcresult bundle is missing/empty (repeatable; enforced in --ci-mode)
  --require-clean-runtime-log <p>  Report UI retries and fail on missing logs, unresolved UI failures or runtime faults (repeatable; enforced in --ci-mode)
  --repo-root <path>               Override repo root directory
  --json-report <path>             Write structured JSON verification report to <path>
  -h, --help                       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --validate-only)
      MODE="validate"
      shift
      ;;
    --ci-mode)
      CI_MODE=1
      shift
      ;;
    --self-test)
      SELF_TEST=1
      shift
      ;;
    --require-tool)
      [[ $# -ge 2 ]] || { echo "ERROR: --require-tool requires an argument" >&2; exit 2; }
      REQUIRED_TOOLS+=("$2")
      shift 2
      ;;
    --require-xcresult)
      [[ $# -ge 2 ]] || { echo "ERROR: --require-xcresult requires an argument" >&2; exit 2; }
      REQUIRED_XCRESULTS+=("$2")
      shift 2
      ;;
    --require-clean-runtime-log)
      [[ $# -ge 2 ]] || { echo "ERROR: --require-clean-runtime-log requires an argument" >&2; exit 2; }
      REQUIRED_RUNTIME_LOGS+=("$2")
      shift 2
      ;;
    --repo-root)
      [[ $# -ge 2 ]] || { echo "ERROR: --repo-root requires an argument" >&2; exit 2; }
      REPO_ROOT="$2"
      shift 2
      ;;
    --json-report)
      [[ $# -ge 2 ]] || { echo "ERROR: --json-report requires an argument" >&2; exit 2; }
      JSON_REPORT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

for base_tool in python3 ruby; do
  if ! command -v "$base_tool" >/dev/null 2>&1; then
    echo "FAIL-CLOSED: Required base tool '$base_tool' not found on PATH." >&2
    exit 1
  fi
done

run_validation() {
  local target_root="$1"
  local report_path="$2"
  local ci_flag="$3"
  shift 3

  local tools_csv=""
  local xcresults_csv=""
  local runtime_logs_csv=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tool)
        tools_csv="${tools_csv:+${tools_csv},}$2"
        shift 2
        ;;
      --xcresult)
        xcresults_csv="${xcresults_csv:+${xcresults_csv},}$2"
        shift 2
        ;;
      --runtime-log)
        runtime_logs_csv="${runtime_logs_csv:+${runtime_logs_csv},}$2"
        shift 2
        ;;
      *)
        shift
        ;;
    esac
  done

  python3 - "$target_root" "$report_path" "$ci_flag" "$tools_csv" "$xcresults_csv" "$runtime_logs_csv" <<'PYEOF'
import datetime
import json
import os
import platform
import re
import shutil
import subprocess
import sys

repo_root, report_path, ci_flag, tools_csv, xcresults_csv, runtime_logs_csv = sys.argv[1:7]
ci_mode = ci_flag == "1"
required_tools = [t for t in tools_csv.split(",") if t]
required_xcresults = [p for p in xcresults_csv.split(",") if p]
required_runtime_logs = [p for p in runtime_logs_csv.split(",") if p]

errors = []
checks = []


def record_check(name, ok, detail):
    checks.append({"check": name, "passed": ok, "detail": detail})
    if not ok:
        errors.append(f"[{name}] {detail}")


def load_yaml_via_ruby(path):
    if not os.path.isfile(path):
        return None, f"Missing YAML file: {os.path.relpath(path, repo_root)}"
    proc = subprocess.run(
        [
            "ruby",
            "-ryaml",
            "-rjson",
            "-e",
            "doc = YAML.safe_load(File.read(ARGV[0]), aliases: true); puts JSON.generate(doc)",
            path,
        ],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        return None, f"Invalid YAML in {os.path.relpath(path, repo_root)}: {proc.stderr.strip()}"
    try:
        return json.loads(proc.stdout), None
    except json.JSONDecodeError as exc:
        return None, f"Failed decoding Ruby YAML->JSON for {path}: {exc}"


def load_json_file(path):
    if not os.path.isfile(path):
        return None, f"Missing JSON file: {os.path.relpath(path, repo_root)}"
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh), None
    except Exception as exc:
        return None, f"Invalid JSON in {os.path.relpath(path, repo_root)}: {exc}"


def is_truthy_xcode_yes(val):
    return val is True or str(val).strip().upper() == "YES"


# ----------------------------------------------------------------------------
# 1. Machine-Readable Registry Validation
# ----------------------------------------------------------------------------
registry_path = os.path.join(repo_root, "docs", "governance", "apple-diagnostics-gate-registry.json")
registry, reg_err = load_json_file(registry_path)
if reg_err:
    record_check("registry_json_parse", False, reg_err)
else:
    record_check("registry_json_parse", True, "apple-diagnostics-gate-registry.json parsed cleanly")

    for top_key in (
        "schema_version",
        "issue_ref",
        "owner",
        "last_audited",
        "environment_truth",
        "targets",
        "xcode_test_plans",
        "ci_ruleset_audit",
        "rules",
    ):
        if top_key not in registry or not registry[top_key]:
            record_check("registry_top_level_schema", False, f"Missing or empty top-level key '{top_key}'")

    # Target inventory coverage check
    expected_targets = {
        "ReaderPodCore",
        "ReaderPodShaders",
        "ReaderPodApp",
        "ShareExtension",
        "ReaderPodAppTests",
        "ReaderPodUITests",
        "ReaderPodMacApp",
    }
    declared_targets = {t.get("name") for t in registry.get("targets", []) if isinstance(t, dict)}
    missing_targets = sorted(expected_targets - declared_targets)
    record_check(
        "registry_target_coverage",
        not missing_targets,
        "All 7 targets declared" if not missing_targets else f"Missing targets: {', '.join(missing_targets)}",
    )

    # Validate rules schema, statuses, triggers, expiry & wildcard bans
    valid_statuses = {
        "enabled_hard_gate",
        "ci_nightly",
        "diagnostic_runbook",
        "not_applicable",
        "blocked_no_device",
    }
    valid_triggers = {"pr", "nightly", "release", "manual"}
    required_rule_fields = (
        "id",
        "name",
        "official_apple_doc_url",
        "targets",
        "supported_platforms",
        "status",
        "xcode_test_plan",
        "command",
        "trigger",
        "owner",
        "positive_fixture",
        "negative_fixture",
        "limitations",
        "exception_policy",
    )

    today = datetime.date.today()
    seen_ids = set()
    rules = registry.get("rules", [])
    rule_schema_ok = True
    exception_ok = True

    if not isinstance(rules, list) or len(rules) < 12:
        rule_schema_ok = False
        record_check("registry_rules_non_empty", False, f"Expected >= 12 rules, found {len(rules) if isinstance(rules, list) else 0}")

    for rule in rules if isinstance(rules, list) else []:
        rid = rule.get("id", "<missing-id>")
        if rid in seen_ids:
            rule_schema_ok = False
            errors.append(f"[registry_duplicate_rule_id] Duplicate rule id '{rid}'")
        seen_ids.add(rid)

        for field in required_rule_fields:
            if field not in rule:
                rule_schema_ok = False
                errors.append(f"[registry_rule_field] Rule {rid} missing required field '{field}'")

        doc_url = str(rule.get("official_apple_doc_url", ""))
        if not doc_url.startswith("https://developer.apple.com/"):
            rule_schema_ok = False
            errors.append(f"[registry_apple_doc_url] Rule {rid} must cite official https://developer.apple.com/ URL, got '{doc_url}'")

        if rule.get("status") not in valid_statuses:
            rule_schema_ok = False
            errors.append(f"[registry_rule_status] Rule {rid} has invalid status '{rule.get('status')}'")

        if rule.get("trigger") not in valid_triggers:
            rule_schema_ok = False
            errors.append(f"[registry_rule_trigger] Rule {rid} has invalid trigger '{rule.get('trigger')}'")

        # Platform honesty check: TSan must never claim physical iPhone/iPad support
        if "Thread Sanitizer" in str(rule.get("name", "")):
            supported_joined = " ".join(str(p) for p in rule.get("supported_platforms", []))
            if re.search(r"Physical\s+iPhone|Physical\s+iPad|iOS\s+[\d.]+\+?\s+Device", supported_joined, re.I):
                rule_schema_ok = False
                errors.append(f"[registry_tsan_platform_truth] Rule {rid} falsely lists physical iOS device support for TSan")

        # Exception policy checks: zero wildcards, zero expired exceptions
        exc_policy = rule.get("exception_policy")
        if not isinstance(exc_policy, dict):
            exception_ok = False
            errors.append(f"[exception_policy] Rule {rid} missing exception_policy object")
        else:
            if exc_policy.get("wildcard_suppressions_allowed") is not False:
                exception_ok = False
                errors.append(f"[exception_policy] Rule {rid} must enforce wildcard_suppressions_allowed = false")
            active_excs = exc_policy.get("active_exceptions", [])
            if not isinstance(active_excs, list):
                exception_ok = False
                errors.append(f"[exception_policy] Rule {rid} active_exceptions must be a list")
            else:
                for exc in active_excs:
                    if not isinstance(exc, dict):
                        exception_ok = False
                        errors.append(f"[exception_policy] Rule {rid} contains non-object exception entry")
                        continue
                    for req_k in ("owner", "reason", "approved_by", "scope", "expires_on"):
                        if not exc.get(req_k):
                            exception_ok = False
                            errors.append(f"[exception_policy] Rule {rid} exception missing '{req_k}'")
                    scope_str = str(exc.get("scope", ""))
                    if "*" in scope_str:
                        exception_ok = False
                        errors.append(f"[exception_policy] Rule {rid} exception contains forbidden wildcard scope '{scope_str}'")
                    expires_raw = str(exc.get("expires_on", ""))
                    try:
                        expires_date = datetime.date.fromisoformat(expires_raw)
                        if expires_date < today:
                            exception_ok = False
                            errors.append(f"[exception_expired] Rule {rid} exception expired on {expires_raw} (today={today.isoformat()})")
                    except ValueError:
                        exception_ok = False
                        errors.append(f"[exception_policy] Rule {rid} exception has invalid ISO date '{expires_raw}'")

    record_check("registry_rules_schema", rule_schema_ok, f"Validated {len(seen_ids)} rules")
    record_check("exception_policy_and_expiry", exception_ok, "Zero expired exceptions and zero wildcard suppressions")

    # Matrix markdown doc parity
    matrix_doc_path = os.path.join(repo_root, "docs", "governance", "apple-diagnostics-matrix.md")
    if not os.path.isfile(matrix_doc_path):
        record_check("matrix_doc_parity", False, "Missing docs/governance/apple-diagnostics-matrix.md")
    else:
        matrix_text = open(matrix_doc_path, encoding="utf-8").read()
        missing_in_doc = sorted(rid for rid in seen_ids if rid not in matrix_text)
        record_check(
            "matrix_doc_parity",
            not missing_in_doc,
            "All rule IDs documented in apple-diagnostics-matrix.md"
            if not missing_in_doc
            else f"Rule IDs missing from apple-diagnostics-matrix.md: {', '.join(missing_in_doc)}",
        )

# ----------------------------------------------------------------------------
# 2. Versioned Xcode Test Plans Validation (ios/TestPlans/*.xctestplan)
# ----------------------------------------------------------------------------
expected_plans = {
    "FastCore.xctestplan",
    "RuntimeAPI.xctestplan",
    "ASan.xctestplan",
    "TSan.xctestplan",
    "UBSan.xctestplan",
    "ReleasePerformance.xctestplan",
    "DiagnosticDeep.xctestplan",
}

testplans_dir = os.path.join(repo_root, "ios", "TestPlans")
plans_ok = True
loaded_plans = {}

for plan_name in sorted(expected_plans):
    p_path = os.path.join(testplans_dir, plan_name)
    data, err = load_json_file(p_path)
    if err:
        plans_ok = False
        errors.append(f"[testplan_missing_or_invalid] {err}")
        continue
    loaded_plans[plan_name] = data

    if data.get("version") != 1:
        plans_ok = False
        errors.append(f"[testplan_schema] {plan_name}: expected version=1, got {data.get('version')}")
    if not isinstance(data.get("configurations"), list) or not data["configurations"]:
        plans_ok = False
        errors.append(f"[testplan_schema] {plan_name}: configurations must be a non-empty array")
    if not isinstance(data.get("defaultOptions"), dict):
        plans_ok = False
        errors.append(f"[testplan_schema] {plan_name}: missing defaultOptions object")
    if not isinstance(data.get("testTargets"), list) or not data["testTargets"]:
        plans_ok = False
        errors.append(f"[testplan_schema] {plan_name}: testTargets must be a non-empty array")

    opts = data.get("defaultOptions", {})
    if opts.get("testRepetitionMode") != "none":
        plans_ok = False
        errors.append(f"[testplan_no_retry_masking] {plan_name}: testRepetitionMode must be 'none', got '{opts.get('testRepetitionMode')}'")

    # Universal invariant: ASan and TSan MUST NEVER be enabled simultaneously
    def _effective_opts(base, override):
        merged = dict(base)
        merged.update(override or {})
        return merged

    for cfg in data.get("configurations", []):
        eff = _effective_opts(opts, cfg.get("options"))
        asan_on = bool((eff.get("addressSanitizer") or {}).get("enabled"))
        tsan_on = bool(eff.get("threadSanitizerEnabled"))
        if asan_on and tsan_on:
            plans_ok = False
            errors.append(f"[testplan_asan_tsan_mutex] {plan_name} ({cfg.get('name')}): ASan and TSan MUST NEVER be enabled simultaneously")

# Plan-specific strict assertions
def _require_plan_opt(plan_name, condition, msg):
    global plans_ok
    if plan_name in loaded_plans and not condition:
        plans_ok = False
        errors.append(f"[testplan_policy:{plan_name}] {msg}")

if "FastCore.xctestplan" in loaded_plans:
    o = loaded_plans["FastCore.xctestplan"]["defaultOptions"]
    _require_plan_opt("FastCore.xctestplan", (o.get("mainThreadCheckerDetectionPolicy") or {}).get("severity") == "failure", "mainThreadCheckerDetectionPolicy.severity must be 'failure'")
    _require_plan_opt("FastCore.xctestplan", not (o.get("addressSanitizer") or {}).get("enabled") and not o.get("threadSanitizerEnabled"), "FastCore must not enable ASan/TSan")

if "RuntimeAPI.xctestplan" in loaded_plans:
    o = loaded_plans["RuntimeAPI.xctestplan"]["defaultOptions"]
    test_targets_list = loaded_plans["RuntimeAPI.xctestplan"].get("testTargets", [])
    targets = {t.get("target", {}).get("name") for t in test_targets_list}
    env_entries = o.get("environmentVariableEntries") or []
    env_map = {e.get("key"): str(e.get("value", "")) for e in env_entries if isinstance(e, dict)}
    ui_target = next((t for t in test_targets_list if (t.get("target") or {}).get("name") == "ReaderPodUITests"), {})
    ui_skipped = set(ui_target.get("skippedTests") or [])
    _require_plan_opt("RuntimeAPI.xctestplan", (o.get("mainThreadCheckerDetectionPolicy") or {}).get("severity") == "failure", "mainThreadCheckerDetectionPolicy.severity must be 'failure'")
    _require_plan_opt("RuntimeAPI.xctestplan", o.get("mainThreadCheckerEnabled") is True, "mainThreadCheckerEnabled must be true")
    _require_plan_opt("RuntimeAPI.xctestplan", env_map.get("MTC_CRASH_ON_REPORT") == "1", "environmentVariableEntries must set MTC_CRASH_ON_REPORT=1 so libMainThreadChecker aborts non-zero on off-main UIKit calls")
    _require_plan_opt("RuntimeAPI.xctestplan", (o.get("threadPerformanceCheckerRuntimeIssueDetection") or {}).get("severity") == "failure", "threadPerformanceCheckerRuntimeIssueDetection.severity must be 'failure'")
    _require_plan_opt("RuntimeAPI.xctestplan", (o.get("runtimeIssueDetection") or {}).get("severity") == "failure", "runtimeIssueDetection.severity must be 'failure'")
    _require_plan_opt("RuntimeAPI.xctestplan", {"ReaderPodAppTests", "ReaderPodUITests"}.issubset(targets), f"RuntimeAPI must include ReaderPodAppTests & ReaderPodUITests (got {sorted(targets)})")
    _require_plan_opt("RuntimeAPI.xctestplan", "ReaderPodPerformanceUITests" in ui_skipped, "RuntimeAPI ReaderPodUITests target must skip noisy Simulator ReaderPodPerformanceUITests (belongs exclusively in ReleasePerformance.xctestplan)")

if "ASan.xctestplan" in loaded_plans:
    o = loaded_plans["ASan.xctestplan"]["defaultOptions"]
    asan = o.get("addressSanitizer") or {}
    _require_plan_opt("ASan.xctestplan", asan.get("enabled") is True and asan.get("detectStackUseAfterReturn") is True, "ASan must enable addressSanitizer.enabled=true and detectStackUseAfterReturn=true")
    _require_plan_opt("ASan.xctestplan", o.get("threadSanitizerEnabled") is False, "ASan must keep threadSanitizerEnabled=false")

if "TSan.xctestplan" in loaded_plans:
    o = loaded_plans["TSan.xctestplan"]["defaultOptions"]
    _require_plan_opt("TSan.xctestplan", o.get("threadSanitizerEnabled") is True, "TSan must enable threadSanitizerEnabled=true")
    _require_plan_opt("TSan.xctestplan", (o.get("addressSanitizer") or {}).get("enabled") is False, "TSan must keep addressSanitizer.enabled=false")

if "UBSan.xctestplan" in loaded_plans:
    o = loaded_plans["UBSan.xctestplan"]["defaultOptions"]
    _require_plan_opt("UBSan.xctestplan", o.get("undefinedBehaviorSanitizerEnabled") is True, "UBSan must enable undefinedBehaviorSanitizerEnabled=true")
    _require_plan_opt("UBSan.xctestplan", not (o.get("addressSanitizer") or {}).get("enabled") and not o.get("threadSanitizerEnabled"), "UBSan must keep ASan/TSan disabled")

if "ReleasePerformance.xctestplan" in loaded_plans:
    o = loaded_plans["ReleasePerformance.xctestplan"]["defaultOptions"]
    _require_plan_opt("ReleasePerformance.xctestplan", (o.get("addressSanitizer") or {}).get("enabled") is False, "ReleasePerformance must disable ASan")
    _require_plan_opt("ReleasePerformance.xctestplan", o.get("threadSanitizerEnabled") is False, "ReleasePerformance must disable TSan")
    _require_plan_opt("ReleasePerformance.xctestplan", o.get("undefinedBehaviorSanitizerEnabled") is False, "ReleasePerformance must disable UBSan")
    _require_plan_opt("ReleasePerformance.xctestplan", (o.get("mainThreadCheckerDetectionPolicy") or {}).get("enabled") is False, "ReleasePerformance must disable Main Thread Checker")
    _require_plan_opt("ReleasePerformance.xctestplan", (o.get("threadPerformanceCheckerRuntimeIssueDetection") or {}).get("enabled") is False, "ReleasePerformance must disable Thread Performance Checker")
    _require_plan_opt("ReleasePerformance.xctestplan", (o.get("runtimeIssueDetection") or {}).get("enabled") is False, "ReleasePerformance must disable Runtime Issue Detection")
    _require_plan_opt("ReleasePerformance.xctestplan", o.get("mallocScribbleEnabled") is False and o.get("mallocGuardEdgesEnabled") is False and o.get("nsZombieEnabled") is False, "ReleasePerformance must disable malloc diagnostics and NSZombies")

if "DiagnosticDeep.xctestplan" in loaded_plans:
    o = loaded_plans["DiagnosticDeep.xctestplan"]["defaultOptions"]
    _require_plan_opt("DiagnosticDeep.xctestplan", o.get("mallocScribbleEnabled") is True, "DiagnosticDeep must enable mallocScribbleEnabled=true")
    _require_plan_opt("DiagnosticDeep.xctestplan", o.get("mallocGuardEdgesEnabled") is True, "DiagnosticDeep must enable mallocGuardEdgesEnabled=true")
    _require_plan_opt("DiagnosticDeep.xctestplan", o.get("nsZombieEnabled") is True, "DiagnosticDeep must enable nsZombieEnabled=true")
    _require_plan_opt("DiagnosticDeep.xctestplan", (o.get("mallocStackLoggingOptions") or {}).get("loggingType") == "liveAllocations", "DiagnosticDeep must configure liveAllocations malloc stack logging")

# Verify every plan referenced in the JSON registry exists on disk
if registry and isinstance(registry.get("rules"), list):
    for rule in registry["rules"]:
        tp = rule.get("xcode_test_plan")
        if tp:
            full_tp = os.path.join(repo_root, tp)
            if not os.path.isfile(full_tp):
                plans_ok = False
                errors.append(f"[registry_testplan_ref] Rule {rule.get('id')} references missing Test Plan '{tp}'")

record_check("xcode_test_plans", plans_ok, f"Validated {len(loaded_plans)}/{len(expected_plans)} Xcode Test Plans")

# ----------------------------------------------------------------------------
# 3. Declarative XcodeGen ios/project.yml & Release.xcconfig Validation
# ----------------------------------------------------------------------------
project_yml_path = os.path.join(repo_root, "ios", "project.yml")
project_yml, py_err = load_yaml_via_ruby(project_yml_path)
proj_ok = True
if py_err:
    proj_ok = False
    errors.append(f"[project_yml] {py_err}")
else:
    base_settings = ((project_yml.get("settings") or {}).get("base")) or {}
    if str(base_settings.get("SWIFT_VERSION")) != "6.0":
        proj_ok = False
        errors.append(f"[project_yml_compiler] SWIFT_VERSION must be '6.0', got '{base_settings.get('SWIFT_VERSION')}'")
    if str(base_settings.get("SWIFT_STRICT_CONCURRENCY")) != "complete":
        proj_ok = False
        errors.append(f"[project_yml_compiler] SWIFT_STRICT_CONCURRENCY must be 'complete', got '{base_settings.get('SWIFT_STRICT_CONCURRENCY')}'")
    if not is_truthy_xcode_yes(base_settings.get("SWIFT_TREAT_WARNINGS_AS_ERRORS")):
        proj_ok = False
        errors.append(f"[project_yml_compiler] SWIFT_TREAT_WARNINGS_AS_ERRORS must be YES, got '{base_settings.get('SWIFT_TREAT_WARNINGS_AS_ERRORS')}'")
    if not is_truthy_xcode_yes(base_settings.get("ENABLE_USER_SCRIPT_SANDBOXING")):
        proj_ok = False
        errors.append("[project_yml_compiler] ENABLE_USER_SCRIPT_SANDBOXING must be YES")

    dep_target = ((project_yml.get("options") or {}).get("deploymentTarget") or {}).get("iOS")
    if str(dep_target) != "18.0":
        proj_ok = False
        errors.append(f"[project_yml_platform] options.deploymentTarget.iOS must be '18.0', got '{dep_target}'")

    share_settings = ((((project_yml.get("targets") or {}).get("ShareExtension") or {}).get("settings") or {}).get("base")) or {}
    if not is_truthy_xcode_yes(share_settings.get("APPLICATION_EXTENSION_API_ONLY")):
        proj_ok = False
        errors.append("[project_yml_extension] ShareExtension must enforce APPLICATION_EXTENSION_API_ONLY = YES")

    schemes = project_yml.get("schemes") or {}
    app_test = ((schemes.get("ReaderPodApp") or {}).get("test")) or {}
    scheme_plans = app_test.get("testPlans") or []
    if not isinstance(scheme_plans, list) or not scheme_plans:
        proj_ok = False
        errors.append("[project_yml_testplans] schemes.ReaderPodApp.test.testPlans must be declared")
    else:
        default_plans = [p for p in scheme_plans if isinstance(p, dict) and p.get("defaultPlan") is True]
        if len(default_plans) != 1 or default_plans[0].get("path") != "TestPlans/FastCore.xctestplan":
            proj_ok = False
            errors.append("[project_yml_testplans] schemes.ReaderPodApp.test.testPlans must declare exactly one defaultPlan: TestPlans/FastCore.xctestplan")
        declared_paths = {p.get("path") for p in scheme_plans if isinstance(p, dict)}
        expected_rel = {f"TestPlans/{n}" for n in expected_plans}
        missing_in_scheme = sorted(expected_rel - declared_paths)
        if missing_in_scheme:
            proj_ok = False
            errors.append(f"[project_yml_testplans] Missing testPlans in ReaderPodApp scheme: {', '.join(missing_in_scheme)}")
        for rel_p in sorted(declared_paths):
            if not rel_p or not os.path.isfile(os.path.join(repo_root, "ios", rel_p)):
                proj_ok = False
                errors.append(f"[project_yml_testplans] Declared testPlan path does not exist under ios/: '{rel_p}'")

    perf_scheme = schemes.get("ReaderPodReleasePerformance") or {}
    if (perf_scheme.get("test") or {}).get("config") != "Release":
        proj_ok = False
        errors.append("[project_yml_perf_scheme] ReaderPodReleasePerformance.test.config must be 'Release'")

# Release.xcconfig strict check
release_cfg_path = os.path.join(repo_root, "ios", "Config", "Release.xcconfig")
if not os.path.isfile(release_cfg_path):
    proj_ok = False
    errors.append("[release_xcconfig] Missing ios/Config/Release.xcconfig")
else:
    rcfg = open(release_cfg_path, encoding="utf-8").read()
    if re.search(r"pk_test_|preview\.workers\.dev|orvilo-preview", rcfg, re.I):
        proj_ok = False
        errors.append("[release_xcconfig] Release.xcconfig contains forbidden dev/preview credentials or hosts")
    if not re.search(r"^ENABLE_NS_ASSERTIONS\s*=\s*NO$", rcfg, re.M):
        proj_ok = False
        errors.append("[release_xcconfig] Release.xcconfig must set ENABLE_NS_ASSERTIONS = NO")

record_check("project_yml_and_release_config", proj_ok, "XcodeGen Swift 6 settings, Test Plans, and Release.xcconfig verified")

# ----------------------------------------------------------------------------
# 4. Isolated Negative Diagnostic Fixtures (Test Targets ONLY — ZERO Prod Leak)
# ----------------------------------------------------------------------------
fixtures_ok = True
core_fixture = os.path.join(
    repo_root, "ios", "Packages", "ReaderPodCore", "Tests", "ReaderPodCoreTests", "AppleDiagnosticsGateFixtureTests.swift"
)
app_fixture = os.path.join(repo_root, "ios", "Tests", "AppleRuntimeAPIDiagnosticFixtureTests.swift")

for fpath, required_tokens in (
    (core_fixture, ("READERPOD_DIAGNOSTIC_NEGATIVE_PROBE", "tsan_race", "asan_oob")),
    (app_fixture, ("READERPOD_DIAGNOSTIC_NEGATIVE_PROBE", "main_thread_ui", "XCTSkipUnless")),
):
    if not os.path.isfile(fpath):
        fixtures_ok = False
        errors.append(f"[diagnostic_fixture_missing] Missing isolated test fixture: {os.path.relpath(fpath, repo_root)}")
    else:
        ftxt = open(fpath, encoding="utf-8").read()
        for tok in required_tokens:
            if tok not in ftxt:
                fixtures_ok = False
                errors.append(f"[diagnostic_fixture_token] {os.path.relpath(fpath, repo_root)} missing required token '{tok}'")

# Ensure zero leak of READERPOD_DIAGNOSTIC_NEGATIVE_PROBE into production source dirs
for prod_dir in (
    os.path.join(repo_root, "ios", "Apps"),
    os.path.join(repo_root, "ios", "Packages", "ReaderPodCore", "Sources"),
):
    if os.path.isdir(prod_dir):
        for root, _, files in os.walk(prod_dir):
            for fname in files:
                if fname.endswith((".swift", ".m", ".mm", ".c", ".cpp", ".h", ".metal")):
                    p = os.path.join(root, fname)
                    if "READERPOD_DIAGNOSTIC_NEGATIVE_PROBE" in open(p, encoding="utf-8", errors="ignore").read():
                        fixtures_ok = False
                        errors.append(f"[diagnostic_fixture_prod_leak] Production file references negative probe env var: {os.path.relpath(p, repo_root)}")

record_check("isolated_negative_fixtures", fixtures_ok, "Isolated TSan/ASan/MTC test fixtures present with zero production leakage")

# ----------------------------------------------------------------------------
# 5. CI Workflow Wiring Checks
# ----------------------------------------------------------------------------
ci_ok = True
ios_ci_path = os.path.join(repo_root, ".github", "workflows", "ios-ci.yml")
nightly_ci_path = os.path.join(repo_root, ".github", "workflows", "ios-diagnostics-nightly.yml")

ios_ci_doc, ios_ci_err = load_yaml_via_ruby(ios_ci_path)
if ios_ci_err:
    ci_ok = False
    errors.append(f"[ci_wiring] {ios_ci_err}")
else:
    raw_ios_ci = open(ios_ci_path, encoding="utf-8").read()
    if "verify-apple-gates.sh --validate-only" not in raw_ios_ci:
        ci_ok = False
        errors.append("[ci_wiring] .github/workflows/ios-ci.yml must run scripts/verify-apple-gates.sh --validate-only")
    if "swift test --sanitize=thread" not in raw_ios_ci:
        ci_ok = False
        errors.append("[ci_wiring] .github/workflows/ios-ci.yml must run swift test --sanitize=thread")
    ios_jobs = ios_ci_doc.get("jobs") or {}
    unit_job = ios_jobs.get("ios-app-unit-tests") or {}
    ui_job = ios_jobs.get("ios-ui-tests") or {}
    unit_run_joined = "\n".join(str((st or {}).get("run", "")) for st in (unit_job.get("steps") or []))
    ui_run_joined = "\n".join(str((st or {}).get("run", "")) for st in (ui_job.get("steps") or []))
    if not unit_job:
        ci_ok = False
        errors.append("[ci_wiring] .github/workflows/ios-ci.yml missing dedicated fast-fail job 'ios-app-unit-tests'")
    if "-testPlan RuntimeAPI" not in unit_run_joined or "-only-testing:ReaderPodAppTests" not in unit_run_joined:
        ci_ok = False
        errors.append("[ci_wiring] ios-app-unit-tests must execute -only-testing:ReaderPodAppTests under -testPlan RuntimeAPI with zero retries")
    if "--require-clean-runtime-log" not in unit_run_joined:
        ci_ok = False
        errors.append("[ci_wiring] ios-app-unit-tests must audit ReaderPodAppTests runtime log with --require-clean-runtime-log")
    if "-testPlan RuntimeAPI" not in ui_run_joined or "-only-testing:ReaderPodUITests" not in ui_run_joined:
        ci_ok = False
        errors.append("[ci_wiring] ios-ui-tests must execute -only-testing:ReaderPodUITests under -testPlan RuntimeAPI")
    if "--require-clean-runtime-log" not in ui_run_joined:
        ci_ok = False
        errors.append("[ci_wiring] ios-ui-tests must audit ReaderPodUITests runtime log with --require-clean-runtime-log so MTC/TPC/sanitizer faults can never be masked across retries")
    # Ensure ReaderPodAppTests step NEVER uses -retry-tests-on-failure in any job
    for jid, jcfg in ios_jobs.items():
        if not isinstance(jcfg, dict):
            continue
        for st in (jcfg.get("steps") or []):
            run_cmd = str((st or {}).get("run", ""))
            if "-only-testing:ReaderPodAppTests" in run_cmd and "-retry-tests-on-failure" in run_cmd:
                ci_ok = False
                errors.append(f"[ci_wiring] Job '{jid}' ReaderPodAppTests RuntimeAPI step must NEVER enable -retry-tests-on-failure")
    gate_job = ios_jobs.get("ios-ci-gate") or {}
    gate_name = gate_job.get("name")
    if gate_name != "iOS Core & Build Gate":
        ci_ok = False
        errors.append(f"[ci_wiring] Required check job name mutated: expected 'iOS Core & Build Gate', got '{gate_name}'")
    gate_needs = gate_job.get("needs") or []
    if isinstance(gate_needs, str):
        gate_needs = [gate_needs]
    if "ios-app-unit-tests" not in gate_needs:
        ci_ok = False
        errors.append("[ci_wiring] ios-ci-gate ('iOS Core & Build Gate') must depend on 'ios-app-unit-tests' so fast-fail RuntimeAPI unit/snapshot tests gate merge")
    if "needs.ios-app-unit-tests.result" not in raw_ios_ci:
        ci_ok = False
        errors.append("[ci_wiring] ios-ci-gate must enforce needs.ios-app-unit-tests.result == 'success'")
    if "ios-ui-tests" not in gate_needs:
        ci_ok = False
        errors.append("[ci_wiring] ios-ci-gate ('iOS Core & Build Gate') must depend on 'ios-ui-tests' so RuntimeAPI UI tests gate merge")
    if "needs.ios-ui-tests.result" not in raw_ios_ci:
        ci_ok = False
        errors.append("[ci_wiring] ios-ci-gate must enforce needs.ios-ui-tests.result == 'success'")
    if raw_ios_ci.count("--require-clean-runtime-log") < 2:
        ci_ok = False
        errors.append("[ci_wiring] ios-ci.yml must audit BOTH ReaderPodAppTests and ReaderPodUITests logs with --require-clean-runtime-log so MTC/TPC/sanitizer faults can never be masked across retries")

nightly_doc, nightly_err = load_yaml_via_ruby(nightly_ci_path)
if nightly_err:
    ci_ok = False
    errors.append(f"[ci_nightly] {nightly_err}")
else:
    raw_nightly = open(nightly_ci_path, encoding="utf-8").read()
    for token in ("RuntimeAPI", "ASan", "TSan", "UBSan", "actions/upload-artifact@v7", "verify-apple-gates.sh", "fromJson("):
        if token not in raw_nightly:
            ci_ok = False
            errors.append(f"[ci_nightly] ios-diagnostics-nightly.yml missing required token '{token}'")

# Permanent anti-regression guard: GitHub Actions evaluates job-level `if:` BEFORE matrix expansion,
# so referencing `matrix.*` inside `jobs.<id>.if` invalidates the workflow at runtime.
for wf_name, wf_doc in (("ios-ci.yml", ios_ci_doc), ("ios-diagnostics-nightly.yml", nightly_doc)):
    if isinstance(wf_doc, dict):
        for job_id, job_cfg in (wf_doc.get("jobs") or {}).items():
            if isinstance(job_cfg, dict) and re.search(r"\bmatrix\.", str(job_cfg.get("if", ""))):
                ci_ok = False
                errors.append(
                    f"[ci_invalid_job_matrix_if] {wf_name} job '{job_id}' references matrix.* inside job-level `if:` (evaluated before matrix expansion)"
                )

record_check("ci_workflow_wiring", ci_ok, "ios-ci.yml and ios-diagnostics-nightly.yml verified")

# ----------------------------------------------------------------------------
# 6. CI-Mode Fail-Closed Tool, .xcresult & Runtime Diagnostic Log Enforcement
# ----------------------------------------------------------------------------
ui_retries = set()
if ci_mode:
    tools_ok = True
    for tool in required_tools:
        if shutil.which(tool) is None:
            tools_ok = False
            errors.append(f"[ci_missing_tool] Required tool '{tool}' is not available on PATH (fail-closed)")
    record_check("ci_required_tools", tools_ok, f"Checked {len(required_tools)} required tool(s)")

    xc_ok = True
    for xc_rel in required_xcresults:
        xc_full = xc_rel if os.path.isabs(xc_rel) else os.path.join(repo_root, xc_rel)
        if not os.path.isdir(xc_full):
            xc_ok = False
            errors.append(f"[ci_missing_xcresult] Required .xcresult bundle not found: '{xc_rel}' (fail-closed)")
        else:
            # Valid Apple .xcresult bundle contains Info.plist or database.sqlite3/Data
            entries = set(os.listdir(xc_full))
            if not (entries & {"Info.plist", "database.sqlite3", "Data"}):
                xc_ok = False
                errors.append(f"[ci_invalid_xcresult] Directory '{xc_rel}' does not appear to be a valid .xcresult bundle (entries={sorted(entries)})")
    record_check("ci_required_xcresults", xc_ok, f"Checked {len(required_xcresults)} .xcresult bundle(s)")

    runtime_log_ok = True
    runtime_fault_patterns = [
        ("MAIN_THREAD_CHECKER", re.compile(r"Main Thread Checker:|must be used from main thread only|libMainThreadChecker\.dylib.*(?:error|warning|violation|abort)", re.I)),
        ("THREAD_PERFORMANCE_CHECKER", re.compile(r"Thread Performance Checker:|Thread running at QOS_CLASS_.*waiting on a lower QoS thread|This method should not be called on the main thread as it may lead to UI unresponsiveness", re.I)),
        ("ADDRESS_SANITIZER", re.compile(r"ERROR:\s*AddressSanitizer:|heap-buffer-overflow|stack-use-after-return|use-after-free", re.I)),
        ("THREAD_SANITIZER", re.compile(r"WARNING:\s*ThreadSanitizer:|SUMMARY:\s*ThreadSanitizer:\s*data race", re.I)),
        ("UNDEFINED_BEHAVIOR_SANITIZER", re.compile(r"runtime error:.*undefined behavior|UndefinedBehaviorSanitizer", re.I)),
        ("ZOMBIE_OR_MEMORY_CRASH", re.compile(r"message sent to deallocated instance|EXC_BAD_ACCESS|SIGABRT", re.I)),
    ]
    # Only use XCTest result lines. Never publish arbitrary log text in warnings or Markdown.
    ui_result = re.compile(
        r"Test Case '-\[ReaderPodUITests\.([A-Za-z_]\w*) (test\w*)\]' (failed|passed) \(\d+(?:\.\d+)? seconds?\)\.",
        re.ASCII,
    )
    for log_rel in required_runtime_logs:
        log_full = log_rel if os.path.isabs(log_rel) else os.path.join(repo_root, log_rel)
        if not os.path.isfile(log_full):
            runtime_log_ok = False
            errors.append(f"[ci_missing_runtime_log] Required runtime diagnostic log not found: '{log_rel}' (fail-closed)")
            continue
        # A pass in a different run or shard cannot resolve a failure in this one.
        failed, recovered = set(), set()
        log_text = open(log_full, encoding="utf-8", errors="replace").read()
        for lno, line in enumerate(log_text.splitlines(), 1):
            result = ui_result.fullmatch(line)
            if result:
                suite, method, outcome = result.groups()
                case = f"{suite}/{method}"
                if outcome == "failed":
                    failed.add(case)
                    recovered.discard(case)
                elif case in failed:
                    failed.remove(case)
                    recovered.add(case)
            for fault_kind, rx in runtime_fault_patterns:
                if rx.search(line):
                    runtime_log_ok = False
                    errors.append(f"[ci_runtime_fault:{fault_kind}] {log_rel}:{lno}: {line.strip()[:200]}")
                    break
        ui_retries.update(recovered)
        for case in sorted(failed):
            runtime_log_ok = False
            errors.append(f"[ci_ui_failure] {log_rel}: {case} failed without a subsequent pass")
    record_check("ci_clean_runtime_logs", runtime_log_ok, f"Audited {len(required_runtime_logs)} runtime diagnostic log(s)")
    if ui_retries:
        for case in sorted(ui_retries):
            print(f"::warning::{case} passed only on retry. Inspect the first attempt in the UI test artifact.")
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a", encoding="utf-8") as output:
                print("### UI tests that passed only on retry\n", file=output)
                for case in sorted(ui_retries):
                    print(f"- `{case}`", file=output)
                print("\nInspect the first attempt in the UI test artifact.", file=output)

# Optional JSON report
# Simulator jobs verify the build's archive revision without a .git directory.
git_sha = os.environ.get("GITHUB_SHA", "unknown")
try:
    sha_proc = subprocess.run(["git", "-C", repo_root, "rev-parse", "--short", "HEAD"], capture_output=True, text=True)
    if sha_proc.returncode == 0:
        git_sha = sha_proc.stdout.strip()
except Exception:
    pass

report_obj = {
    "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "commit_sha": git_sha,
    "host_os": platform.system(),
    "host_arch": platform.machine(),
    "ci_mode": ci_mode,
    "status": "PASS" if not errors else "FAIL",
    "ui_tests_passed_on_retry": sorted(ui_retries),
    "checks": checks,
    "errors": errors,
}

if report_path:
    os.makedirs(os.path.dirname(os.path.abspath(report_path)), exist_ok=True)
    with open(report_path, "w", encoding="utf-8") as fh:
        json.dump(report_obj, fh, indent=2)
        fh.write("\n")

if errors:
    print(f"FAIL: Apple Diagnostics Gate detected {len(errors)} violation(s):", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print(
    f"PASS: Apple Diagnostics Gate verified ({len(checks)} checks, 0 violations, host={platform.system()}/{platform.machine()}, sha={git_sha})."
)
PYEOF
}

run_self_test() {
  echo "=== [Self-Test 0/14] Live repository baseline MUST PASS ==="
  run_validation "$REPO_ROOT" "" "0"

  local sandbox
  sandbox="$(mktemp -d)"
  trap 'rm -rf "$sandbox"' RETURN

  copy_sandbox() {
    local dst="$1"
    mkdir -p "$dst/docs/governance" "$dst/ios/TestPlans" "$dst/ios/Config" \
      "$dst/ios/Tests" "$dst/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests" \
      "$dst/.github/workflows"
    cp "$REPO_ROOT/docs/governance/apple-diagnostics-gate-registry.json" "$dst/docs/governance/"
    cp "$REPO_ROOT/docs/governance/apple-diagnostics-matrix.md" "$dst/docs/governance/"
    cp "$REPO_ROOT/ios/TestPlans/"*.xctestplan "$dst/ios/TestPlans/"
    cp "$REPO_ROOT/ios/project.yml" "$dst/ios/"
    cp "$REPO_ROOT/ios/Config/Release.xcconfig" "$dst/ios/Config/"
    cp "$REPO_ROOT/ios/Tests/AppleRuntimeAPIDiagnosticFixtureTests.swift" "$dst/ios/Tests/"
    cp "$REPO_ROOT/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/AppleDiagnosticsGateFixtureTests.swift" \
      "$dst/ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/"
    cp "$REPO_ROOT/.github/workflows/ios-ci.yml" "$dst/.github/workflows/"
    cp "$REPO_ROOT/.github/workflows/ios-diagnostics-nightly.yml" "$dst/.github/workflows/"
  }

  expect_fail() {
    local label="$1"
    local dir="$2"
    shift 2
    if run_validation "$dir" "" "$@" >/dev/null 2>&1; then
      echo "FAIL: Self-test '$label' unexpectedly PASSED (exit 0); gate failed to catch violation!" >&2
      exit 1
    fi
    echo "PASS: Self-test '$label' failed closed (non-zero exit)."
  }

  # 1. Malformed registry JSON
  local s1="$sandbox/case1"
  copy_sandbox "$s1"
  printf '{ broken json' > "$s1/docs/governance/apple-diagnostics-gate-registry.json"
  expect_fail "1/14 malformed registry JSON" "$s1" "0"

  # 2. Missing Test Plan referenced by registry & project.yml
  local s2="$sandbox/case2"
  copy_sandbox "$s2"
  rm -f "$s2/ios/TestPlans/TSan.xctestplan"
  expect_fail "2/14 missing TSan.xctestplan" "$s2" "0"

  # 3. Downgraded Main Thread Checker severity in RuntimeAPI.xctestplan
  local s3="$sandbox/case3"
  copy_sandbox "$s3"
  python3 - "$s3/ios/TestPlans/RuntimeAPI.xctestplan" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["defaultOptions"]["mainThreadCheckerDetectionPolicy"] = {"severity": "warning"}
json.dump(d, open(p, "w"), indent=2)
PY
  expect_fail "3/14 disabled/warning MTC in RuntimeAPI.xctestplan" "$s3" "0"

  # 4. Retry masking enabled in RuntimeAPI.xctestplan
  local s4="$sandbox/case4"
  copy_sandbox "$s4"
  python3 - "$s4/ios/TestPlans/RuntimeAPI.xctestplan" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["defaultOptions"]["testRepetitionMode"] = "retryOnFailure"
json.dump(d, open(p, "w"), indent=2)
PY
  expect_fail "4/14 retryOnFailure masking in RuntimeAPI.xctestplan" "$s4" "0"

  # 5. ASan + TSan enabled simultaneously
  local s5="$sandbox/case5"
  copy_sandbox "$s5"
  python3 - "$s5/ios/TestPlans/ASan.xctestplan" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["defaultOptions"]["threadSanitizerEnabled"] = True
json.dump(d, open(p, "w"), indent=2)
PY
  expect_fail "5/14 simultaneous ASan+TSan mutex violation" "$s5" "0"

  # 6. Sanitizer enabled inside ReleasePerformance.xctestplan
  local s6="$sandbox/case6"
  copy_sandbox "$s6"
  python3 - "$s6/ios/TestPlans/ReleasePerformance.xctestplan" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["defaultOptions"]["addressSanitizer"] = {"enabled": True}
json.dump(d, open(p, "w"), indent=2)
PY
  expect_fail "6/14 sanitizer enabled in ReleasePerformance.xctestplan" "$s6" "0"

  # 7. Expired exception + wildcard suppression in registry
  local s7="$sandbox/case7"
  copy_sandbox "$s7"
  python3 - "$s7/docs/governance/apple-diagnostics-gate-registry.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["rules"][0]["exception_policy"]["active_exceptions"] = [{
    "owner": "dev",
    "reason": "temp",
    "approved_by": "lead",
    "scope": "ios/*",
    "expires_on": "2020-01-01"
}]
json.dump(d, open(p, "w"), indent=2)
PY
  expect_fail "7/14 expired exception & wildcard scope in registry" "$s7" "0"

  # 8. Weakened SWIFT_STRICT_CONCURRENCY in ios/project.yml
  local s8="$sandbox/case8"
  copy_sandbox "$s8"
  python3 - "$s8/ios/project.yml" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read().replace("SWIFT_STRICT_CONCURRENCY: complete", "SWIFT_STRICT_CONCURRENCY: minimal")
open(p, "w", encoding="utf-8").write(txt)
PY
  expect_fail "8/14 weakened SWIFT_STRICT_CONCURRENCY in ios/project.yml" "$s8" "0"

  # 9. Missing .xcresult bundle in --ci-mode
  local s9="$sandbox/case9"
  copy_sandbox "$s9"
  expect_fail "9/14 missing .xcresult artifact in --ci-mode" "$s9" "1" --xcresult "build/DoesNotExist.xcresult"

  # 10. Missing required tool in --ci-mode
  local s10="$sandbox/case10"
  copy_sandbox "$s10"
  expect_fail "10/14 missing required tool in --ci-mode" "$s10" "1" --tool "nonexistent_apple_xcodebuild_tool_xyz"

  # 11. Invalid matrix.* reference inside job-level if: in ios-diagnostics-nightly.yml
  local s11="$sandbox/case11"
  copy_sandbox "$s11"
  python3 - "$s11/.github/workflows/ios-diagnostics-nightly.yml" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read().replace(
    "if: needs.validate-apple-gate-registry.outputs.run_simulator == 'true'",
    "if: matrix.plan == 'RuntimeAPI'",
)
open(p, "w", encoding="utf-8").write(txt)
PY
  expect_fail "11/14 invalid matrix.* inside job-level if: in ios-diagnostics-nightly.yml" "$s11" "0"

  # 12. Missing MTC_CRASH_ON_REPORT=1 in RuntimeAPI.xctestplan
  local s12="$sandbox/case12"
  copy_sandbox "$s12"
  python3 - "$s12/ios/TestPlans/RuntimeAPI.xctestplan" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["defaultOptions"]["environmentVariableEntries"] = []
json.dump(d, open(p, "w"), indent=2)
PY
  expect_fail "12/14 missing MTC_CRASH_ON_REPORT=1 in RuntimeAPI.xctestplan" "$s12" "0"

  # 13. Dropped ios-ui-tests / ios-app-unit-tests from ios-ci-gate.needs or enabled retries on ReaderPodAppTests
  local s13="$sandbox/case13"
  copy_sandbox "$s13"
  python3 - "$s13/.github/workflows/ios-ci.yml" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
updated = txt.replace(
    "needs: [changes, architecture-guard, swift-package-tests, ios-app-build, ios-app-unit-tests, ios-ui-tests]",
    "needs: [changes, architecture-guard, swift-package-tests, ios-app-build, ios-app-unit-tests]",
)
assert updated != txt, "Expected ios-ci-gate needs line to match for self-test mutation"
open(p, "w", encoding="utf-8").write(updated)
PY
  expect_fail "13a/14 dropped ios-ui-tests from ios-ci-gate.needs" "$s13" "0"

  local s13b="$sandbox/case13b"
  copy_sandbox "$s13b"
  python3 - "$s13b/.github/workflows/ios-ci.yml" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
updated = txt.replace(
    "needs: [changes, architecture-guard, swift-package-tests, ios-app-build, ios-app-unit-tests, ios-ui-tests]",
    "needs: [changes, architecture-guard, swift-package-tests, ios-app-build, ios-ui-tests]",
)
assert updated != txt, "Expected ios-ci-gate needs line to match for self-test mutation"
open(p, "w", encoding="utf-8").write(updated)
PY
  expect_fail "13b/14 dropped ios-app-unit-tests from ios-ci-gate.needs" "$s13b" "0"

  local s13c="$sandbox/case13c"
  copy_sandbox "$s13c"
  python3 - "$s13c/.github/workflows/ios-ci.yml" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
updated = txt.replace(
    "-only-testing:ReaderPodAppTests \\",
    "-only-testing:ReaderPodAppTests \\\n            -retry-tests-on-failure \\",
)
assert updated != txt, "Expected ReaderPodAppTests invocation to match for self-test mutation"
open(p, "w", encoding="utf-8").write(updated)
PY
  expect_fail "13c/14 enabled -retry-tests-on-failure on ReaderPodAppTests" "$s13c" "0"

  # 14. Clean DYLD_INSERT_LIBRARIES=.../libMainThreadChecker.dylib passes, while Main Thread Checker violation fails closed
  local s14="$sandbox/case14"
  copy_sandbox "$s14"
  mkdir -p "$s14/build"
  printf 'DYLD_INSERT_LIBRARIES=/Applications/Xcode.app/Contents/Developer/usr/lib/libMainThreadChecker.dylib\nTest Suite All tests passed.\n' > "$s14/build/clean-runtime.log"
  if ! run_validation "$s14" "" "1" --runtime-log "build/clean-runtime.log" >/dev/null 2>&1; then
    echo "FAIL: Self-test '14a/14 clean DYLD_INSERT_LIBRARIES runtime log' unexpectedly failed!" >&2
    exit 1
  fi
  echo "PASS: Self-test '14a/14 clean DYLD_INSERT_LIBRARIES runtime log' passed cleanly (no false positive)."
  printf 'Main Thread Checker: UI API called on a background thread: -[UIView setNeedsLayout]\n' > "$s14/build/runtime.log"
  expect_fail "14/14 runtime log containing Main Thread Checker violation fails closed" "$s14" "1" --runtime-log "build/runtime.log"

  echo "PASS: All 14 fail-closed negative self-tests exited non-zero and live repository passed."
}

if [[ "$SELF_TEST" -eq 1 ]]; then
  run_self_test
  exit 0
fi

EXTRA_ARGS=()
for t in "${REQUIRED_TOOLS[@]}"; do
  EXTRA_ARGS+=(--tool "$t")
done
for x in "${REQUIRED_XCRESULTS[@]}"; do
  EXTRA_ARGS+=(--xcresult "$x")
done
for l in "${REQUIRED_RUNTIME_LOGS[@]}"; do
  EXTRA_ARGS+=(--runtime-log "$l")
done

run_validation "$REPO_ROOT" "$JSON_REPORT" "$CI_MODE" "${EXTRA_ARGS[@]}"
