"""Join the actual Worker test transport to isolated PostgreSQL over loopback only."""
import os
import subprocess
from pathlib import Path

import pytest

from apps.discovery.models import CatalogItem, DiscoverySource
from apps.library.models import CanonicalArticle


@pytest.mark.django_db(transaction=True)
@pytest.mark.skipif(not os.environ.get("READERPOD_MANUAL_LOOPBACK_GUARD"), reason="explicit no-egress Node guard required")
def test_manual_owner_midnight_worker_django_pair(live_server, monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "isolated-worker")
    origin = "https://publisher.example.org"
    source = DiscoverySource.objects.create(
        name="Fixture journals", site_domain="publisher.example.org", feed_url=origin + "/rss.xml",
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
    )
    assert CatalogItem.objects.filter(source=source).count() == 0
    expected = {f"{origin}/stories/item-{i}" for i in range(51)}
    assert not CanonicalArticle.objects.filter(canonical_url__in=expected).exists()
    url = live_server.url.replace("localhost", "127.0.0.1")
    assert url.startswith("http://127.0.0.1:")
    root = Path(__file__).resolve().parents[4]
    result = subprocess.run(
        ["node", "--import", os.environ["READERPOD_MANUAL_LOOPBACK_GUARD"],
         "--import", "./workers/__tests__/ts-loader.mjs", "--test",
         "--test-name-pattern=across UTC", "workers/__tests__/manual-discover-collection.test.mjs"],
        cwd=root / "infra",
        env={**os.environ, "READERPOD_TEST_LOCAL_MANUAL_D": url},
        check=False, capture_output=True, text=True, timeout=85,
    )
    assert result.returncode == 0, result.stdout[-6000:] + result.stderr[-1000:]
    rows = list(CatalogItem.objects.filter(source=source).select_related("article"))
    assert {row.article.canonical_url for row in rows} == expected
    assert all(row.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY for row in rows)
    assert all(row.rights_state == CatalogItem.RightsState.METADATA_ONLY and not row.summary for row in rows)
