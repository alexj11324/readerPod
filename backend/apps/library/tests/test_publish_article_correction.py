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
