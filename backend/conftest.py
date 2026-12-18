"""No runtime authority is configured in database-free unit tests."""
import pytest

from apps.discovery import owner_paywall_snapshot


@pytest.fixture(autouse=True)
def uncommissioned_paywall_in_database_free_unit_tests(request, monkeypatch):
    if request.node.get_closest_marker("django_db") or {
        "db", "transactional_db", "django_db_reset_sequences", "django_db_serialized_rollback",
    }.intersection(request.fixturenames):
        return

    def no_authority():
        raise owner_paywall_snapshot.OwnerPaywallUnavailable("unit_tests_have_no_database")

    monkeypatch.setattr(owner_paywall_snapshot, "load_current_owner_paywall", no_authority)
