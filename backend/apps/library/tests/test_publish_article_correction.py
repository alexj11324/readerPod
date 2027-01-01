import pytest
from django.core.management import call_command
from django.core.management.base import CommandError
from django.db import connection
from django.test import Client

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.audio.models import Highlight
from apps.library.api import _serialize_article
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store


@pytest.mark.django_db
@pytest.mark.parametrize("position", [0, 1, 2, 9, 31])
def test_correction_publishes_only_one_new_public_edition(settings, monkeypatch, tmp_path, position):
    settings.CLOUDFLARE_R2_ENDPOINT = ""
    settings.CONTENT_WRITE_MARKDOWN = True
    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path / "r2"))
    article = CanonicalArticle.objects.create(
        canonical_url="https://publisher.example/story",
        url_hash="story",
        source_domain="publisher.example",
        title="Story",
    )
    owner = UserProfile.objects.create(clerk_user_id="correction-test-owner")
    saved = LibraryItem.objects.create(user=owner, article=article, note="Keep my note", progress_ratio=0.4)
    original = article_content_repo.write_article_content(article, markdown_body="Retain this paragraph.\n\nOriginal body.")
    retained_locator = original["blocks"][0]["locator_id"]
    saved.progress_locator_id = retained_locator
    saved.save(update_fields=["progress_locator_id"])
    highlight = Highlight.objects.create(
        user=owner, article=article, library_item=saved,
        start_locator_id=retained_locator, end_locator_id=retained_locator,
    )
    previous_key = article.r2_markdown_key
    correction = tmp_path / "reviewed.md"
    correction.write_text("Retain this paragraph.\n\nOriginal body.", encoding="utf-8")
    stored = article_content_repo.read_article_content(article, prefer_markdown=True)
    with monkeypatch.context() as patch:
        patch.setattr(article_content_repo, "read_article_content", lambda *args, **kwargs: {
            **stored, "content_version": 0,
        })
        with pytest.raises(CommandError, match="does not match"):
            call_command("publish_article_correction", str(article.id), "1", str(correction))
    if connection.vendor == "postgresql":
        with pytest.raises(CommandError, match="must write to the configured R2 store"):
            call_command("publish_article_correction", str(article.id), "1", str(correction), "--apply")
    # Exercise the command with temporary local object storage, including on the PG CI runner.
    # The production admission check is tested above; the store's actual write backend stays local.
    monkeypatch.setattr(type(content_store), "is_r2_enabled", property(lambda _store: True))
    correction.write_text("Changes only, deleting the anchor.", encoding="utf-8")
    with pytest.raises(CommandError, match="reading or annotation anchor"):
        call_command("publish_article_correction", str(article.id), "1", str(correction), "--apply")
    # Moving a retained paragraph across arbitrary new siblings must preserve
    # both reading progress and highlights, including after a failed write.
    paragraphs = ["Corrected body.", *(f"Corrected paragraph {i}." for i in range(1, position))]
    paragraphs.insert(position, "Retain this paragraph.")
    corrected = "\n\n".join(paragraphs)
    correction.write_text(corrected, encoding="utf-8")
    call_command("publish_article_correction", str(article.id), "1", str(correction))
    article.refresh_from_db()
    assert article.content_version == 1
    with monkeypatch.context() as patch:
        def storage_failed(*args, **kwargs):
            raise OSError("fixture failure")

        patch.setattr(content_store, "put_text", storage_failed)
        with pytest.raises(OSError, match="fixture failure"):
            call_command("publish_article_correction", str(article.id), "1", str(correction), "--apply")
    article.refresh_from_db()
    assert article.content_version == 1 and article.r2_markdown_key == previous_key

    call_command("publish_article_correction", str(article.id), "1", str(correction), "--apply")
    article.refresh_from_db()
    assert article.content_version == 2
    assert article.r2_markdown_key != previous_key
    assert _serialize_article(article).content_version == 2
    saved.refresh_from_db()
    assert saved.note == "Keep my note" and saved.progress_ratio == 0.4
    assert saved.progress_locator_id == retained_locator
    highlight.refresh_from_db()
    assert highlight.start_locator_id == retained_locator
    assert content_store.get_text(previous_key).strip() == "Retain this paragraph.\n\nOriginal body."
    assert content_store.get_text(article.r2_markdown_key).strip() == corrected
    installed = article_content_repo.read_article_content(article, prefer_markdown=True)
    assert installed["blocks"][position]["locator_id"] == retained_locator
    # Existing authorized cloud metadata/content routes expose the reviewed stored
    # edition to background hydration without consulting the publisher.
    visitor = UserProfile.objects.create(clerk_user_id="correction-test-visitor")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda _self, _request, token: {
        "fixture-owner": owner, "fixture-visitor": visitor,
    }.get(token))
    client = Client()
    path = f"/v1/library/items/{saved.id}"
    meta = client.get(path, HTTP_AUTHORIZATION="Bearer fixture-owner")
    content = client.get(path + "/content?format=markdown_v1", HTTP_AUTHORIZATION="Bearer fixture-owner")
    assert meta.status_code == content.status_code == 200
    assert meta.json()["article"]["content_version"] == content.json()["content_version"] == 2
    assert content.json()["blocks"][position]["locator_id"] == retained_locator
    assert content.json()["markdown_body"].strip() == corrected
    assert client.get(path, HTTP_AUTHORIZATION="Bearer fixture-visitor").status_code == 404
    assert client.get(path + "/content", HTTP_AUTHORIZATION="Bearer fixture-visitor").status_code == 404
    with pytest.raises(CommandError, match="no longer current"):
        call_command("publish_article_correction", str(article.id), "1", str(correction), "--apply")
    call_command("publish_article_correction", str(article.id), "2", str(correction), "--apply")
    article.refresh_from_db()
    assert article.content_version == 2


@pytest.mark.django_db
def test_reviewed_correction_emits_owner_only_replayable_hint(settings, monkeypatch, tmp_path):
    from datetime import timedelta
    from uuid import uuid4

    from django.utils import timezone

    from apps.sync.models import SyncChangeLog
    from apps.sync.service import (
        ARTICLE_CORRECTION_ORIGIN,
        pull_sync_deltas,
        push_sync_mutations,
    )

    settings.CLOUDFLARE_R2_ENDPOINT = ""
    settings.CONTENT_WRITE_MARKDOWN = True
    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path / "r2"))
    monkeypatch.setattr(type(content_store), "is_r2_enabled", property(lambda _store: True))
    article = CanonicalArticle.objects.create(
        canonical_url="https://publisher.example/reviewed", url_hash="reviewed",
        source_domain="publisher.example", title="Reviewed", access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    owners = [UserProfile.objects.create(clerk_user_id=f"correction-fixture-{n}") for n in range(4)]
    saved = [
        LibraryItem.objects.create(user=owners[0], article=article, state=LibraryItem.State.QUEUE, note="Private queue note"),
        LibraryItem.objects.create(user=owners[1], article=article, state=LibraryItem.State.ARCHIVE),
        LibraryItem.objects.create(user=owners[2], article=article, saved_via=LibraryItem.SavedVia.AUTHORIZED_WEB),
        LibraryItem.objects.create(user=owners[3], article=article, saved_via=LibraryItem.SavedVia.NEWSLETTER_FORWARDING),
    ]
    article_content_repo.write_article_content(article, markdown_body="Original readable paragraph.")
    reviewed = tmp_path / "reviewed.md"
    reviewed.write_text("Original readable paragraph.\n\nApproved addition.", encoding="utf-8")

    # Dry run and a storage failure must not create events or publish a version.
    call_command("publish_article_correction", str(article.pk), "1", str(reviewed))
    assert not SyncChangeLog.objects.exists()
    with monkeypatch.context() as patch:
        def write_failed(*args, **kwargs):
            raise OSError("fixture storage unavailable")
        patch.setattr(article_content_repo, "write_article_content", write_failed)
        with pytest.raises(OSError):
            call_command("publish_article_correction", str(article.pk), "1", str(reviewed), "--apply")
    article.refresh_from_db()
    assert article.content_version == 1 and not SyncChangeLog.objects.exists()

    # Pre-existing expired, unrelated change is not replayed to the correction-aware consumer.
    expired = SyncChangeLog.objects.create(
        user=owners[0], entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM, entity_id=saved[0].pk,
        operation=SyncChangeLog.Operation.UPSERT, origin_device_id="ios-fixture-old", mutation_id=uuid4(),
        payload_json={"note": "Expired normal metadata"},
    )
    SyncChangeLog.objects.filter(pk=expired.pk).update(created_at=timezone.now() - timedelta(days=40))
    call_command("publish_article_correction", str(article.pk), "1", str(reviewed), "--apply")
    article.refresh_from_db()
    hints = list(SyncChangeLog.objects.filter(origin_device_id=ARTICLE_CORRECTION_ORIGIN).order_by("user_id"))
    assert article.content_version == 2
    assert {hint.user_id for hint in hints} == {owners[0].pk, owners[1].pk}
    assert {hint.entity_id for hint in hints} == {saved[0].pk, saved[1].pk}
    assert all(hint.payload_json["approved_article_version"] == 2 for hint in hints)
    call_command("publish_article_correction", str(article.pk), "2", str(reviewed), "--apply")
    assert SyncChangeLog.objects.filter(origin_device_id=ARTICLE_CORRECTION_ORIGIN).count() == 2

    # Legacy wire is unchanged; cursor may advance without an understood marker.
    # Do not emit an ordinary upsert that could cause old metadata-only refresh.
    legacy = pull_sync_deltas(user=owners[0], cursor=expired.seq, device_id="ios-legacy-fixture")
    assert not legacy["changes"]
    assert legacy["next_cursor"] > expired.seq
    # Upgraded cursor starts at zero (even after old cursor advanced), only approved
    # retained hints cross expiry; no unrelated old private metadata.
    SyncChangeLog.objects.filter(origin_device_id=ARTICLE_CORRECTION_ORIGIN).update(
        created_at=timezone.now() - timedelta(days=35)
    )
    new = pull_sync_deltas(user=owners[0], cursor=0, device_id="ios-new-fixture",
                           limit=1, article_corrections=True)
    assert not new["resync_required"]
    assert new["changes"][0]["entity_id"] == saved[0].pk
    assert new["changes"][0]["payload"] == {"article_id": str(article.pk), "approved_article_version": 2}
    assert new["next_cursor"] > expired.seq
    # A later expired ordinary row must not trap the upgraded cursor below the
    # expiry floor. Pagination must still retain the earlier correction.
    late_expired = SyncChangeLog.objects.create(
        user=owners[0], entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM, entity_id=saved[0].pk,
        operation=SyncChangeLog.Operation.UPSERT, origin_device_id="ios-fixture-old", mutation_id=uuid4(),
        payload_json={"note": "Expired later ordinary metadata"},
    )
    SyncChangeLog.objects.filter(pk=late_expired.pk).update(created_at=timezone.now() - timedelta(days=35))
    current = SyncChangeLog.objects.create(
        user=owners[0], entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM, entity_id=saved[0].pk,
        operation=SyncChangeLog.Operation.UPSERT, origin_device_id="ios-fixture-new", mutation_id=uuid4(),
        payload_json={"note": "Current ordinary metadata"},
    )
    page1 = pull_sync_deltas(user=owners[0], cursor=0, device_id="ios-page-fixture",
                             limit=1, article_corrections=True)
    assert page1["has_more"] and page1["changes"] == new["changes"]
    page2 = pull_sync_deltas(user=owners[0], cursor=page1["next_cursor"], device_id="ios-page-fixture",
                             limit=1, article_corrections=True)
    assert not page2["has_more"] and page2["next_cursor"] == current.seq
    assert page2["changes"][0]["payload"] == {"note": "Current ordinary metadata"}
    current.delete()
    exhausted = pull_sync_deltas(user=owners[0], cursor=page1["next_cursor"], device_id="ios-page-fixture",
                                 limit=1, article_corrections=True)
    assert not exhausted["changes"] and exhausted["next_cursor"] == late_expired.seq
    for owner in owners[2:]:
        assert not pull_sync_deltas(user=owner, cursor=0, device_id="ios-other-fixture",
                                    article_corrections=True)["changes"]

    # Neither a forged server origin nor a marker from the ordinary mutation API can publish a correction.
    for device, payload, code in [
        (ARTICLE_CORRECTION_ORIGIN, {}, "reserved_server_origin"),
        ("ios-client-fixture", {"approved_article_version": 30}, "server_owned_article_correction"),
    ]:
        result = push_sync_mutations(user=owners[0], device_id=device, platform="ios", app_version="1.0",
            mutations=[{"mutation_id": str(uuid4()), "entity_type": "library_item", "entity_id": str(saved[0].pk),
                        "operation": "upsert", "payload": payload}])
        assert result["results"][0]["status"] == "rejected"
        assert result["results"][0]["error_code"] == code
    assert SyncChangeLog.objects.filter(origin_device_id=ARTICLE_CORRECTION_ORIGIN).count() == 2
    saved[0].delete()
    withdrawn_holder = pull_sync_deltas(user=owners[0], cursor=0, device_id="ios-other-fixture",
                                         article_corrections=True)
    assert not withdrawn_holder["changes"]
    assert withdrawn_holder["next_cursor"] > 0  # skipped holder does not block the stream


@pytest.mark.django_db
def test_reviewed_correction_does_not_publish_on_holder_race_or_event_failure(settings, monkeypatch, tmp_path):
    from django.db.models import QuerySet

    from apps.library.management.commands import publish_article_correction as correction
    from apps.sync.models import SyncChangeLog

    settings.CLOUDFLARE_R2_ENDPOINT = ""
    settings.CONTENT_WRITE_MARKDOWN = True
    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path / "r2"))
    monkeypatch.setattr(type(content_store), "is_r2_enabled", property(lambda _store: True))
    article = CanonicalArticle.objects.create(canonical_url="https://publisher.example/racing", url_hash="racing",
                                              source_domain="publisher.example", title="Race")
    a = UserProfile.objects.create(clerk_user_id="correction-race-first")
    b = UserProfile.objects.create(clerk_user_id="correction-race-late")
    LibraryItem.objects.create(user=a, article=article)
    article_content_repo.write_article_content(article, markdown_body="Original readable paragraph.")
    reviewed = tmp_path / "reviewed.md"
    reviewed.write_text("Original readable paragraph.\n\nReviewed addition.", encoding="utf-8")
    old = (article.content_version, article.r2_markdown_key)
    original_select = QuerySet.select_for_update
    seen = []
    with monkeypatch.context() as patch:
        def simulated_new_holder(query, *args, **kwargs):
            if query.model is CanonicalArticle and not seen:
                seen.append(True)
                LibraryItem.objects.create(user=b, article=article)
            return original_select(query, *args, **kwargs)
        patch.setattr(QuerySet, "select_for_update", simulated_new_holder)
        with pytest.raises(CommandError, match="holders changed"):
            call_command("publish_article_correction", str(article.pk), "1", str(reviewed), "--apply")
    assert seen == [True]
    article.refresh_from_db()
    assert (article.content_version, article.r2_markdown_key) == old
    assert not SyncChangeLog.objects.exists()

    # Event append failure rolls back the accepted version/pointer and all events.
    with monkeypatch.context() as patch:
        def event_failed(*args, **kwargs):
            raise RuntimeError("fixture event append failed")
        patch.setattr(correction, "append_library_item_change", event_failed)
        with pytest.raises(RuntimeError, match="fixture event append failed"):
            call_command("publish_article_correction", str(article.pk), "1", str(reviewed), "--apply")
    article.refresh_from_db()
    assert (article.content_version, article.r2_markdown_key) == old
    assert not SyncChangeLog.objects.exists()
