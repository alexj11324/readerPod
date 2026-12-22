"""Only an authorized, explicit Django admin edit can withdraw a published article."""

import json
from datetime import datetime
from hashlib import sha256
from io import BytesIO
from unittest.mock import Mock

import pytest
from botocore.exceptions import ClientError
from django.urls import reverse

from apps.accounts.models import UserProfile
from apps.discovery.models import CatalogItem, DiscoverySource
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle
from apps.library.storage import content_store

pytestmark = pytest.mark.django_db
KEY = "discover/publication/v1/current.json"
ETAG = '"e023a25ab058fb3d55daf771408a052a"'
DOMAIN = "papers.example"


def digest(value):
    return sha256(value.encode()).hexdigest()


@pytest.fixture
def edition(monkeypatch, settings):
    settings.CLOUDFLARE_R2_ENDPOINT = "https://storage.invalid"
    settings.CLOUDFLARE_R2_BUCKET = "test-catalog"
    settings.CLOUDFLARE_R2_ACCESS_KEY_ID = "test"
    settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY = "test"
    source = DiscoverySource.objects.create(
        name="Research", site_domain=DOMAIN, default_topics=["science"],
        feed_url=f"https://{DOMAIN}/Feed?channel=A",
    )
    url, url_hash = canonicalize_url(f"https://{DOMAIN}/article/1")
    article = CanonicalArticle.objects.create(
        url_hash=url_hash, canonical_url=url, source_domain=DOMAIN, title="First edition",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = CatalogItem.objects.create(
        article=article, source=source, url_hash=url_hash, canonical_url=url,
        title=article.title, source_name=source.name, source_domain=DOMAIN,
        authors=[{"name": "Writer"}], topics=["science"],
    )
    imported = {
        "id": str(item.pk), "canonical_url": url, "title": item.title, "content_kind": "article",
        "catalog_source_id": str(source.pk), "source_domain": DOMAIN,
    }
    daily = {
        "canonical_url": f"https://{DOMAIN}/article/2", "content_kind": "article",
        "daily_feed_key": digest('["https://papers.example/Feed?channel=A","papers.example","rss"]'),
        "source_domain": DOMAIN,
    }
    sibling = {
        **daily, "canonical_url": f"https://{DOMAIN}/article/3",
        "daily_feed_key": digest('["https://papers.example/Feed?channel=a","papers.example","rss"]'),
    }
    body = {
        "automated": True, "run_completed_at": "2020-01-01T00:00:00Z",
        "items": [imported, daily, sibling], "item_count": 3,
        "recommendations": {"keys": ["existing"]}, "withdrawn_article_digests": ["a" * 64],
    }
    r2 = Mock()
    r2.get_object.side_effect = lambda **kwargs: {
        "ETag": ETAG, "Body": BytesIO(json.dumps(body).encode()),
    }
    monkeypatch.setattr(content_store, "_client", lambda: r2)
    return item, body, r2


def edit(client, row, **changes):
    path = reverse(f"admin:discovery_{row._meta.model_name}_change", args=[row.pk])
    form = client.get(path).context["adminform"].form
    data = {"_save": "Save"}
    for field in form:
        value = field.value()
        if isinstance(value, datetime):
            data[field.name + "_0"], data[field.name + "_1"] = value.date(), value.time()
        elif value is not None:
            data[field.name] = value
    response = client.post(path, {**data, **changes})
    assert response.status_code != 200, response.context["adminform"].form.errors
    return response.status_code


@pytest.mark.parametrize("changes", [
    {"rights_state": "withdrawn"}, {"rights_state": "partial_preview"},
    {"rights_state": "access_restricted"}, {"rights_state": "authorized_private_full"},
])
def test_explicit_article_withdrawal_only_changes_the_selected_work(admin_client, edition, changes):
    item, body, r2 = edition
    assert edit(admin_client, item, **changes) == 302
    r2.get_object.assert_called_once_with(Bucket="test-catalog", Key=KEY)
    r2.put_object.assert_called_once()
    written = r2.put_object.call_args.kwargs
    assert (written["Bucket"], written["Key"], written["IfMatch"]) == ("test-catalog", KEY, ETAG)
    assert json.loads(written["Body"]) == {
        **body, "items": body["items"][1:], "item_count": 2,
        "withdrawn_article_digests": sorted(["a" * 64, item.url_hash]),
    }
    assert edit(admin_client, item, **changes) == 302
    assert r2.get_object.call_count == r2.put_object.call_count == 1


@pytest.mark.parametrize("changes", [
    {"is_dead_link": True},
    {"is_suppressed": True},
    {"triage_action": "suppress_from_discover"},
])
def test_dead_link_and_discover_suppression_leave_r2_publication_untouched(admin_client, edition, changes):
    item, _, r2 = edition
    assert edit(admin_client, item, **changes) == 302
    item.refresh_from_db()
    for field, expected in changes.items():
        assert getattr(item, field) == expected
    assert not r2.mock_calls


def test_source_withdrawal_uses_exact_feed_or_catalog_source(admin_client, edition):
    item, body, r2 = edition
    assert edit(admin_client, item.source, is_withdrawn=True) == 302
    assert json.loads(r2.put_object.call_args.kwargs["Body"]) == {
        **body, "items": body["items"][2:], "item_count": 1,
        "withdrawn_article_digests": sorted([
            "a" * 64, item.url_hash, digest(body["items"][1]["canonical_url"]),
        ]),
    }


def test_inactivity_ordinary_updates_and_unprivileged_requests_leave_release_untouched(
    admin_client, client, edition, django_user_model,
):
    item, _, r2 = edition
    target = reverse("admin:discovery_catalogitem_change", args=[item.pk])
    assert client.post(target, {"rights_state": "withdrawn"}).status_code == 302
    client.force_login(django_user_model.objects.create(username="observer", is_staff=True))
    assert client.post(target, {"rights_state": "withdrawn"}).status_code == 403
    item.refresh_from_db()
    assert item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert edit(admin_client, item.source, is_active=False) == 302
    assert edit(admin_client, item, title="New headline", rights_state="transient_error") == 302
    CatalogItem.objects.filter(pk=item.pk).update(is_dead_link=True)
    item.refresh_from_db()
    assert item.title == "New headline"
    assert not r2.mock_calls


def test_withdrawing_the_final_daily_article_keeps_a_tombstone(admin_client, edition):
    item, body, r2 = edition
    daily = body["items"][1]
    daily["canonical_url"] = item.canonical_url
    body.update(items=[daily], item_count=1)
    del body["withdrawn_article_digests"]
    assert edit(admin_client, item, rights_state="withdrawn") == 302
    assert json.loads(r2.put_object.call_args.kwargs["Body"]) == {
        **body, "items": [], "item_count": 0, "withdrawn_article_digests": [item.url_hash],
    }


def test_submitted_replacement_feed_cannot_target_the_other_publication(admin_client, edition):
    item, body, r2 = edition
    assert edit(admin_client, item.source, is_withdrawn=True, feed_url=f"https://{DOMAIN}/Feed?channel=a") == 302
    assert json.loads(r2.put_object.call_args.kwargs["Body"])["items"] == [body["items"][2]]


def test_user_owned_record_cannot_authorize_a_publication_change(admin_client, edition):
    item, _, r2 = edition
    owner = UserProfile.objects.create(clerk_user_id="synthetic-owner")
    CanonicalArticle.objects.filter(pk=item.article_id).update(owner_user=owner)
    assert edit(admin_client, item, rights_state="withdrawn") == 503
    assert not r2.mock_calls


@pytest.mark.parametrize("problem", ["changed", "malformed", "unconfigured", "missing_etag", "incomplete"])
def test_unconfirmed_withdrawal_cannot_report_success_or_commit(admin_client, edition, problem, settings):
    item, body, r2 = edition
    if problem == "changed":
        r2.put_object.side_effect = ClientError(
            {"Error": {"Code": "PreconditionFailed"}, "ResponseMetadata": {"HTTPStatusCode": 412}},
            "PutObject",
        )
    elif problem == "missing_etag":
        r2.get_object.side_effect = lambda **kwargs: {"Body": BytesIO(json.dumps(body).encode())}
    elif problem == "incomplete":
        body["items"].pop()
    elif problem == "malformed":
        body["withdrawn_article_digests"] = ["not a digest"]
    else:
        settings.CLOUDFLARE_R2_ENDPOINT = ""
    assert edit(admin_client, item, rights_state="withdrawn") == 503
    item.refresh_from_db()
    assert item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert r2.put_object.call_count == (1 if problem == "changed" else 0)


def test_r2_withdrawal_followed_by_db_rollback_recovers_idempotently_on_retry(
    admin_client, edition, monkeypatch,
):
    from django.contrib.admin.models import LogEntry
    from django.db import DatabaseError

    item, body, r2 = edition
    stored = {"etag": ETAG, "body": json.loads(json.dumps(body))}

    def fake_get(**kwargs):
        return {"ETag": stored["etag"], "Body": BytesIO(json.dumps(stored["body"]).encode())}

    def fake_put(**kwargs):
        assert kwargs["IfMatch"] == stored["etag"]
        stored["body"] = json.loads(kwargs["Body"])
        stored["etag"] = '"updated-after-withdrawal"'
        return {}

    r2.get_object.side_effect = fake_get
    r2.put_object.side_effect = fake_put

    original_log = LogEntry.objects.log_actions
    fail_once = {"armed": True}

    def fail_after_r2(*args, **kwargs):
        if fail_once["armed"]:
            fail_once["armed"] = False
            raise DatabaseError("simulated commit failure after R2 put")
        return original_log(*args, **kwargs)

    monkeypatch.setattr(LogEntry.objects, "log_actions", fail_after_r2)
    with pytest.raises(DatabaseError, match="simulated commit failure"):
        edit(admin_client, item, rights_state="withdrawn")

    # R2 already holds the withdrawal + digest tombstone, while DB rolled back.
    item.refresh_from_db()
    assert item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert item.url_hash in stored["body"]["withdrawn_article_digests"]
    assert all(row["canonical_url"] != item.canonical_url for row in stored["body"]["items"])
    assert r2.put_object.call_count == 1

    # Retrying the admin withdrawal recovers DB state idempotently without rewriting R2.
    assert edit(admin_client, item, rights_state="withdrawn") == 302
    item.refresh_from_db()
    assert item.rights_state == CatalogItem.RightsState.WITHDRAWN
    assert item.url_hash in stored["body"]["withdrawn_article_digests"]
    assert r2.put_object.call_count == 1
