import importlib.util
import io
import json
from pathlib import Path
from types import SimpleNamespace

import pytest
from django.core.management import call_command
from django.core.management.base import CommandError
from django.db.migrations.executor import MigrationExecutor
from django.test import override_settings
from ninja.testing import TestClient

from apps.library.storage import content_store
from readerpod.api import api


def _load_migration_safety_guard():
    guard_path = Path(__file__).resolve().parents[4] / "scripts" / "django-migration-safety-guard.py"
    spec = importlib.util.spec_from_file_location("django_migration_safety_guard", guard_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.mark.django_db
def test_deep_health_returns_200_when_db_ok_and_no_pending_migrations():
    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://example.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="test-key-id",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="test-secret-key",
    ):
        client = TestClient(api)
        resp = client.get("/health/deep")
    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "ok"
    assert body["db_ok"] is True
    assert body["pending_migrations_count"] == 0
    assert body["pending_migrations"] == []
    assert body["degraded_reasons"] == []
    assert body["r2_enabled"] is True
    assert body["storage_backend"] == "r2"


@pytest.mark.django_db
def test_deep_health_returns_503_when_migrations_are_pending(monkeypatch):
    fake_migration = SimpleNamespace(app_label="library", name="9999_simulated_drift")
    monkeypatch.setattr(
        MigrationExecutor,
        "migration_plan",
        lambda self, targets: [(fake_migration, False)],
    )
    client = TestClient(api)
    resp = client.get("/health/deep")
    assert resp.status_code == 503
    body = resp.json()
    assert body["status"] == "degraded"
    assert body["db_ok"] is True
    assert body["pending_migrations_count"] == 1
    assert body["pending_migrations"] == ["library.9999_simulated_drift"]
    assert "pending_migrations" in body["degraded_reasons"]


@pytest.mark.django_db
def test_deep_health_returns_503_on_postgresql_when_r2_credentials_missing(monkeypatch):
    from django.db import connection

    monkeypatch.setattr(connection, "vendor", "postgresql")
    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="",
        CLOUDFLARE_R2_ACCESS_KEY_ID="",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="",
    ):
        client = TestClient(api)
        resp = client.get("/health/deep")
    assert resp.status_code == 503
    body = resp.json()
    assert body["status"] == "degraded"
    assert body["r2_enabled"] is False
    assert "r2_credentials_missing" in body["degraded_reasons"]


@pytest.mark.django_db
def test_deep_health_returns_200_on_postgresql_when_r2_credentials_configured(monkeypatch):
    from django.db import connection

    monkeypatch.setattr(connection, "vendor", "postgresql")
    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://example.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="key-id",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="secret-key",
    ):
        client = TestClient(api)
        resp = client.get("/health/deep")
    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "ok"
    assert body["r2_enabled"] is True
    assert body["storage_backend"] == "r2"


@pytest.mark.django_db
def test_ensure_db_migrations_check_passes_and_fails_on_drift(monkeypatch):
    out = io.StringIO()
    call_command("ensure_db_migrations", "--check", stdout=out)
    data = json.loads(out.getvalue())
    assert data["status"] == "ok"
    assert data["pending_migrations_count"] == 0

    fake_migration = SimpleNamespace(app_label="discovery", name="0099_pending")
    monkeypatch.setattr(
        MigrationExecutor,
        "migration_plan",
        lambda self, targets: [(fake_migration, False)],
    )
    out_drift = io.StringIO()
    with pytest.raises(CommandError, match="Database schema drift detected"):
        call_command("ensure_db_migrations", "--check", stdout=out_drift)
    drift_data = json.loads(out_drift.getvalue())
    assert drift_data["status"] == "drifted"
    assert drift_data["pending_migrations"] == ["discovery.0099_pending"]


@pytest.mark.django_db
def test_migrate_content_markdown_apply_fails_closed_on_postgres_without_r2(monkeypatch):
    from apps.library.management.commands import migrate_content_markdown as mod

    monkeypatch.setattr(mod.connection, "vendor", "postgresql")
    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="",
        CLOUDFLARE_R2_ACCESS_KEY_ID="",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="",
    ):
        assert content_store.is_r2_enabled is False
        with pytest.raises(CommandError, match="Refusing --apply on non-SQLite database"):
            call_command("migrate_content_markdown", "--apply")

        # --inventory-only still works and clearly reports storage_backend & r2_enabled
        out = io.StringIO()
        call_command("migrate_content_markdown", "--inventory-only", stdout=out)
        inv = json.loads(out.getvalue())
        assert inv["r2_enabled"] is False
        assert inv["storage_backend"] in {"local_dir", "memory"}

        # --allow-local-r2 explicitly overrides for non-prod testing
        out_apply = io.StringIO()
        call_command("migrate_content_markdown", "--apply", "--allow-local-r2", stdout=out_apply)
        applied = json.loads(out_apply.getvalue())
        assert applied["mode"] == "apply"
        assert applied["r2_enabled"] is False


def test_author_catalog_backfill_migration_is_resumable_non_atomic():
    migration_path = (
        Path(__file__).resolve().parents[3]
        / "apps"
        / "discovery"
        / "migrations"
        / "0013_backfill_author_catalog.py"
    )
    spec = importlib.util.spec_from_file_location("author_catalog_backfill_migration", migration_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    assert module.Migration.atomic is False, (
        "the production author-catalog backfill must commit row-level progress so a gate timeout "
        "cannot roll back the entire migration or hold row locks for minutes"
    )


def test_django_migration_safety_guard_passes_repo_and_blocks_hazards(tmp_path):
    guard = _load_migration_safety_guard()

    repo_backend = Path(__file__).resolve().parents[3]
    count, repo_violations = guard.scan_migrations(repo_backend)
    assert count >= 15
    assert repo_violations == []

    mig_dir = tmp_path / "apps" / "sample" / "migrations"
    mig_dir.mkdir(parents=True)

    # 1. Destructive RemoveField without annotation must fail
    bad_remove = mig_dir / "0002_bad_remove.py"
    bad_remove.write_text(
        "from django.db import migrations\n"
        "class Migration(migrations.Migration):\n"
        "    operations = [migrations.RemoveField(model_name='x', name='y')]\n",
        encoding="utf-8",
    )
    _, violations = guard.scan_migrations(tmp_path)
    assert any("DESTRUCTIVE_CONTRACT_OP" in v for v in violations)

    # 2. Annotated contract removal passes
    bad_remove.write_text(
        "from django.db import migrations\n"
        "class Migration(migrations.Migration):\n"
        "    operations = [\n"
        "        # migration-safety-ignore: code references removed in release v0.8\n"
        "        migrations.RemoveField(model_name='x', name='y'),\n"
        "    ]\n",
        encoding="utf-8",
    )
    _, violations = guard.scan_migrations(tmp_path)
    assert violations == []

    # 3. Non-nullable AddField without default must fail
    bad_add = mig_dir / "0003_bad_add.py"
    bad_add.write_text(
        "from django.db import migrations, models\n"
        "class Migration(migrations.Migration):\n"
        "    operations = [\n"
        "        migrations.AddField(model_name='x', name='z', field=models.CharField(max_length=32)),\n"
        "    ]\n",
        encoding="utf-8",
    )
    _, violations = guard.scan_migrations(tmp_path)
    assert any("UNSAFE_NON_NULLABLE_ADD_FIELD" in v for v in violations)

    # 4. Forward DROP TABLE in RunSQL must fail
    bad_add.unlink()
    bad_sql = mig_dir / "0004_bad_sql.py"
    bad_sql.write_text(
        "from django.db import migrations\n"
        "class Migration(migrations.Migration):\n"
        "    operations = [migrations.RunSQL('DROP TABLE legacy_items;')]\n",
        encoding="utf-8",
    )
    _, violations = guard.scan_migrations(tmp_path)
    assert any("DESTRUCTIVE_RAW_SQL" in v for v in violations)


def test_parse_database_url_preserves_planetscale_sslmode_verify_full():
    from readerpod.settings import parse_database_url

    pscale_url = (
        "postgresql://readerpod:secret@gcp-us-east4-1.pg.psdb.cloud:5432/postgres"
        "?sslmode=verify-full&sslrootcert=system"
    )
    cfg = parse_database_url(pscale_url)
    assert cfg["ENGINE"] == "django.db.backends.postgresql"
    assert cfg["CONN_MAX_AGE"] == 60
    assert cfg["CONN_HEALTH_CHECKS"] is True
    assert cfg["OPTIONS"]["sslmode"] == "verify-full"
    assert cfg["OPTIONS"]["sslrootcert"] == "system"

    # Postgres URLs without an explicit sslmode still fail-closed to sslmode=require.
    bare_pg_url = "postgresql://readerpod:secret@gcp-us-east4-1.pg.psdb.cloud:5432/postgres"
    bare_cfg = parse_database_url(bare_pg_url)
    assert bare_cfg["CONN_HEALTH_CHECKS"] is True
    assert bare_cfg["OPTIONS"]["sslmode"] == "require"

    # Empty sslmode query values also fall back to sslmode=require.
    blank_ssl_url = f"{bare_pg_url}?sslmode="
    blank_cfg = parse_database_url(blank_ssl_url)
    assert blank_cfg["OPTIONS"]["sslmode"] == "require"

    # SQLite URLs must never inject sslmode.
    sqlite_cfg = parse_database_url("sqlite:///tmp/readerpod-test.sqlite3")
    assert sqlite_cfg["ENGINE"] == "django.db.backends.sqlite3"
    assert sqlite_cfg["CONN_MAX_AGE"] == 0
    assert sqlite_cfg["CONN_HEALTH_CHECKS"] is False
    assert "sslmode" not in sqlite_cfg.get("OPTIONS", {})


@pytest.mark.django_db
@pytest.mark.parametrize("stage", ["load", "leaves", "plan", "read"])
@pytest.mark.parametrize("failure", [RuntimeError, TimeoutError, ValueError])
def test_deep_health_never_reports_ready_when_schema_inspection_is_incomplete(monkeypatch, stage, failure):
    """A successful database ping cannot certify an unknown migration state."""

    def fail(*_args):
        raise failure("synthetic database detail")

    def broken_plan():
        yield SimpleNamespace(app_label="library", name="first"), False
        fail()

    def executor(_connection):
        if stage == "load":
            fail()
        graph = SimpleNamespace(leaf_nodes=fail if stage == "leaves" else lambda: [])
        return SimpleNamespace(
            loader=SimpleNamespace(graph=graph),
            migration_plan=fail if stage == "plan" else lambda _targets: broken_plan(),
        )

    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://example.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="test-key-id",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="test-secret-key",
    ):
        client = TestClient(api)
        with monkeypatch.context() as patch:
            patch.setattr("django.db.migrations.executor.MigrationExecutor", executor)
            response = client.get("/health/deep")
        assert response.status_code == 503
        body = response.json()
        assert body["status"] == "degraded"
        assert body["db_ok"] is True
        assert body["degraded_reasons"] == ["migration_check_failed"]
        assert "synthetic database detail" not in response.content.decode()
        assert client.get("/health/deep").status_code == 200


@pytest.mark.django_db
@pytest.mark.parametrize("count", [0, 1, 2, 7, 25, 101])
def test_deep_health_only_accepts_a_complete_empty_migration_plan(monkeypatch, count):
    rows = [SimpleNamespace(app_label="library", name=f"{i:04}_example") for i in range(count)]
    monkeypatch.setattr(MigrationExecutor, "migration_plan", lambda self, targets: [(row, False) for row in rows])
    with override_settings(
        CLOUDFLARE_R2_ENDPOINT="https://example.r2.cloudflarestorage.com",
        CLOUDFLARE_R2_ACCESS_KEY_ID="test-key-id",
        CLOUDFLARE_R2_SECRET_ACCESS_KEY="test-secret-key",
    ):
        response = TestClient(api).get("/health/deep")
    body = response.json()
    assert response.status_code == (503 if count else 200)
    assert body["pending_migrations_count"] == count
    assert body["pending_migrations"] == [f"library.{row.name}" for row in rows]
    assert body["degraded_reasons"] == (["pending_migrations"] if count else [])
