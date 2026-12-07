import pytest
from django.db import connection

from apps.discovery.models import CatalogItem, DiscoverySource
from apps.library.storage import content_store
from apps.translation.models import (
    DiscoverCardTranslation,
    TranslationArtifact,
    TranslationJob,
    TranslationQuotaLedger,
    TranslationSegment,
    UserLanguagePreference,
)
from apps.translation.service import set_default_translation_client

REQUIRED_MODELS = [
    DiscoverySource,
    CatalogItem,
    UserLanguagePreference,
    DiscoverCardTranslation,
    TranslationArtifact,
    TranslationSegment,
    TranslationJob,
    TranslationQuotaLedger,
]


@pytest.fixture(scope="session", autouse=True)
def _ensure_translation_tables(django_db_setup, django_db_blocker):
    """Create translation (and dependency discovery) tables when not yet in INSTALLED_APPS."""
    with django_db_blocker.unblock():
        existing = set(connection.introspection.table_names())
        missing = [m for m in REQUIRED_MODELS if m._meta.db_table not in existing]
        if missing:
            with connection.schema_editor() as editor:
                for model in missing:
                    editor.create_model(model)


@pytest.fixture(autouse=True)
def _reset_translation_globals():
    content_store.clear_memory()
    set_default_translation_client(None)
    yield
    content_store.clear_memory()
    set_default_translation_client(None)
