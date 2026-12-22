#!/usr/bin/env python3
"""Mechanical Performance Architecture Guard (Pillar 1 — Monotonic Ratchet).

Statically inspects Django backend Python modules under `backend/apps/` (using
Python's `ast` module — never brittle regex on Python code) and Cloudflare
Worker TypeScript modules under `infra/workers/` and `infra/workflows/` to
block high-severity performance anti-patterns BEFORE merge:

1. `direct_boto3_client`:
   Calling `boto3.client(...)` outside an approved central singleton module
   (`backend/apps/library/storage.py`, `backend/apps/core/r2_client.py`,
   `backend/apps/core/storage.py`). Each uncached `boto3.client()` parses
   botocore service JSON and creates a new urllib3 connection pool.
   Escape hatch: `# perf-allow: boto3-singleton`

2. `io_inside_atomic_tx`:
   Calling R2/S3/HTTP I/O (`delete_object`, `put_object`, `get_object`,
   `copy_object`, `delete_prefix`, `_purge_r2_prefixes_for_user`,
   `read_article_content`, `write_article_content`, `httpx.*`,
   `urllib.request.*`) inside a `with transaction.atomic():` block or
   `@transaction.atomic`-decorated function, unless deferred inside a
   `transaction.on_commit(...)` callback. Holding Postgres locks/connections
   open across network RTT starves connection pools under load.
   Escape hatch: `# perf-allow: io-in-tx`

3. `undeferred_content_json`:
   Calling `.select_related(... "article" ...)` (or `"library_item__article"`)
   without `.defer(... "content_json" ...)` or `.only(...)` in the same fluent
   queryset chain, which pulls large TOASTed `content_json` payloads over the
   wire on list/metadata queries.
   Escape hatch: `# perf-allow: content-json-required`

4. `loop_save_or_create`:
   Calling `.save()`, `.create()`, or `.update_or_create()` directly inside a
   `for` loop in hot API/service modules instead of `bulk_create`,
   `bulk_update`, or set-based `.update()`.
   Escape hatch: `# perf-allow: loop-write-bounded`

5. `worker_hardcoded_primary_container`:
   Calling `getContainer(..., "primary")` in `infra/workers/` or
   `infra/workflows/` outside the approved leader-only allowlist, which funnels
   stateless traffic onto a single Durable Object container instance.
   Escape hatch: `// perf-allow: primary-container-leader`

Monotonic Ratchet:
  `--check` compares current findings per `(rule, file)` against
  `docs/governance/perf-guard-baseline.json`.
  - Any `(rule, file)` whose count exceeds its baseline count (including any
    brand-new file with baseline count 0) FAILS with exit code 1.
  - Lower counts PASS and are reported as debt burned down.

Usage:
  python3 scripts/perf-architecture-guard.py --check
  python3 scripts/perf-architecture-guard.py --check --summary
  python3 scripts/perf-architecture-guard.py --write-baseline
"""

from __future__ import annotations

import argparse
import ast
import json
import re
import sys
from collections import defaultdict
from dataclasses import dataclass
from datetime import date, datetime, timezone
from pathlib import Path
from typing import Any

BASELINE_SCHEMA_VERSION = "1.0.0"
DEFAULT_BASELINE_REL = Path("docs/governance/perf-guard-baseline.json")

RULE_IDS: tuple[str, ...] = (
    "python_syntax_error",
    "temp_patch_expired_or_malformed",
    "direct_boto3_client",
    "io_inside_atomic_tx",
    "undeferred_content_json",
    "loop_save_or_create",
    "worker_hardcoded_primary_container",
    "read_path_sync_saas_rpc",
    "edge_asset_django_hop",
)

# Rules that can NEVER be exempted via baseline JSON (always exit 1 on any violation).
NON_BASELINEABLE_RULES: frozenset[str] = frozenset(
    {
        "python_syntax_error",
        "temp_patch_expired_or_malformed",
    }
)

RULE_REMEDIATION: dict[str, str] = {
    "python_syntax_error": (
        "Fix the Python syntax error so the AST performance guard can parse and inspect the file."
    ),
    "temp_patch_expired_or_malformed": (
        "Every temporary mitigation MUST use exact syntax `TEMP-PATCH(expires=YYYY-MM-DD, issue=#<digits>)` "
        "with a valid non-expired ISO date. Replace expired patches with the root-cause architectural fix "
        "tracked in the linked GitHub Issue."
    ),
    "direct_boto3_client": (
        "Reuse the cached thread-safe R2/S3 singleton in `backend/apps/library/storage.py` "
        "(or approved central R2 client module) instead of instantiating `boto3.client(...)` directly."
    ),
    "io_inside_atomic_tx": (
        "Move R2/S3/HTTP I/O outside `transaction.atomic()` or register it inside "
        "`transaction.on_commit(...)` so Postgres locks/connections are never held across network I/O."
    ),
    "undeferred_content_json": (
        "Chain `.defer('article__content_json')` (or `.only(...)`) on `.select_related('article')` "
        "queries, or annotate `# perf-allow: content-json-required` when full JSON is genuinely needed."
    ),
    "loop_save_or_create": (
        "Replace per-iteration `.save()` / `.create()` / `.update_or_create()` inside `for` loops "
        "with `bulk_create`, `bulk_update`, or set-based `.update()`."
    ),
    "worker_hardcoded_primary_container": (
        "Route stateless Django requests through the pooled container selector rather than "
        "hardcoding `getContainer(..., \"primary\")` (or annotate leader-only calls with "
        "`// perf-allow: primary-container-leader`)."
    ),
    "read_path_sync_saas_rpc": (
        "Never invoke synchronous RevenueCat (`api.revenuecat.com` / `fetchRevenueCat*` / "
        "`verifiedRevenueCatMembership`) from read-path/router modules. Serve cached entitlement "
        "state via the designated quota/membership Durable Object or webhook sync module."
    ),
    "edge_asset_django_hop": (
        "Pure-Edge avatar, media proxy, and publisher-asset handlers MUST serve strictly from R2 / "
        "Edge Cache without calling `getContainer(...)` or `DJANGO_BACKEND`."
    ),
}

APPROVED_BOTO3_SINGLETON_FILES: frozenset[str] = frozenset(
    {
        "backend/apps/library/storage.py",
        "backend/apps/core/r2_client.py",
        "backend/apps/core/storage.py",
    }
)

APPROVED_PRIMARY_CONTAINER_FILES: frozenset[str] = frozenset()

APPROVED_SAAS_RPC_FILES: frozenset[str] = frozenset(
    {
        "infra/workers/user-quota-do.ts",
        "infra/workers/revenuecat-membership.ts",
        "backend/apps/accounts/webhooks.py",
        "backend/apps/accounts/revenuecat.py",
        "backend/apps/sync/webhooks.py",
    }
)

TEMP_PATCH_TOKEN_RE = re.compile(r"\bTEMP-PATCH\b")
TEMP_PATCH_EXACT_RE = re.compile(
    r"\bTEMP-PATCH\(expires=(\d{4}-\d{2}-\d{2}),\s*issue=#([1-9]\d*)\)"
)

SYNC_SAAS_RPC_RE = re.compile(
    r"""(?:api\.revenuecat\.com|\bfetchRevenueCat[A-Za-z0-9_]*\s*\(|\bverifiedRevenueCatMembership\s*\()"""
)

PURE_EDGE_ASSET_HANDLER_RE = re.compile(
    r"""\bexport\s+(?:async\s+)?function\s+(handleAuthorAvatarServe|handlePublisherAssetServe|handleMediaImageProxy|handleImageProxy)\s*\("""
)
DJANGO_HOP_IN_EDGE_ASSET_RE = re.compile(r"""\b(?:getContainer\s*\(|DJANGO_BACKEND\b)""")

IO_METHOD_NAMES: frozenset[str] = frozenset(
    {
        "delete_object",
        "put_object",
        "get_object",
        "copy_object",
        "delete_prefix",
        "_purge_r2_prefixes_for_user",
        "read_article_content",
        "write_article_content",
    }
)

HTTPX_IO_ATTRS: frozenset[str] = frozenset(
    {
        "get",
        "post",
        "put",
        "patch",
        "delete",
        "head",
        "options",
        "request",
        "stream",
        "Client",
        "AsyncClient",
    }
)

URLLIB_REQUEST_ATTRS: frozenset[str] = frozenset(
    {
        "urlopen",
        "urlretrieve",
        "build_opener",
    }
)

ARTICLE_SELECT_RELATED_TARGETS: frozenset[str] = frozenset(
    {
        "article",
        "library_item__article",
    }
)

LOOP_WRITE_METHODS: frozenset[str] = frozenset(
    {
        "save",
        "create",
        "update_or_create",
    }
)

PRIMARY_CONTAINER_RE = re.compile(
    r"""\bgetContainer\s*\([^;{}]*?,\s*(["'])primary\1\s*,?\s*\)""",
    re.MULTILINE | re.DOTALL,
)


@dataclass(frozen=True, order=True)
class Finding:
    rule: str
    file: str
    line: int
    detail: str


def _has_allow_marker(lines: list[str], lineno: int, marker: str) -> bool:
    """Check current line or immediately preceding line for an explicit allow annotation."""
    for idx in (lineno - 1, lineno - 2):
        if 0 <= idx < len(lines) and marker in lines[idx]:
            return True
    return False


def _has_allow_marker_range(
    lines: list[str], start_line: int, end_line: int, marker: str
) -> bool:
    """Check preceding line and all lines spanning an AST expression for an allow marker."""
    first = max(0, start_line - 2)
    last = min(len(lines), max(start_line, end_line))
    for idx in range(first, last):
        if marker in lines[idx]:
            return True
    return False


def _dotted_name(node: ast.AST) -> str:
    """Resolve simple Attribute/Name chains like `httpx.get` or `urllib.request.urlopen`."""
    parts: list[str] = []
    cur: ast.AST | None = node
    while isinstance(cur, ast.Attribute):
        parts.append(cur.attr)
        cur = cur.value
    if isinstance(cur, ast.Name):
        parts.append(cur.id)
        return ".".join(reversed(parts))
    return ""


def _is_transaction_atomic_expr(node: ast.AST) -> bool:
    """Match `transaction.atomic`, `transaction.atomic(...)`, `atomic`, `atomic(...)`."""
    target = node.func if isinstance(node, ast.Call) else node
    name = _dotted_name(target)
    return name in {"transaction.atomic", "django.db.transaction.atomic", "atomic"}


def _is_transaction_on_commit_call(node: ast.Call) -> bool:
    name = _dotted_name(node.func)
    return name in {"transaction.on_commit", "django.db.transaction.on_commit", "on_commit"}


def _collect_boto3_aliases(tree: ast.AST) -> tuple[set[str], set[str]]:
    """Collect module aliases for `import boto3 [as b]` and direct `from boto3 import client [as c]`."""
    module_aliases: set[str] = {"boto3"}
    client_aliases: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                if alias.name == "boto3":
                    module_aliases.add(alias.asname or "boto3")
        elif isinstance(node, ast.ImportFrom) and node.module == "boto3":
            for alias in node.names:
                if alias.name == "client":
                    client_aliases.add(alias.asname or "client")
    return module_aliases, client_aliases


def _is_boto3_client_call(
    node: ast.Call,
    module_aliases: set[str],
    client_aliases: set[str],
) -> bool:
    if isinstance(node.func, ast.Name) and node.func.id in client_aliases:
        return True
    dotted = _dotted_name(node.func)
    if "." in dotted:
        head, tail = dotted.split(".", 1)
        if head in module_aliases and tail == "client":
            return True
    return False


def _io_call_description(node: ast.Call) -> str | None:
    """Return a human-readable label if `node` is a network/R2/S3 I/O call."""
    if isinstance(node.func, ast.Attribute):
        attr = node.func.attr
        if attr in IO_METHOD_NAMES:
            return f"{_dotted_name(node.func) or f'*.{attr}'}(...)"
    elif isinstance(node.func, ast.Name):
        if node.func.id in IO_METHOD_NAMES:
            return f"{node.func.id}(...)"

    dotted = _dotted_name(node.func)
    if dotted.startswith("httpx."):
        tail = dotted.split(".", 1)[1]
        if tail in HTTPX_IO_ATTRS:
            return f"{dotted}(...)"
    if dotted.startswith("urllib.request."):
        tail = dotted.split(".", 2)[2]
        if tail in URLLIB_REQUEST_ATTRS:
            return f"{dotted}(...)"
    return None


def _collect_on_commit_callback_names(stmts: list[ast.stmt]) -> set[str]:
    """Find local function names passed to `transaction.on_commit(fn)` within a block."""
    names: set[str] = set()
    for stmt in stmts:
        for sub in ast.walk(stmt):
            if isinstance(sub, ast.Call) and _is_transaction_on_commit_call(sub):
                if sub.args and isinstance(sub.args[0], ast.Name):
                    names.add(sub.args[0].id)
                for kw in sub.keywords:
                    if kw.arg == "func" and isinstance(kw.value, ast.Name):
                        names.add(kw.value.id)
    return names


def _build_parent_map(tree: ast.AST) -> dict[ast.AST, ast.AST]:
    parents: dict[ast.AST, ast.AST] = {}
    for parent in ast.walk(tree):
        for child in ast.iter_child_nodes(parent):
            parents[child] = parent
    return parents


def _string_args(call: ast.Call) -> list[str]:
    out: list[str] = []
    for arg in call.args:
        if isinstance(arg, ast.Constant) and isinstance(arg.value, str):
            out.append(arg.value)
    return out


def _chain_has_defer_or_only_excluding_content_json(
    select_call: ast.Call,
    parents: dict[ast.AST, ast.AST],
) -> tuple[bool, int, int]:
    """Inspect the full fluent queryset call chain containing `select_call`.

    Returns `(is_safe, chain_start_line, chain_end_line)`.
    """
    # Ascend to the outermost fluent call/attribute expression.
    root: ast.AST = select_call
    while True:
        parent = parents.get(root)
        if isinstance(parent, ast.Attribute) and parent.value is root:
            root = parent
            continue
        if isinstance(parent, ast.Call) and parent.func is root:
            root = parent
            continue
        break

    start_line = getattr(root, "lineno", select_call.lineno)
    end_line = getattr(root, "end_lineno", select_call.lineno) or select_call.lineno

    # Walk down the fluent chain along `.func.value` links (not unrelated sub-expressions).
    cur: ast.AST | None = root
    while cur is not None:
        if isinstance(cur, ast.Call) and isinstance(cur.func, ast.Attribute):
            method = cur.func.attr
            if method == "defer":
                deferred = _string_args(cur)
                if any(
                    field == "content_json" or field.endswith("__content_json")
                    for field in deferred
                ):
                    return True, start_line, end_line
            elif method == "only":
                only_fields = _string_args(cur)
                requests_content_json = any(
                    field == "content_json" or field.endswith("__content_json")
                    for field in only_fields
                )
                if only_fields and not requests_content_json:
                    return True, start_line, end_line
            cur = cur.func.value
        elif isinstance(cur, ast.Attribute):
            cur = cur.value
        else:
            break

    return False, start_line, end_line


class _PythonPerfVisitor(ast.NodeVisitor):
    """Single-file AST analyzer for Rules 1–4."""

    def __init__(
        self,
        rel_path: str,
        lines: list[str],
        parents: dict[ast.AST, ast.AST],
        *,
        is_hot_service_or_api: bool,
        boto3_module_aliases: set[str],
        boto3_client_aliases: set[str],
    ) -> None:
        self.rel_path = rel_path
        self.lines = lines
        self.parents = parents
        self.is_hot_service_or_api = is_hot_service_or_api
        self.boto3_module_aliases = boto3_module_aliases
        self.boto3_client_aliases = boto3_client_aliases
        self.findings: list[Finding] = []
        self._atomic_depth = 0
        self._on_commit_depth = 0
        self._loop_depth = 0
        self._on_commit_fn_stack: list[set[str]] = []

    def _is_registered_on_commit_fn(self, name: str) -> bool:
        return any(name in scope for scope in self._on_commit_fn_stack)

    def _visit_function(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        # Check if this local function is explicitly registered with `transaction.on_commit(fn)`
        # in an enclosing atomic block.
        is_on_commit_cb = self._atomic_depth > 0 and self._is_registered_on_commit_fn(node.name)
        has_atomic_decorator = any(
            _is_transaction_atomic_expr(dec) for dec in node.decorator_list
        )

        # Nested function definitions do not inherit enclosing `for`-loop execution count directly.
        saved_loop_depth = self._loop_depth
        self._loop_depth = 0

        if has_atomic_decorator:
            self._atomic_depth += 1
        if is_on_commit_cb:
            self._on_commit_depth += 1

        self._on_commit_fn_stack.append(_collect_on_commit_callback_names(node.body))
        try:
            for dec in node.decorator_list:
                self.visit(dec)
            for stmt in node.body:
                self.visit(stmt)
        finally:
            self._on_commit_fn_stack.pop()
            if is_on_commit_cb:
                self._on_commit_depth -= 1
            if has_atomic_decorator:
                self._atomic_depth -= 1
            self._loop_depth = saved_loop_depth

    def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
        self._visit_function(node)

    def visit_AsyncFunctionDef(self, node: ast.AsyncFunctionDef) -> None:
        self._visit_function(node)

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        saved_loop_depth = self._loop_depth
        self._loop_depth = 0
        try:
            self.generic_visit(node)
        finally:
            self._loop_depth = saved_loop_depth

    def visit_With(self, node: ast.With) -> None:
        self._visit_with(node)

    def visit_AsyncWith(self, node: ast.AsyncWith) -> None:
        self._visit_with(node)

    def _visit_with(self, node: ast.With | ast.AsyncWith) -> None:
        enters_atomic = any(
            _is_transaction_atomic_expr(item.context_expr) for item in node.items
        )
        for item in node.items:
            self.visit(item.context_expr)
            if item.optional_vars is not None:
                self.visit(item.optional_vars)
        if enters_atomic:
            self._atomic_depth += 1
            self._on_commit_fn_stack.append(_collect_on_commit_callback_names(node.body))
        try:
            for stmt in node.body:
                self.visit(stmt)
        finally:
            if enters_atomic:
                self._on_commit_fn_stack.pop()
                self._atomic_depth -= 1

    def visit_For(self, node: ast.For) -> None:
        self._visit_for(node)

    def visit_AsyncFor(self, node: ast.AsyncFor) -> None:
        self._visit_for(node)

    def _visit_for(self, node: ast.For | ast.AsyncFor) -> None:
        self.visit(node.iter)
        self.visit(node.target)
        self._loop_depth += 1
        try:
            for stmt in node.body:
                self.visit(stmt)
        finally:
            self._loop_depth -= 1
        for stmt in node.orelse:
            self.visit(stmt)

    def visit_Call(self, node: ast.Call) -> None:
        # Rule 1: direct_boto3_client
        if _is_boto3_client_call(node, self.boto3_module_aliases, self.boto3_client_aliases):
            if (
                self.rel_path not in APPROVED_BOTO3_SINGLETON_FILES
                and not _has_allow_marker(self.lines, node.lineno, "perf-allow: boto3-singleton")
            ):
                self.findings.append(
                    Finding(
                        rule="direct_boto3_client",
                        file=self.rel_path,
                        line=node.lineno,
                        detail="Direct `boto3.client(...)` outside approved singleton module",
                    )
                )

        # Rule 2: io_inside_atomic_tx
        if self._atomic_depth > 0 and self._on_commit_depth == 0:
            io_desc = _io_call_description(node)
            if io_desc is not None and not _has_allow_marker(
                self.lines, node.lineno, "perf-allow: io-in-tx"
            ):
                self.findings.append(
                    Finding(
                        rule="io_inside_atomic_tx",
                        file=self.rel_path,
                        line=node.lineno,
                        detail=f"External/R2 I/O `{io_desc}` called inside `transaction.atomic()`",
                    )
                )

        # Rule 3: undeferred_content_json
        if isinstance(node.func, ast.Attribute) and node.func.attr == "select_related":
            targets = [s for s in _string_args(node) if s in ARTICLE_SELECT_RELATED_TARGETS]
            if targets:
                is_safe, start_line, end_line = _chain_has_defer_or_only_excluding_content_json(
                    node, self.parents
                )
                if not is_safe and not _has_allow_marker_range(
                    self.lines, start_line, end_line, "perf-allow: content-json-required"
                ):
                    joined = ", ".join(repr(t) for t in targets)
                    self.findings.append(
                        Finding(
                            rule="undeferred_content_json",
                            file=self.rel_path,
                            line=node.lineno,
                            detail=(
                                f"`.select_related({joined})` without `.defer('...content_json')` "
                                "or `.only(...)`"
                            ),
                        )
                    )

        # Rule 4: loop_save_or_create
        if (
            self.is_hot_service_or_api
            and self._loop_depth > 0
            and isinstance(node.func, ast.Attribute)
            and node.func.attr in LOOP_WRITE_METHODS
            and not _has_allow_marker(self.lines, node.lineno, "perf-allow: loop-write-bounded")
        ):
            self.findings.append(
                Finding(
                    rule="loop_save_or_create",
                    file=self.rel_path,
                    line=node.lineno,
                    detail=f"ORM write `.{node.func.attr}(...)` called inside a `for` loop",
                )
            )

        # Handle `transaction.on_commit(...)`: exempt ONLY deferred `ast.Lambda` bodies
        # (local `def` callbacks are exempted via `_collect_on_commit_callback_names`).
        # Eager calls passed directly as arguments (e.g. `transaction.on_commit(store.delete_object("k"))`)
        # execute immediately inside the transaction and MUST still trigger `io_inside_atomic_tx`.
        if _is_transaction_on_commit_call(node):
            self.visit(node.func)
            for expr in [*node.args, *(kw.value for kw in node.keywords)]:
                if isinstance(expr, ast.Lambda):
                    # Lambda default values evaluate eagerly inside the transaction.
                    for default_expr in expr.args.defaults:
                        self.visit(default_expr)
                    for kw_default in expr.args.kw_defaults:
                        if kw_default is not None:
                            self.visit(kw_default)
                    self._on_commit_depth += 1
                    try:
                        self.visit(expr.body)
                    finally:
                        self._on_commit_depth -= 1
                else:
                    self.visit(expr)
            return

        self.generic_visit(node)


def _should_scan_python_file(rel_path: str) -> bool:
    parts = Path(rel_path).parts
    if "__pycache__" in parts or "migrations" in parts or "tests" in parts:
        return False
    filename = Path(rel_path).name
    if filename.startswith("test_") or filename.endswith("_test.py"):
        return False
    return True


def _is_hot_service_or_api_file(rel_path: str) -> bool:
    parts = Path(rel_path).parts
    if "management" in parts:
        return False
    return True


def inspect_temp_patch_markers(
    rel_path: str,
    lines: list[str],
    *,
    today_utc: date,
) -> list[Finding]:
    """Validate EVERY `TEMP-PATCH` occurrence on each line for exact format and non-expiry."""
    findings: list[Finding] = []
    for idx, line in enumerate(lines, start=1):
        for token_match in TEMP_PATCH_TOKEN_RE.finditer(line):
            match = TEMP_PATCH_EXACT_RE.match(line, token_match.start())
            if not match:
                findings.append(
                    Finding(
                        rule="temp_patch_expired_or_malformed",
                        file=rel_path,
                        line=idx,
                        detail=(
                            "Malformed `TEMP-PATCH` marker — required exact syntax: "
                            "`TEMP-PATCH(expires=YYYY-MM-DD, issue=#<digits>)`"
                        ),
                    )
                )
                continue

            raw_date, issue_num = match.group(1), match.group(2)
            try:
                expires_on = date.fromisoformat(raw_date)
            except ValueError:
                findings.append(
                    Finding(
                        rule="temp_patch_expired_or_malformed",
                        file=rel_path,
                        line=idx,
                        detail=(
                            f"Invalid ISO expiry date `{raw_date}` in "
                            f"`TEMP-PATCH(expires={raw_date}, issue=#{issue_num})`"
                        ),
                    )
                )
                continue

            if expires_on < today_utc:
                findings.append(
                    Finding(
                        rule="temp_patch_expired_or_malformed",
                        file=rel_path,
                        line=idx,
                        detail=(
                            f"Expired `TEMP-PATCH` (expires={raw_date} < today={today_utc.isoformat()}, "
                            f"issue=#{issue_num}) — replace with permanent root-cause fix"
                        ),
                    )
                )
    return findings


def _skip_ts_balanced(code_only: str, open_idx: int, open_ch: str, close_ch: str) -> int | None:
    """Return index immediately after the matching `close_ch` for `code_only[open_idx] == open_ch`."""
    n = len(code_only)
    if open_idx < 0 or open_idx >= n or code_only[open_idx] != open_ch:
        return None
    depth = 0
    in_string: str | None = None
    i = open_idx
    while i < n:
        ch = code_only[i]
        if in_string is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_string:
                in_string = None
            i += 1
            continue
        if ch in {'"', "'", "`"}:
            in_string = ch
            i += 1
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return None


def _extract_braced_function_span(code_only: str, lparen_idx: int) -> tuple[int, int] | None:
    """Locate the actual `{ ... }` body span for a TS function whose parameter `(` is at `lparen_idx`.

    Correctly skips balanced `(...)` parameter lists (including default `= {}` values and inline
    object parameter types) as well as optional TypeScript return type annotations (`: Promise<...>`
    or inline object return types `: { ok: boolean }`).
    """
    after_params = _skip_ts_balanced(code_only, lparen_idx, "(", ")")
    if after_params is None:
        return None

    n = len(code_only)
    i = after_params
    while i < n and code_only[i].isspace():
        i += 1
    if i >= n:
        return None

    if code_only[i] == "{":
        end_idx = _skip_ts_balanced(code_only, i, "{", "}")
        return (i, end_idx) if end_idx is not None else None

    # Optional TypeScript return type annotation starting with `:`
    if code_only[i] != ":":
        return None

    i += 1
    angle_depth = 0
    paren_depth = 0
    bracket_depth = 0
    expect_type = True
    in_string: str | None = None

    while i < n:
        ch = code_only[i]
        nxt = code_only[i + 1] if i + 1 < n else ""
        if in_string is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_string:
                in_string = None
                expect_type = False
            i += 1
            continue
        if ch in {'"', "'", "`"}:
            in_string = ch
            i += 1
            continue
        if ch.isspace():
            i += 1
            continue
        if ch == "=" and nxt == ">":
            expect_type = True
            i += 2
            continue
        if ch == "<":
            angle_depth += 1
            expect_type = True
            i += 1
            continue
        if ch == ">":
            if angle_depth > 0:
                angle_depth -= 1
            expect_type = False
            i += 1
            continue
        if ch == "(":
            paren_depth += 1
            expect_type = True
            i += 1
            continue
        if ch == ")":
            if paren_depth > 0:
                paren_depth -= 1
            expect_type = False
            i += 1
            continue
        if ch == "[":
            bracket_depth += 1
            expect_type = True
            i += 1
            continue
        if ch == "]":
            if bracket_depth > 0:
                bracket_depth -= 1
            expect_type = False
            i += 1
            continue
        if ch in {"|", "&", ":", "?"}:
            expect_type = True
            i += 1
            continue
        if ch == "{" and angle_depth == 0 and paren_depth == 0 and bracket_depth == 0:
            end_idx = _skip_ts_balanced(code_only, i, "{", "}")
            if end_idx is None:
                return None
            if expect_type:
                # Inline object return type literal (e.g. `: { ok: boolean } { body }`)
                i = end_idx
                expect_type = False
                continue
            return (i, end_idx)
        if ch == ";":
            # Ambient/overload declaration with no body
            return None
        if ch.isalpha() or ch in {"_", "$"}:
            start = i
            while i < n and (code_only[i].isalnum() or code_only[i] in {"_", "$"}):
                i += 1
            ident = code_only[start:i]
            expect_type = ident in {"extends", "is", "asserts", "keyof", "typeof", "readonly", "infer"}
            continue
        expect_type = False
        i += 1

    return None


def inspect_python_file(path: Path, repo_root: Path, *, today_utc: date) -> list[Finding]:
    rel_path = path.relative_to(repo_root).as_posix()
    source = path.read_text(encoding="utf-8")
    lines = source.splitlines()
    findings = inspect_temp_patch_markers(rel_path, lines, today_utc=today_utc)
    try:
        tree = ast.parse(source, filename=rel_path)
    except SyntaxError as exc:
        findings.append(
            Finding(
                rule="python_syntax_error",
                file=rel_path,
                line=exc.lineno or 1,
                detail=f"SyntaxError parsing Python module: {exc}",
            )
        )
        return findings

    parents = _build_parent_map(tree)
    boto3_module_aliases, boto3_client_aliases = _collect_boto3_aliases(tree)
    visitor = _PythonPerfVisitor(
        rel_path=rel_path,
        lines=lines,
        parents=parents,
        is_hot_service_or_api=_is_hot_service_or_api_file(rel_path),
        boto3_module_aliases=boto3_module_aliases,
        boto3_client_aliases=boto3_client_aliases,
    )
    visitor.visit(tree)
    findings.extend(visitor.findings)

    # Fitness function: read_path_sync_saas_rpc in Python backend outside approved webhook/billing modules
    if rel_path not in APPROVED_SAAS_RPC_FILES:
        for idx, line in enumerate(lines, start=1):
            code_part = line.split("#", 1)[0]
            if SYNC_SAAS_RPC_RE.search(code_part) and not _has_allow_marker(
                lines, idx, "perf-allow: saas-rpc-cached"
            ):
                findings.append(
                    Finding(
                        rule="read_path_sync_saas_rpc",
                        file=rel_path,
                        line=idx,
                        detail=(
                            "Synchronous RevenueCat SaaS RPC outside approved quota/membership/"
                            "webhook module"
                        ),
                    )
                )

    return findings


def _strip_ts_comments_preserving_lines(source: str) -> str:
    """Replace TS single-line and block comments with spaces while preserving line numbers."""
    result: list[str] = []
    i = 0
    n = len(source)
    in_string: str | None = None
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if in_string is not None:
            result.append(ch)
            if ch == "\\" and i + 1 < n:
                result.append(source[i + 1])
                i += 2
                continue
            if ch == in_string:
                in_string = None
            i += 1
            continue
        if ch in {'"', "'", "`"}:
            in_string = ch
            result.append(ch)
            i += 1
            continue
        if ch == "/" and nxt == "/":
            while i < n and source[i] != "\n":
                result.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            result.append("  ")
            i += 2
            while i < n:
                if source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    result.append("  ")
                    i += 2
                    break
                result.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        result.append(ch)
        i += 1
    return "".join(result)


def inspect_worker_ts_file(path: Path, repo_root: Path, *, today_utc: date) -> list[Finding]:
    rel_path = path.relative_to(repo_root).as_posix()
    raw = path.read_text(encoding="utf-8")
    lines = raw.splitlines()
    code_only = _strip_ts_comments_preserving_lines(raw)

    findings = inspect_temp_patch_markers(rel_path, lines, today_utc=today_utc)

    # Rule: worker_hardcoded_primary_container
    if rel_path not in APPROVED_PRIMARY_CONTAINER_FILES:
        for match in PRIMARY_CONTAINER_RE.finditer(code_only):
            start_line = code_only.count("\n", 0, match.start()) + 1
            end_line = code_only.count("\n", 0, match.end()) + 1
            if _has_allow_marker_range(
                lines, start_line, end_line, "perf-allow: primary-container-leader"
            ):
                continue
            findings.append(
                Finding(
                    rule="worker_hardcoded_primary_container",
                    file=rel_path,
                    line=start_line,
                    detail='Hardcoded `getContainer(..., "primary")` outside leader-only allowlist',
                )
            )

    # Rule: read_path_sync_saas_rpc
    if rel_path not in APPROVED_SAAS_RPC_FILES:
        for match in SYNC_SAAS_RPC_RE.finditer(code_only):
            start_line = code_only.count("\n", 0, match.start()) + 1
            end_line = code_only.count("\n", 0, match.end()) + 1
            if _has_allow_marker_range(
                lines, start_line, end_line, "perf-allow: saas-rpc-cached"
            ):
                continue
            findings.append(
                Finding(
                    rule="read_path_sync_saas_rpc",
                    file=rel_path,
                    line=start_line,
                    detail=(
                        "Synchronous RevenueCat SaaS RPC outside approved quota/membership/"
                        "webhook module"
                    ),
                )
            )

    # Rule: edge_asset_django_hop (pure-Edge avatar/publisher-asset/media-proxy handlers)
    for fn_match in PURE_EDGE_ASSET_HANDLER_RE.finditer(code_only):
        fn_name = fn_match.group(1)
        lparen_idx = fn_match.end() - 1
        span = _extract_braced_function_span(code_only, lparen_idx)
        if span is None:
            continue
        body_start, body_end = span
        body_slice = code_only[body_start:body_end]
        for hop_match in DJANGO_HOP_IN_EDGE_ASSET_RE.finditer(body_slice):
            abs_pos = body_start + hop_match.start()
            hop_line = code_only.count("\n", 0, abs_pos) + 1
            findings.append(
                Finding(
                    rule="edge_asset_django_hop",
                    file=rel_path,
                    line=hop_line,
                    detail=(
                        f"Pure-Edge asset handler `{fn_name}` invokes Django container "
                        f"(`{hop_match.group(0).strip()}`)"
                    ),
                )
            )

    return findings


def scan_repository(repo_root: Path, *, today_utc: date | None = None) -> list[Finding]:
    """Scan `backend/apps/` and `infra/workers/` + `infra/workflows/`."""
    effective_today = today_utc or datetime.now(timezone.utc).date()
    findings: list[Finding] = []

    backend_apps = repo_root / "backend" / "apps"
    if backend_apps.exists():
        for py_file in sorted(backend_apps.rglob("*.py")):
            if not py_file.is_file():
                continue
            rel_path = py_file.relative_to(repo_root).as_posix()
            if not _should_scan_python_file(rel_path):
                continue
            findings.extend(inspect_python_file(py_file, repo_root, today_utc=effective_today))

    for ts_dir_rel in ("infra/workers", "infra/workflows"):
        ts_dir = repo_root / ts_dir_rel
        if not ts_dir.exists():
            continue
        for ts_file in sorted(ts_dir.rglob("*.ts")):
            if not ts_file.is_file():
                continue
            rel_path = ts_file.relative_to(repo_root).as_posix()
            if "/__tests__/" in f"/{rel_path}" or ts_file.name.endswith(".d.ts"):
                continue
            findings.extend(
                inspect_worker_ts_file(ts_file, repo_root, today_utc=effective_today)
            )

    findings.sort()
    return findings


def counts_by_rule_and_file(findings: list[Finding]) -> dict[str, dict[str, int]]:
    grouped: dict[str, dict[str, int]] = {rule: {} for rule in RULE_IDS}
    for f in findings:
        bucket = grouped.setdefault(f.rule, {})
        bucket[f.file] = bucket.get(f.file, 0) + 1
    return {
        rule: dict(sorted(files.items()))
        for rule, files in sorted(grouped.items())
    }


def build_baseline_payload(findings: list[Finding]) -> dict[str, Any]:
    baselineable_findings = [f for f in findings if f.rule not in NON_BASELINEABLE_RULES]
    counts = counts_by_rule_and_file(baselineable_findings)
    for rule in NON_BASELINEABLE_RULES:
        counts[rule] = {}
    totals = {rule: sum(files.values()) for rule, files in counts.items()}
    return {
        "schema_version": BASELINE_SCHEMA_VERSION,
        "policy": (
            "Strictly monotonic ratchet: current findings per (rule, file) must NEVER exceed "
            "this baseline. `temp_patch_expired_or_malformed` has ZERO baseline exemption and "
            "always fails CI. Burn all remaining debt counts down to 0 across Waves 1-4."
        ),
        "totals": totals,
        "total_debt": sum(totals.values()),
        "counts": counts,
    }


def load_baseline(baseline_path: Path) -> dict[str, dict[str, int]]:
    raw = json.loads(baseline_path.read_text(encoding="utf-8"))
    counts_raw = raw.get("counts")
    if not isinstance(counts_raw, dict):
        raise ValueError(f"Invalid baseline format in {baseline_path}: missing `counts` object")
    normalized: dict[str, dict[str, int]] = {rule: {} for rule in RULE_IDS}
    for rule, files_map in counts_raw.items():
        if not isinstance(files_map, dict):
            raise ValueError(f"Invalid baseline counts for rule `{rule}`")
        normalized[rule] = {
            str(file_path): int(count)
            for file_path, count in files_map.items()
            if int(count) > 0
        }
    return normalized


@dataclass(frozen=True)
class RatchetResult:
    regressions: list[tuple[str, str, int, int, list[Finding]]]
    burn_downs: list[tuple[str, str, int, int]]
    current_counts: dict[str, dict[str, int]]
    baseline_counts: dict[str, dict[str, int]]

    @property
    def passed(self) -> bool:
        return not self.regressions


def evaluate_ratchet(
    findings: list[Finding],
    baseline_counts: dict[str, dict[str, int]],
) -> RatchetResult:
    current_counts = counts_by_rule_and_file(findings)
    findings_by_key: dict[tuple[str, str], list[Finding]] = defaultdict(list)
    for finding in findings:
        findings_by_key[(finding.rule, finding.file)].append(finding)

    regressions: list[tuple[str, str, int, int, list[Finding]]] = []
    burn_downs: list[tuple[str, str, int, int]] = []

    all_rules = sorted(set(RULE_IDS) | set(current_counts.keys()) | set(baseline_counts.keys()))
    for rule in all_rules:
        cur_files = current_counts.get(rule, {})
        # Non-baselineable rules (e.g. `temp_patch_expired_or_malformed`) NEVER honor baseline exemptions.
        base_files = {} if rule in NON_BASELINEABLE_RULES else baseline_counts.get(rule, {})
        for file_path in sorted(set(cur_files.keys()) | set(base_files.keys())):
            cur = cur_files.get(file_path, 0)
            base = base_files.get(file_path, 0)
            if cur > base:
                regressions.append(
                    (rule, file_path, base, cur, findings_by_key[(rule, file_path)])
                )
            elif cur < base:
                burn_downs.append((rule, file_path, base, cur))

    return RatchetResult(
        regressions=regressions,
        burn_downs=burn_downs,
        current_counts=current_counts,
        baseline_counts=baseline_counts,
    )


def format_summary(result: RatchetResult) -> str:
    lines: list[str] = [
        "=== Performance Architecture Guard — Monotonic Ratchet Summary ===",
        f"{'Rule':<36} {'Current':>8} {'Baseline':>8} {'Delta':>8}",
        "-" * 64,
    ]
    total_cur = 0
    total_base = 0
    for rule in RULE_IDS:
        cur = sum(result.current_counts.get(rule, {}).values())
        base = sum(result.baseline_counts.get(rule, {}).values())
        delta = cur - base
        total_cur += cur
        total_base += base
        delta_str = f"{delta:+d}" if delta != 0 else "0"
        lines.append(f"{rule:<36} {cur:>8} {base:>8} {delta_str:>8}")
    lines.append("-" * 64)
    total_delta = total_cur - total_base
    total_delta_str = f"{total_delta:+d}" if total_delta != 0 else "0"
    lines.append(f"{'TOTAL DEBT REMAINING (target: 0)':<36} {total_cur:>8} {total_base:>8} {total_delta_str:>8}")

    if result.burn_downs:
        lines.append("")
        lines.append(
            f"Debt burned down in {len(result.burn_downs)} (rule, file) pair(s) "
            "— run `--write-baseline` to ratchet baseline downward:"
        )
        for rule, file_path, base, cur in result.burn_downs:
            lines.append(f"  - [{rule}] {file_path}: {base} -> {cur}")

    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Static AST & structure performance architecture guard with monotonic ratchet."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root path (defaults to repo containing this script).",
    )
    parser.add_argument(
        "--baseline",
        type=Path,
        default=None,
        help="Path to monotonic ratchet baseline JSON (defaults to docs/governance/perf-guard-baseline.json).",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Compare findings against baseline and exit 1 on any regression.",
    )
    parser.add_argument(
        "--summary",
        action="store_true",
        help="Print per-rule debt summary remaining to burn down to 0.",
    )
    parser.add_argument(
        "--write-baseline",
        action="store_true",
        help="Write/refresh the baseline JSON from current repository findings.",
    )
    parser.add_argument(
        "--today",
        type=str,
        default=None,
        help="Override UTC date (YYYY-MM-DD) for deterministic TEMP-PATCH expiry checks.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON findings/summary to stdout.",
    )
    args = parser.parse_args(argv)

    today_utc: date
    if args.today is not None:
        try:
            today_utc = date.fromisoformat(args.today)
        except ValueError:
            print(
                f"ERROR: Invalid --today date `{args.today}` (expected YYYY-MM-DD).",
                file=sys.stderr,
            )
            return 2
    else:
        today_utc = datetime.now(timezone.utc).date()

    repo_root = args.root.resolve()
    baseline_path = (
        args.baseline.resolve()
        if args.baseline is not None
        else (repo_root / DEFAULT_BASELINE_REL)
    )

    findings = scan_repository(repo_root, today_utc=today_utc)

    if args.write_baseline:
        payload = build_baseline_payload(findings)
        baseline_path.parent.mkdir(parents=True, exist_ok=True)
        baseline_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        print(
            f"Wrote baseline to {baseline_path} "
            f"(total_debt={payload['total_debt']}, totals={payload['totals']})."
        )
        return 0

    if not baseline_path.exists():
        print(
            f"ERROR: Baseline file not found: {baseline_path}. "
            "Run with `--write-baseline` to generate it.",
            file=sys.stderr,
        )
        return 2

    baseline_counts = load_baseline(baseline_path)
    result = evaluate_ratchet(findings, baseline_counts)

    if args.json:
        print(
            json.dumps(
                {
                    "passed": result.passed,
                    "totals": {
                        rule: sum(result.current_counts.get(rule, {}).values())
                        for rule in RULE_IDS
                    },
                    "baseline_totals": {
                        rule: sum(result.baseline_counts.get(rule, {}).values())
                        for rule in RULE_IDS
                    },
                    "regressions": [
                        {
                            "rule": rule,
                            "file": file_path,
                            "baseline": base,
                            "current": cur,
                            "findings": [
                                {"line": f.line, "detail": f.detail} for f in items
                            ],
                        }
                        for rule, file_path, base, cur, items in result.regressions
                    ],
                },
                indent=2,
            )
        )
        return 0 if result.passed else 1

    if args.summary:
        print(format_summary(result))

    if args.check or not args.summary:
        if not result.passed:
            print(
                f"FAIL: Performance Architecture Guard detected {len(result.regressions)} "
                "ratchet regression(s):",
                file=sys.stderr,
            )
            for rule, file_path, base, cur, items in result.regressions:
                print(
                    f"\n  [{rule}] {file_path}: count regressed {base} -> {cur} (+{cur - base})",
                    file=sys.stderr,
                )
                for item in items:
                    print(f"    - {item.file}:{item.line} [{item.rule}] {item.detail}", file=sys.stderr)
                remediation = RULE_REMEDIATION.get(rule, "")
                if remediation:
                    print(f"    Remediation: {remediation}", file=sys.stderr)
            return 1

        total_cur = sum(sum(files.values()) for files in result.current_counts.values())
        print(
            f"PASS: Performance Architecture Guard verified 0 regressions against baseline "
            f"(tracked debt remaining: {total_cur})."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
