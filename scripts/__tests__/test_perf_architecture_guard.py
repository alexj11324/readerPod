"""Unit tests for scripts/perf-architecture-guard.py (Pillar 1 AST & Monotonic Ratchet)."""

from __future__ import annotations

import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
GUARD_SCRIPT = REPO_ROOT / "scripts" / "perf-architecture-guard.py"


def _load_guard_module():
    spec = importlib.util.spec_from_file_location("perf_architecture_guard", GUARD_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


guard = _load_guard_module()


def _write_file(root: Path, rel_path: str, content: str) -> Path:
    target = root / rel_path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    return target


class PerfArchitectureGuardRuleTests(unittest.TestCase):
    def test_direct_boto3_client_flags_unapproved_and_allows_singleton_and_escape(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "backend/apps/library/storage.py",
                "import boto3\nclient = boto3.client('s3')\n",
            )
            _write_file(
                root,
                "backend/apps/audio/service.py",
                (
                    "import boto3\n"
                    "def bad():\n"
                    "    return boto3.client('s3')\n"
                    "def allowed():\n"
                    "    return boto3.client('s3')  # perf-allow: boto3-singleton\n"
                ),
            )

            findings = guard.scan_repository(root)
            boto_findings = [f for f in findings if f.rule == "direct_boto3_client"]
            self.assertEqual(len(boto_findings), 1)
            self.assertEqual(boto_findings[0].file, "backend/apps/audio/service.py")
            self.assertEqual(boto_findings[0].line, 3)

    def test_io_inside_atomic_tx_flags_with_and_decorator_and_allows_on_commit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "backend/apps/library/service.py",
                (
                    "import httpx\n"
                    "import urllib.request\n"
                    "from django.db import transaction\n\n"
                    "def bad_with_block(store, article):\n"
                    "    with transaction.atomic():\n"
                    "        store.delete_object('k1')\n"
                    "        httpx.get('https://example.com')\n"
                    "        urllib.request.urlopen('https://example.com')\n"
                    "        article_content_repo.write_article_content(article)\n\n"
                    "@transaction.atomic\n"
                    "def bad_decorator(user):\n"
                    "    _purge_r2_prefixes_for_user(user.id)\n\n"
                    "def good_on_commit(store):\n"
                    "    with transaction.atomic():\n"
                    "        transaction.on_commit(lambda: store.delete_object('safe'))\n"
                    "        def _deferred_cleanup():\n"
                    "            store.put_object('k2', b'data')\n"
                    "            httpx.post('https://example.com/hook')\n"
                    "        transaction.on_commit(_deferred_cleanup)\n\n"
                    "def good_outside_tx(store):\n"
                    "    store.get_object('k3')\n"
                    "    store.copy_object('a', 'b')\n"
                ),
            )

            findings = guard.scan_repository(root)
            io_findings = [f for f in findings if f.rule == "io_inside_atomic_tx"]
            self.assertEqual(
                [(f.line, f.file) for f in io_findings],
                [
                    (7, "backend/apps/library/service.py"),
                    (8, "backend/apps/library/service.py"),
                    (9, "backend/apps/library/service.py"),
                    (10, "backend/apps/library/service.py"),
                    (14, "backend/apps/library/service.py"),
                ],
            )

    def test_undeferred_content_json_flags_missing_defer_and_allows_defer_only_and_escape(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "backend/apps/library/api.py",
                (
                    "def queries(LibraryItem, Highlight):\n"
                    "    bad1 = LibraryItem.objects.select_related('article').filter(active=True)\n"
                    "    bad2 = Highlight.objects.select_related('library_item__article').all()\n"
                    "    ok1 = LibraryItem.objects.select_related('article').defer('article__content_json').all()\n"
                    "    ok2 = Highlight.objects.select_related('library_item__article').defer('library_item__article__content_json')\n"
                    "    ok3 = LibraryItem.objects.select_related('article').only('id', 'article__title')\n"
                    "    # perf-allow: content-json-required\n"
                    "    ok4 = LibraryItem.objects.select_related('article').first()\n"
                    "    ok5 = LibraryItem.objects.select_related('user').all()\n"
                    "    return bad1, bad2, ok1, ok2, ok3, ok4, ok5\n"
                ),
            )

            findings = guard.scan_repository(root)
            undef_findings = [f for f in findings if f.rule == "undeferred_content_json"]
            self.assertEqual([f.line for f in undef_findings], [2, 3])

    def test_loop_save_or_create_flags_orm_writes_in_for_loop(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "backend/apps/discovery/service.py",
                (
                    "def mutate(items, Model):\n"
                    "    for item in items:\n"
                    "        item.save(update_fields=['state'])\n"
                    "        Model.objects.create(name=item.name)\n"
                    "        Model.objects.update_or_create(id=item.id, defaults={'x': 1})\n"
                    "        item.save()  # perf-allow: loop-write-bounded\n"
                    "    Model.objects.bulk_create(items)\n"
                    "    Model.objects.bulk_update(items, ['state'])\n"
                    "    items[0].save()\n"
                ),
            )

            findings = guard.scan_repository(root)
            loop_findings = [f for f in findings if f.rule == "loop_save_or_create"]
            self.assertEqual([f.line for f in loop_findings], [3, 4, 5])

    def test_worker_hardcoded_primary_container_ignores_comments_and_shards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "infra/workers/router.ts",
                (
                    '// Example: getContainer(env.DJANGO_BACKEND, "primary")\n'
                    '/* Block comment getContainer(env.DJANGO_BACKEND, "primary") */\n'
                    'export function bad(env: Env) {\n'
                    '  return getContainer(env.DJANGO_BACKEND, "primary");\n'
                    '}\n'
                    'export function badSingleQuote(env: Env) {\n'
                    "  return getContainer(env.DJANGO_BACKEND as never, 'primary');\n"
                    '}\n'
                    'export function goodShard(env: Env, shard: string) {\n'
                    '  return getContainer(env.DJANGO_BACKEND, shard);\n'
                    '}\n'
                    'export function goodLeader(env: Env) {\n'
                    '  // perf-allow: primary-container-leader\n'
                    '  return getContainer(env.DJANGO_BACKEND, "primary");\n'
                    '}\n'
                ),
            )

            findings = guard.scan_repository(root)
            worker_findings = [
                f for f in findings if f.rule == "worker_hardcoded_primary_container"
            ]
            self.assertEqual([f.line for f in worker_findings], [4, 7])


class PerfArchitectureRatchetTests(unittest.TestCase):
    def test_monotonic_ratchet_passes_equal_and_burndown_and_fails_regression(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            baseline_path = root / "docs/governance/perf-guard-baseline.json"
            service_file = _write_file(
                root,
                "backend/apps/audio/service.py",
                (
                    "import boto3\n"
                    "def a(): return boto3.client('s3')\n"
                    "def b(): return boto3.client('s3')\n"
                ),
            )

            # Step 1: write baseline (debt = 2)
            out = io.StringIO()
            with redirect_stdout(out):
                rc = guard.main(
                    ["--root", str(root), "--baseline", str(baseline_path), "--write-baseline"]
                )
            self.assertEqual(rc, 0)
            payload = json.loads(baseline_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["counts"]["direct_boto3_client"]["backend/apps/audio/service.py"], 2)

            # Step 2: check exact match -> PASS
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = guard.main(
                    ["--root", str(root), "--baseline", str(baseline_path), "--check", "--summary"]
                )
            self.assertEqual(rc, 0)
            self.assertIn("TOTAL DEBT REMAINING", out.getvalue())

            # Step 3: burn down from 2 -> 1 -> PASS and report burn-down
            service_file.write_text(
                "import boto3\ndef a(): return boto3.client('s3')\n",
                encoding="utf-8",
            )
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = guard.main(
                    ["--root", str(root), "--baseline", str(baseline_path), "--check", "--summary"]
                )
            self.assertEqual(rc, 0)
            self.assertIn("2 -> 1", out.getvalue())

            # Step 4: regress existing file 2 -> 3 -> FAIL (exit 1)
            service_file.write_text(
                (
                    "import boto3\n"
                    "def a(): return boto3.client('s3')\n"
                    "def b(): return boto3.client('s3')\n"
                    "def c(): return boto3.client('s3')\n"
                ),
                encoding="utf-8",
            )
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = guard.main(
                    ["--root", str(root), "--baseline", str(baseline_path), "--check"]
                )
            self.assertEqual(rc, 1)
            self.assertIn("backend/apps/audio/service.py:4", err.getvalue())
            self.assertIn("direct_boto3_client", err.getvalue())
            self.assertIn("Remediation:", err.getvalue())

            # Step 5: restore original file, add brand-new violating file -> FAIL (exit 1)
            service_file.write_text(
                "import boto3\ndef a(): return boto3.client('s3')\n",
                encoding="utf-8",
            )
            _write_file(
                root,
                "infra/workers/new-route.ts",
                'export const run = (env: Env) => getContainer(env.DJANGO_BACKEND, "primary");\n',
            )
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = guard.main(
                    ["--root", str(root), "--baseline", str(baseline_path), "--check"]
                )
            self.assertEqual(rc, 1)
            self.assertIn("infra/workers/new-route.ts:1", err.getvalue())
            self.assertIn("worker_hardcoded_primary_container", err.getvalue())

    def test_live_repository_passes_checked_in_baseline(self) -> None:
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = guard.main(["--root", str(REPO_ROOT), "--check", "--summary"])
        self.assertEqual(rc, 0, f"Live guard failed:\nSTDOUT:\n{out.getvalue()}\nSTDERR:\n{err.getvalue()}")


if __name__ == "__main__":
    unittest.main()
