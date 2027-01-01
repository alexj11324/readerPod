"""Tests for explicit user-initiated manual article re-extraction (POST /v1/library/items/{id}/reextract)."""

from __future__ import annotations

import hashlib
import json
from datetime import UTC, datetime

import pytest
from django.test import Client

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.models import CatalogItem, DiscoverySource
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_MARKDOWN_V1,
    parse_markdown_to_canonical_document,
    sha256_text,
)
from apps.extraction.service import ContentExtractionService
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store

WORKER_SECRET = "reextract-edge-worker-secret-2026"


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(
        clerk_user_id="reextract_alice",
        email="reextract.alice@example.com",
    )
    bob = UserProfile.objects.create(
        clerk_user_id="reextract_bob",
        email="reextract.bob@example.com",
    )
    return {"alice": alice, "bob": bob}


@pytest.fixture
def auth_client(monkeypatch, users):
    content_store.clear_memory()
    token_map = {
        "tok-alice": users["alice"],
        "tok-bob": users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    monkeypatch.setenv("WORKER_SHARED_SECRET", WORKER_SECRET)
    return Client()


def _headers(
    token: str | None = "tok-alice",
    *,
    worker_secret: str | None = WORKER_SECRET,
    manual_reextract: str | None = "1",
    api_user_id: str | None = None,
) -> dict[str, str]:
    hdrs: dict[str, str] = {}
    if token is not None:
        hdrs["HTTP_AUTHORIZATION"] = f"Bearer {token}"
    if worker_secret is not None:
        hdrs["HTTP_X_WORKER_SECRET"] = worker_secret
    if manual_reextract is not None:
        hdrs["HTTP_X_READERPOD_MANUAL_REEXTRACT"] = manual_reextract
    if api_user_id is not None:
        hdrs["HTTP_X_READERPOD_API_USER_ID"] = api_user_id
    return hdrs


def _seed_v1_article(
    user: UserProfile,
    *,
    url: str = "https://example-journal.org/essays/reextract-target",
    source_type: str = CanonicalArticle.SourceType.WEB,
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
    owner_user: UserProfile | None = None,
    saved_via: str = LibraryItem.SavedVia.MANUAL,
    import_status: str = LibraryItem.ImportStatus.READY,
    access_state: str = CanonicalArticle.AccessState.PUBLIC_FULL,
    fallback_reason: str | None = None,
    body_markdown: str = "Corrupted legacy BS4 snippet.",
) -> tuple[CanonicalArticle, LibraryItem]:
    url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
    source_domain = url.split("://", 1)[1].split("/", 1)[0] if "://" in url else "example-journal.org"
    article = CanonicalArticle.objects.create(
        source_type=source_type,
        canonical_url=url,
        url_hash=url_hash,
        visibility_zone=visibility_zone,
        owner_user=owner_user,
        source_domain=source_domain,
        title="Corrupted Old Title",
        authors=["Legacy Author"],
        detected_language="en",
        content_version=1,
        access_state=access_state,
        fallback_reason=fallback_reason,
        word_count=4,
    )
    if body_markdown:
        article_content_repo.write_article_content(
            article,
            markdown_body=body_markdown,
            detected_language="en",
            save_article=True,
        )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.QUEUE,
        saved_via=saved_via,
        import_status=import_status,
        tags=["systems", "reading"],
        note="Keep my personal note",
        progress_ratio=0.42,
    )
    return article, item


def _build_clean_preextracted_payload(
    *,
    markdown_body: str | None = None,
    hero_image_url: str | None = "https://media.example-journal.org/clean-cover-2400.jpg",
    title: str = "Clean Defuddle Re-Extracted Article",
    authors: list[str] | None = None,
    word_count: int = 380,
) -> dict:
    md = markdown_body or (
        "![Lead editorial illustration](https://media.example-journal.org/clean-cover-2400.jpg)\n\n"
        "# Clean Defuddle Re-Extracted Article\n\n"
        "First clean paragraph extracted via Cloudflare Edge Defuddle with full fidelity.\n\n"
        "Second clean paragraph proving permanent R2 and PostgreSQL persistence across editions."
    )
    doc = parse_markdown_to_canonical_document(md)
    sidecar = doc["sidecar"]
    if hero_image_url and sidecar["blocks"] and sidecar["blocks"][0]["block_type"] == "image":
        sidecar["blocks"][0]["block_type"] = "cover"
        sidecar["blocks"][0]["media_ref"] = hero_image_url
    return {
        "title": title,
        "authors": ["Ada Lovelace"] if authors is None else authors,
        "published_at": "2026-12-20T15:30:00Z",
        "detected_language": "en",
        "access_state": "public_full",
        "word_count": word_count,
        "hero_image_url": hero_image_url,
        "extractor_provider": "dom_defuddle",
        "canonical_url": "https://example-journal.org/essays/reextract-target",
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "markdown_body": doc["markdown_body"],
        "content_sha256": doc["content_sha256"],
        "sidecar": sidecar,
        "blocks": doc["blocks"],
    }


@pytest.mark.django_db
def test_reextract_happy_path_bumps_edition_persists_r2_and_skips_bs4_scraper(
    auth_client, users, monkeypatch
):
    def _forbid_scraper(*args, **kwargs):
        raise AssertionError("Django BeautifulSoup scraper must NEVER run on manual reextract")

    monkeypatch.setattr(ContentExtractionService, "extract", _forbid_scraper)

    article, item = _seed_v1_article(
        users["alice"],
        import_status=LibraryItem.ImportStatus.FALLBACK,
        access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        fallback_reason="legacy_bs4_truncated",
    )
    old_md_key = article.r2_markdown_key
    old_sidecar_key = article.r2_sidecar_key
    old_v1_text = content_store.get_text(old_md_key)
    assert old_md_key.endswith("/v1.md")
    assert old_v1_text is not None and "Corrupted legacy BS4 snippet." in old_v1_text

    preextracted = _build_clean_preextracted_payload()
    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract?format=markdown_v1",
        data=json.dumps({"preextracted_content": preextracted}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 200, resp.content
    body = resp.json()

    assert body["hero_image_url"] == "https://media.example-journal.org/clean-cover-2400.jpg"
    lib_item = body["library_item"]
    assert lib_item["id"] == str(item.id)
    assert lib_item["import_status"] == "ready"
    assert lib_item["note"] == "Keep my personal note"
    assert lib_item["tags"] == ["systems", "reading"]
    assert lib_item["progress_ratio"] == pytest.approx(0.42)

    art_summary = lib_item["article"]
    assert art_summary["content_version"] == 2
    assert art_summary["title"] == "Clean Defuddle Re-Extracted Article"
    assert art_summary["authors"] == ["Ada Lovelace"]
    assert art_summary["word_count"] == 380
    assert art_summary["access_state"] == "public_full"
    assert art_summary["fallback_reason"] is None

    content = body["content"]
    assert content["article_id"] == str(article.id)
    assert content["content_version"] == 2
    assert content["content_format"] == "markdown_v1"
    assert content["markdown_body"] is not None
    assert "First clean paragraph extracted via Cloudflare Edge Defuddle" in content["markdown_body"]
    assert content["blocks"][0]["block_type"] == "cover"
    assert content["blocks"][0]["media_ref"] == "https://media.example-journal.org/clean-cover-2400.jpg"

    # Verify DB state and immutable R2 edition bump
    article.refresh_from_db()
    item.refresh_from_db()
    assert article.content_version == 2
    assert article.r2_markdown_key == f"public-catalog/{article.id}/v2.md"
    assert article.r2_sidecar_key == f"public-catalog/{article.id}/v2.sidecar.json"
    assert article.r2_content_key == f"public-catalog/{article.id}/v2.json"
    assert article.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert article.published_at == datetime(2026, 12, 20, 15, 30, tzinfo=UTC)
    assert article.fallback_reason is None
    assert item.import_status == LibraryItem.ImportStatus.READY

    # Old v1 edition remains immutable in R2 while v2 holds the clean markdown
    assert content_store.get_text(old_md_key) == old_v1_text
    assert content_store.get_text(old_sidecar_key) is not None
    v2_text = content_store.get_text(article.r2_markdown_key)
    assert v2_text is not None and "Second clean paragraph proving permanent R2" in v2_text

    # Subsequent GET /v1/library/items/{id}/content returns clean v2 content
    get_resp = auth_client.get(
        f"/v1/library/items/{item.id}/content?format=markdown_v1",
        **_headers("tok-alice", worker_secret=None),
    )
    assert get_resp.status_code == 200
    get_body = get_resp.json()
    assert get_body["content_version"] == 2
    assert get_body["content_format"] == "markdown_v1"
    assert "First clean paragraph extracted via Cloudflare Edge Defuddle" in get_body["markdown_body"]

    # Format negotiation (?format=json_v1) on reextract matches get_article_content
    resp_json = auth_client.post(
        f"/v1/library/items/{item.id}/reextract?format=json_v1",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload(authors=[])}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp_json.status_code == 200
    json_body = resp_json.json()
    assert json_body["library_item"]["article"]["content_version"] == 2
    # Repeated ordinary submission preserves the newly accepted edition and metadata.
    assert json_body["library_item"]["article"]["authors"] == ["Ada Lovelace"]
    assert json_body["content"]["content_format"] == "json_v1"
    assert json_body["content"]["markdown_body"] is None
    assert json_body["content"]["sidecar"] is None

    # OpenAPI schema advertises operationId=reextractLibraryItem
    openapi = auth_client.get("/v1/openapi.json").json()
    reextract_path = openapi["paths"]["/v1/library/items/{item_id}/reextract"]
    assert reextract_path["post"]["operationId"] == "reextractLibraryItem"


@pytest.mark.django_db
def test_reextract_reuses_accepted_public_x_post(auth_client, users):
    article, item = _seed_v1_article(
        users["alice"],
        url="https://x.com/karpathy/status/1900000000000000001",
        source_type=CanonicalArticle.SourceType.X_POST,
    )
    md = "Long-form thread update about reliable software systems."
    preextracted = {
        "title": "Karpathy on Systems",
        "authors": ["@karpathy"],
        "access_state": "public_full",
        "extractor_provider": "fxtwitter_api",
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "markdown_body": md,
        "content_sha256": sha256_text(md),
    }
    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": preextracted}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 200
    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == f"public-catalog/{article.id}/v1.md"


@pytest.mark.django_db
def test_reextract_rejects_untrusted_callers_and_fails_closed_without_secret(
    auth_client, users, monkeypatch
):
    article, item = _seed_v1_article(users["alice"])
    old_key = article.r2_markdown_key
    payload = json.dumps({"preextracted_content": _build_clean_preextracted_payload()})

    # Unauthenticated -> 401
    unauth = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=payload,
        content_type="application/json",
    )
    assert unauth.status_code == 401

    # Missing X-Worker-Secret -> 403
    no_secret = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=payload,
        content_type="application/json",
        **_headers("tok-alice", worker_secret=None),
    )
    assert no_secret.status_code == 403
    assert no_secret.json()["code"] == "reextract_forbidden"

    # Wrong X-Worker-Secret -> 403
    bad_secret = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=payload,
        content_type="application/json",
        **_headers("tok-alice", worker_secret="spoofed-secret"),
    )
    assert bad_secret.status_code == 403

    # Unset server WORKER_SHARED_SECRET -> fail closed 403 even if header supplied
    monkeypatch.delenv("WORKER_SHARED_SECRET", raising=False)
    monkeypatch.delenv("INTERNAL_WORKER_SECRET", raising=False)
    unset_secret = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=payload,
        content_type="application/json",
        **_headers("tok-alice", worker_secret=WORKER_SECRET),
    )
    assert unset_secret.status_code == 403

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
def test_reextract_requires_manual_reextract_attestation_even_with_pat_and_worker_secret(
    auth_client, users
):
    """A Personal API Token forwarded with X-Worker-Secret + X-ReaderPod-Api-User-Id cannot invoke reextract without X-ReaderPod-Manual-Reextract: 1."""
    article, item = _seed_v1_article(users["alice"])
    old_key = article.r2_markdown_key
    payload = json.dumps({"preextracted_content": _build_clean_preextracted_payload()})

    missing_attestation = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=payload,
        content_type="application/json",
        **_headers(
            token=None,
            worker_secret=WORKER_SECRET,
            manual_reextract=None,
            api_user_id=users["alice"].clerk_user_id,
        ),
    )
    assert missing_attestation.status_code == 403
    assert missing_attestation.json()["code"] == "reextract_forbidden"

    wrong_attestation = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=payload,
        content_type="application/json",
        **_headers(
            token=None,
            worker_secret=WORKER_SECRET,
            manual_reextract="0",
            api_user_id=users["alice"].clerk_user_id,
        ),
    )
    assert wrong_attestation.status_code == 403
    assert wrong_attestation.json()["code"] == "reextract_forbidden"

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
def test_reextract_enforces_cross_tenant_isolation(auth_client, users):
    article, alice_item = _seed_v1_article(users["alice"])
    old_key = article.r2_markdown_key

    resp = auth_client.post(
        f"/v1/library/items/{alice_item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json",
        **_headers("tok-bob"),
    )
    assert resp.status_code == 404

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
@pytest.mark.parametrize(
    ("kwargs", "expected_code"),
    [
        ({"saved_via": "file_import"}, "reextract_not_eligible"),
        ({"saved_via": LibraryItem.SavedVia.AUTHORIZED_WEB}, "reextract_not_eligible"),
        (
            {
                "visibility_zone": CanonicalArticle.VisibilityZone.PRIVATE,
                "saved_via": LibraryItem.SavedVia.AUTHORIZED_WEB,
            },
            "reextract_not_eligible",
        ),
        ({"source_type": "pdf"}, "reextract_not_eligible"),
        ({"source_type": "epub"}, "reextract_not_eligible"),
        ({"source_type": CanonicalArticle.SourceType.PODCAST}, "reextract_not_eligible"),
        ({"source_type": CanonicalArticle.SourceType.YOUTUBE}, "reextract_not_eligible"),
        ({"source_type": CanonicalArticle.SourceType.WECHAT}, "reextract_not_eligible"),
        ({"url": "gmail://thread/abc123"}, "reextract_not_eligible"),
        ({"access_state": CanonicalArticle.AccessState.AUTHORIZED_FULL}, "reextract_not_eligible"),
        ({"access_state": CanonicalArticle.AccessState.PAYWALL_PREVIEW}, "reextract_withheld"),
        ({"url": "https://www.ft.com/content/12345"}, "reextract_withheld"),
        ({"url": "https://www.wsj.com/articles/paywalled-123"}, "reextract_withheld"),
    ],
)
def test_reextract_rejects_ineligible_and_paywalled_items(auth_client, users, kwargs, expected_code):
    seed_kwargs = dict(kwargs)
    if seed_kwargs.get("visibility_zone") == CanonicalArticle.VisibilityZone.PRIVATE:
        seed_kwargs["owner_user"] = users["alice"]
    article, item = _seed_v1_article(users["alice"], **seed_kwargs)
    old_key = article.r2_markdown_key

    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 422
    assert resp.json()["code"] == expected_code

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
def test_reextract_rejects_admin_blocklisted_domain(auth_client, users, monkeypatch):
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "blocked-journal.example.org")
    article, item = _seed_v1_article(
        users["alice"],
        url="https://blocked-journal.example.org/story/1",
    )
    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 422
    assert resp.json()["code"] == "reextract_withheld"
    article.refresh_from_db()
    assert article.content_version == 1


@pytest.mark.django_db
@pytest.mark.parametrize(
    ("canonical_url", "expected_code", "blocklist"),
    [
        ("https://www.ft.com/content/redirected-999", "reextract_withheld", None),
        ("https://www.wsj.com/articles/redirected-999", "reextract_withheld", None),
        (
            "https://blocked-redirect.example.org/story",
            "reextract_withheld",
            "blocked-redirect.example.org",
        ),
        ("http://127.0.0.1/internal", "reextract_not_eligible", None),
        ("file:///etc/passwd", "reextract_not_eligible", None),
    ],
)
def test_reextract_validates_preextracted_canonical_url_against_ssrf_and_paywall_policy(
    auth_client, users, monkeypatch, canonical_url, expected_code, blocklist
):
    if blocklist:
        monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", blocklist)
    article, item = _seed_v1_article(
        users["alice"], access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        import_status=LibraryItem.ImportStatus.FALLBACK, fallback_reason="legacy_partial_body",
    )
    old_key = article.r2_markdown_key

    preextracted = _build_clean_preextracted_payload()
    preextracted["canonical_url"] = canonical_url

    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": preextracted}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 422
    assert resp.json()["code"] == expected_code

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
@pytest.mark.parametrize(
    ("rights_state", "source_withdrawn"),
    [
        (CatalogItem.RightsState.WITHDRAWN, False),
        (CatalogItem.RightsState.ACCESS_RESTRICTED, False),
        (CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL, True),
    ],
)
def test_reextract_rejects_withdrawn_or_restricted_catalog_item_or_source(
    auth_client, users, rights_state, source_withdrawn
):
    article, item = _seed_v1_article(
        users["alice"],
        url=f"https://catalog-journal.example.org/story/{rights_state}-{source_withdrawn}",
    )
    old_key = article.r2_markdown_key
    source = DiscoverySource.objects.create(
        name="Catalog Journal",
        feed_url=f"https://catalog-journal.example.org/feed-{rights_state}-{source_withdrawn}.xml",
        site_domain="catalog-journal.example.org",
        is_withdrawn=source_withdrawn,
    )
    CatalogItem.objects.create(
        article=article,
        source=source,
        canonical_url=article.canonical_url,
        url_hash=article.url_hash,
        title=article.title,
        source_name="Catalog Journal",
        source_domain=article.source_domain,
        rights_state=rights_state,
    )

    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 422
    assert resp.json()["code"] == "reextract_withheld"

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
@pytest.mark.parametrize(
    ("body_factory", "expected_code"),
    [
        (lambda: {}, "reextract_first_capture_required"),
        (
            lambda: {
                "preextracted_content": {
                    **_build_clean_preextracted_payload(),
                    "access_state": "paywall_preview",
                }
            },
            "reextract_withheld",
        ),
        (
            lambda: {
                "preextracted_content": {
                    **_build_clean_preextracted_payload(),
                    "access_state": "partial_extraction",
                }
            },
            "reextract_invalid_content",
        ),
        (
            lambda: {
                "preextracted_content": {
                    "title": "Empty Markdown",
                    "access_state": "public_full",
                    "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                    "markdown_body": "   \n  ",
                }
            },
            "reextract_invalid_content",
        ),
        (
            lambda: {
                "preextracted_content": {
                    "title": "Media Only",
                    "access_state": "public_full",
                    "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                    "markdown_body": "![only image](https://cdn.example.org/only.png)",
                }
            },
            "reextract_invalid_content",
        ),
        (
            lambda: {
                "preextracted_content": {
                    **_build_clean_preextracted_payload(),
                    "content_sha256": "0" * 64,
                }
            },
            "reextract_checksum_mismatch",
        ),
        (
            lambda: {
                "preextracted_content": {
                    **_build_clean_preextracted_payload(),
                    "sidecar": {"blocks": [{"position": "not-an-int"}]},
                }
            },
            "reextract_invalid_content",
        ),
    ],
)
def test_reextract_rejects_invalid_paywall_empty_or_checksum_mismatched_payloads(
    auth_client, users, body_factory, expected_code
):
    article, item = _seed_v1_article(
        users["alice"], access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        import_status=LibraryItem.ImportStatus.FALLBACK, fallback_reason="legacy_partial_body",
    )
    old_key = article.r2_markdown_key
    old_v1_text = content_store.get_text(old_key)

    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps(body_factory()),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 422
    assert resp.json()["code"] == expected_code

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key
    assert article.title == "Corrupted Old Title"
    assert content_store.get_text(old_key) == old_v1_text


@pytest.mark.django_db
def test_reextract_rolls_back_db_when_r2_write_fails(auth_client, users, monkeypatch):
    article, item = _seed_v1_article(
        users["alice"], access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        import_status=LibraryItem.ImportStatus.FALLBACK, fallback_reason="legacy_partial_body",
    )
    old_key = article.r2_markdown_key
    old_sidecar_key = article.r2_sidecar_key
    old_v1_text = content_store.get_text(old_key)

    original_put_text = content_store.put_text

    def fail_v2_markdown(key: str, text: str, content_type: str = "text/markdown; charset=utf-8"):
        if key.endswith("/v2.md"):
            raise OSError("simulated R2 put_object failure")
        return original_put_text(key, text, content_type=content_type)

    monkeypatch.setattr(content_store, "put_text", fail_v2_markdown)

    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 502
    assert resp.json()["code"] == "reextract_storage_failed"

    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key
    assert article.r2_sidecar_key == old_sidecar_key
    assert article.title == "Corrupted Old Title"
    assert content_store.get_text(old_key) == old_v1_text

    # Existing v1 edition remains readable via GET /content
    get_resp = auth_client.get(
        f"/v1/library/items/{item.id}/content",
        **_headers("tok-alice", worker_secret=None, manual_reextract=None),
    )
    assert get_resp.status_code == 200
    assert get_resp.json()["content_version"] == 1
    assert "Corrupted legacy BS4 snippet." in get_resp.json()["markdown_body"]


@pytest.mark.django_db
def test_reextract_rolls_back_when_library_item_deleted_during_r2_write(
    auth_client, users, monkeypatch
):
    """Synthetic deletion during a storage write rolls back the unaccepted article bump."""
    article, item = _seed_v1_article(
        users["alice"], access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        import_status=LibraryItem.ImportStatus.FALLBACK, fallback_reason="legacy_partial_body",
    )
    old_key = article.r2_markdown_key
    original_write = article_content_repo.write_article_content

    def write_while_item_deleted(*args, **kwargs):
        result = original_write(*args, **kwargs)
        LibraryItem.objects.filter(id=item.id).delete()
        return result

    monkeypatch.setattr(article_content_repo, "write_article_content", write_while_item_deleted)

    resp = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 404
    article.refresh_from_db()
    assert article.content_version == 1
    assert article.r2_markdown_key == old_key


@pytest.mark.django_db
@pytest.mark.parametrize("probe_only", [True, False], ids=["preflight", "late_payload"])
def test_reextract_reuses_accepted_edition_without_storage_writes(auth_client, users, monkeypatch, probe_only):
    article, item = _seed_v1_article(
        users["alice"], body_markdown="First accepted paragraph.\n\nKeep the reading anchor."
    )
    stored = article_content_repo.read_article_content(article, requesting_user_id=users["alice"].id)
    assert stored is not None
    locator = stored["blocks"][1]["locator_id"]
    item.progress_locator_id = locator
    item.save(update_fields=["progress_locator_id"])
    original = (article.content_version, article.r2_markdown_key, article.title, article.updated_at)
    writes = []

    def forbid_write(*args, **kwargs):
        writes.append("attempted")
        raise AssertionError("Accepted edition must never write storage on ordinary reextract")

    monkeypatch.setattr(article_content_repo, "write_article_content", forbid_write)
    payload = {} if probe_only else {"preextracted_content": _build_clean_preextracted_payload()}
    response = auth_client.post(
        f"/v1/library/items/{item.id}/reextract?format=markdown_v1",
        data=json.dumps(payload), content_type="application/json", **_headers("tok-alice"),
    )
    assert response.status_code == 200, response.content
    body = response.json()
    assert body["content"]["content_version"] == 1
    assert "First accepted paragraph." in body["content"]["markdown_body"]
    assert body["content"]["blocks"][1]["locator_id"] == locator
    assert writes == []
    article.refresh_from_db()
    item.refresh_from_db()
    assert (article.content_version, article.r2_markdown_key, article.title, article.updated_at) == original
    assert item.progress_locator_id == locator
    assert content_store.get_text(f"public-catalog/{article.id}/v2.md") is None


@pytest.mark.django_db
@pytest.mark.parametrize("source_type,url", [
    (CanonicalArticle.SourceType.WEB, "https://example-journal.org/essays/reextract-target"),
    (CanonicalArticle.SourceType.X_POST, "https://x.com/author/status/1900000000000000001"),
])
def test_first_bodyless_capture_and_late_winner_preserve_first_edition(auth_client, users, source_type, url):
    article, item = _seed_v1_article(
        users["alice"], source_type=source_type, url=url, body_markdown="",
        access_state=CanonicalArticle.AccessState.FETCH_FAILED,
        import_status=LibraryItem.ImportStatus.FAILED, fallback_reason="first_fetch_failed",
    )
    preflight = auth_client.post(
        f"/v1/library/items/{item.id}/reextract", data="{}", content_type="application/json", **_headers("tok-alice"),
    )
    assert preflight.status_code == 422 and preflight.json()["code"] == "reextract_first_capture_required"
    winner = _build_clean_preextracted_payload(markdown_body="First accepted body.")
    winner["canonical_url"] = url
    response = auth_client.post(f"/v1/library/items/{item.id}/reextract", data=json.dumps({"preextracted_content": winner}), content_type="application/json", **_headers("tok-alice"))
    assert response.status_code == 200, response.content
    article.refresh_from_db()
    assert article.content_version == 1
    assert response.json()["content"]["markdown_body"].strip() == "First accepted body."
    late = _build_clean_preextracted_payload(markdown_body="Late proposed different body.")
    late["canonical_url"] = url
    late_response = auth_client.post(f"/v1/library/items/{item.id}/reextract", data=json.dumps({"preextracted_content": late}), content_type="application/json", **_headers("tok-alice"))
    assert late_response.status_code == 200
    assert late_response.json()["content"] == response.json()["content"]
    article.refresh_from_db()
    assert article.content_version == 1
    assert content_store.get_text(f"public-catalog/{article.id}/v2.md") is None


@pytest.mark.django_db
@pytest.mark.parametrize("failure", ["missing_marker", "missing_body", "wrong_version", "wrong_checksum", "storage_error"])
def test_accepted_or_ready_unknown_storage_fails_closed(auth_client, users, monkeypatch, failure):
    article, item = _seed_v1_article(users["alice"], body_markdown="" if failure == "missing_marker" else "Accepted stored prose.")
    stored = article_content_repo.read_article_content(article, requesting_user_id=users["alice"].id)
    def _read(*args, **kwargs):
        if failure == "storage_error":
            raise OSError("fixture read outage")
        if failure == "wrong_version":
            return {**stored, "content_version": 99}
        if failure == "wrong_checksum":
            return {**stored, "content_sha256": "0" * 64}
        return None
    if failure != "missing_marker":
        monkeypatch.setattr(article_content_repo, "read_article_content", _read)
    def _write(*args, **kwargs):
        pytest.fail("Uncertain accepted edition must not be overwritten")
    monkeypatch.setattr(article_content_repo, "write_article_content", _write)
    for payload in ({}, {"preextracted_content": _build_clean_preextracted_payload()}):
        response = auth_client.post(f"/v1/library/items/{item.id}/reextract", data=json.dumps(payload), content_type="application/json", **_headers("tok-alice"))
        assert response.status_code == 502, response.content
        assert response.json()["code"] == "reextract_storage_failed"
    article.refresh_from_db()
    assert article.content_version == 1


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("race", ["none", "edition_changed", "pointer_changed", "withdrawn", "owner_item_removed", "progress_changed"])
def test_reextract_reads_outside_lock_and_rechecks_current_edition(auth_client, users, monkeypatch, race):
    """A stored read may overlap an approved change; no stale body or acquisition."""
    from django.db import connection

    article, item = _seed_v1_article(users["alice"], body_markdown="Accepted edition before the read.")
    original_read = article_content_repo.read_article_content
    seen = []

    def read_during_change(*args, **kwargs):
        assert not connection.in_atomic_block, "Stored edition I/O must not hold a database transaction"
        result = original_read(*args, **kwargs)
        seen.append(result)
        if race == "edition_changed":
            CanonicalArticle.objects.filter(id=article.id).update(content_version=2)
        elif race == "pointer_changed":
            CanonicalArticle.objects.filter(id=article.id).update(r2_markdown_key="synthetic-replaced-pointer")
        elif race == "withdrawn":
            CanonicalArticle.objects.filter(id=article.id).update(access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW)
        elif race == "owner_item_removed":
            LibraryItem.objects.filter(id=item.id).delete()
        elif race == "progress_changed":
            LibraryItem.objects.filter(id=item.id).update(progress_ratio=0.5)
        return result

    def forbid_write(*args, **kwargs):
        pytest.fail("A racing accepted edition cannot authorize an ordinary replacement")

    monkeypatch.setattr(article_content_repo, "read_article_content", read_during_change)
    monkeypatch.setattr(article_content_repo, "write_article_content", forbid_write)
    response = auth_client.post(
        f"/v1/library/items/{item.id}/reextract", data="{}", content_type="application/json", **_headers("tok-alice")
    )
    expected = {
        "none": 200, "edition_changed": 502, "pointer_changed": 502,
        "withdrawn": 422, "owner_item_removed": 404, "progress_changed": 200,
    }
    assert response.status_code == expected[race], response.content
    assert len(seen) == 1 and seen[0] is not None
    if race in ("edition_changed", "pointer_changed"):
        assert response.json()["code"] == "reextract_edition_changed"
    elif race == "withdrawn":
        assert response.json()["code"] == "reextract_withheld"
    elif race == "progress_changed":
        assert response.json()["library_item"]["progress_ratio"] == 0.5
    if response.status_code != 200:
        assert "Accepted edition before the read." not in response.content.decode()


@pytest.mark.django_db(transaction=True)
def test_first_capture_readback_releases_database_transaction(auth_client, users, monkeypatch):
    from django.db import connection

    article, item = _seed_v1_article(
        users["alice"], body_markdown="", access_state=CanonicalArticle.AccessState.FETCH_FAILED,
        import_status=LibraryItem.ImportStatus.FAILED, fallback_reason="first_fetch_failed",
    )
    original_read = article_content_repo.read_article_content
    calls = []

    def read_without_lock(*args, **kwargs):
        assert not connection.in_atomic_block
        calls.append(True)
        return original_read(*args, **kwargs)

    monkeypatch.setattr(article_content_repo, "read_article_content", read_without_lock)
    response = auth_client.post(
        f"/v1/library/items/{item.id}/reextract",
        data=json.dumps({"preextracted_content": _build_clean_preextracted_payload()}),
        content_type="application/json", **_headers("tok-alice"),
    )
    assert response.status_code == 200, response.content
    assert calls == [True]
    article.refresh_from_db()
    assert article.content_version == 1
