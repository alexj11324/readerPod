#!/usr/bin/env python3
"""Big-Tech Mandatory Telemetry Governance CI Guard.

Enforces 4 mechanical telemetry governance rules against the Single Source of Truth
registry (`shared/telemetry-registry.json`) across iOS (Swift), Cloudflare Edge Workers
(TypeScript), and Django Backend (Python):

1. unregistered_telemetry_event (Zero "wild" ad-hoc events):
   Every custom PostHog / ReliabilityTelemetry event emitted in production code under
   `infra/workers/`, `backend/apps/`, and `ios/` MUST be declared in
   `shared/telemetry-registry.json` on the matching surface.

2. unused_active_telemetry_event & unused_telemetry_emitter_method (Zero dead frameworks):
   Every event marked `"status": "active"` in `shared/telemetry-registry.json` MUST have
   at least 1 real production emission site (and for `ReliabilityTelemetry` methods, at
   least 1 production caller outside `ReliabilityTelemetry.swift` and tests). Every
   `public func record*(...)` method on `ReliabilityTelemetryEmitter` MUST have at least
   1 production caller outside `Tests/`.

3. telemetry_pii_key_violation (Zero PII/raw-content leakage):
   Rejects forbidden PII/content property keys (`email`, `raw_url`, `article_url`,
   `feed_url`, `token`, `authorization`, `password`, `secret`, `html`, `body`,
   `markdown`, `cookie`, `phone`, `clerk_user_id`, `ip_address`) inside any PostHog or
   telemetry property dictionary across all three surfaces.

4. telemetry_registry_schema_invalid (SSOT schema integrity):
   Validates `shared/telemetry-registry.json` for strict `snake_case` unique event names,
   valid `surface`, `status`, `owner_domain`, non-empty `description`, property schema
   hygiene, valid `forbidden_pii_keys`, and required `slo_threshold` objects on all
   failure/reliability/diagnostics events.

Usage:
  python3 scripts/telemetry-governance-guard.py --check
  python3 scripts/telemetry-governance-guard.py --check --summary
  python3 scripts/telemetry-governance-guard.py --check --json
"""

from __future__ import annotations

import argparse
import ast
import json
import re
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

SNAKE_CASE_RE = re.compile(r"^[a-z][a-z0-9]*(?:_[a-z0-9]+)*$")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")

VALID_SURFACES = frozenset({"ios", "edge", "django"})
VALID_STATUSES = frozenset({"active", "planned"})
VALID_CATEGORIES = frozenset({"reliability", "failure", "diagnostics", "product", "pipeline"})
VALID_SEVERITIES = frozenset({"critical", "high", "medium", "low"})
VALID_OWNER_DOMAINS = frozenset(
    {
        "D1_runtime",
        "D2_ui",
        "D3_persistence",
        "D4_extraction_media",
        "D5_ai",
        "D6_contracts",
        "D7_release_ci",
        "D8_visual_design",
        "D9_publishers",
        "D10_apple_platform",
        "growth_monetization",
    }
)

MANDATORY_FORBIDDEN_PII_KEYS = frozenset(
    {
        "email",
        "raw_url",
        "article_url",
        "feed_url",
        "token",
        "authorization",
        "password",
        "secret",
        "html",
        "body",
        "markdown",
        "cookie",
        "phone",
        "clerk_user_id",
        "ip_address",
    }
)

FAILURE_OR_RELIABILITY_NAME_TOKENS = (
    "_failed",
    "_failure",
    "_error",
    "_drop",
    "_missing",
    "_conflict",
    "_breach",
    "_fallback",
    "_cancelled",
    "_replace",
    "_diagnostic",
    "metrickit",
    "canary",
    "reader_",
    "feed_refresh",
    "article_image",
    "source_add",
    "author_avatar",
    "supply_",
    "reconcile",
    "duplicate",
    "url_resolution",
)

SLO_NUMERIC_THRESHOLD_KEYS = frozenset(
    {
        "max_rate_pct",
        "min_rate_pct",
        "green_max_pct",
        "green_min_pct",
        "critical_below_pct",
        "critical_above_pct",
        "max_p95_ms",
        "max_p50_ms",
        "warm_cache_p95_ms_max",
        "cold_network_p95_ms_max",
        "max_count",
        "max_value",
        "min_value",
        "green_max_value",
    }
)

EXCLUDED_DIR_NAMES = frozenset(
    {
        "__tests__",
        "tests",
        "Tests",
        "UITests",
        "ReaderPodTests",
        "ReaderPodUITests",
        "node_modules",
        ".venv",
        ".build",
        "__pycache__",
        "migrations",
        "DerivedData",
    }
)


@dataclass(frozen=True)
class Violation:
    rule: str
    file: str
    line: int
    message: str
    surface: str = "registry"
    event_name: str | None = None
    key: str | None = None


@dataclass(frozen=True)
class EmittedCall:
    event_name: str
    surface: str
    file: str
    line: int
    source_kind: str  # e.g. "capturePostHogEvent", "LiveServicesManager.track", "ReliabilityTelemetry", "posthog.capture"
    property_keys: tuple[str, ...]
    counts_as_active_production: bool = True


@dataclass(frozen=True)
class PropertyDictSite:
    surface: str
    file: str
    line: int
    event_name: str | None
    keys: tuple[str, ...]


@dataclass(frozen=True)
class ReliabilityMethodInfo:
    method_name: str
    file: str
    line: int
    emitted_events: tuple[str, ...]
    property_keys: tuple[str, ...]
    production_callers: tuple[str, ...]


# ---------------------------------------------------------------------------
# Lexical & Balanced Delimiter Helpers (TypeScript / Swift)
# ---------------------------------------------------------------------------


def strip_c_style_comments(source: str, nested_block_comments: bool = False) -> str:
    """Strip // and /* */ comments while preserving exact line numbers and string literals."""
    out: list[str] = []
    i = 0
    n = len(source)
    in_str: str | None = None
    block_depth = 0

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if block_depth > 0:
            if nested_block_comments and ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue

        if in_str is not None:
            if in_str == '"""':
                if source[i : i + 3] == '"""':
                    out.append('"""')
                    in_str = None
                    i += 3
                    continue
                out.append(ch)
                if ch == "\\" and i + 1 < n:
                    out.append(source[i + 1])
                    i += 2
                    continue
                i += 1
                continue
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(source[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue

        if ch == "/" and nxt == "/":
            out.append("  ")
            i += 2
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue

        if source[i : i + 3] == '"""':
            in_str = '"""'
            out.append('"""')
            i += 3
            continue

        if ch in ('"', "'", "`"):
            in_str = ch
            out.append(ch)
            i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def find_matching_delimiter(text: str, start_idx: int, open_ch: str, close_ch: str) -> int:
    """Return index of matching close_ch for open_ch at start_idx, or -1 if unmatched."""
    if start_idx < 0 or start_idx >= len(text) or text[start_idx] != open_ch:
        return -1
    depth = 0
    in_str: str | None = None
    i = start_idx
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ('"', "'", "`"):
            in_str = ch
        elif ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def split_top_level_args(args_text: str) -> list[str]:
    """Split a comma-separated argument string respecting nested delimiters and strings."""
    parts: list[str] = []
    buf: list[str] = []
    paren = brace = bracket = 0
    in_str: str | None = None
    i = 0
    n = len(args_text)
    while i < n:
        ch = args_text[i]
        if in_str is not None:
            buf.append(ch)
            if ch == "\\" and i + 1 < n:
                buf.append(args_text[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ('"', "'", "`"):
            in_str = ch
            buf.append(ch)
        elif ch == "(":
            paren += 1
            buf.append(ch)
        elif ch == ")":
            paren = max(0, paren - 1)
            buf.append(ch)
        elif ch == "{":
            brace += 1
            buf.append(ch)
        elif ch == "}":
            brace = max(0, brace - 1)
            buf.append(ch)
        elif ch == "[":
            bracket += 1
            buf.append(ch)
        elif ch == "]":
            bracket = max(0, bracket - 1)
            buf.append(ch)
        elif ch == "," and paren == 0 and brace == 0 and bracket == 0:
            part = "".join(buf).strip()
            if part:
                parts.append(part)
            buf = []
        else:
            buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        parts.append(tail)
    return parts


def extract_string_literals(expr: str) -> list[str]:
    """Extract plain double-, single-, or non-interpolated backtick string literals."""
    results: list[str] = []
    for m in re.finditer(
        r'"([^"\\]*(?:\\.[^"\\]*)*)"|\'([^\'\\]*(?:\\.[^\'\\]*)*)\'|`([^`\\$]*(?:\\.[^`\\$]*)*)`',
        expr,
    ):
        val = next((g for g in m.groups() if g is not None), None)
        if val is not None:
            results.append(val)
    return results


def _strip_ts_type_wrappers(expr: str) -> str:
    """Strip outer parentheses, `Object.freeze(...)`, and trailing `as ...` / `satisfies ...`."""
    cur = expr.strip()
    while True:
        prev = cur
        if cur.startswith("(") and find_matching_delimiter(cur, 0, "(", ")") == len(cur) - 1:
            cur = cur[1:-1].strip()
        if cur.startswith("Object.freeze(") and find_matching_delimiter(cur, len("Object.freeze"), "(", ")") == len(cur) - 1:
            cur = cur[len("Object.freeze(") : -1].strip()
        if cur.startswith("{"):
            end_brace = find_matching_delimiter(cur, 0, "{", "}")
            if end_brace != -1 and end_brace < len(cur) - 1:
                tail = cur[end_brace + 1 :].strip()
                if re.match(r"^(?:as|satisfies)\b", tail):
                    cur = cur[: end_brace + 1].strip()
        else:
            m = re.match(r"^([A-Za-z_$][A-Za-z0-9_$]*)\s+(?:as|satisfies)\b", cur)
            if m:
                cur = m.group(1)
        if cur == prev:
            break
    return cur


def _extract_nested_ts_object_keys(expr: str, obj_vars: dict[str, list[str]] | None = None) -> list[str]:
    """Find and extract keys from any nested `{ ... }` object literals inside a TS expression."""
    keys: list[str] = []
    in_str: str | None = None
    i = 0
    n = len(expr)
    while i < n:
        ch = expr[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ('"', "'", "`"):
            in_str = ch
            i += 1
            continue
        if ch == "{":
            # Skip arrow-function block bodies `(...) => { ... }`
            before = expr[:i].rstrip()
            end_brace = find_matching_delimiter(expr, i, "{", "}")
            if end_brace == -1:
                i += 1
                continue
            if not before.endswith("=>"):
                keys.extend(extract_ts_object_keys(expr[i : end_brace + 1], obj_vars))
            i = end_brace + 1
            continue
        i += 1
    return keys


def extract_ts_object_keys(
    obj_expr: str, obj_vars: dict[str, list[str]] | None = None
) -> list[str]:
    """Extract all property keys (including nested objects, ternaries, spreads & ES6 shorthands)."""
    expr = _strip_ts_type_wrappers(obj_expr)
    if not expr.startswith("{") or not expr.endswith("}"):
        return []
    inner = expr[1:-1]
    keys: list[str] = []
    for entry in split_top_level_args(inner):
        e = entry.strip()
        if not e:
            continue
        if e.startswith("..."):
            spread_target = _strip_ts_type_wrappers(e[3:].strip())
            if obj_vars and spread_target in obj_vars:
                keys.extend(obj_vars[spread_target])
            else:
                keys.extend(_extract_nested_ts_object_keys(e[3:], obj_vars))
            continue
        # Find top-level colon separating key and value
        colon_idx = _find_top_level_char(e, ":")
        if colon_idx != -1:
            raw_key = e[:colon_idx].strip()
            val_expr = e[colon_idx + 1 :].strip()
            if (raw_key.startswith('"') and raw_key.endswith('"')) or (
                raw_key.startswith("'") and raw_key.endswith("'")
            ):
                keys.append(raw_key[1:-1])
            elif re.fullmatch(r"[A-Za-z_$][A-Za-z0-9_$]*", raw_key):
                keys.append(raw_key)
            cleaned_val = _strip_ts_type_wrappers(val_expr)
            if cleaned_val.startswith("{") and cleaned_val.endswith("}"):
                keys.extend(extract_ts_object_keys(cleaned_val, obj_vars))
            elif "{" in val_expr:
                keys.extend(_extract_nested_ts_object_keys(val_expr, obj_vars))
        else:
            # ES6 shorthand property: `{ domain, email }`
            if re.fullmatch(r"[A-Za-z_$][A-Za-z0-9_$]*", e):
                keys.append(e)
    return keys


def _find_top_level_char(text: str, target: str) -> int:
    paren = brace = bracket = 0
    in_str: str | None = None
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ('"', "'", "`"):
            in_str = ch
        elif ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == target and paren == 0 and brace == 0 and bracket == 0:
            return i
        i += 1
    return -1


def extract_swift_dict_keys(dict_expr: str) -> list[str]:
    """Extract string keys from a Swift dictionary literal `["key": val, ...]`."""
    expr = dict_expr.strip()
    if not expr.startswith("[") or not expr.endswith("]"):
        return []
    inner = expr[1:-1].strip()
    if inner == ":" or not inner:
        return []
    keys: list[str] = []
    for entry in split_top_level_args(inner):
        colon_idx = _find_top_level_char(entry, ":")
        if colon_idx == -1:
            continue
        raw_key = entry[:colon_idx].strip()
        val_expr = entry[colon_idx + 1 :].strip()
        if raw_key.startswith('"') and raw_key.endswith('"') and len(raw_key) >= 2:
            keys.append(raw_key[1:-1])
        if val_expr.startswith("[") and val_expr.endswith("]"):
            keys.extend(extract_swift_dict_keys(val_expr))
    return keys


def is_excluded_path(path: Path, root: Path) -> bool:
    try:
        rel_parts = path.relative_to(root).parts
    except ValueError:
        rel_parts = path.parts
    return any(part in EXCLUDED_DIR_NAMES for part in rel_parts)


def line_number_at(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


# ---------------------------------------------------------------------------
# Surface 1: Edge Worker Scanner (infra/workers/)
# ---------------------------------------------------------------------------


def scan_edge_workers(repo_root: Path) -> tuple[list[EmittedCall], list[PropertyDictSite]]:
    workers_dir = repo_root / "infra" / "workers"
    emitted: list[EmittedCall] = []
    prop_sites: list[PropertyDictSite] = []
    if not workers_dir.exists():
        return emitted, prop_sites

    for path in sorted(workers_dir.rglob("*")):
        if not path.is_file() or path.suffix not in {".ts", ".js", ".mjs"}:
            continue
        if is_excluded_path(path, workers_dir):
            continue

        raw = path.read_text(encoding="utf-8", errors="replace")
        if not any(
            tok in raw
            for tok in (
                "capturePostHogEvent",
                "posthog.capture",
                "captureTelemetryEvent",
                "reviewPostHogSink",
            )
        ):
            continue
        cleaned = strip_c_style_comments(raw, nested_block_comments=False)
        rel_path = str(path.relative_to(repo_root))

        # Collect module & local string constants (UPPER_CASE and camelCase, quotes and plain backticks)
        str_consts: dict[str, str] = {}
        for cm in re.finditer(
            r"\b(?:export\s+)?(?:const|let)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*(?::[^=\n]{1,60})?=\s*"
            r"(?:\"([^\"\\\n]+)\"|'([^'\\\n]+)'|`([^`\\\n$]+)`)",
            cleaned,
        ):
            val = next((g for g in cm.groups()[1:] if g is not None), None)
            if val is not None:
                str_consts[cm.group(1)] = val

        # Collect local object variable definitions for resolving `capturePostHogEvent(env, "ev", props, ctx)`
        obj_vars: dict[str, list[str]] = {}
        for vm in re.finditer(
            r"\b(?:const|let)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*(?::[^=\n]{1,120})?=\s*\{",
            cleaned,
        ):
            brace_start = vm.end() - 1
            brace_end = find_matching_delimiter(cleaned, brace_start, "{", "}")
            if brace_end != -1:
                obj_vars[vm.group(1)] = extract_ts_object_keys(
                    cleaned[brace_start : brace_end + 1], obj_vars
                )

        # 1) capturePostHogEvent(...) and posthog.capture(...)
        call_re = re.compile(
            r"(?<!function\s)(?:\bcapturePostHogEvent|\bposthog\.capture|\bcaptureTelemetryEvent)\s*\("
        )
        for m in call_re.finditer(cleaned):
            # Guard against function declaration `export function capturePostHogEvent(`
            prefix = cleaned[max(0, m.start() - 32) : m.start()]
            if re.search(r"\bfunction\s+$", prefix):
                continue
            open_paren = cleaned.find("(", m.start())
            close_paren = find_matching_delimiter(cleaned, open_paren, "(", ")")
            if close_paren == -1:
                continue

            lineno = line_number_at(cleaned, m.start())
            call_name = m.group(0).split("(")[0].strip()
            args = split_top_level_args(cleaned[open_paren + 1 : close_paren])
            if not args:
                continue

            event_names: list[str] = []
            props_keys: list[str] = []

            if call_name == "posthog.capture":
                # posthog.capture({ distinctId, event, properties: {...} | payload }) or positional
                first_unwrapped = _strip_ts_type_wrappers(args[0])
                if len(args) == 1 and first_unwrapped.startswith("{") and first_unwrapped.endswith("}"):
                    for entry in split_top_level_args(first_unwrapped[1:-1]):
                        e = entry.strip()
                        if not e:
                            continue
                        colon_idx = _find_top_level_char(e, ":")
                        if colon_idx != -1:
                            k = e[:colon_idx].strip().strip("\"'")
                            v = e[colon_idx + 1 :].strip()
                            if k == "event":
                                event_names.extend(_resolve_ts_event_expr(v, str_consts))
                            elif k == "properties":
                                props_keys.extend(_extract_ts_props_arg(v, obj_vars))
                        elif e == "event":
                            event_names.extend(_resolve_ts_event_expr("event", str_consts))
                        elif e == "properties":
                            props_keys.extend(_extract_ts_props_arg("properties", obj_vars))
                else:
                    # Positional (distinctId, event, properties) or (event, properties)
                    if len(args) >= 3:
                        if not _looks_like_ts_object_expr(args[1], obj_vars):
                            event_names.extend(_resolve_ts_event_expr(args[1], str_consts))
                        props_keys.extend(_extract_ts_props_arg(args[2], obj_vars))
                    elif len(args) == 2:
                        if _looks_like_ts_object_expr(args[1], obj_vars):
                            event_names.extend(_resolve_ts_event_expr(args[0], str_consts))
                            props_keys.extend(_extract_ts_props_arg(args[1], obj_vars))
                        else:
                            event_names.extend(_resolve_ts_event_expr(args[1], str_consts))
            else:
                # Standard: capturePostHogEvent(env, event, properties, ctx?)
                # Alternate: capturePostHogEvent(env, ctx, event, properties) when arg[1] is ctx and arg[3] is props
                if (
                    len(args) >= 4
                    and _looks_like_ts_ctx_arg(args[1])
                    and not _looks_like_ts_object_expr(args[2], obj_vars)
                    and _looks_like_ts_object_expr(args[3], obj_vars)
                ):
                    event_names.extend(_resolve_ts_event_expr(args[2], str_consts))
                    props_keys.extend(_extract_ts_props_arg(args[3], obj_vars))
                else:
                    if len(args) >= 2 and not _looks_like_ts_object_expr(args[1], obj_vars):
                        event_names.extend(_resolve_ts_event_expr(args[1], str_consts))
                    if len(args) >= 3:
                        props_keys.extend(_extract_ts_props_arg(args[2], obj_vars))

            dedup_keys = tuple(dict.fromkeys(props_keys))
            if dedup_keys:
                prop_sites.append(
                    PropertyDictSite(
                        surface="edge",
                        file=rel_path,
                        line=lineno,
                        event_name=event_names[0] if event_names else None,
                        keys=dedup_keys,
                    )
                )
            for ev in dict.fromkeys(event_names):
                emitted.append(
                    EmittedCall(
                        event_name=ev,
                        surface="edge",
                        file=rel_path,
                        line=lineno,
                        source_kind=call_name,
                        property_keys=dedup_keys,
                        counts_as_active_production=True,
                    )
                )

        # 2) PostHog preview/review sink envelopes (e.g. discover-observability.ts reviewPostHogSink)
        if "reviewPostHogSink" in cleaned:
            for rm in re.finditer(r"\bevent\s*:\s*([A-Z][A-Z0-9_]*|\"[^\"]+\"|'[^']+')", cleaned):
                ev_names = _resolve_ts_event_expr(rm.group(1), str_consts)
                lineno = line_number_at(cleaned, rm.start())
                for ev in ev_names:
                    emitted.append(
                        EmittedCall(
                            event_name=ev,
                            surface="edge",
                            file=rel_path,
                            line=lineno,
                            source_kind="reviewPostHogSink",
                            property_keys=(),
                            # Review preview sink is explicitly not installed in the default production Worker.
                            counts_as_active_production=False,
                        )
                    )

    return emitted, prop_sites


def _resolve_ts_event_expr(expr: str, str_consts: dict[str, str]) -> list[str]:
    stripped = _strip_ts_type_wrappers(expr)
    if stripped.startswith("{"):
        return []
    lits = extract_string_literals(stripped)
    if lits:
        return lits
    if stripped in str_consts:
        return [str_consts[stripped]]
    return []


def _looks_like_ts_object_expr(arg: str, obj_vars: dict[str, list[str]]) -> bool:
    stripped = _strip_ts_type_wrappers(arg)
    return (stripped.startswith("{") and stripped.endswith("}")) or (stripped in obj_vars)


def _looks_like_ts_ctx_arg(arg: str) -> bool:
    return arg.strip() in {"ctx", "executionCtx", "execCtx", "context"}


def _extract_ts_props_arg(arg: str, obj_vars: dict[str, list[str]]) -> list[str]:
    stripped = _strip_ts_type_wrappers(arg)
    if stripped.startswith("{") and stripped.endswith("}"):
        return extract_ts_object_keys(stripped, obj_vars)
    if stripped in obj_vars:
        return list(obj_vars[stripped])
    if "{" in stripped:
        return _extract_nested_ts_object_keys(stripped, obj_vars)
    return []


# ---------------------------------------------------------------------------
# Surface 2: Django Backend Scanner (backend/apps/) via Python AST
# ---------------------------------------------------------------------------


def scan_django_backend(repo_root: Path) -> tuple[list[EmittedCall], list[PropertyDictSite]]:
    apps_dir = repo_root / "backend" / "apps"
    emitted: list[EmittedCall] = []
    prop_sites: list[PropertyDictSite] = []
    if not apps_dir.exists():
        return emitted, prop_sites

    for path in sorted(apps_dir.rglob("*.py")):
        if not path.is_file() or is_excluded_path(path, apps_dir):
            continue
        raw = path.read_text(encoding="utf-8", errors="replace")
        try:
            tree = ast.parse(raw, filename=str(path))
        except SyntaxError:
            continue

        rel_path = str(path.relative_to(repo_root))
        imports_posthog = _module_imports_posthog(tree)

        # Module-level string constants (both Assign and AnnAssign)
        module_str_consts: dict[str, str] = {}
        for node in tree.body:
            if (
                isinstance(node, ast.Assign)
                and len(node.targets) == 1
                and isinstance(node.targets[0], ast.Name)
                and isinstance(node.value, ast.Constant)
                and isinstance(node.value.value, str)
            ):
                module_str_consts[node.targets[0].id] = node.value.value
            elif (
                isinstance(node, ast.AnnAssign)
                and isinstance(node.target, ast.Name)
                and isinstance(node.value, ast.Constant)
                and isinstance(node.value.value, str)
            ):
                module_str_consts[node.target.id] = node.value.value

        # Walk per scope so local dicts and string constants resolve accurately
        for scope in _iter_python_scopes(tree):
            local_consts = dict(module_str_consts)
            local_dict_keys: dict[str, list[str]] = {}
            for node in ast.walk(scope):
                if isinstance(node, ast.Assign) and len(node.targets) == 1:
                    target = node.targets[0]
                    if isinstance(target, ast.Name):
                        if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                            local_consts[target.id] = node.value.value
                        else:
                            dkeys = _extract_py_dict_keys(node.value, local_dict_keys)
                            if dkeys:
                                local_dict_keys[target.id] = dkeys
                    elif (
                        isinstance(target, ast.Subscript)
                        and isinstance(target.value, ast.Name)
                        and isinstance(target.slice, ast.Constant)
                        and isinstance(target.slice.value, str)
                    ):
                        local_dict_keys.setdefault(target.value.id, []).append(target.slice.value)
                elif isinstance(node, ast.AnnAssign) and node.value is not None:
                    target = node.target
                    if isinstance(target, ast.Name):
                        if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                            local_consts[target.id] = node.value.value
                        else:
                            dkeys = _extract_py_dict_keys(node.value, local_dict_keys)
                            if dkeys:
                                local_dict_keys[target.id] = dkeys
                elif (
                    isinstance(node, ast.Call)
                    and isinstance(node.func, ast.Attribute)
                    and node.func.attr == "update"
                    and isinstance(node.func.value, ast.Name)
                ):
                    extra_keys: list[str] = []
                    for arg in node.args:
                        extra_keys.extend(_extract_py_dict_keys(arg, local_dict_keys))
                    for kw in node.keywords:
                        if kw.arg:
                            extra_keys.append(kw.arg)
                        extra_keys.extend(_extract_py_dict_keys(kw.value, local_dict_keys))
                    if extra_keys:
                        local_dict_keys.setdefault(node.func.value.id, []).extend(extra_keys)

            for node in _iter_direct_calls_in_scope(scope):
                call_kind = _classify_py_telemetry_call(node, imports_posthog)
                if call_kind is None:
                    continue

                ev_names, props_node = _extract_py_event_and_props(node, local_consts)
                pkeys = _extract_py_dict_keys(props_node, local_dict_keys) if props_node is not None else []
                dedup_keys = tuple(dict.fromkeys(pkeys))

                if dedup_keys:
                    prop_sites.append(
                        PropertyDictSite(
                            surface="django",
                            file=rel_path,
                            line=node.lineno,
                            event_name=ev_names[0] if ev_names else None,
                            keys=dedup_keys,
                        )
                    )
                for ev in dict.fromkeys(ev_names):
                    emitted.append(
                        EmittedCall(
                            event_name=ev,
                            surface="django",
                            file=rel_path,
                            line=node.lineno,
                            source_kind=call_kind,
                            property_keys=dedup_keys,
                            counts_as_active_production=True,
                        )
                    )

    return emitted, prop_sites


def _module_imports_posthog(tree: ast.Module) -> bool:
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            if any(alias.name == "posthog" or alias.name.startswith("posthog.") for alias in node.names):
                return True
        elif isinstance(node, ast.ImportFrom) and node.module and (
            node.module == "posthog" or node.module.startswith("posthog.")
        ):
            return True
    return False


def _iter_python_scopes(tree: ast.Module) -> list[ast.AST]:
    scopes: list[ast.AST] = [tree]
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            scopes.append(node)
    return scopes


def _iter_direct_calls_in_scope(scope: ast.AST) -> list[ast.Call]:
    calls: list[ast.Call] = []

    def visit(node: ast.AST) -> None:
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                continue
            if isinstance(child, ast.Call):
                calls.append(child)
            visit(child)

    visit(scope)
    return calls


def _classify_py_telemetry_call(call: ast.Call, imports_posthog: bool) -> str | None:
    if isinstance(call.func, ast.Attribute) and call.func.attr == "capture":
        recv = call.func.value
        if isinstance(recv, ast.Name) and ("posthog" in recv.id.lower() or imports_posthog):
            return f"{recv.id}.capture"
        if isinstance(recv, ast.Attribute) and "posthog" in recv.attr.lower():
            return f"{recv.attr}.capture"
    if isinstance(call.func, ast.Name) and call.func.id in {
        "capture_posthog_event",
        "capture_telemetry_event",
    }:
        return call.func.id
    return None


def _resolve_py_event_node(node: ast.AST | None, consts: dict[str, str]) -> list[str]:
    if node is None:
        return []
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return [node.value]
    if isinstance(node, ast.Name) and node.id in consts:
        return [consts[node.id]]
    if isinstance(node, ast.IfExp):
        return _resolve_py_event_node(node.body, consts) + _resolve_py_event_node(node.orelse, consts)
    return []


def _extract_py_event_and_props(
    call: ast.Call, consts: dict[str, str]
) -> tuple[list[str], ast.AST | None]:
    kw_map = {kw.arg: kw.value for kw in call.keywords if kw.arg}
    props_node: ast.AST | None = kw_map.get("properties")
    ev_names: list[str] = []

    if "event" in kw_map:
        ev_names = _resolve_py_event_node(kw_map["event"], consts)
    elif len(call.args) >= 2 and "distinct_id" not in kw_map:
        # posthog.capture(distinct_id, event, properties?)
        ev_names = _resolve_py_event_node(call.args[1], consts)
        if not ev_names:
            ev_names = _resolve_py_event_node(call.args[0], consts)
        if props_node is None and len(call.args) >= 3:
            props_node = call.args[2]
    elif len(call.args) >= 1:
        ev_names = _resolve_py_event_node(call.args[0], consts)
        if props_node is None and len(call.args) >= 2:
            props_node = call.args[1]

    return ev_names, props_node


def _extract_py_dict_keys(
    node: ast.AST,
    local_dict_keys: dict[str, list[str]],
    _visited: frozenset[str] = frozenset(),
) -> list[str]:
    if isinstance(node, ast.Dict):
        keys: list[str] = []
        for k, v in zip(node.keys, node.values):
            if k is None:
                # Dict unpacking: `{**extra, "b": 2}`
                keys.extend(_extract_py_dict_keys(v, local_dict_keys, _visited))
            else:
                if isinstance(k, ast.Constant) and isinstance(k.value, str):
                    keys.append(k.value)
                keys.extend(_extract_py_dict_keys(v, local_dict_keys, _visited))
        return keys
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "dict":
        keys = []
        for arg in node.args:
            keys.extend(_extract_py_dict_keys(arg, local_dict_keys, _visited))
        for kw in node.keywords:
            if kw.arg is not None:
                keys.append(kw.arg)
            keys.extend(_extract_py_dict_keys(kw.value, local_dict_keys, _visited))
        return keys
    if isinstance(node, ast.IfExp):
        return _extract_py_dict_keys(node.body, local_dict_keys, _visited) + _extract_py_dict_keys(
            node.orelse, local_dict_keys, _visited
        )
    if isinstance(node, (ast.List, ast.Tuple)):
        keys = []
        for elt in node.elts:
            keys.extend(_extract_py_dict_keys(elt, local_dict_keys, _visited))
        return keys
    if isinstance(node, ast.Name) and node.id in local_dict_keys and node.id not in _visited:
        return list(local_dict_keys[node.id])
    return []


# ---------------------------------------------------------------------------
# Surface 3: iOS Scanner (ios/) — Swift Direct Calls + ReliabilityTelemetry
# ---------------------------------------------------------------------------


def scan_ios_telemetry(
    repo_root: Path,
) -> tuple[list[EmittedCall], list[PropertyDictSite], list[ReliabilityMethodInfo]]:
    ios_dir = repo_root / "ios"
    emitted: list[EmittedCall] = []
    prop_sites: list[PropertyDictSite] = []
    reliability_methods: list[ReliabilityMethodInfo] = []

    if not ios_dir.exists():
        return emitted, prop_sites, reliability_methods

    swift_files = [
        p
        for p in sorted(ios_dir.rglob("*.swift"))
        if p.is_file() and not is_excluded_path(p, ios_dir)
    ]

    raw_by_file: dict[Path, str] = {}
    cleaned_by_file: dict[Path, str] = {}

    def get_cleaned(path_obj: Path) -> str:
        cached = cleaned_by_file.get(path_obj)
        if cached is None:
            cached = strip_c_style_comments(raw_by_file[path_obj], nested_block_comments=True)
            cleaned_by_file[path_obj] = cached
        return cached

    for p in swift_files:
        raw_by_file[p] = p.read_text(encoding="utf-8", errors="replace")

    # 1) Inspect ReliabilityTelemetryEventName & ReliabilityTelemetryEmitter across class + extensions
    rt_path = (
        repo_root
        / "ios"
        / "Packages"
        / "ReaderPodCore"
        / "Sources"
        / "ReaderPodCore"
        / "ReliabilityTelemetry.swift"
    )
    enum_case_to_event: dict[str, str] = {}
    raw_methods: list[dict[str, Any]] = []
    emitter_spans_by_file: dict[Path, list[tuple[int, int]]] = {}

    if rt_path in raw_by_file:
        rt_text = get_cleaned(rt_path)
        rt_rel = str(rt_path.relative_to(repo_root))
        enum_case_to_event = _parse_reliability_event_enum(rt_text)
    else:
        rt_text = ""
        rt_rel = ""

    # Collect `public func record*(...)` from BOTH `class ReliabilityTelemetryEmitter` AND any
    # `extension ReliabilityTelemetryEmitter` in ReliabilityTelemetry.swift or any other Swift file.
    for p in swift_files:
        if "ReliabilityTelemetryEmitter" not in raw_by_file[p]:
            continue
        p_cleaned = get_cleaned(p)
        p_rel = str(p.relative_to(repo_root))
        file_methods, spans = _parse_reliability_emitter_methods(p_cleaned, p_rel, enum_case_to_event)
        if spans:
            emitter_spans_by_file[p] = spans
        raw_methods.extend(file_methods)

    if enum_case_to_event or raw_methods:
        # Count real production callers outside ReliabilityTelemetry.swift, emitter extensions, and Tests/
        other_swift_paths = [p for p in swift_files if p != rt_path]
        direct_case_callers: dict[str, list[str]] = {ev: [] for ev in enum_case_to_event.values()}

        for other_p in other_swift_paths:
            if ".capture(" not in raw_by_file[other_p] and ".capture (" not in raw_by_file[other_p]:
                continue
            other_text = get_cleaned(other_p)
            other_rel = str(other_p.relative_to(repo_root))
            excluded_spans = emitter_spans_by_file.get(other_p, [])
            for case_name, ev_name in enum_case_to_event.items():
                for cap_m in re.finditer(rf"\.capture\s*\(\s*\.{re.escape(case_name)}\b", other_text):
                    if any(s <= cap_m.start() <= e for s, e in excluded_spans):
                        continue
                    direct_case_callers[ev_name].append(other_rel)
                    break

        wired_events: set[str] = set()
        for m_info in raw_methods:
            callers: list[str] = []
            method_name = m_info["method_name"]
            method_file = m_info["file"]
            call_pat = re.compile(rf"(?<!func\s)(?:\.|self\.)?\b{re.escape(method_name)}\s*\(")
            for other_p in other_swift_paths:
                if method_name not in raw_by_file[other_p]:
                    continue
                other_cleaned = get_cleaned(other_p)
                excluded_spans = emitter_spans_by_file.get(other_p, [])
                for cm in call_pat.finditer(other_cleaned):
                    if any(s <= cm.start() <= e for s, e in excluded_spans):
                        continue
                    pre = other_cleaned[max(0, cm.start() - 24) : cm.start()]
                    if re.search(r"\bfunc\s+$", pre):
                        continue
                    callers.append(str(other_p.relative_to(repo_root)))
                    break

            info = ReliabilityMethodInfo(
                method_name=method_name,
                file=method_file,
                line=m_info["line"],
                emitted_events=tuple(m_info["emitted_events"]),
                property_keys=tuple(m_info["property_keys"]),
                production_callers=tuple(callers),
            )
            reliability_methods.append(info)

            if info.property_keys:
                prop_sites.append(
                    PropertyDictSite(
                        surface="ios",
                        file=method_file,
                        line=info.line,
                        event_name=info.emitted_events[0] if info.emitted_events else None,
                        keys=info.property_keys,
                    )
                )

            has_prod_caller = len(callers) > 0
            for ev in info.emitted_events:
                if has_prod_caller:
                    wired_events.add(ev)
                emitted.append(
                    EmittedCall(
                        event_name=ev,
                        surface="ios",
                        file=method_file,
                        line=info.line,
                        source_kind=f"ReliabilityTelemetryEmitter.{info.method_name}",
                        property_keys=info.property_keys,
                        counts_as_active_production=has_prod_caller,
                    )
                )

        # Also record every ReliabilityTelemetryEventName case so unregistered enum cases fail Rule 1,
        # and direct .capture(.caseName) callers count for Rule 2.
        for case_name, ev_name in enum_case_to_event.items():
            case_match = re.search(rf"\bcase\s+{re.escape(case_name)}\b", rt_text)
            case_line = line_number_at(rt_text, case_match.start()) if case_match else 1
            if direct_case_callers.get(ev_name):
                emitted.append(
                    EmittedCall(
                        event_name=ev_name,
                        surface="ios",
                        file=rt_rel,
                        line=case_line,
                        source_kind="ReliabilityTelemetryEmitter.capture",
                        property_keys=(),
                        counts_as_active_production=True,
                    )
                )
            elif ev_name not in wired_events:
                emitted.append(
                    EmittedCall(
                        event_name=ev_name,
                        surface="ios",
                        file=rt_rel,
                        line=case_line,
                        source_kind="ReliabilityTelemetryEventName",
                        property_keys=(),
                        counts_as_active_production=False,
                    )
                )

    # 2) Scan ALL production Swift files for direct PostHog / bridge / track / emit calls
    direct_call_re = re.compile(
        r"(?<!func\s)(?:"
        r"PostHogSDK\.shared\.capture"
        r"|LiveServicesManager\.track"
        r"|enqueuePostHogCapture"
        r"|forwardToPostHog"
        r"|\bemit"
        r"|\btrack"
        r")\s*\("
    )

    for p in swift_files:
        raw_text = raw_by_file[p]
        if not any(
            tok in raw_text
            for tok in (
                "PostHogSDK.shared.capture",
                "LiveServicesManager.track",
                "enqueuePostHogCapture",
                "forwardToPostHog",
                "emit(",
                "emit (",
            )
        ) and p.name != "LiveServicesManager.swift":
            continue
        text = get_cleaned(p)
        rel_path = str(p.relative_to(repo_root))

        for m in direct_call_re.finditer(text):
            call_head = m.group(0).split("(")[0].strip()
            # Skip function definitions like `public static func track(` or `private func forwardToPostHog(`
            prefix = text[max(0, m.start() - 40) : m.start()]
            if re.search(r"\bfunc\s+$", prefix):
                continue
            # For bare `track(` only match inside LiveServicesManager.swift (e.g. track("author_feed_load_failed", ...))
            if call_head == "track":
                if p.name != "LiveServicesManager.swift":
                    continue
                if re.search(r"[.\w]$", text[max(0, m.start() - 1) : m.start()]):
                    continue
            # For bare `emit(`, require `event:` label to avoid unrelated Swift `emit(...)` helpers
            open_paren = text.find("(", m.start())
            close_paren = find_matching_delimiter(text, open_paren, "(", ")")
            if close_paren == -1:
                continue

            args_str = text[open_paren + 1 : close_paren]
            if call_head == "emit" and not re.search(r"\bevent\s*:", args_str):
                continue

            lineno = line_number_at(text, m.start())
            args = split_top_level_args(args_str)
            if not args:
                continue

            event_names: list[str] = []
            props_arg_expr: str | None = None

            for idx, arg in enumerate(args):
                colon_idx = _find_top_level_char(arg, ":")
                if colon_idx != -1:
                    label = arg[:colon_idx].strip()
                    val = arg[colon_idx + 1 :].strip()
                    if label == "event":
                        event_names.extend(extract_string_literals(val))
                    elif label == "properties":
                        props_arg_expr = val
                elif idx == 0:
                    event_names.extend(extract_string_literals(arg))

            prop_keys: list[str] = []
            if props_arg_expr:
                if props_arg_expr.startswith("["):
                    prop_keys.extend(extract_swift_dict_keys(props_arg_expr))
                elif re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", props_arg_expr):
                    # Resolve local dictionary variable in enclosing function/block (e.g. MetricKit `properties`)
                    prop_keys.extend(_resolve_local_swift_dict_keys(text, m.start(), props_arg_expr))

            dedup_keys = tuple(dict.fromkeys(prop_keys))
            if dedup_keys:
                prop_sites.append(
                    PropertyDictSite(
                        surface="ios",
                        file=rel_path,
                        line=lineno,
                        event_name=event_names[0] if event_names else None,
                        keys=dedup_keys,
                    )
                )

            for ev in dict.fromkeys(event_names):
                emitted.append(
                    EmittedCall(
                        event_name=ev,
                        surface="ios",
                        file=rel_path,
                        line=lineno,
                        source_kind=call_head,
                        property_keys=dedup_keys,
                        counts_as_active_production=True,
                    )
                )

    return emitted, prop_sites, reliability_methods


def _parse_reliability_event_enum(rt_text: str) -> dict[str, str]:
    m = re.search(r"\benum\s+ReliabilityTelemetryEventName\b[^{]*\{", rt_text)
    if not m:
        return {}
    brace_start = m.end() - 1
    brace_end = find_matching_delimiter(rt_text, brace_start, "{", "}")
    if brace_end == -1:
        return {}
    body = rt_text[brace_start + 1 : brace_end]
    mapping: dict[str, str] = {}
    for cm in re.finditer(r"\bcase\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*=\s*\"([^\"]+)\")?", body):
        case_name = cm.group(1)
        raw_val = cm.group(2) if cm.group(2) is not None else case_name
        mapping[case_name] = raw_val
    return mapping


def _parse_reliability_emitter_methods(
    rt_text: str, rt_rel: str, enum_case_to_event: dict[str, str]
) -> tuple[list[dict[str, Any]], list[tuple[int, int]]]:
    """Extract all `public func record*(...)` methods across class and extension blocks."""
    methods: list[dict[str, Any]] = []
    spans: list[tuple[int, int]] = []

    for blk_m in re.finditer(r"\b(?:class|extension)\s+ReliabilityTelemetryEmitter\b[^{]*\{", rt_text):
        blk_start = blk_m.end() - 1
        blk_end = find_matching_delimiter(rt_text, blk_start, "{", "}")
        if blk_end == -1:
            continue
        spans.append((blk_m.start(), blk_end))

        for fm in re.finditer(
            r"\bpublic\s+func\s+(record[A-Za-z0-9_]*)\s*\(", rt_text[blk_start:blk_end]
        ):
            abs_start = blk_start + fm.start()
            method_name = fm.group(1)
            lineno = line_number_at(rt_text, abs_start)
            paren_open = rt_text.find("(", abs_start)
            paren_close = find_matching_delimiter(rt_text, paren_open, "(", ")")
            if paren_close == -1:
                continue
            body_open = rt_text.find("{", paren_close)
            if body_open == -1 or body_open > blk_end:
                continue
            body_close = find_matching_delimiter(rt_text, body_open, "{", "}")
            if body_close == -1:
                continue
            body = rt_text[body_open + 1 : body_close]

            emitted_events: list[str] = []
            # 1) capture(.enumCase, ...)
            for cap_m in re.finditer(r"\bcapture\s*\(\s*\.([A-Za-z_][A-Za-z0-9_]*)", body):
                c_name = cap_m.group(1)
                if c_name in enum_case_to_event:
                    emitted_events.append(enum_case_to_event[c_name])
            # 2) emit(event: "...")
            for em_m in re.finditer(r"\bemit\s*\(\s*event\s*:\s*\"([^\"]+)\"", body):
                emitted_events.append(em_m.group(1))

            # Extract all dictionary keys constructed inside the method body
            prop_keys: list[str] = []
            for dm in re.finditer(r"\"([A-Za-z0-9_]+)\"\s*:", body):
                prop_keys.append(dm.group(1))
            for sm in re.finditer(r'\[\s*"([A-Za-z0-9_]+)"\s*\]\s*=', body):
                prop_keys.append(sm.group(1))

            methods.append(
                {
                    "method_name": method_name,
                    "file": rt_rel,
                    "line": lineno,
                    "emitted_events": list(dict.fromkeys(emitted_events)),
                    "property_keys": list(dict.fromkeys(prop_keys)),
                }
            )
    return methods, spans


def _find_enclosing_swift_func_start(text: str, pos: int) -> int:
    """Locate the start of the innermost Swift `func ... { ... }` containing `pos` (no char limit)."""
    best_start = 0
    for fm in re.finditer(r"\bfunc\s+[A-Za-z_][A-Za-z0-9_]*", text[:pos]):
        p_open = text.find("(", fm.end())
        if p_open == -1 or p_open > pos:
            continue
        p_close = find_matching_delimiter(text, p_open, "(", ")")
        if p_close == -1 or p_close > pos:
            continue
        b_open = text.find("{", p_close)
        if b_open == -1 or b_open > pos:
            continue
        b_close = find_matching_delimiter(text, b_open, "{", "}")
        if b_close != -1 and b_close >= pos:
            best_start = fm.start()
    return best_start


def _resolve_local_swift_dict_keys(text: str, call_pos: int, var_name: str) -> list[str]:
    """Find string keys assigned to a local Swift dictionary variable in the enclosing function."""
    window_start = _find_enclosing_swift_func_start(text, call_pos)
    snippet = text[window_start:call_pos]

    keys: list[str] = []
    # Initial literal: `var properties: [String: ...] = [ ... ]`
    init_re = re.compile(rf"\b(?:let|var)\s+{re.escape(var_name)}\b[^=\n]*=\s*\[")
    for im in init_re.finditer(snippet):
        b_start = im.end() - 1
        b_end = find_matching_delimiter(snippet, b_start, "[", "]")
        if b_end != -1:
            keys.extend(extract_swift_dict_keys(snippet[b_start : b_end + 1]))

    # Subscript assignments: `properties["foo"] = ...`
    sub_re = re.compile(rf'\b{re.escape(var_name)}\s*\[\s*"([^"]+)"\s*\]\s*=')
    for sm in sub_re.finditer(snippet):
        keys.append(sm.group(1))

    return keys


# ---------------------------------------------------------------------------
# Rule 4: Registry Schema Validation
# ---------------------------------------------------------------------------


def _requires_slo_threshold(event_obj: dict[str, Any]) -> bool:
    category = str(event_obj.get("category") or "")
    if category in {"failure", "reliability", "diagnostics"}:
        return True
    name = str(event_obj.get("event_name") or "")
    return any(tok in name for tok in FAILURE_OR_RELIABILITY_NAME_TOKENS)


def validate_registry_schema(
    registry_data: Any, registry_rel_path: str
) -> tuple[list[Violation], dict[str, dict[str, Any]], set[str]]:
    violations: list[Violation] = []
    events_by_name: dict[str, dict[str, Any]] = {}
    forbidden_pii_keys: set[str] = set(MANDATORY_FORBIDDEN_PII_KEYS)

    def add_err(msg: str, event_name: str | None = None) -> None:
        violations.append(
            Violation(
                rule="telemetry_registry_schema_invalid",
                file=registry_rel_path,
                line=1,
                message=msg,
                surface="registry",
                event_name=event_name,
            )
        )

    if not isinstance(registry_data, dict):
        add_err("Registry root must be a JSON object.")
        return violations, events_by_name, forbidden_pii_keys

    schema_version = registry_data.get("schema_version")
    if not isinstance(schema_version, str) or not SEMVER_RE.fullmatch(schema_version):
        add_err("Registry `schema_version` must be a semantic version string (e.g. `1.0.0`).")

    raw_pii = registry_data.get("forbidden_pii_keys")
    if not isinstance(raw_pii, list) or not raw_pii:
        add_err("Registry `forbidden_pii_keys` must be a non-empty list of snake_case strings.")
    else:
        seen_pii: set[str] = set()
        for item in raw_pii:
            if not isinstance(item, str) or not SNAKE_CASE_RE.fullmatch(item):
                add_err(f"`forbidden_pii_keys` contains invalid non-snake_case key: {item!r}.")
            elif item in seen_pii:
                add_err(f"`forbidden_pii_keys` contains duplicate key: {item!r}.")
            else:
                seen_pii.add(item)
        missing_mandatory = sorted(MANDATORY_FORBIDDEN_PII_KEYS - seen_pii)
        if missing_mandatory:
            add_err(
                "`forbidden_pii_keys` is missing mandatory PII/content keys: "
                + ", ".join(missing_mandatory)
            )
        forbidden_pii_keys = seen_pii | set(MANDATORY_FORBIDDEN_PII_KEYS)

    raw_events = registry_data.get("events")
    if not isinstance(raw_events, list) or not raw_events:
        add_err("Registry `events` must be a non-empty list of event definition objects.")
        return violations, events_by_name, forbidden_pii_keys

    for idx, ev in enumerate(raw_events):
        if not isinstance(ev, dict):
            add_err(f"Event entry at index {idx} must be a JSON object.")
            continue

        ev_name = ev.get("event_name")
        if not isinstance(ev_name, str) or not SNAKE_CASE_RE.fullmatch(ev_name):
            add_err(
                f"Event entry at index {idx} has invalid `event_name` {ev_name!r} (must be strict snake_case)."
            )
            continue

        if ev_name in events_by_name:
            add_err(f"Duplicate `event_name` declared in registry: `{ev_name}`.", event_name=ev_name)
        else:
            events_by_name[ev_name] = ev

        surface = ev.get("surface")
        if surface not in VALID_SURFACES:
            add_err(
                f"Event `{ev_name}` has invalid `surface` {surface!r}; expected one of {sorted(VALID_SURFACES)}.",
                event_name=ev_name,
            )

        status = ev.get("status")
        if status not in VALID_STATUSES:
            add_err(
                f"Event `{ev_name}` has invalid `status` {status!r}; expected one of {sorted(VALID_STATUSES)}.",
                event_name=ev_name,
            )

        category = ev.get("category")
        if category is not None and category not in VALID_CATEGORIES:
            add_err(
                f"Event `{ev_name}` has invalid `category` {category!r}; expected one of {sorted(VALID_CATEGORIES)}.",
                event_name=ev_name,
            )

        owner_domain = ev.get("owner_domain")
        if not isinstance(owner_domain, str) or owner_domain not in VALID_OWNER_DOMAINS:
            add_err(
                f"Event `{ev_name}` has invalid `owner_domain` {owner_domain!r}; expected one of {sorted(VALID_OWNER_DOMAINS)}.",
                event_name=ev_name,
            )

        desc = ev.get("description")
        if not isinstance(desc, str) or len(desc.strip()) < 8:
            add_err(
                f"Event `{ev_name}` must declare a non-empty `description` (>= 8 chars).",
                event_name=ev_name,
            )

        req_props = ev.get("required_properties")
        allow_props = ev.get("allowed_properties")
        if not isinstance(req_props, list) or not all(
            isinstance(k, str) and SNAKE_CASE_RE.fullmatch(k) for k in req_props
        ):
            add_err(
                f"Event `{ev_name}` must declare `required_properties` as a list of snake_case strings.",
                event_name=ev_name,
            )
            req_props = []
        if not isinstance(allow_props, list) or not all(
            isinstance(k, str) and SNAKE_CASE_RE.fullmatch(k) for k in allow_props
        ):
            add_err(
                f"Event `{ev_name}` must declare `allowed_properties` as a list of snake_case strings.",
                event_name=ev_name,
            )
            allow_props = []

        if len(set(req_props)) != len(req_props):
            add_err(f"Event `{ev_name}` has duplicate keys in `required_properties`.", event_name=ev_name)
        if len(set(allow_props)) != len(allow_props):
            add_err(f"Event `{ev_name}` has duplicate keys in `allowed_properties`.", event_name=ev_name)

        missing_from_allowed = sorted(set(req_props) - set(allow_props))
        if missing_from_allowed:
            add_err(
                f"Event `{ev_name}` has `required_properties` not in `allowed_properties`: "
                + ", ".join(missing_from_allowed),
                event_name=ev_name,
            )

        pii_in_schema = sorted((set(req_props) | set(allow_props)) & forbidden_pii_keys)
        if pii_in_schema:
            add_err(
                f"Event `{ev_name}` declares forbidden PII key(s) in schema: " + ", ".join(pii_in_schema),
                event_name=ev_name,
            )

        slo = ev.get("slo_threshold")
        if _requires_slo_threshold(ev) and not isinstance(slo, dict):
            add_err(
                f"Failure/reliability event `{ev_name}` MUST declare a non-null `slo_threshold` object.",
                event_name=ev_name,
            )
        elif slo is not None:
            if not isinstance(slo, dict):
                add_err(f"Event `{ev_name}` `slo_threshold` must be an object or null.", event_name=ev_name)
            else:
                if not isinstance(slo.get("metric"), str) or not slo["metric"].strip():
                    add_err(f"Event `{ev_name}` `slo_threshold.metric` must be a non-empty string.", event_name=ev_name)
                if not isinstance(slo.get("window"), str) or not slo["window"].strip():
                    add_err(f"Event `{ev_name}` `slo_threshold.window` must be a non-empty string.", event_name=ev_name)
                if slo.get("severity") not in VALID_SEVERITIES:
                    add_err(
                        f"Event `{ev_name}` `slo_threshold.severity` must be one of {sorted(VALID_SEVERITIES)}.",
                        event_name=ev_name,
                    )
                has_numeric_bound = any(
                    isinstance(slo.get(k), (int, float)) and not isinstance(slo.get(k), bool)
                    for k in SLO_NUMERIC_THRESHOLD_KEYS
                )
                if not has_numeric_bound:
                    add_err(
                        f"Event `{ev_name}` `slo_threshold` must include at least one numeric threshold bound.",
                        event_name=ev_name,
                    )

    return violations, events_by_name, forbidden_pii_keys


# ---------------------------------------------------------------------------
# Full Governance Evaluation
# ---------------------------------------------------------------------------


def run_governance_check(repo_root: Path, registry_path: Path) -> dict[str, Any]:
    try:
        registry_rel = str(registry_path.relative_to(repo_root))
    except ValueError:
        registry_rel = str(registry_path)

    violations: list[Violation] = []

    if not registry_path.exists():
        violations.append(
            Violation(
                rule="telemetry_registry_schema_invalid",
                file=registry_rel,
                line=1,
                message=f"Telemetry registry file not found: {registry_rel}",
            )
        )
        return _build_report(violations, {}, [], [], [], set(MANDATORY_FORBIDDEN_PII_KEYS))

    try:
        registry_data = json.loads(registry_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        violations.append(
            Violation(
                rule="telemetry_registry_schema_invalid",
                file=registry_rel,
                line=exc.lineno,
                message=f"Invalid JSON in telemetry registry: {exc.msg}",
            )
        )
        return _build_report(violations, {}, [], [], [], set(MANDATORY_FORBIDDEN_PII_KEYS))

    # Rule 4: Registry Schema Validation
    schema_violations, events_by_name, forbidden_pii_keys = validate_registry_schema(
        registry_data, registry_rel
    )
    violations.extend(schema_violations)

    # Scan all 3 surfaces
    edge_calls, edge_props = scan_edge_workers(repo_root)
    django_calls, django_props = scan_django_backend(repo_root)
    ios_calls, ios_props, reliability_methods = scan_ios_telemetry(repo_root)

    all_calls = edge_calls + django_calls + ios_calls
    all_prop_sites = edge_props + django_props + ios_props

    # Rule 1: unregistered_telemetry_event (Zero "wild" ad-hoc events)
    active_emissions_by_event: dict[str, list[EmittedCall]] = {}
    for call in all_calls:
        reg_entry = events_by_name.get(call.event_name)
        if reg_entry is None:
            violations.append(
                Violation(
                    rule="unregistered_telemetry_event",
                    file=call.file,
                    line=call.line,
                    surface=call.surface,
                    event_name=call.event_name,
                    message=(
                        f"Wild unregistered telemetry event `{call.event_name}` emitted via "
                        f"`{call.source_kind}` on surface `{call.surface}`. Register it in "
                        f"`{registry_rel}` before emitting."
                    ),
                )
            )
            continue

        if reg_entry.get("surface") != call.surface:
            violations.append(
                Violation(
                    rule="unregistered_telemetry_event",
                    file=call.file,
                    line=call.line,
                    surface=call.surface,
                    event_name=call.event_name,
                    message=(
                        f"Telemetry event `{call.event_name}` emitted on surface `{call.surface}`, "
                        f"but `{registry_rel}` declares surface `{reg_entry.get('surface')}`."
                    ),
                )
            )
            continue

        if call.counts_as_active_production:
            active_emissions_by_event.setdefault(call.event_name, []).append(call)

    # Rule 2a: unused_active_telemetry_event (Zero dead active events)
    for ev_name, reg_entry in sorted(events_by_name.items()):
        if reg_entry.get("status") == "active":
            sites = active_emissions_by_event.get(ev_name, [])
            if not sites:
                violations.append(
                    Violation(
                        rule="unused_active_telemetry_event",
                        file=registry_rel,
                        line=1,
                        surface=str(reg_entry.get("surface", "registry")),
                        event_name=ev_name,
                        message=(
                            f"Active telemetry event `{ev_name}` (surface `{reg_entry.get('surface')}`) "
                            f"has 0 production emission call sites. Either wire it in production code "
                            f"or downgrade status to `planned`."
                        ),
                    )
                )

    # Rule 2b: unused_telemetry_emitter_method (Zero dead ReliabilityTelemetryEmitter.record* methods)
    for rm in reliability_methods:
        if len(rm.production_callers) == 0:
            violations.append(
                Violation(
                    rule="unused_telemetry_emitter_method",
                    file=rm.file,
                    line=rm.line,
                    surface="ios",
                    event_name=rm.emitted_events[0] if rm.emitted_events else None,
                    message=(
                        f"`ReliabilityTelemetryEmitter.{rm.method_name}(...)` has 0 production callers "
                        f"outside `ReliabilityTelemetry.swift` and `Tests/`. Never leave dead telemetry "
                        f"emitter helpers unwired."
                    ),
                )
            )

    # Rule 3: telemetry_pii_key_violation (Zero PII/raw-content keys)
    seen_pii_violations: set[tuple[str, int, str]] = set()
    for site in all_prop_sites:
        for prop_key in site.keys:
            normalized = prop_key.strip().lower()
            if normalized in forbidden_pii_keys:
                dedupe = (site.file, site.line, normalized)
                if dedupe in seen_pii_violations:
                    continue
                seen_pii_violations.add(dedupe)
                violations.append(
                    Violation(
                        rule="telemetry_pii_key_violation",
                        file=site.file,
                        line=site.line,
                        surface=site.surface,
                        event_name=site.event_name,
                        key=prop_key,
                        message=(
                            f"Forbidden PII/content telemetry property key `{prop_key}` detected "
                            f"on surface `{site.surface}`"
                            + (f" (event `{site.event_name}`)" if site.event_name else "")
                            + ". Replace with privacy-safe aggregate keys (e.g. `domain_host`, `error_code`)."
                        ),
                    )
                )

    return _build_report(
        violations,
        events_by_name,
        all_calls,
        all_prop_sites,
        reliability_methods,
        forbidden_pii_keys,
    )


def _build_report(
    violations: list[Violation],
    events_by_name: dict[str, dict[str, Any]],
    all_calls: list[EmittedCall],
    all_prop_sites: list[PropertyDictSite],
    reliability_methods: list[ReliabilityMethodInfo],
    forbidden_pii_keys: set[str],
) -> dict[str, Any]:
    counts_by_surface: dict[str, dict[str, int]] = {
        s: {"active": 0, "planned": 0, "total": 0} for s in sorted(VALID_SURFACES)
    }
    slo_backed_count = 0
    for ev in events_by_name.values():
        surface = ev.get("surface")
        status = ev.get("status")
        if surface in counts_by_surface:
            counts_by_surface[surface]["total"] += 1
            if status in ("active", "planned"):
                counts_by_surface[surface][status] += 1
        if isinstance(ev.get("slo_threshold"), dict):
            slo_backed_count += 1

    violations_by_rule: dict[str, int] = {}
    for v in violations:
        violations_by_rule[v.rule] = violations_by_rule.get(v.rule, 0) + 1

    return {
        "ok": len(violations) == 0,
        "summary": {
            "registered_events_total": len(events_by_name),
            "active_events_total": sum(1 for e in events_by_name.values() if e.get("status") == "active"),
            "planned_events_total": sum(1 for e in events_by_name.values() if e.get("status") == "planned"),
            "slo_backed_events_total": slo_backed_count,
            "by_surface": counts_by_surface,
            "production_emission_sites_scanned": sum(1 for c in all_calls if c.counts_as_active_production),
            "property_dictionaries_scanned": len(all_prop_sites),
            "reliability_emitter_methods_total": len(reliability_methods),
            "reliability_emitter_methods_wired": sum(1 for m in reliability_methods if m.production_callers),
            "forbidden_pii_keys_count": len(forbidden_pii_keys),
            "violations_total": len(violations),
            "violations_by_rule": violations_by_rule,
        },
        "reliability_methods": [asdict(m) for m in reliability_methods],
        "violations": [asdict(v) for v in violations],
    }


def format_summary(report: dict[str, Any]) -> str:
    s = report["summary"]
    lines = [
        "=== ReaderPod Mandatory Telemetry Governance Summary ===",
        (
            f"Registered events : {s['registered_events_total']} total "
            f"({s['active_events_total']} active, {s['planned_events_total']} planned, "
            f"{s['slo_backed_events_total']} with SLO thresholds)"
        ),
    ]
    for surface in ("ios", "edge", "django"):
        c = s["by_surface"][surface]
        lines.append(f"  - {surface:6s} : {c['active']} active / {c['planned']} planned ({c['total']} total)")
    lines.extend(
        [
            (
                f"Call sites scanned: {s['production_emission_sites_scanned']} active emission sites, "
                f"{s['property_dictionaries_scanned']} property dictionaries"
            ),
            (
                f"ReliabilityEmitter: {s['reliability_emitter_methods_wired']}/{s['reliability_emitter_methods_total']} "
                "`record*` methods wired in production"
            ),
            f"Forbidden PII keys: {s['forbidden_pii_keys_count']} enforced",
            f"Violations        : {s['violations_total']}",
        ]
    )
    if report["ok"]:
        lines.append("PASS: All 4 mandatory telemetry governance rules satisfied (0 violations).")
    else:
        lines.append("FAIL: Telemetry governance violations detected:")
        for v in report["violations"]:
            lines.append(f"  - [{v['rule']}] {v['file']}:{v['line']} — {v['message']}")
    return "\n".join(lines)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Enforce ReaderPod Big-Tech Mandatory Telemetry Governance rules."
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Run all 4 telemetry governance rules and exit 1 on any violation.",
    )
    parser.add_argument(
        "--summary",
        action="store_true",
        help="Print a human-readable telemetry inventory and compliance summary.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit the full telemetry governance report as JSON to stdout.",
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=None,
        help="Override repository root directory (defaults to parent of scripts/).",
    )
    parser.add_argument(
        "--registry",
        type=Path,
        default=None,
        help="Override path to shared/telemetry-registry.json.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    repo_root = (args.repo_root or Path(__file__).resolve().parent.parent).resolve()
    registry_path = (args.registry or (repo_root / "shared" / "telemetry-registry.json")).resolve()

    if not repo_root.exists():
        print(f"ERROR: Repository root does not exist: {repo_root}", file=sys.stderr)
        return 2

    report = run_governance_check(repo_root, registry_path)

    if args.json:
        print(json.dumps(report, indent=2))
    elif args.summary or not args.check:
        print(format_summary(report))
    else:
        # --check only
        if report["ok"]:
            s = report["summary"]
            print(
                f"PASS: Telemetry governance verified {s['active_events_total']} active / "
                f"{s['planned_events_total']} planned events across iOS/Edge/Django "
                f"({s['reliability_emitter_methods_wired']}/{s['reliability_emitter_methods_total']} "
                f"ReliabilityTelemetry methods wired, 0 violations)."
            )
        else:
            print(format_summary(report), file=sys.stderr)

    if args.check and not report["ok"]:
        return 1
    if not args.check and not args.summary and not args.json and not report["ok"]:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
