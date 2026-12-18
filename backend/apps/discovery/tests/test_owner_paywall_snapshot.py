from datetime import timedelta

import pytest
from django.db import DatabaseError, connection
from django.test import Client
from django.test.utils import CaptureQueriesContext
from django.utils import timezone

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.metadata_policy import source_polling_disposition
from apps.discovery.models import DiscoverRecommendationSnapshot
from apps.discovery.owner_paywall_snapshot import (
    OWNER_PAYWALL_CURRENT_KEY,
    OWNER_PAYWALL_POLICY_VERSION,
    OWNER_PAYWALL_RANKING_ENGINE,
    OwnerPaywallUnavailable,
    current_owner_paywall,
    load_current_owner_paywall,
    owner_paywall_operation,
    parse_owner_paywall_snapshot,
)
from apps.extraction.models import ImportJob
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo


def create_approved_fixture(domains, *, revision=1):
    return DiscoverRecommendationSnapshot.objects.create(
        snapshot_scope_key=OWNER_PAYWALL_CURRENT_KEY,
        policy_version=OWNER_PAYWALL_POLICY_VERSION,
        ranking_engine=OWNER_PAYWALL_RANKING_ENGINE,
        payload_json={"revision": revision, "domains": domains},
        expires_at=timezone.now() + timedelta(days=1),
    )


@pytest.mark.django_db
def test_live_revision_removal_unavailable_and_private_library(monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "local-fixture-secret")
    user = UserProfile.objects.create(clerk_user_id="test-reader")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: user if token == "test-reader" else None)
    url, url_hash = canonicalize_url("https://edition.held.example/synthetic/article")
    article = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=url_hash, visibility_zone="public", source_type="web",
        source_domain="edition.held.example", title="Synthetic owner-policy edition", access_state="public_full",
    )
    item = LibraryItem.objects.create(user=user, article=article, import_status="ready")
    private = CanonicalArticle.objects.create(
        canonical_url=url, url_hash=url_hash, visibility_zone="private", owner_user=user, source_type="web",
        source_domain="edition.held.example", title="Synthetic private edition", access_state="authorized_full",
    )
    private_item = LibraryItem.objects.create(user=user, article=private, import_status="ready")
    for target in (article, private):
        article_content_repo.write_article_content(target, blocks=[{
            "locator_id": "blk_v1_0000_1111aaaa", "position": 0, "block_type": "paragraph",
            "plain_text": "A readable synthetic saved edition with no publisher traffic.",
        }])
    client = Client()
    service_path = "/v1/discover/owner-paywall-snapshot"
    service = {"HTTP_X_WORKER_SECRET": "local-fixture-secret"}
    human = {"HTTP_AUTHORIZATION": "Bearer test-reader"}
    assert client.get(service_path, **service).status_code == 503
    assert client.get(service_path, **human).status_code == 401
    assert client.get(service_path, HTTP_X_READERPOD_API_USER_ID=user.clerk_user_id, **service).status_code == 401
    row = create_approved_fixture(["held.example", "another.example"])
    before = client.get(service_path, **service)
    assert before.status_code == 200
    assert before.json() == {"revision": 1, "domains": ["another.example", "held.example"]}
    assert "no-store" in before["Cache-Control"]
    assert evaluate_extraction_policy(url).decision == "paywall_handoff"
    assert evaluate_extraction_policy("https://held.example.invalid/fictional").decision == "open"
    assert source_polling_disposition(site_domain="held.example", feed_url="", is_active=True, is_withdrawn=False) == "policy_hold"
    detail = client.get(f"/v1/library/items/{item.id}", **human)
    assert detail.json()["article"]["fallback_reason"] == "owner_paywall_policy"
    assert client.get(f"/v1/library/items/{item.id}/content", **human).json()["code"] == "owner_paywall_policy"
    assert client.get(f"/v1/library/items/{private_item.id}/content", **human).status_code == 200

    with CaptureQueriesContext(connection) as ready_queries:
        assert client.get("/v1/library/items", **human).status_code == 200
    other = UserProfile.objects.create(clerk_user_id="another-reader")
    expected_pending = set()
    for n in range(4):
        key = f"fallback-{n}"
        link, digest = canonicalize_url(f"https://edition.held.example/example-{n}")
        fallback = CanonicalArticle.objects.create(
            canonical_url=link, url_hash=digest, visibility_zone="public", source_type="web",
            source_domain="edition.held.example", title="Fallback", access_state="fetch_failed",
        )
        saved = LibraryItem.objects.create(user=user, article=fallback, import_status="fallback", idempotency_key=key)
        ImportJob.objects.create(
            user=other if n == 2 else user, idempotency_key=key, submitted_url=url if n == 3 else link,
            status="fallback", provider_used="owner_paywall_policy",
        )
        if n < 2:
            expected_pending.add(str(saved.id))
    with CaptureQueriesContext(connection) as mixed_queries:
        page = client.get("/v1/library/items", **human).json()["items"]
    assert {it["id"] for it in page if it["owner_paywall_recovery_pending"]} == expected_pending
    assert len(mixed_queries) <= len(ready_queries) + 1, "At most one hold-history lookup for the entire page"

    with owner_paywall_operation():
        assert current_owner_paywall().revision == 1
        DiscoverRecommendationSnapshot.objects.filter(pk=row.pk).update(payload_json={"revision": 2, "domains": []})
        assert current_owner_paywall().held("held.example")  # One decision within already-admitted work.
    assert client.get(service_path, **service).json() == {"revision": 2, "domains": []}
    stale = client.get(f"/v1/library/items/{item.id}", HTTP_X_READERPOD_OWNER_PAYWALL_REVISION="1", **service, **human)
    assert stale.status_code == 503
    assert stale.json()["code"] == "owner_paywall_snapshot_changed"
    forged = client.get(f"/v1/library/items/{item.id}", HTTP_X_READERPOD_OWNER_PAYWALL_REVISION="1", **human)
    assert forged.status_code == 200
    assert forged.json()["article"]["access_state"] == "public_full"
    assert evaluate_extraction_policy(url).decision == "open"
    assert source_polling_disposition(site_domain="held.example", feed_url="", is_active=True, is_withdrawn=False) == "active"
    detail = client.get(f"/v1/library/items/{item.id}", **human)
    assert detail.json()["article"]["access_state"] == "public_full"
    assert detail.json()["article"]["fallback_reason"] is None
    assert client.get(f"/v1/library/items/{item.id}/content", **human).status_code == 200

    def broken(*args, **kwargs):
        raise DatabaseError("synthetic unavailable connection")

    monkeypatch.setattr(DiscoverRecommendationSnapshot.objects, "filter", broken)
    with pytest.raises(OwnerPaywallUnavailable):
        load_current_owner_paywall()
    assert evaluate_extraction_policy(url).decision == "open"
    assert client.get(service_path, **service).status_code == 503
    ordinary = client.get(f"/v1/library/items/{item.id}/content", **human)
    assert ordinary.status_code == 200
    assert ordinary.json()["owner_paywall_decision"] == "unknown"


@pytest.mark.parametrize("rev,domains", [(False, []), (0, []), (1, ["held.example", "held.example"]), (1, ["https://held.example"])])
def test_snapshot_invalidity_cannot_be_an_approved_empty_policy(rev, domains):
    with pytest.raises(OwnerPaywallUnavailable):
        parse_owner_paywall_snapshot(rev, domains)


@pytest.mark.django_db
@pytest.mark.parametrize("retry_mode", ["same_key", "new_key", "native"])
@pytest.mark.parametrize("stored_edition", [True, False])
def test_held_import_recovers_original_item_on_approved_removal(retry_mode, stored_edition, monkeypatch):
    from apps.extraction.service import ContentExtractionService

    owner = UserProfile.objects.create(clerk_user_id="hold-owner")
    other = UserProfile.objects.create(clerk_user_id="hold-other")
    identities = {user.clerk_user_id: user for user in (owner, other)}
    monkeypatch.setenv("WORKER_SHARED_SECRET", "local-hold-service")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: identities.get(token))
    origin_calls = []

    def no_publisher_fetch(*args, **kwargs):
        origin_calls.append(True)
        raise AssertionError("Do not fetch a real publisher or retry an Edge terminal result")

    monkeypatch.setattr(ContentExtractionService, "extract", no_publisher_fetch)
    client = Client()
    row = create_approved_fixture(["held.example"])
    url = "https://edition.held.example/synthetic-first-save"
    original_key = "original-owner-hold-key"
    retry_key = original_key if retry_mode == "same_key" else "new-key-for-same-article"
    ordinary_text = "Complete authorized synthetic body from an ordinary publisher response."
    private_text = "Unchanged private saved body for this same URL, separate from the public edition."
    stored_text = "Existing verified synthetic public edition from an earlier ordinary save."
    extracted = {
        "title": "Synthetic first save after approval removal",
        "access_state": "public_full",
        "blocks": [{"block_type": "paragraph", "plain_text": ordinary_text, "position": 0}],
    }

    def submit(key, receipt=None, *, revision=None, trusted=True, actor="hold-owner"):
        headers = {"HTTP_AUTHORIZATION": f"Bearer {actor}", "HTTP_IDEMPOTENCY_KEY": key}
        if trusted:
            headers["HTTP_X_WORKER_SECRET"] = "local-hold-service"
        if revision:
            headers["HTTP_X_READERPOD_OWNER_PAYWALL_REVISION"] = str(revision)
        payload = {"url": url, "saved_via": "share_extension", "tags": ["unchanged-tag"]}
        if receipt is not None:
            payload["preextracted_content"] = receipt
        return client.post("/v1/library/imports", payload, content_type="application/json", **headers)

    held = submit(original_key, extracted, revision=1)
    assert held.status_code == 201, held.content
    saved = held.json()
    item_id = saved["library_item"]["id"]
    content_path = f"/v1/library/items/{item_id}/content"
    assert saved["library_item"]["import_status"] == "fallback"
    assert saved["library_item"]["article"]["fallback_reason"] == "owner_paywall_policy"
    assert client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner").status_code == 404
    item = LibraryItem.objects.get(pk=item_id)
    article = item.article
    assert article_content_repo.read_article_content(article, requesting_user_id=owner.id) is None
    private = CanonicalArticle.objects.create(
        canonical_url=article.canonical_url, url_hash=article.url_hash, visibility_zone="private",
        owner_user=owner, source_type="web", source_domain=article.source_domain,
        title="Private copy", access_state="authorized_full",
    )
    private_item = LibraryItem.objects.create(user=owner, article=private, import_status="ready")
    block = {"locator_id": "blk_v1_0000_1111aaaa", "position": 0, "block_type": "paragraph"}
    article_content_repo.write_article_content(private, blocks=[{**block, "plain_text": private_text}])

    for approved in (None, {"revision": 1, "domains": ["not a domain"]}):
        change = {"expires_at": timezone.now() - timedelta(seconds=1)} if approved is None else {
            "expires_at": timezone.now() + timedelta(days=1), "payload_json": approved,
        }
        DiscoverRecommendationSnapshot.objects.filter(pk=row.pk).update(**change)
        unknown = submit(retry_key, extracted)
        assert unknown.status_code == 200
        prior = unknown.json()["library_item"]
        assert prior["import_status"] == "fallback"
        assert prior["owner_paywall_recovery_pending"] is True
        assert prior["article"]["owner_paywall_decision"] == "unknown"
        assert prior["article"]["fallback_reason"] != "owner_paywall_policy"
        withheld = client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner")
        assert withheld.status_code == 503
        assert withheld.json()["code"] == "owner_paywall_removal_unverified"
        article.refresh_from_db()
        assert article_content_repo.read_article_content(article, requesting_user_id=owner.id) is None
        private_content = client.get(
            f"/v1/library/items/{private_item.id}/content", HTTP_AUTHORIZATION="Bearer hold-owner",
        )
        assert private_content.json()["blocks"][0]["plain_text"] == private_text
    if stored_edition:
        # Another user may already retain a valid public edition. Its presence
        # may not satisfy release of this user's known, outstanding owner hold.
        article_content_repo.write_article_content(article, blocks=[{**block, "plain_text": stored_text}])
        other_item = LibraryItem.objects.create(user=other, article=article, import_status="ready")
        withheld = client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner")
        assert withheld.status_code == 503
        ordinary = client.get(f"/v1/library/items/{other_item.id}/content", HTTP_AUTHORIZATION="Bearer hold-other")
        assert ordinary.status_code == 200
        assert ordinary.json()["owner_paywall_decision"] == "unknown"
        assert ordinary.json()["blocks"][0]["plain_text"] == stored_text

    DiscoverRecommendationSnapshot.objects.filter(pk=row.pk).update(payload_json={"revision": 2, "domains": []})
    stale = submit(retry_key, extracted, revision=1)
    assert stale.status_code == 503
    assert client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-other").status_code == 404
    injected = submit(retry_key, extracted, trusted=False)
    assert injected.status_code == 200
    assert injected.json()["library_item"]["import_status"] == "fallback"
    if stored_edition:
        assert client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner").status_code == 200
    else:
        assert client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner").status_code == 404
        denied = submit(retry_key, {
            "access_state": "fetch_failed", "fallback_reason": "publisher_restricted", "blocks": [],
        }, revision=2)
        assert denied.status_code == 200
        body = denied.json()["library_item"]
        assert body["article"]["fallback_reason"] == "publisher_restricted"
        assert body["article"]["access_state"] == "fetch_failed"
        assert client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner").status_code == 404

    if retry_mode == "native":
        from apps.extraction.locators import build_content_blocks
        from apps.extraction.service import ExtractedContent

        def native_success(service, candidate):
            origin_calls.append(candidate)
            return ExtractedContent(
                canonical_url=candidate, source_type="web", source_domain=article.source_domain,
                title=extracted["title"], authors=[], published_at=None, detected_language="en",
                access_state="public_full", fallback_reason=None, word_count=8, provider_used="synthetic",
                blocks=build_content_blocks(extracted["blocks"]),
            )

        with monkeypatch.context() as direct:
            direct.setattr(ContentExtractionService, "extract", native_success)
            released = submit(retry_key, trusted=False)
    else:
        released = submit(retry_key, extracted, revision=2)
    assert released.status_code == 200, released.content
    assert released.json()["deduplicated"] is True
    assert released.json()["import_job_id"] == saved["import_job_id"]
    assert released.json()["library_item"]["id"] == item_id
    assert released.json()["library_item"]["import_status"] == "ready"
    assert released.json()["library_item"]["owner_paywall_recovery_pending"] is False
    assert released.json()["library_item"]["tags"] == ["unchanged-tag"]
    assert released.json()["library_item"]["article"]["access_state"] == "public_full"
    assert released.json()["library_item"]["article"]["owner_paywall_decision"] == "not_listed"
    content = client.get(content_path, HTTP_AUTHORIZATION="Bearer hold-owner")
    assert content.status_code == 200, content.content
    assert content.json()["blocks"][0]["plain_text"] == (stored_text if stored_edition else ordinary_text)
    assert content.json()["content_version"] == article.content_version
    assert content.json()["owner_paywall_decision"] == "not_listed"
    private_content = client.get(f"/v1/library/items/{private_item.id}/content", HTTP_AUTHORIZATION="Bearer hold-owner")
    assert private_content.json()["blocks"][0]["plain_text"] == private_text
    assert ImportJob.objects.filter(user_id=owner.id).count() == 1
    job = ImportJob.objects.get(pk=saved["import_job_id"])
    assert (job.status, job.error_category) == ("completed", "")
    assert origin_calls == ([article.canonical_url] if retry_mode == "native" and not stored_edition else [])
