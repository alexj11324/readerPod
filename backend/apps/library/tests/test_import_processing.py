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
@pytest.mark.parametrize(
    ("stored", "readable", "stale"),
    [(False, False, False), (False, True, False), (True, False, False), (True, True, False), (True, True, True)],
)
def test_web_import_requires_readable_content_for_ready(stored, readable, stale):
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
        if stale:
            # Retain actual v1 JSON, but move only the canonical article edition.
            article.content_version += 1
            article.r2_content_key = None
            article.r2_markdown_key = ""
            article.r2_sidecar_key = ""
            article.save(update_fields=["content_version", "r2_content_key", "r2_markdown_key", "r2_sidecar_key"])

    def extract(_url):
        assert not stored, "An unreadable stored pointer cannot trigger a new extraction"
        return SimpleNamespace(
            title="Body proof", authors=[], word_count=30, detected_language="en",
            access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            fallback_reason=None, provider_used="test", latency_ms=37, cost_units=0.25,
            to_content_payload=lambda *_args, **_kwargs: {"blocks": blocks},
        )

    processed = mark_import_job_extracted(
        article=article, item=item, job=job,
        extraction_service=SimpleNamespace(extract=extract),  # type: ignore[arg-type]
    )
    item.refresh_from_db()
    expected_ready = readable and not stale
    assert item.import_status == (LibraryItem.ImportStatus.READY if expected_ready else LibraryItem.ImportStatus.FALLBACK)
    assert processed.status == (ImportJob.Status.COMPLETED if expected_ready else ImportJob.Status.FALLBACK)
    if not expected_ready:
        assert processed.error_category == "content_not_ready"

        article.refresh_from_db()
        if stored:
            assert article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
        else:
            assert article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
            assert article.fallback_reason == "content_not_ready"
            assert processed.latency_ms == 37
            assert processed.cost_units == 0.25


@pytest.mark.django_db
@pytest.mark.parametrize("exception", [OSError, ValueError])
def test_web_stored_body_failure_terminalizes_without_extraction(monkeypatch, exception):
    user = UserProfile.objects.create(clerk_user_id="import-storage-unavailable")
    url, url_hash = canonicalize_url("https://example.org/stored-body-unavailable")
    article = CanonicalArticle.objects.create(
        source_type="web", canonical_url=url, url_hash=url_hash, source_domain="example.org",
        title="Existing article", access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        content_json={"blocks": [{"plain_text": "Previously stored body"}]},
    )
    item = LibraryItem.objects.create(user=user, article=article)
    job = ImportJob.objects.create(
        user=user, idempotency_key="processor-storage-unavailable", submitted_url=url,
        source_type="web", status=ImportJob.Status.FETCHING,
    )
    initial = CanonicalArticle.objects.filter(pk=article.pk).values().get()

    def storage_failure(_article, *, requesting_user_id):
        assert requesting_user_id == user.id
        raise exception("synthetic failure")

    def forbidden_extraction(_url):
        pytest.fail("storage failure must not begin origin extraction")

    monkeypatch.setattr(article_content_repo, "read_article_content", storage_failure)
    mark_import_job_extracted(
        article=article, item=item, job=job,
        extraction_service=SimpleNamespace(extract=forbidden_extraction),  # type: ignore[arg-type]
    )
    item.refresh_from_db()
    job.refresh_from_db()
    assert item.import_status == LibraryItem.ImportStatus.FAILED
    assert job.status == ImportJob.Status.FAILED
    assert job.error_category == "stored_content_unavailable"
    assert job.completed_at is not None
    assert CanonicalArticle.objects.filter(pk=article.pk).values().get() == initial


@pytest.mark.django_db
@pytest.mark.parametrize(
    "stale_mode",
    [
        "stale_markdown_key",
        "stale_sidecar_key",
        "noncanonical_markdown_key",
        "stale_r2_json_key_without_payload_version",
        "mismatched_article_id",
    ],
)
def test_stored_markdown_and_json_edition_verification_rejects_stale_keys(stale_mode):
    from apps.library.storage import build_r2_content_key, content_store

    user = UserProfile.objects.create(clerk_user_id=f"import-stale-{stale_mode}")
    url, url_hash = canonicalize_url(f"https://example.org/{stale_mode}")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=url,
        url_hash=url_hash,
        source_domain="example.org",
        title="Edition check",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    readable_blocks = [
        {
            "locator_id": "blk_v1_0000_1111aaaa",
            "position": 0,
            "block_type": "paragraph",
            "plain_text": "Readable edition one article text.",
        }
    ]
    article_content_repo.write_article_content(article, blocks=readable_blocks)

    if stale_mode == "stale_markdown_key":
        # Bump canonical edition to v2 while leaving r2_markdown_key pointing at v1.md (Cubic P1).
        article.content_version = 2
        article.save(update_fields=["content_version"])
        read_doc = article_content_repo.read_article_content(article, requesting_user_id=user.id)
        assert read_doc is not None
        assert read_doc["content_version"] == 1
    elif stale_mode == "stale_sidecar_key":
        # v2 Markdown exists, but r2_sidecar_key still points to v1.sidecar.json.
        v1_sidecar_key = article.r2_sidecar_key
        article.content_version = 2
        article_content_repo.write_article_content(article, blocks=readable_blocks)
        article.r2_sidecar_key = v1_sidecar_key
        article.save(update_fields=["content_version", "r2_sidecar_key"])
    elif stale_mode == "noncanonical_markdown_key":
        content_store.put_text("legacy/unversioned.md", "Readable unversioned markdown.")
        article.r2_markdown_key = "legacy/unversioned.md"
        article.r2_sidecar_key = ""
        article.save(update_fields=["r2_markdown_key", "r2_sidecar_key"])
    elif stale_mode == "stale_r2_json_key_without_payload_version":
        v1_key = build_r2_content_key(
            article_id=article.id, content_version=1, visibility_zone="public"
        )
        content_store.put_json(v1_key, {"blocks": readable_blocks})
        article.content_version = 2
        article.r2_markdown_key = ""
        article.r2_sidecar_key = ""
        article.r2_content_key = v1_key
        article.content_json = None
        article.save(
            update_fields=[
                "content_version",
                "r2_markdown_key",
                "r2_sidecar_key",
                "r2_content_key",
                "content_json",
            ]
        )
    elif stale_mode == "mismatched_article_id":
        article.r2_markdown_key = ""
        article.r2_sidecar_key = ""
        article.r2_content_key = None
        article.content_json = {
            "article_id": "00000000-0000-0000-0000-000000000000",
            "content_version": 1,
            "blocks": readable_blocks,
        }
        article.save(
            update_fields=["r2_markdown_key", "r2_sidecar_key", "r2_content_key", "content_json"]
        )

    item = LibraryItem.objects.create(
        user=user, article=article, import_status=LibraryItem.ImportStatus.QUEUED
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key=f"processor-stale-{stale_mode}",
        submitted_url=url,
        source_type="web",
    )
    initial = CanonicalArticle.objects.filter(pk=article.pk).values().get()

    def forbidden_extraction(_url):
        pytest.fail("stale stored pointer must not trigger origin extraction")

    processed = mark_import_job_extracted(
        article=article,
        item=item,
        job=job,
        extraction_service=SimpleNamespace(extract=forbidden_extraction),  # type: ignore[arg-type]
    )
    item.refresh_from_db()
    assert item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert processed.status == ImportJob.Status.FALLBACK
    assert processed.error_category == "content_not_ready"
    assert CanonicalArticle.objects.filter(pk=article.pk).values().get() == initial


@pytest.mark.django_db
def test_stored_v2_markdown_matching_current_edition_confirms_ready():
    user = UserProfile.objects.create(clerk_user_id="import-v2-match")
    url, url_hash = canonicalize_url("https://example.org/v2-current-edition")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=url,
        url_hash=url_hash,
        source_domain="example.org",
        title="Edition two",
        content_version=2,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        article,
        blocks=[
            {
                "locator_id": "blk_v1_0000_2222bbbb",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Current edition two readable prose.",
            }
        ],
    )
    item = LibraryItem.objects.create(
        user=user, article=article, import_status=LibraryItem.ImportStatus.QUEUED
    )
    job = ImportJob.objects.create(
        user=user, idempotency_key="processor-v2-match", submitted_url=url, source_type="web"
    )

    def forbidden_extraction(_url):
        pytest.fail("verified stored v2 body must not trigger origin extraction")

    processed = mark_import_job_extracted(
        article=article,
        item=item,
        job=job,
        extraction_service=SimpleNamespace(extract=forbidden_extraction),  # type: ignore[arg-type]
    )
    item.refresh_from_db()
    assert item.import_status == LibraryItem.ImportStatus.READY
    assert processed.status == ImportJob.Status.COMPLETED


@pytest.mark.django_db
def test_bodyless_extraction_persists_canonical_metadata_and_does_not_clobber_stored_body():
    user = UserProfile.objects.create(clerk_user_id="import-metadata-persist")
    url, url_hash = canonicalize_url("https://example.org/metadata-only-essay")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=url,
        url_hash=url_hash,
        source_domain="example.org",
        title=url,
        access_state=CanonicalArticle.AccessState.FETCH_FAILED,
    )
    item = LibraryItem.objects.create(
        user=user, article=article, import_status=LibraryItem.ImportStatus.QUEUED
    )
    job = ImportJob.objects.create(
        user=user, idempotency_key="processor-meta-persist", submitted_url=url, source_type="web"
    )
    extracted = SimpleNamespace(
        title="Extracted Metadata Title",
        authors=["Jane Reporter"],
        word_count=350,
        detected_language="zh-Hans",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        fallback_reason="js_wall",
        provider_used="defuddle",
        latency_ms=88,
        cost_units=0.1,
        to_content_payload=lambda *_args, **_kwargs: {"blocks": []},
    )
    processed = mark_import_job_extracted(
        article=article,
        item=item,
        job=job,
        extraction_service=SimpleNamespace(extract=lambda _url: extracted),  # type: ignore[arg-type]
    )
    article.refresh_from_db()
    item.refresh_from_db()
    assert item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert processed.status == ImportJob.Status.FALLBACK
    assert processed.error_category == "content_not_ready"
    assert article.title == "Extracted Metadata Title"
    assert article.authors == ["Jane Reporter"]
    assert article.detected_language == "zh-Hans"
    assert article.word_count == 0
    assert article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    assert article.fallback_reason == "js_wall"

    # Concurrent safety: once a readable body is stored, a stale bodyless verdict cannot clobber it.
    from apps.library.import_processing import record_bodyless_web_verdict

    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.save(update_fields=["access_state"])
    article_content_repo.write_article_content(
        article,
        blocks=[
            {
                "locator_id": "blk_v1_0000_4444dddd",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Stored readable body written concurrently.",
            }
        ],
    )
    record_bodyless_web_verdict(
        article,
        CanonicalArticle.AccessState.METADATA_ONLY,
        "content_not_ready",
        title="Stale Race Title",
    )
    article.refresh_from_db()
    assert article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
    assert article.title == "Extracted Metadata Title"


@pytest.mark.django_db
def test_private_stored_body_enforces_owner_and_corrupt_json_fails_cleanly():
    from apps.library.storage import content_store

    alice = UserProfile.objects.create(clerk_user_id="private-owner-alice")
    bob = UserProfile.objects.create(clerk_user_id="private-other-bob")
    url, url_hash = canonicalize_url("https://example.org/private-capture")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=url,
        url_hash=url_hash,
        source_domain="example.org",
        title="Private essay",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    article_content_repo.write_article_content(
        article,
        blocks=[
            {
                "locator_id": "blk_v1_0000_3333cccc",
                "position": 0,
                "block_type": "paragraph",
                "plain_text": "Alice private readable text.",
            }
        ],
    )

    def forbidden_extraction(_url):
        pytest.fail("stored private body must not trigger origin extraction")

    bob_item = LibraryItem.objects.create(
        user=bob, article=article, import_status=LibraryItem.ImportStatus.QUEUED
    )
    bob_job = ImportJob.objects.create(
        user=bob, idempotency_key="private-bob-refused", submitted_url=url, source_type="web"
    )
    bob_processed = mark_import_job_extracted(
        article=article,
        item=bob_item,
        job=bob_job,
        extraction_service=SimpleNamespace(extract=forbidden_extraction),  # type: ignore[arg-type]
    )
    bob_item.refresh_from_db()
    assert bob_item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert bob_processed.status == ImportJob.Status.FALLBACK

    alice_item = LibraryItem.objects.create(
        user=alice, article=article, import_status=LibraryItem.ImportStatus.QUEUED
    )
    alice_job = ImportJob.objects.create(
        user=alice, idempotency_key="private-alice-ok", submitted_url=url, source_type="web"
    )
    alice_processed = mark_import_job_extracted(
        article=article,
        item=alice_item,
        job=alice_job,
        extraction_service=SimpleNamespace(extract=forbidden_extraction),  # type: ignore[arg-type]
    )
    alice_item.refresh_from_db()
    assert alice_item.import_status == LibraryItem.ImportStatus.READY
    assert alice_processed.status == ImportJob.Status.COMPLETED

    # Corrupt non-dict JSON in R2 fails cleanly as stored_content_unavailable without crashing.
    corrupt_url, corrupt_hash = canonicalize_url("https://example.org/corrupt-json-array")
    corrupt_article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=corrupt_url,
        url_hash=corrupt_hash,
        source_domain="example.org",
        title="Corrupt payload",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        r2_content_key="public-catalog/corrupt/v1.json",
    )
    content_store.put_text("public-catalog/corrupt/v1.json", "[1, 2, 3]", content_type="application/json")
    corrupt_item = LibraryItem.objects.create(
        user=alice, article=corrupt_article, import_status=LibraryItem.ImportStatus.QUEUED
    )
    corrupt_job = ImportJob.objects.create(
        user=alice, idempotency_key="corrupt-json-fail", submitted_url=corrupt_url, source_type="web"
    )
    corrupt_processed = mark_import_job_extracted(
        article=corrupt_article,
        item=corrupt_item,
        job=corrupt_job,
        extraction_service=SimpleNamespace(extract=forbidden_extraction),  # type: ignore[arg-type]
    )
    corrupt_item.refresh_from_db()
    assert corrupt_item.import_status == LibraryItem.ImportStatus.FAILED
    assert corrupt_processed.status == ImportJob.Status.FAILED
    assert corrupt_processed.error_category == "stored_content_unavailable"


@pytest.mark.django_db
def test_direct_import_does_not_replace_body_written_during_source_fetch():
    user = UserProfile.objects.create(clerk_user_id="import-late-already-ready")
    url, url_hash = canonicalize_url("https://example.org/synthetic/late-direct")
    article = CanonicalArticle.objects.create(
        source_type="web", canonical_url=url, url_hash=url_hash,
        source_domain="example.org", title="Winning edition",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    item = LibraryItem.objects.create(user=user, article=article)
    job = ImportJob.objects.create(user=user, idempotency_key="synthetic-late-direct", submitted_url=url)
    winner = [{
        "locator_id": "blk_v1_0000_1111aaaa", "position": 0, "block_type": "paragraph",
        "plain_text": "Existing successful source content.", "media_ref": None,
    }]

    def finish_while_fetching(_url):
        latest = CanonicalArticle.objects.get(pk=article.pk)
        article_content_repo.write_article_content(latest, blocks=winner)
        # No method to serialize a stale incoming body: the pre-existing
        # successful edition must be reused before considering the response.
        return object()

    result = mark_import_job_extracted(
        article=article, item=item, job=job,
        extraction_service=SimpleNamespace(extract=finish_while_fetching),  # type: ignore[arg-type]
    )
    assert result.status == ImportJob.Status.COMPLETED
    item.refresh_from_db()
    assert item.import_status == LibraryItem.ImportStatus.READY
    article.refresh_from_db()
    document = article_content_repo.read_article_content(article, requesting_user_id=user.pk)
    assert document["blocks"][0]["plain_text"] == "Existing successful source content."
