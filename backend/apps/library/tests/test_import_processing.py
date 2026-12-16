from types import SimpleNamespace

import pytest

from apps.accounts.models import UserProfile
from apps.extraction.models import ImportJob
from apps.extraction.security import canonicalize_url
from apps.library.import_processing import mark_import_job_extracted
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo


@pytest.mark.django_db
def test_mark_import_job_extracted_preserves_paywall_fallback_state(monkeypatch):
    user = UserProfile.objects.create(clerk_user_id="import_processor_user")
    canonical_url, url_hash = canonicalize_url("https://example.org/paywalled-longform")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        source_domain="example.org",
        title=canonical_url,
        access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="processor-fallback-test",
        submitted_url=canonical_url,
        source_type="web",
    )

    def fake_write(target_article, **_kwargs):
        target_article.content_json = {"schema_version": 1, "blocks": []}
        return {"blocks": []}

    monkeypatch.setattr(article_content_repo, "write_article_content", fake_write)
    extracted = SimpleNamespace(
        title="Paywalled longform",
        authors=["Reporter"],
        word_count=90,
        detected_language="en",
        access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        fallback_reason="http200_incomplete",
        provider_used="defuddle",
        latency_ms=123,
        cost_units=0.0,
        to_content_payload=lambda *_args, **_kwargs: {"blocks": []},
    )
    service = SimpleNamespace(extract=lambda _url: extracted)

    processed = mark_import_job_extracted(
        article=article,
        item=item,
        job=job,
        extraction_service=service,  # type: ignore[arg-type]
    )

    item.refresh_from_db()
    assert processed.status == ImportJob.Status.FALLBACK
    assert item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert processed.provider_used == "defuddle"
    assert processed.latency_ms == 123
    assert article.access_state == CanonicalArticle.AccessState.PAYWALL_PREVIEW


@pytest.mark.django_db
def test_mark_import_job_extracted_marks_unsupported_format_failed(monkeypatch):
    user = UserProfile.objects.create(clerk_user_id="import_processor_unsupported")
    canonical_url, url_hash = canonicalize_url("https://example.org/unsupported-binary")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        source_domain="example.org",
        title=canonical_url,
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="processor-unsupported-test",
        submitted_url=canonical_url,
        source_type="web",
    )

    monkeypatch.setattr(
        article_content_repo,
        "write_article_content",
        lambda target_article, **_kwargs: {"blocks": []},
    )
    extracted = SimpleNamespace(
        title="Unsupported binary",
        authors=[],
        word_count=0,
        detected_language="en",
        access_state=CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
        fallback_reason=None,
        provider_used="defuddle",
        latency_ms=25,
        cost_units=0.0,
        to_content_payload=lambda *_args, **_kwargs: {"blocks": []},
    )
    service = SimpleNamespace(extract=lambda _url: extracted)

    processed = mark_import_job_extracted(
        article=article,
        item=item,
        job=job,
        extraction_service=service,  # type: ignore[arg-type]
    )

    item.refresh_from_db()
    assert processed.status == ImportJob.Status.FAILED
    assert processed.error_category == "unsupported_format"
    assert item.import_status == LibraryItem.ImportStatus.FAILED


@pytest.mark.django_db
@pytest.mark.parametrize("stored", [False, True])
@pytest.mark.parametrize("readable", [False, True])
def test_web_import_requires_readable_content_for_ready(stored, readable):
    user = UserProfile.objects.create(clerk_user_id="import-body-proof")
    url, hash_value = canonicalize_url("https://example.org/body-proof")
    article = CanonicalArticle.objects.create(
        source_type="web", canonical_url=url, url_hash=hash_value,
        source_domain="example.org", title="Body proof",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    item = LibraryItem.objects.create(user=user, article=article, import_status=LibraryItem.ImportStatus.QUEUED)
    job = ImportJob.objects.create(user=user, idempotency_key="processor-body-proof", submitted_url=url, source_type="web")
    blocks = [{
        "locator_id": "blk_v1_0000_1111aaaa", "position": 0,
        "block_type": "paragraph" if readable else "image",
        "plain_text": "Synthetic article text" if readable else "Image caption",
        "media_ref": None if readable else "https://media.example.org/illustration.jpg",
    }]
    if stored:
        article_content_repo.write_article_content(article, blocks=blocks)

    def extract(_url):
        assert not stored, "An unreadable stored pointer cannot trigger a new extraction"
        return SimpleNamespace(
            title="Body proof", authors=[], word_count=30, detected_language="en",
            access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            fallback_reason=None, provider_used="test", latency_ms=0, cost_units=0,
            to_content_payload=lambda *_args, **_kwargs: {"blocks": blocks},
        )

    processed = mark_import_job_extracted(
        article=article, item=item, job=job,
        extraction_service=SimpleNamespace(extract=extract),  # type: ignore[arg-type]
    )
    item.refresh_from_db()
    assert item.import_status == (LibraryItem.ImportStatus.READY if readable else LibraryItem.ImportStatus.FALLBACK)
    assert processed.status == (ImportJob.Status.COMPLETED if readable else ImportJob.Status.FALLBACK)
    if not readable:
        assert processed.error_category == "content_not_ready"
