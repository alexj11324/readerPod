#!/usr/bin/env python3
"""Big-Tech Expand-and-Contract Django Migration Safety Guard.

Statically inspects Django migration files under `backend/apps/*/migrations/[0-9]*.py`
using Python's AST to catch zero-downtime / rolling-deploy hazards BEFORE merge:

1. DESTRUCTIVE_CONTRACT_OP:
   `migrations.DeleteModel`, `migrations.RemoveField`, `migrations.RenameField`,
   `migrations.RenameModel` break N-1 running containers during rolling deploy unless
   staged as a post-contract migration and explicitly annotated with:
   `# migration-safety-ignore: <ticket/reason>`

2. DESTRUCTIVE_RAW_SQL:
   `DROP TABLE`, `DROP COLUMN`, or `TRUNCATE` in forward `RunSQL` / `RunPython`
   statements (reverse rollback functions like `reverse_*` are permitted).

3. UNSAFE_NON_NULLABLE_ADD_FIELD:
   `migrations.AddField` with neither `null=True` nor a `default=` value (causes
   full-table lock/rewrite or fails on existing production rows).

Usage:
  python3 scripts/django-migration-safety-guard.py [migrations_root]
"""

from __future__ import annotations

import ast
import re
import sys
from pathlib import Path

DESTRUCTIVE_MIGRATION_OPS = {
    "DeleteModel",
    "RemoveField",
    "RenameField",
    "RenameModel",
}

DESTRUCTIVE_SQL_RE = re.compile(
    r"\b(DROP\s+TABLE|DROP\s+COLUMN|TRUNCATE\s+TABLE|TRUNCATE)\b",
    re.IGNORECASE,
)

IGNORE_MARKER = "migration-safety-ignore:"


def _has_ignore_comment(lines: list[str], lineno: int) -> bool:
    """Allow an explicit `# migration-safety-ignore: <reason>` on the same or preceding line."""
    for idx in (lineno - 1, lineno - 2):
        if 0 <= idx < len(lines) and IGNORE_MARKER in lines[idx]:
            return True
    return False


def _call_attr_name(node: ast.Call) -> str | None:
    if isinstance(node.func, ast.Attribute):
        return node.func.attr
    if isinstance(node.func, ast.Name):
        return node.func.id
    return None


def _is_bool_true(node: ast.AST | None) -> bool:
    return isinstance(node, ast.Constant) and node.value is True


def _check_add_field(
    call: ast.Call,
    lines: list[str],
    rel_path: str,
    created_models_in_file: set[str],
) -> list[str]:
    """Check migrations.AddField(..., field=models.X(...)) for unsafe non-nullable additions."""
    if _has_ignore_comment(lines, call.lineno):
        return []

    model_kw = next((kw.value for kw in call.keywords if kw.arg == "model_name"), None)
    if (
        isinstance(model_kw, ast.Constant)
        and isinstance(model_kw.value, str)
        and model_kw.value.lower() in created_models_in_file
    ):
        # Adding a non-nullable field to a brand-new table created in the same migration is lock-safe.
        return []

    field_kw = next((kw.value for kw in call.keywords if kw.arg == "field"), None)
    if not isinstance(field_kw, ast.Call):
        return []

    field_type = _call_attr_name(field_kw) or ""
    # ManyToManyField creates a join table and does not alter the existing table's columns.
    if field_type == "ManyToManyField":
        return []

    kw_map = {kw.arg: kw.value for kw in field_kw.keywords if kw.arg}
    has_null_true = _is_bool_true(kw_map.get("null"))
    has_default = "default" in kw_map or "db_default" in kw_map
    has_auto_now = _is_bool_true(kw_map.get("auto_now")) or _is_bool_true(
        kw_map.get("auto_now_add")
    )

    if not (has_null_true or has_default or has_auto_now):
        return [
            f"{rel_path}:{call.lineno} [UNSAFE_NON_NULLABLE_ADD_FIELD] "
            f"AddField({field_type}) must set `null=True` or an explicit `default=` / `db_default=` "
            f"for zero-downtime PostgreSQL rollouts (or annotate `# {IGNORE_MARKER} <reason>`)."
        ]
    return []


def inspect_migration_file(path: Path, display_root: Path) -> list[str]:
    source = path.read_text(encoding="utf-8")
    lines = source.splitlines()
    try:
        tree = ast.parse(source, filename=str(path))
    except SyntaxError as exc:
        return [f"{path}: SyntaxError parsing migration: {exc}"]

    try:
        rel_path = str(path.relative_to(display_root))
    except ValueError:
        rel_path = str(path)

    violations: list[str] = []

    # Track function names so reverse rollback helpers (`def reverse_...`) are allowed to drop
    # columns/indexes they created on forward rollback.
    parent_func: dict[ast.AST, str] = {}
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            for child in ast.walk(node):
                parent_func[child] = node.name

    # Collect models created in this same migration (tables are brand-new / empty).
    created_models_in_file: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and _call_attr_name(node) == "CreateModel":
            name_kw = next((kw.value for kw in node.keywords if kw.arg == "name"), None)
            if isinstance(name_kw, ast.Constant) and isinstance(name_kw.value, str):
                created_models_in_file.add(name_kw.value.lower())

    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            op_name = _call_attr_name(node)
            if op_name in DESTRUCTIVE_MIGRATION_OPS:
                if not _has_ignore_comment(lines, node.lineno):
                    violations.append(
                        f"{rel_path}:{node.lineno} [DESTRUCTIVE_CONTRACT_OP] "
                        f"`{op_name}` violates Expand-and-Contract zero-downtime rollout unless "
                        f"prior release removed all code references; add `# {IGNORE_MARKER} <reason>` "
                        f"after verifying zero live readers."
                    )
            elif op_name == "AddField":
                violations.extend(_check_add_field(node, lines, rel_path, created_models_in_file))
            elif op_name == "RunSQL":
                # Check forward SQL only (positional arg 0 or keyword `sql=`)
                sql_node: ast.AST | None = node.args[0] if node.args else None
                if sql_node is None:
                    sql_node = next((kw.value for kw in node.keywords if kw.arg == "sql"), None)
                if sql_node is not None and not _has_ignore_comment(lines, node.lineno):
                    for sub in ast.walk(sql_node):
                        if isinstance(sub, ast.Constant) and isinstance(sub.value, str):
                            match = DESTRUCTIVE_SQL_RE.search(sub.value)
                            if match:
                                violations.append(
                                    f"{rel_path}:{sub.lineno} [DESTRUCTIVE_RAW_SQL] "
                                    f"Forward RunSQL contains `{match.group(1)}`. Stage destructive "
                                    f"DDL in a separate contract migration with `# {IGNORE_MARKER} <reason>`."
                                )
            elif op_name == "execute":
                func_name = parent_func.get(node, "")
                if func_name.startswith("reverse"):
                    continue
                if not _has_ignore_comment(lines, node.lineno):
                    for arg in node.args:
                        for sub in ast.walk(arg):
                            if isinstance(sub, ast.Constant) and isinstance(sub.value, str):
                                match = DESTRUCTIVE_SQL_RE.search(sub.value)
                                if match:
                                    violations.append(
                                        f"{rel_path}:{sub.lineno} [DESTRUCTIVE_RAW_SQL] "
                                        f"Forward migration execute() contains `{match.group(1)}`. "
                                        f"Annotate `# {IGNORE_MARKER} <reason>` only after contract verification."
                                    )

    return violations


def scan_migrations(root: Path) -> tuple[int, list[str]]:
    migration_files = sorted(
        p for p in root.glob("apps/*/migrations/[0-9]*.py") if p.is_file()
    )
    all_violations: list[str] = []
    for mfile in migration_files:
        all_violations.extend(inspect_migration_file(mfile, root))
    return len(migration_files), all_violations


def main(argv: list[str]) -> int:
    repo_root = Path(__file__).resolve().parent.parent
    target_root = Path(argv[1]).resolve() if len(argv) > 1 else (repo_root / "backend")
    if not target_root.exists():
        print(f"ERROR: Target root does not exist: {target_root}", file=sys.stderr)
        return 2

    count, violations = scan_migrations(target_root)
    if violations:
        print(
            f"FAILED: Django Migration Safety Guard found {len(violations)} violation(s) "
            f"across {count} migration file(s):",
            file=sys.stderr,
        )
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        return 1

    print(
        f"PASS: Django Migration Safety Guard verified {count} migration file(s) "
        f"(Expand-and-Contract, zero unannotated destructive DDL/non-null hazards)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
