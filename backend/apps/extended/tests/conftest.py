import pytest
from django.db import connection
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.extended.api import router as extended_router
from apps.extended.models import (
    AiPodcastEpisode,
    BrowserExtensionToken,
    ExportDeliveryLog,
    ExportIntegration,
    ExtendedDocument,
    ExtensionOAuthCode,
    GmailConnection,
    NewsletterAlias,
)
from apps.extended.service import document_binary_store
from apps.library.storage import content_store

EXTENDED_MODELS = [
    NewsletterAlias,
    GmailConnection,
    BrowserExtensionToken,
    ExtensionOAuthCode,
    ExtendedDocument,
    ExportIntegration,
    ExportDeliveryLog,
    AiPodcastEpisode,
]


@pytest.fixture(scope="session", autouse=True)
def _ensure_extended_tables(django_db_setup, django_db_blocker):
    with django_db_blocker.unblock():
        existing_tables = set(connection.introspection.table_names())
        missing = [m for m in EXTENDED_MODELS if m._meta.db_table not in existing_tables]
        if missing:
            with connection.schema_editor() as schema_editor:
                for model in missing:
                    schema_editor.create_model(model)


@pytest.fixture(autouse=True)
def _clean_extended_stores():
    content_store.clear_memory()
    document_binary_store.clear_memory()
    yield
    content_store.clear_memory()
    document_binary_store.clear_memory()


@pytest.fixture
def ext_users(db):
    alice = UserProfile.objects.create(
        clerk_user_id="clerk_ext_alice", email="alice@example.com", pro_entitlement_active=True
    )
    bob = UserProfile.objects.create(
        clerk_user_id="clerk_ext_bob", email="bob@example.com", pro_entitlement_active=False
    )
    return {"alice": alice, "bob": bob}


@pytest.fixture
def ext_client(monkeypatch, settings, ext_users):
    settings.EMAIL_WORKER_SECRET = "dev-email-worker-secret"
    token_map = {
        "tok-alice": ext_users["alice"],
        "tok-bob": ext_users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)

    test_api = NinjaAPI(urls_namespace="test_extended_api", auth=ClerkBearerAuth())
    test_api.add_router("", extended_router)
    return TestClient(test_api)
