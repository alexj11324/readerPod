#!/usr/bin/env bash
set -euo pipefail

# ReaderPod Gate C — Supply Chain, Lockfile, License & Release Constraints Guard
# Runs locally and in GitHub Actions CI (.github/workflows/security-ci.yml).
# Supports READERPOD_GUARD_ROOT override for isolated positive/negative fixture testing.

ROOT_DIR="${READERPOD_GUARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT_DIR" <<'PYEOF'
import datetime
import importlib.metadata
import json
import os
import plistlib
import re
import sys
import tomllib

root_dir = sys.argv[1]
is_real_repo = "READERPOD_GUARD_ROOT" not in os.environ
violations = 0


def fail(rule: str, rel_path: str, msg: str) -> None:
    global violations
    violations += 1
    print(f"::error file={rel_path}::[{rule}] {msg}")


def rel(path: str) -> str:
    return os.path.relpath(path, root_dir).replace("\\", "/")


def is_prohibited_spdx_copyleft(license_val, allow_lgpl: bool = False) -> tuple[bool, str]:
    """Return (is_prohibited, normalized_label) for an SPDX expression or license string.
    Handles SPDX OR expressions (permissive alternative satisfies compliance) while
    failing closed on GPL / AGPL / SSPL (always) and LGPL (unless explicitly allowed).
    """
    if isinstance(license_val, list):
        parts = [str(x).strip() for x in license_val if str(x).strip()]
        raw = " AND ".join(parts)
    elif isinstance(license_val, dict):
        raw = str(license_val.get("type") or license_val.get("name") or "").strip()
    else:
        raw = str(license_val or "").strip()

    if not raw:
        return (False, "")

    def token_bad(expr: str) -> bool:
        strong_re = re.compile(
            r"\b(?:A?GPL(?:-[0-9.]+)?(?:-(?:only|or-later))?|GPLv[23]|AGPLv[23]|SSPL(?:-[0-9.]+)?)\b|"
            r"GNU\s+(?:Affero\s+)?General\s+Public\s+License",
            re.I,
        )
        lgpl_re = re.compile(
            r"\b(?:LGPL(?:-[0-9.]+)?(?:-(?:only|or-later))?|LGPLv[23](?:\.[0-9]+)?)\b|"
            r"GNU\s+Lesser\s+General\s+Public\s+License",
            re.I,
        )
        if strong_re.search(expr):
            return True
        if not allow_lgpl and lgpl_re.search(expr):
            return True
        return False

    # Strip outer parens for top-level OR splitting (e.g. "(MIT OR GPL-2.0)" is dual-licensed permissive)
    stripped = raw.strip()
    while stripped.startswith("(") and stripped.endswith(")"):
        depth = 0
        wraps_all = True
        for i, ch in enumerate(stripped):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and i < len(stripped) - 1:
                    wraps_all = False
                    break
        if wraps_all:
            stripped = stripped[1:-1].strip()
        else:
            break

    if re.search(r"\s+OR\s+", stripped):
        alternatives = re.split(r"\s+OR\s+", stripped)
        # Dual-licensed OR is acceptable if AT LEAST ONE alternative is non-prohibited
        if any(not token_bad(alt) for alt in alternatives):
            return (False, raw)
        return (True, raw)

    return (token_bad(stripped), raw)


def normalize_pep503(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower().strip()


# ---------------------------------------------------------------------------
# 1. Lockfile Presence, Structural Parsing & Parity
# ---------------------------------------------------------------------------
infra_lock_path = os.path.join(root_dir, "infra", "package-lock.json")
infra_pkg_path = os.path.join(root_dir, "infra", "package.json")
backend_lock_path = os.path.join(root_dir, "backend", "uv.lock")
backend_pyproject_path = os.path.join(root_dir, "backend", "pyproject.toml")
spm_resolved_path = os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Package.resolved")
ios_project_yml_path = os.path.join(root_dir, "ios", "project.yml")

infra_lock_data = None
if not os.path.exists(infra_lock_path):
    fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/package-lock.json", "Missing infra/package-lock.json")
else:
    try:
        with open(infra_lock_path, encoding="utf-8") as f:
            infra_lock_data = json.load(f)
        if not isinstance(infra_lock_data, dict) or infra_lock_data.get("lockfileVersion", 0) < 2:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/package-lock.json", "lockfileVersion must be >= 2")
        if not isinstance(infra_lock_data.get("packages"), dict) or not infra_lock_data["packages"]:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/package-lock.json", "packages map is missing or empty")
    except Exception as exc:
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/package-lock.json", f"Invalid JSON: {exc}")

if infra_lock_data and os.path.exists(infra_pkg_path):
    try:
        with open(infra_pkg_path, encoding="utf-8") as f:
            infra_pkg_data = json.load(f)
        lock_pkgs = infra_lock_data.get("packages", {})
        for dep_name in sorted((infra_pkg_data.get("dependencies") or {}).keys()):
            if f"node_modules/{dep_name}" not in lock_pkgs:
                fail(
                    "SUPPLY_CHAIN_LOCKFILES_VALID",
                    "infra/package-lock.json",
                    f"Production dependency '{dep_name}' from infra/package.json is missing from infra/package-lock.json",
                )
    except Exception as exc:
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/package.json", f"Invalid JSON: {exc}")

backend_pyproject_data = None
backend_lock_data = None
if not os.path.exists(backend_pyproject_path):
    fail("SUPPLY_CHAIN_LOCKFILES_VALID", "backend/pyproject.toml", "Missing backend/pyproject.toml")
else:
    try:
        with open(backend_pyproject_path, "rb") as f:
            backend_pyproject_data = tomllib.load(f)
    except Exception as exc:
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "backend/pyproject.toml", f"Invalid TOML: {exc}")

if not os.path.exists(backend_lock_path):
    fail("SUPPLY_CHAIN_LOCKFILES_VALID", "backend/uv.lock", "Missing backend/uv.lock")
else:
    try:
        with open(backend_lock_path, "rb") as f:
            backend_lock_data = tomllib.load(f)
        if not isinstance(backend_lock_data.get("package"), list) or not backend_lock_data["package"]:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", "backend/uv.lock", "uv.lock must contain non-empty [[package]] entries")
    except Exception as exc:
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "backend/uv.lock", f"Invalid TOML: {exc}")

if backend_pyproject_data and backend_lock_data:
    locked_py_names = {normalize_pep503(p.get("name", "")) for p in backend_lock_data.get("package", []) if isinstance(p, dict)}
    for raw_dep in backend_pyproject_data.get("project", {}).get("dependencies", []):
        m = re.match(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)", str(raw_dep))
        if m:
            norm = normalize_pep503(m.group(1))
            if norm not in locked_py_names:
                fail(
                    "SUPPLY_CHAIN_LOCKFILES_VALID",
                    "backend/uv.lock",
                    f"Production dependency '{m.group(1)}' from backend/pyproject.toml is missing in backend/uv.lock",
                )

spm_resolved_data = None
if not os.path.exists(spm_resolved_path):
    fail("SUPPLY_CHAIN_LOCKFILES_VALID", "ios/Packages/ReaderPodCore/Package.resolved", "Missing ios/Packages/ReaderPodCore/Package.resolved")
else:
    try:
        with open(spm_resolved_path, encoding="utf-8") as f:
            spm_resolved_data = json.load(f)
        if spm_resolved_data.get("version") not in (2, 3):
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", "ios/Packages/ReaderPodCore/Package.resolved", "Package.resolved version must be 2 or 3")
        pins = spm_resolved_data.get("pins")
        if not isinstance(pins, list) or not pins:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", "ios/Packages/ReaderPodCore/Package.resolved", "Package.resolved must contain pinned dependencies")
        else:
            for pin in pins:
                state = pin.get("state") if isinstance(pin, dict) else None
                if not isinstance(pin, dict) or not pin.get("identity") or not pin.get("location") or not isinstance(state, dict) or not state.get("revision"):
                    fail("SUPPLY_CHAIN_LOCKFILES_VALID", "ios/Packages/ReaderPodCore/Package.resolved", f"Malformed SwiftPM pin entry: {pin}")
    except Exception as exc:
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "ios/Packages/ReaderPodCore/Package.resolved", f"Invalid JSON: {exc}")

# ---------------------------------------------------------------------------
# 2. Copyleft (GPL / AGPL / LGPL) License Compliance Scan (Fail-Closed)
# ---------------------------------------------------------------------------
# Zero GPL/AGPL anywhere. Zero LGPL in iOS or Edge Workers.
# Server-side Django container has explicit, dated, unmodified-wheel LGPL-3.0 exceptions only.
APPROVED_SERVER_LGPL_EXCEPTIONS = {
    "psycopg": {
        "license": "LGPL-3.0-only",
        "owner": "@alexj11324",
        "expires_on": "2027-06-30",
        "reason": "Official PostgreSQL driver (ADR-0001/0004), unmodified PyPI wheel dynamically imported server-side only (never linked into iOS binary).",
    },
    "psycopg-binary": {
        "license": "LGPL-3.0-only",
        "owner": "@alexj11324",
        "expires_on": "2027-06-30",
        "reason": "Companion binary wheel for psycopg (ADR-0001/0004), server-side Django container only.",
    },
    "edge-tts": {
        "license": "LGPL-3.0-only AND MIT",
        "owner": "@alexj11324",
        "expires_on": "2027-06-30",
        "reason": "Server-side Edge Neural TTS streaming client (backend/apps/audio/tts_providers.py), unmodified PyPI wheel dynamically imported server-side only.",
    },
}

today_iso = datetime.date.today().isoformat()
for pkg_name, meta in APPROVED_SERVER_LGPL_EXCEPTIONS.items():
    if today_iso > meta["expires_on"]:
        fail(
            "SUPPLY_CHAIN_EXPIRED_LICENSE_EXCEPTION",
            "scripts/supply-chain-and-release-guard.sh",
            f"Approved server LGPL exception for '{pkg_name}' expired on {meta['expires_on']} (owner: {meta['owner']}). Renew ADR review or migrate.",
        )

# 2a. Cloudflare Edge npm production dependencies (zero GPL/AGPL/LGPL permitted)
if infra_lock_data and isinstance(infra_lock_data.get("packages"), dict):
    for pkg_path, meta in sorted(infra_lock_data["packages"].items()):
        if pkg_path == "" or not isinstance(meta, dict):
            continue
        if meta.get("dev") is True:
            continue
        bad, lic_label = is_prohibited_spdx_copyleft(meta.get("license"), allow_lgpl=False)
        if bad:
            fail(
                "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
                "infra/package-lock.json",
                f"Prohibited copyleft production dependency '{pkg_path}' has license '{lic_label}' (GPL/AGPL/LGPL forbidden in Edge Workers).",
            )

# 2a-marketing. The static marketing build has a separately frozen Bun tree.
# Inspect installed package metadata after the pinned frozen install; do not
# infer licenses from the package name or give build tooling a new exemption.
marketing_dir = os.path.join(root_dir, "infra", "marketing")
marketing_lock = os.path.join(marketing_dir, "bun.lock")
if os.path.isdir(marketing_dir):
    if not os.path.isfile(marketing_lock):
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/marketing/bun.lock", "Missing marketing Bun lockfile")
    modules = os.path.join(marketing_dir, "node_modules")
    if not os.path.isdir(modules):
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/marketing/bun.lock", "Run the pinned Bun frozen install before auditing marketing dependency licenses")
    else:
        audited = set()
        for package_dir, dirs, entries in os.walk(modules, followlinks=False):
            # npm/Bun package roots, including nested dependencies and scopes.
            parent = os.path.dirname(package_dir)
            is_package = os.path.basename(parent) == "node_modules" or (
                os.path.basename(parent).startswith("@") and
                os.path.basename(os.path.dirname(parent)) == "node_modules"
            )
            if not is_package or "package.json" not in entries:
                continue
            try:
                with open(os.path.join(package_dir, "package.json"), encoding="utf-8") as f:
                    package = json.load(f)
                identity = (str(package.get("name")), str(package.get("version")), str(package.get("license")))
                if identity in audited:
                    continue
                audited.add(identity)
                bad, lic_label = is_prohibited_spdx_copyleft(package.get("license"), allow_lgpl=False)
                if bad:
                    fail("SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT", "infra/marketing/bun.lock",
                         f"Prohibited marketing dependency '{package.get('name')}' has license '{lic_label}'.")
            except (OSError, ValueError) as exc:
                fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/marketing/bun.lock", f"Could not audit package metadata: {type(exc).__name__}")
        if not audited:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", "infra/marketing/bun.lock", "No installed marketing package metadata found")
        print(f"Marketing installed dependency license audit: {len(audited)} package/version/license records")

# 2a-ext. Optional Web App & Chromium Extension npm production dependencies (zero GPL/AGPL/LGPL permitted)
for opt_rel, opt_label in (
    ("web/package-lock.json", "ReaderPod Web App"),
    ("extensions/readerpod-chromium/package-lock.json", "ReaderPod Chromium Extension"),
):
    opt_lock_path = os.path.join(root_dir, *opt_rel.split("/"))
    if not os.path.exists(opt_lock_path):
        continue
    try:
        with open(opt_lock_path, encoding="utf-8") as f:
            opt_lock_data = json.load(f)
        if not isinstance(opt_lock_data, dict) or opt_lock_data.get("lockfileVersion", 0) < 2:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", opt_rel, "lockfileVersion must be >= 2")
            continue
        opt_pkgs = opt_lock_data.get("packages")
        if not isinstance(opt_pkgs, dict) or not opt_pkgs:
            fail("SUPPLY_CHAIN_LOCKFILES_VALID", opt_rel, "packages map is missing or empty")
            continue
        for pkg_path, meta in sorted(opt_pkgs.items()):
            if pkg_path == "" or not isinstance(meta, dict):
                continue
            if meta.get("dev") is True:
                continue
            bad, lic_label = is_prohibited_spdx_copyleft(meta.get("license"), allow_lgpl=False)
            if bad:
                fail(
                    "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
                    opt_rel,
                    f"Prohibited copyleft production dependency '{pkg_path}' has license '{lic_label}' (GPL/AGPL/LGPL forbidden in {opt_label}).",
                )
    except Exception as exc:
        fail("SUPPLY_CHAIN_LOCKFILES_VALID", opt_rel, f"Invalid JSON: {exc}")

# 2b. Django backend Python dependencies (zero GPL/AGPL; zero unapproved LGPL)
KNOWN_PROHIBITED_PY_STRONG_COPYLEFT = {
    "pymupdf": "AGPL-3.0",
    "fitz": "AGPL-3.0",
    "mysqlclient": "GPL-2.0",
    "unidecode": "GPL-2.0-or-later",
    "pyqt5": "GPL-3.0",
    "pyqt6": "GPL-3.0",
    "scapy": "GPL-2.0",
    "pyclamd": "GPL-3.0",
    "gpg": "LGPL-2.1/GPL-2.0",
    "python-poppler": "GPL-3.0",
    "gnuplot-py": "GPL-2.0",
    "read-frog": "GPL-3.0",
}
KNOWN_PROHIBITED_PY_LGPL = {
    "chardet": "LGPL-2.1",
    "paramiko": "LGPL-2.1",
    "pygobject": "LGPL-2.1",
    "pyside2": "LGPL-3.0",
    "pyside6": "LGPL-3.0",
    "psycopg2": "LGPL-3.0",
    "psycopg2-binary": "LGPL-3.0",
}

backend_dep_names: set[str] = set()
if backend_pyproject_data:
    for raw_dep in backend_pyproject_data.get("project", {}).get("dependencies", []):
        m = re.match(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)", str(raw_dep))
        if m:
            backend_dep_names.add(normalize_pep503(m.group(1)))
if backend_lock_data:
    for p in backend_lock_data.get("package", []):
        if isinstance(p, dict) and p.get("name"):
            norm = normalize_pep503(p["name"])
            backend_dep_names.add(norm)
            if p.get("license"):
                allow_lgpl = norm in APPROVED_SERVER_LGPL_EXCEPTIONS
                bad, lic_label = is_prohibited_spdx_copyleft(p.get("license"), allow_lgpl=allow_lgpl)
                if bad:
                    fail(
                        "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
                        "backend/uv.lock",
                        f"Prohibited copyleft Python dependency '{p['name']}' declares license '{lic_label}'.",
                    )

for norm_name in sorted(backend_dep_names):
    if norm_name in KNOWN_PROHIBITED_PY_STRONG_COPYLEFT:
        fail(
            "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
            "backend/uv.lock",
            f"Prohibited GPL/AGPL Python dependency '{norm_name}' ({KNOWN_PROHIBITED_PY_STRONG_COPYLEFT[norm_name]}) detected.",
        )
    elif norm_name in KNOWN_PROHIBITED_PY_LGPL and norm_name not in APPROVED_SERVER_LGPL_EXCEPTIONS:
        fail(
            "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
            "backend/uv.lock",
            f"Unapproved LGPL Python dependency '{norm_name}' ({KNOWN_PROHIBITED_PY_LGPL[norm_name]}) detected without dated server-side exception.",
        )

# If scanning the live repo in a Python environment where backend packages are installed (e.g. CI),
# also audit installed distribution metadata directly so newly added GPL/AGPL/LGPL packages are caught dynamically.
if is_real_repo and backend_dep_names:
    for dist in importlib.metadata.distributions():
        raw_name = dist.metadata.get("Name") or ""
        norm = normalize_pep503(raw_name)
        if norm not in backend_dep_names or norm == "readerpod-backend":
            continue
        lic_expr = dist.metadata.get("License-Expression") or ""
        lic_plain = dist.metadata.get("License") or ""
        classifiers = [c for c in dist.metadata.get_all("Classifier", []) if "License ::" in c]
        combined_lic = lic_expr or (" AND ".join(classifiers) if classifiers else lic_plain.splitlines()[0] if lic_plain else "")
        allow_lgpl = norm in APPROVED_SERVER_LGPL_EXCEPTIONS
        bad, lic_label = is_prohibited_spdx_copyleft(combined_lic, allow_lgpl=allow_lgpl)
        if bad:
            fail(
                "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
                "backend/uv.lock",
                f"Installed Python package '{raw_name}' has prohibited copyleft license metadata '{lic_label}'.",
            )

# 2c. iOS SwiftPM prohibited copyleft repo guard
PROHIBITED_IOS_REPOS = ("read-frog", "ffmpeg-kit-gpl", "vlc-kit", "mobilevlc")
if spm_resolved_data and isinstance(spm_resolved_data.get("pins"), list):
    for pin in spm_resolved_data["pins"]:
        ident = str(pin.get("identity", "")).lower()
        loc = str(pin.get("location", "")).lower()
        for banned in PROHIBITED_IOS_REPOS:
            if banned in ident or banned in loc:
                fail(
                    "SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT",
                    "ios/Packages/ReaderPodCore/Package.resolved",
                    f"Prohibited copyleft SwiftPM dependency '{ident}' ({loc}) is forbidden in iOS binaries.",
                )

# ---------------------------------------------------------------------------
# 3. iOS Build Config Strict Environment Isolation (Debug / Staging / Release)
# ---------------------------------------------------------------------------
def parse_xcconfig(path: str) -> dict[str, tuple[int, str]]:
    kv = {}
    with open(path, encoding="utf-8") as f:
        for idx, raw_line in enumerate(f, 1):
            stripped = raw_line.strip()
            if not stripped or stripped.startswith("//") or stripped.startswith("#include"):
                continue
            if "=" in stripped:
                k, v = stripped.split("=", 1)
                kv[k.strip()] = (idx, v.strip())
    return kv


config_files = {
    "Debug": os.path.join(root_dir, "ios", "Config", "Debug.xcconfig"),
    "Staging": os.path.join(root_dir, "ios", "Config", "Staging.xcconfig"),
    "Release": os.path.join(root_dir, "ios", "Config", "Release.xcconfig"),
}
dev_xcconfig_path = os.path.join(root_dir, "ios", "Config", "Development.xcconfig")
if os.path.exists(dev_xcconfig_path):
    config_files["Development"] = dev_xcconfig_path
for cfg_name, cfg_path in config_files.items():
    if not os.path.exists(cfg_path):
        fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), f"Missing ios/Config/{cfg_name}.xcconfig")
        continue
    kv = parse_xcconfig(cfg_path)
    raw_non_comments = "\n".join(
        ln for ln in open(cfg_path, encoding="utf-8").readlines() if not ln.strip().startswith("//")
    )

    if cfg_name == "Debug":
        if kv.get("READERPOD_ENVIRONMENT", (0, ""))[1] != "debug":
            fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), "Debug.xcconfig must set READERPOD_ENVIRONMENT = debug")
        if re.search(r"\b(?:pk_live_|sk_live_)", raw_non_comments):
            fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), "Debug.xcconfig must never contain live production keys (pk_live_/sk_live_)")

    elif cfg_name == "Development":
        if kv.get("READERPOD_ENVIRONMENT", (0, ""))[1] != "debug":
            fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), "Development.xcconfig must set READERPOD_ENVIRONMENT = debug")
        for forbidden in ("pk_live_", "sk_live_", "getreaderpod.app", "orvilo-preview"):
            if forbidden in raw_non_comments:
                fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), f"Development.xcconfig must never contain production token '{forbidden}'")

    elif cfg_name == "Staging":
        if kv.get("READERPOD_ENVIRONMENT", (0, ""))[1] != "staging":
            fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), "Staging.xcconfig must set READERPOD_ENVIRONMENT = staging")
        if kv.get("DEBUG_INFORMATION_FORMAT", (0, ""))[1] != "dwarf-with-dsym":
            fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), "Staging.xcconfig must set DEBUG_INFORMATION_FORMAT = dwarf-with-dsym")
        for forbidden in ("pk_test_", "pk_live_", "sk_live_", "preview.workers.dev", "orvilo-preview", "localhost", "127.0.0.1"):
            if forbidden in raw_non_comments:
                fail("SUPPLY_CHAIN_XCCONFIG_ISOLATION", rel(cfg_path), f"Staging.xcconfig contains forbidden token '{forbidden}'")

    elif cfg_name == "Release":
        required_release_settings = {
            "READERPOD_ENVIRONMENT": "production",
            "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
            # Generate dSYMs, but do not install a second product in the app archive.
            "DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT": "NO",
            "ENABLE_NS_ASSERTIONS": "NO",
            "SWIFT_OPTIMIZATION_LEVEL": "-O",
        }
        for key, expected in required_release_settings.items():
            actual = kv.get(key, (0, ""))[1]
            if actual != expected:
                fail(
                    "SUPPLY_CHAIN_XCCONFIG_ISOLATION",
                    rel(cfg_path),
                    f"Release.xcconfig must set {key} = {expected} (found '{actual or '<missing>'}')",
                )
        for forbidden in ("pk_test_", "preview.workers.dev", "orvilo-preview", "localhost", "127.0.0.1"):
            if forbidden in raw_non_comments:
                fail(
                    "SUPPLY_CHAIN_XCCONFIG_ISOLATION",
                    rel(cfg_path),
                    f"Release.xcconfig contains forbidden dev/preview credential or endpoint '{forbidden}'",
                )
        for secret_key in ("CLERK_PUBLISHABLE_KEY", "POSTHOG_PROJECT_TOKEN", "REVENUECAT_PUBLIC_API_KEY"):
            val = kv.get(secret_key, (0, ""))[1]
            if not (val.startswith("$(") and val.endswith(")")):
                fail(
                    "SUPPLY_CHAIN_XCCONFIG_ISOLATION",
                    rel(cfg_path),
                    f"Release.xcconfig {secret_key} must use CI/Xcode Cloud secret substitution $(...) instead of hardcoded literal '{val}'",
                )

# ---------------------------------------------------------------------------
# 4. PrivacyInfo.xcprivacy, Entitlements & Info.plist Integrity
# ---------------------------------------------------------------------------
def load_plist_strict(path: str, rule_id: str):
    if not os.path.exists(path):
        fail(rule_id, rel(path), f"Missing required plist file: {rel(path)}")
        return None
    try:
        with open(path, "rb") as f:
            doc = plistlib.load(f)
        if not isinstance(doc, dict):
            raise ValueError("plist root must be <dict>")
        return doc
    except Exception as exc:
        fail(rule_id, rel(path), f"Invalid XML plist in {rel(path)}: {exc}")
        return None


app_privacy = load_plist_strict(os.path.join(root_dir, "ios", "Apps", "ReaderPodApp", "PrivacyInfo.xcprivacy"), "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS")
ext_privacy = load_plist_strict(os.path.join(root_dir, "ios", "Apps", "ShareExtension", "PrivacyInfo.xcprivacy"), "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS")
for label, doc, p in [
    ("ReaderPodApp", app_privacy, "ios/Apps/ReaderPodApp/PrivacyInfo.xcprivacy"),
    ("ShareExtension", ext_privacy, "ios/Apps/ShareExtension/PrivacyInfo.xcprivacy"),
]:
    if not doc:
        continue
    if not isinstance(doc.get("NSPrivacyTracking"), bool):
        fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", p, f"{label} PrivacyInfo.xcprivacy missing boolean NSPrivacyTracking")
    if not isinstance(doc.get("NSPrivacyCollectedDataTypes"), list):
        fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", p, f"{label} PrivacyInfo.xcprivacy missing array NSPrivacyCollectedDataTypes")
    apis = doc.get("NSPrivacyAccessedAPITypes")
    if not isinstance(apis, list) or not apis:
        fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", p, f"{label} PrivacyInfo.xcprivacy must declare non-empty NSPrivacyAccessedAPITypes")
    else:
        cats = {}
        for item in apis:
            if isinstance(item, dict) and isinstance(item.get("NSPrivacyAccessedAPIType"), str):
                reasons = item.get("NSPrivacyAccessedAPITypeReasons")
                if isinstance(reasons, list) and reasons and all(isinstance(r, str) and r.strip() for r in reasons):
                    cats[item["NSPrivacyAccessedAPIType"]] = reasons
        if "NSPrivacyAccessedAPICategoryUserDefaults" not in cats:
            fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", p, f"{label} PrivacyInfo.xcprivacy must declare NSPrivacyAccessedAPICategoryUserDefaults")

def parse_ios_project_yml(path: str) -> dict:
    configs: list[str] = []
    config_files_map: dict[str, str] = {}
    project_base: dict[str, str] = {}
    project_configs: dict[str, dict[str, str]] = {}
    target_base: dict[str, dict[str, str]] = {}
    target_configs: dict[str, dict[str, dict[str, str]]] = {}

    stack: list[tuple[int, str]] = []
    block_indent: int | None = None
    with open(path, encoding="utf-8") as f:
        for raw_line in f:
            stripped = raw_line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            indent = len(raw_line) - len(raw_line.lstrip(" "))
            if block_indent is not None:
                if indent > block_indent:
                    continue
                block_indent = None
            while stack and stack[-1][0] >= indent:
                stack.pop()
            if stripped.startswith("-"):
                if re.search(r":\s*[|>][+-]?\s*$", stripped):
                    block_indent = indent
                continue
            m = re.match(r"^([A-Za-z0-9_.-]+):(?:\s+(.*))?$", stripped)
            if not m:
                continue
            key, val_raw = m.group(1), (m.group(2) or "").strip()
            if val_raw in ("|", ">", "|-", ">-", "|+", ">+"):
                block_indent = indent
                continue
            if not val_raw:
                stack.append((indent, key))
                continue
            if len(val_raw) >= 2 and val_raw[0] == val_raw[-1] and val_raw[0] in ("'", '"'):
                val = val_raw[1:-1]
            else:
                val = re.sub(r"\s+#.*$", "", val_raw).strip()
            path_keys = [k for _, k in stack] + [key]
            if len(path_keys) == 2 and path_keys[0] == "configs":
                configs.append(key)
            elif len(path_keys) == 2 and path_keys[0] == "configFiles":
                config_files_map[key] = val
            elif len(path_keys) == 3 and path_keys[0] == "settings" and path_keys[1] == "base":
                project_base[key] = val
            elif len(path_keys) == 4 and path_keys[0] == "settings" and path_keys[1] == "configs":
                project_configs.setdefault(path_keys[2], {})[key] = val
            elif len(path_keys) == 5 and path_keys[0] == "targets" and path_keys[2] == "settings" and path_keys[3] == "base":
                target_base.setdefault(path_keys[1], {})[key] = val
            elif len(path_keys) == 6 and path_keys[0] == "targets" and path_keys[2] == "settings" and path_keys[3] == "configs":
                target_configs.setdefault(path_keys[1], {}).setdefault(path_keys[4], {})[key] = val

    return {
        "configs": configs,
        "config_files": config_files_map,
        "project_base": project_base,
        "project_configs": project_configs,
        "target_base": target_base,
        "target_configs": target_configs,
    }


BUILD_SETTING_RE = re.compile(r"^\$\(([A-Z][A-Z0-9_]*)\)$")


def resolve_ios_build_setting(proj: dict, target: str, cfg: str, var_name: str, xcconfig_cache: dict) -> str:
    for mapping in (
        proj["target_configs"].get(target, {}).get(cfg, {}),
        proj["target_base"].get(target, {}),
        proj["project_configs"].get(cfg, {}),
    ):
        if var_name in mapping:
            return mapping[var_name]
    cfg_rel = proj["config_files"].get(cfg)
    if cfg_rel:
        if cfg not in xcconfig_cache:
            cfg_full = os.path.join(root_dir, "ios", cfg_rel)
            xcconfig_cache[cfg] = parse_xcconfig(cfg_full) if os.path.exists(cfg_full) else {}
        if var_name in xcconfig_cache[cfg]:
            return xcconfig_cache[cfg][var_name][1]
    return proj["project_base"].get(var_name, "")


app_ent = load_plist_strict(os.path.join(root_dir, "ios", "Apps", "ReaderPodApp", "ReaderPodApp.entitlements"), "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS")
ext_ent = load_plist_strict(os.path.join(root_dir, "ios", "Apps", "ShareExtension", "ShareExtension.entitlements"), "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS")
forbidden_ent_keys = ("get-task-allow", "com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation")
raw_groups_by_target: dict[str, list[str]] = {}
for label, doc, p in [
    ("ReaderPodApp", app_ent, "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements"),
    ("ShareExtension", ext_ent, "ios/Apps/ShareExtension/ShareExtension.entitlements"),
]:
    if not doc:
        continue
    for fk in forbidden_ent_keys:
        if doc.get(fk) is True:
            fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", p, f"{label} entitlements must not enable debug/unsafe key '{fk}'")
    groups = doc.get("com.apple.security.application-groups")
    if (
        not isinstance(groups, list)
        or not groups
        or not all(
            isinstance(g, str) and ((g.startswith("group.") and "$(" not in g) or bool(BUILD_SETTING_RE.match(g)))
            for g in groups
        )
    ):
        fail(
            "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
            p,
            f"{label} entitlements must declare valid com.apple.security.application-groups (group.* or $(BUILD_SETTING))",
        )
    else:
        raw_groups_by_target[label] = groups

if "ReaderPodApp" in raw_groups_by_target and "ShareExtension" in raw_groups_by_target:
    uses_build_setting = any(
        bool(BUILD_SETTING_RE.match(g))
        for groups in raw_groups_by_target.values()
        for g in groups
    )
    if not uses_build_setting:
        app_groups = set(raw_groups_by_target["ReaderPodApp"])
        ext_groups = set(raw_groups_by_target["ShareExtension"])
        if not (app_groups & ext_groups):
            fail(
                "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
                "ios/Apps/ShareExtension/ShareExtension.entitlements",
                f"ReaderPodApp ({sorted(app_groups)}) and ShareExtension ({sorted(ext_groups)}) do not share a common App Group identifier.",
            )
    else:
        if not os.path.exists(ios_project_yml_path):
            fail(
                "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
                "ios/project.yml",
                "Parameterized App Group entitlements require ios/project.yml to resolve per-configuration group.* values.",
            )
        else:
            proj = parse_ios_project_yml(ios_project_yml_path)
            if not proj["configs"]:
                fail(
                    "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
                    "ios/project.yml",
                    "ios/project.yml must declare build configs to resolve parameterized App Group entitlements.",
                )
            else:
                xcconfig_cache: dict = {}
                resolved_by_cfg: dict[str, dict[str, set[str]]] = {}
                for cfg in proj["configs"]:
                    resolved_by_cfg[cfg] = {}
                    for label, p in [
                        ("ReaderPodApp", "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements"),
                        ("ShareExtension", "ios/Apps/ShareExtension/ShareExtension.entitlements"),
                    ]:
                        resolved_set: set[str] = set()
                        valid_target_cfg = True
                        for g in raw_groups_by_target[label]:
                            m = BUILD_SETTING_RE.match(g)
                            val = resolve_ios_build_setting(proj, label, cfg, m.group(1), xcconfig_cache) if m else g
                            if not val.startswith("group.") or "$(" in val:
                                fail(
                                    "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
                                    p,
                                    f"{label} entitlements entry '{g}' resolved to invalid App Group '{val or '<unset>'}' in '{cfg}' configuration (must start with group.).",
                                )
                                valid_target_cfg = False
                            else:
                                resolved_set.add(val)
                        if valid_target_cfg:
                            resolved_by_cfg[cfg][label] = resolved_set
                    if "ReaderPodApp" in resolved_by_cfg[cfg] and "ShareExtension" in resolved_by_cfg[cfg]:
                        app_g = resolved_by_cfg[cfg]["ReaderPodApp"]
                        ext_g = resolved_by_cfg[cfg]["ShareExtension"]
                        if not (app_g & ext_g):
                            fail(
                                "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
                                "ios/Apps/ShareExtension/ShareExtension.entitlements",
                                f"ReaderPodApp ({sorted(app_g)}) and ShareExtension ({sorted(ext_g)}) do not share a common App Group identifier in '{cfg}' configuration.",
                            )
                if (
                    "Development" in resolved_by_cfg
                    and "Release" in resolved_by_cfg
                    and "ReaderPodApp" in resolved_by_cfg["Development"]
                    and "ReaderPodApp" in resolved_by_cfg["Release"]
                    and (resolved_by_cfg["Development"]["ReaderPodApp"] & resolved_by_cfg["Release"]["ReaderPodApp"])
                ):
                    fail(
                        "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS",
                        "ios/project.yml",
                        f"Development App Group ({sorted(resolved_by_cfg['Development']['ReaderPodApp'])}) must be isolated from Release App Group ({sorted(resolved_by_cfg['Release']['ReaderPodApp'])}).",
                    )

app_info = load_plist_strict(os.path.join(root_dir, "ios", "Apps", "ReaderPodApp", "Info.plist"), "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS")
ext_info = load_plist_strict(os.path.join(root_dir, "ios", "Apps", "ShareExtension", "Info.plist"), "SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS")
if app_info and not isinstance(app_info.get("ITSAppUsesNonExemptEncryption"), bool):
    fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", "ios/Apps/ReaderPodApp/Info.plist", "ReaderPodApp Info.plist must declare boolean ITSAppUsesNonExemptEncryption")
for label, doc, p in [
    ("ReaderPodApp", app_info, "ios/Apps/ReaderPodApp/Info.plist"),
    ("ShareExtension", ext_info, "ios/Apps/ShareExtension/Info.plist"),
]:
    if not doc:
        continue
    ats = doc.get("NSAppTransportSecurity")
    if doc.get("NSAllowsArbitraryLoads") is True or (
        isinstance(ats, dict) and (ats.get("NSAllowsArbitraryLoads") is True or ats.get("NSAllowsArbitraryLoadsInWebContent") is True or "NSAllowsArbitraryLoads" in ats)
    ):
        fail("SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS", p, f"{label} Info.plist must not enable NSAllowsArbitraryLoads")

print(
    f"ReaderPod Gate C Supply Chain, License & Release Guard checked "
    f"lockfiles (npm={len((infra_lock_data or {}).get('packages', {}))}, uv={len((backend_lock_data or {}).get('package', []))}, spm={len((spm_resolved_data or {}).get('pins', []))}), "
    f"{len(config_files)} xcconfigs, 2 PrivacyInfo manifests, 2 entitlements, 2 Info.plists "
    f"(approved server-only LGPL exceptions: {', '.join(sorted(APPROVED_SERVER_LGPL_EXCEPTIONS))})."
)
if violations > 0:
    print(f"FAILED: {violations} supply-chain / license / release constraint violation(s) found.")
    sys.exit(1)

print("PASS: 0 supply-chain, copyleft license, xcconfig isolation, PrivacyInfo, or entitlement violations.")
PYEOF
