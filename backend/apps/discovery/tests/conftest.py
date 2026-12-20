import pytest
from django.db import connection

from apps.discovery.models import (
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    EditorialPick,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    PublisherProfile,
    UserDiscoveryFeedback,
    UserPreference,
    UserSignal,
)

DISCOVERY_MODELS = [
    DiscoverySource,
    CatalogItem,
    EditorialPick,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    UserSignal,
    UserPreference,
    UserDiscoveryFeedback,
    AuthorProfile,
    PublisherProfile,
]


@pytest.fixture(autouse=True)
def _reset_discover_perf_caches():
    from apps.discovery.service import _clear_discover_perf_caches

    _clear_discover_perf_caches()
    yield
    _clear_discover_perf_caches()


@pytest.fixture(scope="session", autouse=True)
def _ensure_discovery_tables(django_db_setup, django_db_blocker):
    """Create discovery tables in test DB when apps.discovery is not yet in INSTALLED_APPS."""
    with django_db_blocker.unblock():
        existing = set(connection.introspection.table_names())
        missing = [m for m in DISCOVERY_MODELS if m._meta.db_table not in existing]
        if missing:
            with connection.schema_editor() as editor:
                for model in missing:
                    editor.create_model(model)
