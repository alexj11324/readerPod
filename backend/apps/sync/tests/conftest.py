import pytest
from django.db import connection
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth, DirectClerkSessionBearerAuth
from apps.accounts.models import UserProfile
from apps.audio.service import audio_store
from apps.extended.service import document_binary_store
from apps.library.storage import content_store
from apps.sync.api import router as sync_router
from apps.sync.models import (
    EntitlementEvent,
    ErasureAuditReceipt,
    ErasureRequest,
    ExportJob,
    Highlight,
    ListeningProgress,
    Note,
    ReadingHistoryEvent,
    SyncChangeLog,
    SyncCursor,
    UserEntitlement,
)
from apps.sync.service import export_archive_store

SYNC_MODELS = [
    SyncCursor,
    SyncChangeLog,
    Highlight,
    Note,
    ListeningProgress,
    ReadingHistoryEvent,
    UserEntitlement,
    EntitlementEvent,
    ExportJob,
    ErasureRequest,
    ErasureAuditReceipt,
]


@pytest.fixture(scope="session", autouse=True)
def _ensure_sync_tables(django_db_setup, django_db_blocker):
    with django_db_blocker.unblock():
        existing_tables = set(connection.introspection.table_names())
        missing = [m for m in SYNC_MODELS if m._meta.db_table not in existing_tables]
        if missing:
            with connection.schema_editor() as schema_editor:
                for model in missing:
                    schema_editor.create_model(model)


@pytest.fixture(autouse=True)
def _clean_stores():
    content_store.clear_memory()
    export_archive_store.clear_memory()
    document_binary_store.clear_memory()
    audio_store.clear_memory()
    yield
    content_store.clear_memory()
    export_archive_store.clear_memory()
    document_binary_store.clear_memory()
    audio_store.clear_memory()


@pytest.fixture
def revenuecat_test_settings(settings):
    settings.REVENUECAT_WEBHOOK_SECRET = "readerpod-test-fixture"


@pytest.fixture
def sync_users(db):
    alice = UserProfile.objects.create(clerk_user_id="clerk_sync_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="clerk_sync_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def sync_client(monkeypatch, sync_users):
    token_map = {
        "tok-alice": sync_users["alice"],
        "tok-bob": sync_users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    def fake_direct_authenticate(self, request, token: str):
        if (
            request.headers.get("X-Worker-Secret")
            or request.headers.get("X-ReaderPod-Api-User-Id")
            or token.strip().lower().startswith(("rp_live_", "rp_pat_"))
        ):
            return None
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    monkeypatch.setattr(DirectClerkSessionBearerAuth, "authenticate", fake_direct_authenticate)

    test_api = NinjaAPI(urls_namespace="test_sync_api", auth=ClerkBearerAuth())
    test_api.add_router("", sync_router)
    return TestClient(test_api)
