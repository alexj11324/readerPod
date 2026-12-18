import pytest
from django.core.management import call_command
from django.core.management.base import CommandError

from apps.accounts.models import UserProfile
from apps.library.api import _serialize_article
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store


@pytest.mark.django_db
def test_correction_publishes_only_one_new_public_edition(settings, monkeypatch, tmp_path):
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
    article_content_repo.write_article_content(article, markdown_body="Original body.")
    previous_key = article.r2_markdown_key
    correction = tmp_path / "reviewed.md"
    correction.write_text("Corrected body.", encoding="utf-8")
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
    assert content_store.get_text(previous_key).strip() == "Original body."
    assert content_store.get_text(article.r2_markdown_key).strip() == "Corrected body."
    with pytest.raises(CommandError, match="no longer current"):
        call_command("publish_article_correction", str(article.id), "1", str(correction), "--apply")
    call_command("publish_article_correction", str(article.id), "2", str(correction), "--apply")
    article.refresh_from_db()
    assert article.content_version == 2
