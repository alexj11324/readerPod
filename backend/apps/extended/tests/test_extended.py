import hashlib
import io
import zipfile
from uuid import UUID

import httpx
import pytest
from django.test import Client

from apps.extended.models import (
    AI_PODCAST_DISCLOSURE_LABEL,
    ExportDeliveryLog,
    ExportIntegration,
    ExtendedDocument,
    GmailConnection,
    NewsletterAlias,
)
from apps.extended.service import (
    document_binary_store,
    document_upload_key,
    format_export_payload,
    import_from_browser_extension,
    resolve_cfi_to_locator,
    resolve_locator_to_cfi,
)
from apps.extraction.models import ImportJob
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store


def _auth(token: str, **extra: str) -> dict[str, str]:
    headers = {"Authorization": f"Bearer {token}"}
    headers.update(extra)
    return headers


@pytest.mark.django_db
@pytest.mark.parametrize("status", [403, 500])
@pytest.mark.parametrize("stored", [False, True])
def test_authorized_capture_replaces_only_the_owners_failed_edition(
    ext_client, ext_users, monkeypatch, status, stored,
):
    url = "https://members.example.org/essay"
    client = Client()
    headers = {"HTTP_AUTHORIZATION": "Bearer tok-alice"}
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    monkeypatch.setattr(httpx.Client, "get", lambda *_: httpx.Response(status, text="<p>Error</p>"))
    sibling = client.post(
        "/v1/library/imports", data={"url": url, "saved_via": "manual"},
        content_type="application/json", HTTP_IDEMPOTENCY_KEY="public-sibling", **headers,
    ).json()["library_item"]
    LibraryItem.objects.filter(pk=sibling["id"]).update(id=UUID(int=1))
    response = client.post(
        "/v1/library/imports", data={"url": url, "saved_via": "authorized_web"},
        content_type="application/json", HTTP_IDEMPOTENCY_KEY="authorized-failed", **headers,
    )
    assert response.status_code == 201
    item = LibraryItem.objects.get(pk=response.json()["library_item"]["id"])
    assert item.article.owner_user == ext_users["alice"]
    if stored:
        article_content_repo.write_article_content(item.article, markdown_body="Old upstream error page.")
    previous_key = item.article.r2_markdown_key
    path = f"/v1/library/items/{item.pk}/content"
    assert client.get(path, **headers).status_code == 404
    issued = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    )
    token = issued.json()["access_token"]

    def capture(key, html):
        return ext_client.post(
            "/extensions/imports",
            json={"url": url, "capture_mode": "authorized_dom", "page_title": "Recovered", "dom_html": html},
            headers={"Authorization": f"Bearer {token}", "Idempotency-Key": key},
        )

    expected = "fallback" if status == 403 else "failed"
    empty = capture("invalid-retry", "<head><title>Empty</title></head><body><script>x</script></body>")
    assert empty.json()["import_status"] == expected
    item.refresh_from_db()
    assert item.article.r2_markdown_key == previous_key
    assert item.article.fallback_reason == ("paywall_401_403" if status == 403 else "http_500")
    pixel = '<img src="https://example.org/pixel.gif" alt="Only an image">'
    assert capture("only-image", pixel).json()["import_status"] == expected

    retry = capture("authorized-retry", "<article><p>Owner's complete article.</p></article>")
    assert retry.status_code == 200 and retry.json()["import_status"] == "ready"
    item.refresh_from_db()
    assert item.article.access_state == "authorized_full" and not item.article.fallback_reason
    assert item.article.content_version == (2 if stored else 1)
    if stored:
        assert content_store.get_text(previous_key) == "Old upstream error page."
    assert item.article.title == "Recovered"
    assert item.article.owner_user == ext_users["alice"]
    assert item.article.r2_markdown_key.startswith(f"private/{ext_users['alice'].id}/")
    assert client.get(path, HTTP_AUTHORIZATION="Bearer tok-bob").status_code == 404
    capture("authorized-retry", "<p>Replay must not replace the accepted edition.</p>")
    capture("invalid-after-success", "<script>ignored</script>")
    capture("only-image-after-success", pixel)
    body = client.get(path, **headers)
    assert body.status_code == 200 and body.json()["blocks"][0]["plain_text"] == "Owner's complete article."
    capture("authorized-newer", "<p>Newer authorized edition.</p>")
    capture("authorized-retry", "<p>Stale replay.</p>")
    latest = client.get(path, **headers).json()
    assert latest["content_version"] == item.article.content_version
    assert latest["blocks"][0]["plain_text"] == "Owner's complete article."
    replay = client.post(
        "/v1/library/imports", data={"url": url, "saved_via": "authorized_web"},
        content_type="application/json", HTTP_IDEMPOTENCY_KEY="authorized-failed", **headers,
    ).json()["library_item"]
    assert replay["id"] == str(item.pk) and replay["import_status"] == "ready"
    assert replay["saved_via"] == "authorized_web"


@pytest.mark.django_db
def test_media_only_authorized_web_import_cannot_create_a_ready_or_link_only_save(ext_client):
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    ).json()["access_token"]
    response = ext_client.post(
        "/extensions/imports",
        json={"url": "https://example.org/pixel", "capture_mode": "authorized_dom",
              "dom_html": '<img src="https://example.org/pixel.gif" alt="Only an image">'},
        headers=_auth(token, **{"Idempotency-Key": "only-a-pixel"}),
    )
    assert response.status_code == 400
    assert not LibraryItem.objects.exists() and not CanonicalArticle.objects.exists()


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("first", [True, False])
@pytest.mark.parametrize("failure", ["markdown", "sidecar", "readback", "save"])
def test_interrupted_authorized_capture_removes_only_unpublished_files(
    ext_users, monkeypatch, tmp_path, first, failure,
):
    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path))
    owner = ext_users["alice"]
    prefix = f"private/{owner.pk}/"

    def capture(key):
        return import_from_browser_extension(
            user=owner, url="https://members.example.org/interrupted", capture_mode="authorized_dom",
            page_title="Private", dom_html=f"<p>Body of {key}.</p>", tags=[], note="", idempotency_key=key,
        )[0]

    if not first:
        # A historical failed response can occupy v1 without ever having been a successful save.
        previous = capture("previous")
        CanonicalArticle.objects.filter(pk=previous.article_id).update(access_state="fetch_failed", fallback_reason="http_500")
        LibraryItem.objects.filter(pk=previous.pk).update(import_status="failed")
    before = {key: content_store.get_text(key) for key in content_store.list_prefix(prefix)}
    put = content_store.put_text

    def interrupted(key, *args, **kwargs):
        if key.endswith(".md" if failure == "markdown" else ".sidecar.json"):
            raise OSError("Interrupted write")
        return put(key, *args, **kwargs)

    with monkeypatch.context() as fault, pytest.raises(OSError):
        if failure == "readback":
            fault.setattr(content_store, "get_text", lambda key: None)
        elif failure == "save":
            save = CanonicalArticle.save

            def fail_publish(article, *args, **kwargs):
                if article.r2_markdown_key:
                    raise OSError("Interrupted publication")
                return save(article, *args, **kwargs)

            fault.setattr(CanonicalArticle, "save", fail_publish)
        else:
            fault.setattr(content_store, "put_text", interrupted)
        capture("replacement")

    assert {key: content_store.get_text(key) for key in content_store.list_prefix(prefix)} == before
    assert not ImportJob.objects.filter(user=owner, idempotency_key="replacement").exists()
    assert CanonicalArticle.objects.count() == (0 if first else 1)
    retry = capture("replacement")
    assert retry.article.content_version == (1 if first else 2)
    assert content_store.get_text(retry.article.r2_markdown_key) == "Body of replacement."
    assert all(content_store.get_text(key) == body for key, body in before.items())


@pytest.mark.django_db
def test_first_successful_authorized_edition_survives_changes_in_format_and_identity(ext_users, monkeypatch):
    owner = ext_users["alice"]

    def capture(key, title, html):
        return import_from_browser_extension(
            user=owner, url="https://example.org/permanent", capture_mode="authorized_dom",
            page_title=title, dom_html=html, tags=[key], note=key, idempotency_key=key,
        )[0]

    first = capture("original", "Publisher title", "<p>The first accepted edition.</p>")
    before = CanonicalArticle.objects.values().get(pk=first.article_id)
    paths = content_store.list_prefix(f"private/{owner.pk}/")
    saved = {key: content_store.get_text(key) for key in paths}

    def unexpected(*args, **kwargs):
        pytest.fail("A repeat capture must not recheck or replace a successful edition.")

    monkeypatch.setattr(content_store, "get_text", unexpected)
    monkeypatch.setattr(content_store, "put_text", unexpected)
    for key, html in (("empty-page", ""), ("late-preview", "<p>Please sign in.</p>"),
                      ("new-layout", "<h1>Changed</h1><ul><li>Other content.</li></ul>")):
        item = capture(key, "Different headline", html)
        assert item.pk == first.pk and item.note == "original" and item.tags == ["original"]
    assert CanonicalArticle.objects.values().get(pk=first.article_id) == before
    assert content_store.list_prefix(f"private/{owner.pk}/") == paths
    assert saved[before["r2_markdown_key"]] == "The first accepted edition."


@pytest.mark.django_db
@pytest.mark.parametrize("original, reuse", [
    ("manual", False), ("authorized_web", False), ("url_only", False), ("authorized_dom", False),
    ("manual", True), ("authorized_web", True),
])
def test_capture_key_cannot_rebind_another_url_or_source(ext_client, original, reuse):
    client = Client()
    owner = {"HTTP_AUTHORIZATION": "Bearer tok-alice"}
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    ).json()["access_token"]
    url = "https://example.org/first"

    def submit(source, key, target):
        if source in {"manual", "authorized_web"}:
            return client.post(
                "/v1/library/imports", data={"url": target, "saved_via": source},
                content_type="application/json", HTTP_IDEMPOTENCY_KEY=key, **owner,
            )
        return ext_client.post(
            "/extensions/imports", json={"url": target, "capture_mode": source, "dom_html": f"<p>{key}</p>"},
            headers=_auth(token, **{"Idempotency-Key": key}),
        )

    if reuse:
        assert submit(original, "existing-save", url).status_code == 201
    assert submit(original, "reserved-key", url).status_code == (200 if reuse else 201)
    other = "https://example.org/second"
    conflict = submit("authorized_dom", "reserved-key", other)
    accepted = submit("authorized_dom", "accepted-key", other)
    replay = submit("authorized_dom", "reserved-key", other)
    path = f"/v1/library/items/{accepted.json()['library_item_id']}/content"
    assert client.get(path, **owner).json()["blocks"][0]["plain_text"] == "accepted-key"
    assert conflict.status_code == replay.status_code == 400
    assert conflict.json()["error_code"] == "invalid_idempotency_key"
    invalid = ext_client.post(
        "/extensions/imports", json={"url": other, "capture_mode": "authorized_dom", "dom_html": ""},
        headers=_auth(token, **{"Idempotency-Key": "reserved-key"}),
    )
    assert invalid.status_code == 400 and invalid.json()["error_code"] == "invalid_idempotency_key"
    for source in ("manual", "authorized_web", "url_only", "authorized_dom"):
        if source != original:
            assert submit(source, "reserved-key", url).status_code == 400
    assert submit(original, "reserved-key", url).status_code == 200


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("legacy_mode", ["authorized_dom", "url_only"])
@pytest.mark.parametrize("reuse_url", [True, False])
def test_legacy_extension_key_cannot_be_claimed_by_import_or_another_mode(
    ext_client, ext_users, legacy_mode, reuse_url, monkeypatch,
):
    url = "https://example.org/legacy"
    owner = ext_users["alice"]
    key = "legacy-extension-key"
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice"),
    ).json()["access_token"]

    def extension(mode):
        return ext_client.post(
            "/extensions/imports", json={"url": url, "capture_mode": mode, "dom_html": "<p>Original.</p>"},
            headers=_auth(token, **{"Idempotency-Key": key}),
        )

    original = extension(legacy_mode).json()["library_item_id"]
    LibraryItem.objects.filter(pk=original).update(saved_via="browser_extension")
    ImportJob.objects.filter(user=owner, idempotency_key=key).delete()
    client = Client()
    headers = {"HTTP_AUTHORIZATION": "Bearer tok-alice"}

    def ordinary(target, idem):
        return client.post(
            "/v1/library/imports", data={"url": target, "saved_via": "manual"},
            content_type="application/json", HTTP_IDEMPOTENCY_KEY=idem, **headers,
        )

    if reuse_url and legacy_mode == "authorized_dom":
        assert ordinary(url, "public-sibling").status_code == 201
    if reuse_url:
        public = LibraryItem.objects.get(user=owner, article__visibility_zone="public")
        article_content_repo.write_article_content(public.article, markdown_body="Independent public save.")
        LibraryItem.objects.filter(pk=public.pk).update(import_status="ready")
        monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-worker-secret")
        probe = client.post(
            "/v1/library/imports/existing-readable", data={"url": url, "saved_via": "manual"},
            content_type="application/json", HTTP_IDEMPOTENCY_KEY=key, HTTP_X_WORKER_SECRET="fixture-worker-secret",
            HTTP_X_READERPOD_IMPORT_REPLAY="1", **headers,
        )
        assert probe.status_code == 404 and not ImportJob.objects.filter(user=owner, idempotency_key=key).exists()
    before = set(LibraryItem.objects.values_list("pk", flat=True))
    conflict = ordinary(url if reuse_url else url + "/other", key)
    opposite = extension("url_only" if legacy_mode == "authorized_dom" else "authorized_dom")
    replay = extension(legacy_mode)
    assert replay.status_code == 200 and replay.json()["library_item_id"] == original
    assert conflict.status_code == opposite.status_code == 400
    assert set(LibraryItem.objects.values_list("pk", flat=True)) == before


@pytest.mark.django_db
@pytest.mark.parametrize("source", ["manual", "authorized_web"])
def test_library_binding_without_receipt_still_rejects_cross_route_reuse(ext_client, ext_users, source):
    owner, key = ext_users["alice"], "original-library-request"
    url = "https://example.org/legacy-library"
    client = Client()

    def submit(target):
        return client.post(
            "/v1/library/imports", data={"url": target, "saved_via": source}, content_type="application/json",
            HTTP_IDEMPOTENCY_KEY=key, HTTP_AUTHORIZATION="Bearer tok-alice",
        )

    saved = submit(url).json()["library_item"]
    ImportJob.objects.filter(user=owner, idempotency_key=key).delete()
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    ).json()["access_token"]
    conflict = ext_client.post(
        "/extensions/imports",
        json={"url": url, "capture_mode": "url_only" if source == "manual" else "authorized_dom",
              "dom_html": "<p>Conflicting capture.</p>"}, headers=_auth(token, **{"Idempotency-Key": key}),
    )
    assert conflict.status_code == 400 and submit(url + "/other").status_code == 400
    assert submit(url).json()["library_item"]["id"] == saved["id"]
    assert LibraryItem.objects.filter(user=owner).count() == 1


@pytest.mark.django_db(transaction=True)
def test_deleted_legacy_extension_key_cannot_create_a_new_edition(ext_client, ext_users):
    owner = ext_users["alice"]
    request = dict(
        user=owner, url="https://example.org/legacy-delete", capture_mode="authorized_dom",
        page_title="Private", dom_html="<p>Previous capture.</p>", tags=[], note="", idempotency_key="legacy-delete",
    )
    item, _ = import_from_browser_extension(**request)
    LibraryItem.objects.filter(pk=item.pk).update(saved_via="browser_extension")
    ImportJob.objects.filter(user=owner, idempotency_key="legacy-delete").delete()
    assert Client().delete(
        f"/v1/library/items/{item.pk}", HTTP_AUTHORIZATION="Bearer tok-alice",
    ).status_code == 204
    with pytest.raises(ValueError, match="Idempotency-Key"):
        import_from_browser_extension(**request)
    assert not LibraryItem.objects.exists() and not content_store.list_prefix(f"private/{owner.pk}/")


@pytest.mark.django_db(transaction=True)
def test_capture_key_replay_does_not_resurrect_deleted_private_content(ext_client, ext_users):
    client = Client()
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    ).json()["access_token"]

    def capture(key):
        return ext_client.post(
            "/extensions/imports", json={"url": "https://example.org/capture", "capture_mode": "authorized_dom",
                                         "dom_html": f"<p>{key}</p>"},
            headers=_auth(token, **{"Idempotency-Key": key}),
        )

    initial = capture("first-key")
    assert initial.status_code == 201 and capture("second-key").status_code == 200
    assert client.delete(
        f"/v1/library/items/{initial.json()['library_item_id']}", HTTP_AUTHORIZATION="Bearer tok-alice",
    ).status_code == 204
    assert [capture(key).status_code for key in ("first-key", "second-key")] == [400, 400]
    assert not LibraryItem.objects.exists() and not CanonicalArticle.objects.exists()
    assert not content_store.list_prefix(f"private/{ext_users['alice'].pk}/")
    assert capture("fresh-key").status_code == 201
    assert capture("second-key").status_code == 400
    assert content_store.get_text(LibraryItem.objects.get().article.r2_markdown_key) == "fresh-key"


@pytest.mark.django_db(transaction=True)
def test_concurrent_capture_key_cannot_also_claim_a_library_import(ext_client, ext_users, monkeypatch):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connection, connections

    from apps.extended import service
    from apps.library import api

    if connection.vendor != "postgresql":
        pytest.skip("Concurrent key claims require PostgreSQL.")
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    ).json()["access_token"]
    ready = Barrier(2, timeout=15)
    canonicalize = service.canonicalize_url

    def simultaneous(url):
        result = canonicalize(url)
        ready.wait()
        return result

    def submit(private):
        try:
            return Client().post(
                "/v1/extended/extensions/imports" if private else "/v1/library/imports",
                data={"url": "https://example.org/private", "capture_mode": "authorized_dom",
                      "dom_html": "<p>Authorized body.</p>"} if private else
                {"url": "https://example.org/public", "saved_via": "manual"},
                content_type="application/json", HTTP_IDEMPOTENCY_KEY="shared-claim",
                HTTP_AUTHORIZATION=f"Bearer {token}" if private else "Bearer tok-alice",
            ).status_code
        finally:
            connections.close_all()

    monkeypatch.setattr(api, "canonicalize_url", simultaneous)
    monkeypatch.setattr(service, "canonicalize_url", simultaneous)
    with ThreadPoolExecutor(max_workers=2) as pool:
        assert sorted(pool.map(submit, [True, False])) == [201, 400]
    receipt = ImportJob.objects.get(user=ext_users["alice"], idempotency_key="shared-claim")
    assert LibraryItem.objects.get().article.canonical_url == receipt.submitted_url
    assert CanonicalArticle.objects.count() == 1


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("same_url", [True, False])
def test_concurrent_authorized_capture_writes_one_edition(ext_users, monkeypatch, same_url):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connection, connections

    from apps.extended import service

    if connection.vendor != "postgresql":
        pytest.skip("Row-lock serialization requires PostgreSQL.")
    ready = Barrier(2, timeout=15)
    parse = service._extract_newsletter_blocks

    def simultaneous_parse(*args):
        blocks = parse(*args)
        ready.wait()
        return blocks

    def capture(index):
        try:
            return import_from_browser_extension(
                user=ext_users["alice"], url=f"https://members.example.org/concurrent/{0 if same_url else index}",
                capture_mode="authorized_dom", page_title="Headline", dom_html="<p>Private article.</p>",
                tags=[], note="", idempotency_key="concurrent-capture",
            )[0].pk
        except ValueError as exc:
            assert "Idempotency-Key" in str(exc)
            return None
        finally:
            connections.close_all()

    monkeypatch.setattr(service, "_extract_newsletter_blocks", simultaneous_parse)
    with ThreadPoolExecutor(max_workers=2) as pool:
        ids = list(pool.map(capture, range(2)))
    assert ids.count(None) == (0 if same_url else 1)
    assert len(set(ids) - {None}) == 1
    article = LibraryItem.objects.get().article
    assert article.content_version == 1
    assert not any("/v2." in key for key in content_store.list_prefix(f"private/{ext_users['alice'].pk}/"))


@pytest.mark.django_db
@pytest.mark.parametrize("status", [200, 403, 500])
def test_late_fetch_cannot_demote_an_authorized_capture(ext_client, monkeypatch, status):
    url = "https://members.example.org/race"
    token = ext_client.post(
        "/extensions/tokens", json={"browser": "safari", "label": "Reader"}, headers=_auth("tok-alice")
    ).json()["access_token"]

    def fetch(_client, target):
        capture = ext_client.post(
            "/extensions/imports",
            json={"url": target, "capture_mode": "authorized_dom", "dom_html": "<p>Newer authorized edition.</p>"},
            headers=_auth(token, **{"Idempotency-Key": "newer-authorization"}),
        )
        assert capture.json()["import_status"] == "ready"
        return httpx.Response(status, text="<p>Stale upstream response.</p>")

    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
    monkeypatch.setattr(httpx.Client, "get", fetch)
    client = Client()
    headers = {"HTTP_AUTHORIZATION": "Bearer tok-alice"}
    initial = client.post(
        "/v1/library/imports", data={"url": url, "saved_via": "authorized_web"},
        content_type="application/json", HTTP_IDEMPOTENCY_KEY="older-attempt", **headers,
    ).json()["library_item"]
    item = LibraryItem.objects.get(pk=initial["id"])
    assert item.import_status == initial["import_status"] == "ready"
    assert item.article.access_state == initial["article"]["access_state"] == "authorized_full"
    body = client.get(f"/v1/library/items/{item.pk}/content", **headers)
    assert body.json()["blocks"][0]["plain_text"] == "Newer authorized edition."


def _build_sample_epub(*, encrypted: bool = False, readable: bool = True) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, mode="w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("mimetype", "application/epub+zip")
        zf.writestr(
            "META-INF/container.xml",
            """<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>""",
        )
        if encrypted:
            zf.writestr(
                "META-INF/encryption.xml",
                """<?xml version="1.0" encoding="UTF-8"?>
<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
            xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
  <enc:EncryptedData>
    <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
    <enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData>
  </enc:EncryptedData>
</encryption>""",
            )
        zf.writestr(
            "OEBPS/content.opf",
            """<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>The Art of Clear Thinking</dc:title>
    <dc:creator>Ada Lovelace</dc:creator>
    <dc:language>en</dc:language>
  </metadata>
  <manifest>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>""",
        )
        zf.writestr(
            "OEBPS/ch1.xhtml",
            ("<html><body><h1>Chapter One</h1><p>First principles simplify hard systems.</p></body></html>"
             if readable else "<html><body></body></html>"),
        )
        zf.writestr(
            "OEBPS/ch2.xhtml",
            ("<html><body><h1>Chapter Two</h1><p>Deterministic locators bridge CFI and TTS.</p></body></html>"
             if readable else "<html><body></body></html>"),
        )
    return buf.getvalue()


def _build_sample_pdf(*, has_text: bool = True, encrypted: bool = False) -> bytes:
    parts = [b"%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"]
    parts.append(b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n")
    parts.append(b"3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n")
    if has_text:
        parts.append(b"4 0 obj << /Length 44 >> stream\nBT (Cloudflare native PDF reader) Tj ET\nendstream endobj\n")
    if encrypted:
        parts.append(b"trailer << /Root 1 0 R /Encrypt 5 0 R >>\n%%EOF\n")
    else:
        parts.append(b"trailer << /Root 1 0 R >>\n%%EOF\n")
    return b"".join(parts)


@pytest.mark.django_db
def test_newsletter_alias_rotation_blocked_senders_and_inbound_webhook(ext_client, ext_users):
    alice = ext_users["alice"]

    # Provision active alias
    r1 = ext_client.get("/newsletters/alias", headers=_auth("tok-alice"))
    assert r1.status_code == 200
    addr1 = r1.json()["address"]
    assert addr1.startswith("rp-")
    local1 = addr1.split("@")[0]

    # Block a spam domain
    blk = ext_client.post(
        "/newsletters/alias/blocked-senders",
        json={"action": "block", "sender": "spam.example"},
        headers=_auth("tok-alice"),
    )
    assert blk.status_code == 200
    assert "spam.example" in blk.json()["blocked_senders"]

    # Rotate alias -> old alias invalidated, blocked senders inherited
    rot = ext_client.post("/newsletters/alias", headers=_auth("tok-alice"))
    assert rot.status_code == 201
    addr2 = rot.json()["address"]
    local2 = addr2.split("@")[0]
    assert local2 != local1
    assert "spam.example" in rot.json()["blocked_senders"]
    assert NewsletterAlias.objects.get(local_part=local1).status == NewsletterAlias.Status.ROTATED

    # Unauthorized worker secret -> 401
    bad_worker = ext_client.post(
        "/internal/newsletters/inbound",
        json={
            "recipient_local_part": local2,
            "sender_email": "author@substack.example",
            "message_id": "<msg-1@substack.example>",
            "subject": "Weekly Systems Dispatch",
            "html_body": "<h1>Weekly Systems</h1><p>Deep dive into edge routing.</p>",
            "spf_pass": True,
            "dkim_pass": True,
        },
        headers={"Authorization": "Bearer wrong"},
    )
    assert bad_worker.status_code == 401

    # Blocked sender -> rejected_blocked_sender
    blocked_resp = ext_client.post(
        "/internal/newsletters/inbound",
        json={
            "recipient_local_part": local2,
            "sender_email": "promo@spam.example",
            "message_id": "<spam-1@spam.example>",
            "subject": "Buy now",
            "text_body": "Spam body",
            "spf_pass": True,
            "dkim_pass": True,
        },
        headers={"Authorization": "Bearer dev-email-worker-secret"},
    )
    assert blocked_resp.status_code == 202
    assert blocked_resp.json()["status"] == "rejected_blocked_sender"

    # Valid inbound newsletter -> queued + Zone C private article in Inbox
    ok = ext_client.post(
        "/internal/newsletters/inbound",
        json={
            "recipient_local_part": local2,
            "sender_email": "author@substack.example",
            "sender_name": "Jane Author",
            "message_id": "<msg-1@substack.example>",
            "subject": "Weekly Systems Dispatch",
            "html_body": "<h1>Weekly Systems</h1><p>Deep dive into edge routing.</p>",
            "spf_pass": True,
            "dkim_pass": True,
        },
        headers={"Authorization": "Bearer dev-email-worker-secret"},
    )
    assert ok.status_code == 202
    assert ok.json()["status"] == "queued"
    article_id = ok.json()["job_id"]
    article = CanonicalArticle.objects.get(id=article_id)
    assert article.source_type == "newsletter"
    assert article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
    assert article.owner_user_id == alice.id
    item = LibraryItem.objects.get(user=alice, article=article)
    assert item.state == LibraryItem.State.INBOX
    assert item.saved_via == "newsletter_forwarding"

    # Duplicate message_id -> ignored_duplicate
    dup = ext_client.post(
        "/internal/newsletters/inbound",
        json={
            "recipient_local_part": local2,
            "sender_email": "author@substack.example",
            "message_id": "<msg-1@substack.example>",
            "subject": "Weekly Systems Dispatch",
            "text_body": "Duplicate",
            "spf_pass": True,
            "dkim_pass": True,
        },
        headers={"Authorization": "Bearer dev-email-worker-secret"},
    )
    assert dup.status_code == 202
    assert dup.json()["status"] == "ignored_duplicate"


@pytest.mark.django_db
def test_gmail_oauth_and_browser_extension_token_lifecycle(ext_client, ext_users):
    alice = ext_users["alice"]

    # Gmail connect & disconnect purges refresh token
    conn = ext_client.post(
        "/newsletters/gmail",
        json={
            "authorization_code": "oauth-code-123",
            "redirect_uri": "readerpod://oauth/gmail",
            "selected_senders": ["digest@stratechery.example"],
            "selected_labels": ["Newsletters"],
        },
        headers=_auth("tok-alice"),
    )
    assert conn.status_code == 200
    assert conn.json()["status"] == "active"

    disc = ext_client.delete("/newsletters/gmail", headers=_auth("tok-alice"))
    assert disc.status_code == 204
    g = GmailConnection.objects.get(user=alice)
    assert g.status == GmailConnection.Status.REVOKED
    assert g.encrypted_refresh_token is None

    # Issue browser extension token -> import authorized_dom -> revoke
    issued = ext_client.post(
        "/extensions/tokens",
        json={"browser": "safari", "label": "MacBook Pro Safari"},
        headers=_auth("tok-alice"),
    )
    assert issued.status_code == 201
    ext_token = issued.json()["access_token"]
    token_id = issued.json()["token_info"]["id"]
    assert issued.json()["token_info"]["scopes"] == ["import:write"]

    imp = ext_client.post(
        "/extensions/imports",
        json={
            "url": "https://members.example.com/essay-1",
            "capture_mode": "authorized_dom",
            "page_title": "Subscriber Essay",
            "dom_html": "<article><h1>Subscriber Essay</h1><p>Exclusive analysis.</p></article>",
            "tags": ["member"],
        },
        headers={
            "Authorization": f"Bearer {ext_token}",
            "Idempotency-Key": "ext-idem-0001",
        },
    )
    assert imp.status_code == 201
    assert imp.json()["visibility_zone"] == "private"
    assert imp.json()["import_status"] == "ready"
    client = Client()
    path = f"/v1/library/items/{imp.json()['library_item_id']}"
    owner = {"HTTP_AUTHORIZATION": "Bearer tok-alice"}
    assert client.get(f"{path}/content", **owner).status_code == 200
    assert client.get(f"{path}/content", HTTP_AUTHORIZATION="Bearer tok-bob").status_code == 404
    assert client.get(path, **owner).json()["saved_via"] == "authorized_web"
    LibraryItem.objects.filter(pk=imp.json()["library_item_id"]).update(saved_via="browser_extension")
    assert client.get(path, **owner).json()["saved_via"] == "authorized_web"
    snapshot = client.get("/v1/sync/snapshot", {"entity_type": "library_item"}, **owner)
    assert snapshot.json()["items"][0]["saved_via"] == "authorized_web"
    public = ext_client.post(
        "/extensions/imports",
        json={"url": "https://members.example.com/essay-1", "capture_mode": "url_only",
              "dom_html": "<p>Private capture must stay private.</p>"},
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "url-only-extension"},
    ).json()
    assert public["visibility_zone"] == "public" and public["import_status"] == "queued"
    public_path = f"/v1/library/items/{public['library_item_id']}"
    assert client.get(public_path, **owner).json()["saved_via"] == "share_extension"
    assert client.get(f"{public_path}/content", **owner).status_code == 404

    # Revoke token -> subsequent import returns 401
    rev = ext_client.delete(f"/extensions/tokens/{token_id}", headers=_auth("tok-alice"))
    assert rev.status_code == 204
    imp_after = ext_client.post(
        "/extensions/imports",
        json={"url": "https://example.com/2", "capture_mode": "url_only"},
        headers={
            "Authorization": f"Bearer {ext_token}",
            "Idempotency-Key": "ext-idem-0002",
        },
    )
    assert imp_after.status_code == 401


@pytest.mark.django_db
def test_document_completion_rejects_integrity_mismatch_without_readable_item(ext_client, ext_users):
    original = _build_sample_pdf(has_text=True, encrypted=False)
    upload = ext_client.post(
        "/documents/uploads",
        json={"asset_kind": "pdf", "filename": "fixture.pdf", "file_size_bytes": len(original),
              "sha256": hashlib.sha256(original).hexdigest()},
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-integrity"}),
    )
    assert upload.status_code == 201
    doc = ExtendedDocument.objects.get(id=upload.json()["document_id"])
    # Synthetic incorrect transport receipt, not a real users' object.
    document_binary_store.put_bytes(document_upload_key(doc), original[:-1] + b" ")
    result = ext_client.post(f"/documents/{doc.id}/complete", headers=_auth("tok-alice"))
    assert result.status_code == 202
    assert result.json()["error_code"] == "binary_integrity_mismatch"
    assert result.json()["article_id"] is None
    assert document_binary_store.get_bytes(doc.r2_binary_key) is None
    assert not LibraryItem.objects.filter(user=ext_users["alice"]).exists()


@pytest.mark.django_db
def test_epub_without_readable_content_is_not_saved(ext_client, ext_users):
    data = _build_sample_epub(readable=False)
    upload = ext_client.post(
        "/documents/uploads",
        json={"asset_kind": "epub", "filename": "empty.epub", "file_size_bytes": len(data),
              "sha256": hashlib.sha256(data).hexdigest()},
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-empty-epub"}),
    )
    assert upload.status_code == 201
    doc = ExtendedDocument.objects.get(id=upload.json()["document_id"])
    document_binary_store.put_bytes(document_upload_key(doc), data)
    result = ext_client.post(f"/documents/{doc.id}/complete", headers=_auth("tok-alice"))
    assert result.status_code == 202
    assert result.json()["status"] == "failed"
    assert result.json()["error_code"] == "epub_no_readable_text"
    assert not LibraryItem.objects.filter(user=ext_users["alice"]).exists()


@pytest.mark.django_db
def test_epub_and_pdf_ingestion_cfi_bridge_and_drm_rejection(ext_client, ext_users):
    alice = ext_users["alice"]

    # 1. Oversized PDF (>50 MB) -> 413
    too_big = ext_client.post(
        "/documents/uploads",
        json={
            "asset_kind": "pdf",
            "filename": "huge.pdf",
            "file_size_bytes": 55 * 1024 * 1024,
            "sha256": "a" * 64,
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-huge"}),
    )
    assert too_big.status_code == 413

    # 2. DRM-free EPUB upload + complete + TOC + CFI <-> locator_id bridge
    epub_bytes = _build_sample_epub(encrypted=False)
    epub_sha = hashlib.sha256(epub_bytes).hexdigest()
    up = ext_client.post(
        "/documents/uploads",
        json={
            "asset_kind": "epub",
            "filename": "clear-thinking.epub",
            "file_size_bytes": len(epub_bytes),
            "sha256": epub_sha,
            "tags": ["books"],
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-epub-1"}),
    )
    assert up.status_code == 201
    assert "/document-uploads/" in up.json()["upload_url"]
    doc_id = up.json()["document_id"]
    doc = ExtendedDocument.objects.get(id=doc_id)
    document_binary_store.put_bytes(document_upload_key(doc), epub_bytes)

    comp = ext_client.post(f"/documents/{doc_id}/complete", headers=_auth("tok-alice"))
    assert comp.status_code == 202
    status_body = comp.json()
    assert status_body["status"] == "ready"
    assert status_body["drm_status"] == "drm_free"
    assert status_body["page_or_spine_count"] == 2
    assert len(status_body["toc"]) == 2
    assert status_body["toc"][0]["title"] == "Chapter One"
    assert status_body["signed_locator_map_url"] is not None

    # Verify bidirectional CFI <-> locator_id bridge
    doc.refresh_from_db()
    mappings = doc.locator_mappings_json
    assert len(mappings) == 4
    first = mappings[0]
    assert first["locator_id"].startswith("epub_v1_s000_0000_")
    assert first["cfi"].startswith("epubcfi(/6/2!/4/2/1:0)")
    assert resolve_cfi_to_locator(mappings, first["cfi"]) == first["locator_id"]
    assert resolve_locator_to_cfi(mappings, first["locator_id"]) == first["cfi"]
    assert content_store.get_json(doc.r2_locator_map_key) is not None

    # Strict Zone C tenant isolation: Bob gets 404 on Alice's document metadata & download
    bob_get = ext_client.get(f"/documents/{doc_id}", headers=_auth("tok-bob"))
    assert bob_get.status_code == 404
    assert ext_client.get(f"/documents/{doc_id}/download", headers=_auth("tok-bob")).status_code == 404
    assert ext_client.get(f"/documents/{doc_id}/download").status_code == 401
    alice_dl = ext_client.get(f"/documents/{doc_id}/download", headers=_auth("tok-alice"))
    assert alice_dl.status_code == 200
    assert alice_dl.content == epub_bytes
    assert alice_dl.headers["Content-Type"] == "application/epub+zip"
    assert "no-store" in alice_dl.headers["Cache-Control"]

    # Idempotent retry of /complete on an already-ready EPUB succeeds without duplicate article errors
    comp_retry = ext_client.post(f"/documents/{doc_id}/complete", headers=_auth("tok-alice"))
    assert comp_retry.status_code == 202
    assert comp_retry.json()["article_id"] == status_body["article_id"]
    existing = ext_client.post(
        "/documents/uploads",
        json={"asset_kind": "epub", "filename": "clear-thinking.epub",
              "file_size_bytes": len(epub_bytes), "sha256": epub_sha},
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-existing-epub"}),
    )
    assert existing.status_code == 201
    assert existing.json() == {"document_id": doc_id, "upload_url": None, "expires_at": None}

    # 3. DRM-encrypted EPUB -> cleanly rejected & binary deleted (and retry stays drm_rejected)
    drm_epub = _build_sample_epub(encrypted=True)
    drm_sha = hashlib.sha256(drm_epub).hexdigest()
    up_drm = ext_client.post(
        "/documents/uploads",
        json={
            "asset_kind": "epub",
            "filename": "locked.epub",
            "file_size_bytes": len(drm_epub),
            "sha256": drm_sha,
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-drm-epub"}),
    )
    drm_doc_id = up_drm.json()["document_id"]
    drm_doc = ExtendedDocument.objects.get(id=drm_doc_id)
    document_binary_store.put_bytes(document_upload_key(drm_doc), drm_epub)
    comp_drm = ext_client.post(f"/documents/{drm_doc_id}/complete", headers=_auth("tok-alice"))
    assert comp_drm.status_code == 202
    assert comp_drm.json()["drm_status"] == "drm_rejected"
    assert comp_drm.json()["status"] == "failed"
    assert comp_drm.json()["error_code"] == "drm_encrypted_rejected"
    assert document_binary_store.get_bytes(drm_doc.r2_binary_key) is None
    assert ext_client.get(f"/documents/{drm_doc_id}/download", headers=_auth("tok-alice")).status_code == 404
    comp_drm_retry = ext_client.post(f"/documents/{drm_doc_id}/complete", headers=_auth("tok-alice"))
    assert comp_drm_retry.status_code == 202
    assert comp_drm_retry.json()["drm_status"] == "drm_rejected"
    assert comp_drm_retry.json()["error_code"] == "drm_encrypted_rejected"

    # 4. DRM-free text PDF vs scanned PDF vs encrypted PDF
    text_pdf = _build_sample_pdf(has_text=True, encrypted=False)
    up_pdf = ext_client.post(
        "/documents/uploads",
        json={
            "asset_kind": "pdf",
            "filename": "paper.pdf",
            "file_size_bytes": len(text_pdf),
            "sha256": hashlib.sha256(text_pdf).hexdigest(),
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-pdf-1"}),
    )
    pdf_doc = ExtendedDocument.objects.get(id=up_pdf.json()["document_id"])
    document_binary_store.put_bytes(document_upload_key(pdf_doc), text_pdf)
    comp_pdf = ext_client.post(f"/documents/{pdf_doc.id}/complete", headers=_auth("tok-alice"))
    assert comp_pdf.json()["status"] == "ready"
    assert comp_pdf.json()["has_text_layer"] is True
    pdf_dl = ext_client.get(f"/documents/{pdf_doc.id}/download", headers=_auth("tok-alice"))
    assert pdf_dl.status_code == 200
    assert pdf_dl.content == text_pdf
    assert pdf_dl.headers["Content-Type"] == "application/pdf"
    assert ext_client.get(f"/documents/{pdf_doc.id}/download", headers=_auth("tok-bob")).status_code == 404

    scanned_pdf = _build_sample_pdf(has_text=False, encrypted=False)
    up_scan = ext_client.post(
        "/documents/uploads",
        json={
            "asset_kind": "pdf",
            "filename": "scan.pdf",
            "file_size_bytes": len(scanned_pdf),
            "sha256": hashlib.sha256(scanned_pdf).hexdigest(),
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-pdf-2"}),
    )
    scan_doc = ExtendedDocument.objects.get(id=up_scan.json()["document_id"])
    document_binary_store.put_bytes(document_upload_key(scan_doc), scanned_pdf)
    comp_scan = ext_client.post(f"/documents/{scan_doc.id}/complete", headers=_auth("tok-alice"))
    assert comp_scan.json()["status"] == "fallback_original_only"
    assert comp_scan.json()["has_text_layer"] is False

    enc_pdf = _build_sample_pdf(has_text=True, encrypted=True)
    up_enc = ext_client.post(
        "/documents/uploads",
        json={
            "asset_kind": "pdf",
            "filename": "secret.pdf",
            "file_size_bytes": len(enc_pdf),
            "sha256": hashlib.sha256(enc_pdf).hexdigest(),
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "doc-idem-pdf-3"}),
    )
    enc_doc = ExtendedDocument.objects.get(id=up_enc.json()["document_id"])
    document_binary_store.put_bytes(document_upload_key(enc_doc), enc_pdf)
    comp_enc = ext_client.post(f"/documents/{enc_doc.id}/complete", headers=_auth("tok-alice"))
    assert comp_enc.json()["drm_status"] == "drm_rejected"
    assert comp_enc.json()["status"] == "failed"
    assert ext_client.get(f"/documents/{enc_doc.id}/download", headers=_auth("tok-alice")).status_code == 404
    assert alice.id == enc_doc.user_id


@pytest.mark.django_db
def test_pluggable_export_formatters_and_integrations(ext_client, ext_users):
    alice = ext_users["alice"]
    bundle = {
        "title": "How to Read a Book",
        "url": "https://example.com/how-to-read",
        "source_domain": "example.com",
        "authors": ["Mortimer Adler"],
        "tags": ["reading", "craft"],
        "highlights": [
            {
                "quoted_text": "Active reading demands asking questions.",
                "locator_id": "blk_v1_0001_deadbeef",
                "note": "Core principle",
            }
        ],
        "notes": [{"body": "Apply this to technical papers."}],
    }

    md = format_export_payload("markdown", bundle)
    assert "> Active reading demands asking questions." in md["content"]

    obs = format_export_payload("obsidian", bundle)
    assert "[[Mortimer Adler]]" in obs["content"]
    assert "> [!quote]" in obs["content"]
    assert "#reading" in obs["content"]

    rw = format_export_payload("readwise", bundle)
    assert len(rw["highlights"]) == 1
    assert rw["highlights"][0]["author"] == "Mortimer Adler"

    qc = format_export_payload("quote_card", bundle, theme="ink", aspect_ratio="1:1")
    assert qc["quote"] == "Active reading demands asking questions."
    assert qc["theme"] == "ink"

    # The active provider still has an independent local configuration lifecycle.
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.com/how-to-read",
        url_hash=hashlib.sha256(b"https://example.com/how-to-read").hexdigest(),
        source_domain="example.com",
        title="How to Read a Book",
    )
    item = LibraryItem.objects.create(user=alice, article=article, note="Great summary")

    put_resp = ext_client.put(
        "/exports/integrations/readwise",
        json={
            "api_token": "synthetic-readwise",
            "auto_sync_enabled": True,
            "config": {"format": "highlights"},
        },
        headers=_auth("tok-alice"),
    )
    assert put_resp.status_code == 200
    assert put_resp.json()["status"] == "active"

    trig = ext_client.post(
        "/exports/integrations/readwise/trigger",
        json={"library_item_ids": [str(item.id)]},
        headers=_auth("tok-alice", **{"Idempotency-Key": "exp-sync-0001"}),
    )
    assert trig.status_code == 202
    assert ExportDeliveryLog.objects.filter(entity_id=item.id).count() == 1

    disc = ext_client.delete("/exports/integrations/readwise", headers=_auth("tok-alice"))
    assert disc.status_code == 204
    integ = ExportIntegration.objects.get(user=alice, provider="readwise")
    assert integ.encrypted_credentials is None
    assert integ.status == ExportIntegration.Status.REVOKED


@pytest.mark.django_db
def test_ai_dual_host_podcast_pro_gating_and_disclosure(ext_client, ext_users):
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.com/podcast-source",
        url_hash=hashlib.sha256(b"https://example.com/podcast-source").hexdigest(),
        source_domain="example.com",
        title="Edge Compute Architecture",
    )

    # Bob is Free tier -> 403
    bob_resp = ext_client.post(
        "/audio/ai-podcasts",
        json={"article_id": str(article.id), "target_language": "zh-Hans"},
        headers=_auth("tok-bob", **{"Idempotency-Key": "pod-idem-bob-1"}),
    )
    assert bob_resp.status_code == 403

    # Alice is Pro tier -> 202 with mandatory disclosure label
    alice_resp = ext_client.post(
        "/audio/ai-podcasts",
        json={"article_id": str(article.id), "target_language": "zh-Hans"},
        headers=_auth("tok-alice", **{"Idempotency-Key": "pod-idem-alice-1"}),
    )
    assert alice_resp.status_code == 202
    ep = alice_resp.json()
    assert ep["disclosure_label"] == AI_PODCAST_DISCLOSURE_LABEL

    get_ep = ext_client.get(f"/audio/ai-podcasts/{ep['id']}", headers=_auth("tok-alice"))
    assert get_ep.status_code == 200
    assert get_ep.json()["disclosure_label"] == AI_PODCAST_DISCLOSURE_LABEL


@pytest.mark.django_db
@pytest.mark.parametrize("retired", ["notion", "kindle"])
def test_retired_export_not_discoverable_or_callable_even_with_active_row(
    ext_client, ext_users, retired
):
    from apps.extended.service import (
        configure_export_integration,
        disconnect_export_integration,
        trigger_export_sync,
    )

    alice, bob = ext_users["alice"], ext_users["bob"]
    for who in (alice, bob):
        ExportIntegration.objects.create(
            user=who,
            provider=retired,
            status="active",
            auto_sync_enabled=True,
            config_json={"legacy": "not-for-the-client"},
            encrypted_credentials=b"fixture-value",
        )
    ExportIntegration.objects.create(user=alice, provider="obsidian")
    before = list(ExportIntegration.objects.order_by("pk").values())
    logs = list(ExportDeliveryLog.objects.order_by("pk").values())
    listing = ext_client.get("/exports/integrations", headers=_auth("tok-alice"))
    assert listing.status_code == 200
    assert [i["provider"] for i in listing.json()["integrations"]] == ["obsidian"]
    assert "not-for-the-client" not in str(listing.json())
    path = "/exports/integrations/" + retired
    assert ext_client.post(path + "/trigger", json={}).status_code == 401
    for method, suffix in [("put", ""), ("delete", ""), ("post", "/trigger")]:
        kwargs = {"json": {"api_token": "older-client"}} if method != "delete" else {}
        response = getattr(ext_client, method)(path + suffix, headers=_auth("tok-alice"), **kwargs)
        assert response.status_code == 410
        assert response.json()["error_code"] == "INTEGRATION_RETIRED"
        assert "older-client" not in str(response.json())
        assert "no-store" in response.headers["Cache-Control"]
    for operation in [
        configure_export_integration,
        disconnect_export_integration,
        trigger_export_sync,
    ]:
        with pytest.raises(ValueError, match="unavailable"):
            operation(user=alice, provider=retired)
    with pytest.raises(ValueError, match="Unsupported export"):
        format_export_payload(retired, {})
    assert list(ExportIntegration.objects.order_by("pk").values()) == before
    assert list(ExportDeliveryLog.objects.order_by("pk").values()) == logs


@pytest.mark.django_db(transaction=True)
def test_complete_document_upload_decouples_r2_io_from_db_transaction_and_handles_phase2_failure(
    ext_users, monkeypatch
):
    from django.db import connection

    from apps.extended import service

    alice = ext_users["alice"]
    pdf_bytes = _build_sample_pdf(has_text=True, encrypted=False)
    pdf_sha = hashlib.sha256(pdf_bytes).hexdigest()

    session = service.create_document_upload(
        user=alice,
        asset_kind="pdf",
        filename="decoupled.pdf",
        file_size_bytes=len(pdf_bytes),
        sha256=pdf_sha,
        idempotency_key="doc-idem-decoupled-1",
    )
    doc = ExtendedDocument.objects.get(id=session["document_id"])
    upload_key = document_upload_key(doc)
    document_binary_store.put_bytes(upload_key, pdf_bytes)

    observed_atomic_states: dict[str, bool] = {}
    orig_get_bytes = document_binary_store.get_bytes
    orig_parse_pdf = service._parse_pdf_bytes
    orig_copy_object = document_binary_store.copy_object
    orig_put_json = content_store.put_json

    def traced_get_bytes(key: str):
        observed_atomic_states["get_bytes"] = connection.in_atomic_block
        return orig_get_bytes(key)

    def traced_parse_pdf(raw_bytes: bytes, fallback_title: str):
        observed_atomic_states["parse_pdf"] = connection.in_atomic_block
        return orig_parse_pdf(raw_bytes, fallback_title=fallback_title)

    def traced_copy_object(src_key: str, dst_key: str, **kwargs):
        observed_atomic_states["copy_object"] = connection.in_atomic_block
        return orig_copy_object(src_key, dst_key, **kwargs)

    def traced_put_json(key: str, payload: dict):
        observed_atomic_states["put_json"] = connection.in_atomic_block
        return orig_put_json(key, payload)

    monkeypatch.setattr(document_binary_store, "get_bytes", traced_get_bytes)
    monkeypatch.setattr(service, "_parse_pdf_bytes", traced_parse_pdf)
    monkeypatch.setattr(document_binary_store, "copy_object", traced_copy_object)
    monkeypatch.setattr(content_store, "put_json", traced_put_json)

    completed = service.complete_document_upload(user=alice, document_id=doc.id)
    assert completed is not None
    assert completed.status == ExtendedDocument.Status.READY
    assert completed.article_id is not None
    assert observed_atomic_states == {
        "get_bytes": False,
        "parse_pdf": False,
        "copy_object": False,
        "put_json": False,
    }
    assert document_binary_store.get_bytes(completed.r2_binary_key) == pdf_bytes
    assert document_binary_store.get_bytes(upload_key) is None

    # Phase 2 unexpected storage failure rolls doc status back to FAILED and cleans partial R2 writes.
    pdf2 = _build_sample_pdf(has_text=True, encrypted=False) + b"\n%phase2-fail"
    session2 = service.create_document_upload(
        user=alice,
        asset_kind="pdf",
        filename="phase2-fail.pdf",
        file_size_bytes=len(pdf2),
        sha256=hashlib.sha256(pdf2).hexdigest(),
        idempotency_key="doc-idem-decoupled-fail",
    )
    doc2 = ExtendedDocument.objects.get(id=session2["document_id"])
    upload_key2 = document_upload_key(doc2)
    document_binary_store.put_bytes(upload_key2, pdf2)

    def fail_put_json(key: str, payload: dict):
        raise OSError("Simulated R2 outage in Phase 2")

    monkeypatch.setattr(content_store, "put_json", fail_put_json)
    with pytest.raises(OSError, match="Simulated R2 outage"):
        service.complete_document_upload(user=alice, document_id=doc2.id)

    doc2.refresh_from_db()
    assert doc2.status == ExtendedDocument.Status.FAILED
    assert doc2.error_code == "document_processing_failed"
    assert doc2.article_id is None
    assert document_binary_store.get_bytes(doc2.r2_binary_key) is None
    # Original upload stays intact so caller can retry once R2 recovers.
    assert document_binary_store.get_bytes(upload_key2) == pdf2


def test_document_binary_store_caches_boto3_client_with_config_and_uses_server_side_copy(
    settings, monkeypatch
):
    import boto3

    from apps.extended.service import DocumentBinaryStore

    settings.CLOUDFLARE_R2_ENDPOINT = "https://r2-unit-test.invalid"
    settings.CLOUDFLARE_R2_ACCESS_KEY_ID = "test-ak"
    settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY = "test-sk"
    settings.CLOUDFLARE_R2_BUCKET = "readerpod-unit-bucket"

    created_clients: list[tuple[dict, object]] = []
    copy_calls: list[dict] = []
    put_calls: list[dict] = []

    class FakeS3Client:
        def copy_object(self, **kwargs):
            copy_calls.append(kwargs)

        def put_object(self, **kwargs):
            put_calls.append(kwargs)

    def fake_boto3_client(service_name: str, **kwargs):
        assert service_name == "s3"
        client = FakeS3Client()
        created_clients.append((kwargs, client))
        return client

    monkeypatch.setattr(boto3, "client", fake_boto3_client)

    store = DocumentBinaryStore()
    c1 = store._client()
    c2 = store._client()
    assert c1 is c2
    assert len(created_clients) == 1
    cfg = created_clients[0][0]["config"]
    assert cfg.connect_timeout == 5
    assert cfg.read_timeout == 60
    assert cfg.max_pool_connections == 16

    store.copy_object(
        "private/u1/document-uploads/d1.pdf",
        "private/u1/pdfs/d1.pdf",
        content_type="application/pdf",
        fallback_data=b"%PDF-1.4",
    )
    assert len(copy_calls) == 1
    assert copy_calls[0]["Bucket"] == "readerpod-unit-bucket"
    assert copy_calls[0]["CopySource"] == {
        "Bucket": "readerpod-unit-bucket",
        "Key": "private/u1/document-uploads/d1.pdf",
    }
    assert copy_calls[0]["Key"] == "private/u1/pdfs/d1.pdf"
    assert put_calls == []


@pytest.mark.django_db
def test_trigger_export_sync_batches_delivery_logs_and_defers_content_json(ext_users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.extended.service import configure_export_integration, trigger_export_sync

    alice = ext_users["alice"]
    configure_export_integration(
        user=alice,
        provider="readwise",
        api_token="synthetic-batch-token",
        auto_sync_enabled=True,
    )

    items: list[LibraryItem] = []
    for idx in range(20):
        article = CanonicalArticle.objects.create(
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=f"https://example.com/export-batch-{idx}",
            url_hash=hashlib.sha256(f"export-batch-{idx}".encode()).hexdigest(),
            source_domain="example.com",
            title=f"Export Article {idx}",
            content_json={"blocks": [{"plain_text": "huge-toast-payload" * 50}]},
        )
        items.append(LibraryItem.objects.create(user=alice, article=article, note=f"Note {idx}"))

    with CaptureQueriesContext(connection) as first_ctx:
        trigger_export_sync(user=alice, provider="readwise")

    # Constant query count (~4 queries) instead of 1 + 2*20 = 41 queries.
    assert len(first_ctx) <= 6, f"Expected batched export sync, got {len(first_ctx)} queries"
    assert not any("content_json" in q["sql"] for q in first_ctx)
    assert ExportDeliveryLog.objects.filter(integration__user=alice).count() == 20

    # Re-sync updates existing delivery logs in a single bulk upsert too.
    LibraryItem.objects.filter(pk=items[0].pk).update(note="Updated note")
    with CaptureQueriesContext(connection) as second_ctx:
        trigger_export_sync(user=alice, provider="readwise")

    assert len(second_ctx) <= 6, f"Expected batched re-sync, got {len(second_ctx)} queries"
    assert ExportDeliveryLog.objects.filter(integration__user=alice).count() == 20


@pytest.mark.django_db
def test_list_owned_forwarded_newsletters_defers_content_json_and_reads_multiple_items(ext_users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.extended.service import (
        get_or_provision_newsletter_alias,
        ingest_inbound_newsletter,
        list_owned_forwarded_newsletters,
    )

    alice = ext_users["alice"]
    alias = get_or_provision_newsletter_alias(alice)
    for idx in range(4):
        res = ingest_inbound_newsletter(
            {
                "recipient_local_part": alias.local_part,
                "sender_email": f"editor{idx}@dispatch.invalid",
                "sender_name": f"Editor {idx}",
                "message_id": f"<batch-nl-{idx}@dispatch.invalid>",
                "subject": f"Dispatch Issue {idx}",
                "markdown_body": f"# Issue {idx}\n\nParagraph content for issue {idx}.",
                "spf_pass": True,
                "dkim_pass": True,
            }
        )
        assert res["status"] == "queued"

    with CaptureQueriesContext(connection) as ctx:
        inbox = list_owned_forwarded_newsletters(user=alice, limit=25)

    assert inbox["count"] == 4
    assert len(inbox["items"]) == 4
    # Must NOT execute N lazy SELECTs for article.content_json.
    assert len(ctx) <= 3, f"Unexpected query count: {len(ctx)}"
    for item in inbox["items"]:
        assert item["sender_email"].endswith("@dispatch.invalid")
        assert item["plain_text"]
        assert item["blocks"]
        assert item["markdown_body"]


@pytest.mark.django_db(transaction=True)
def test_complete_document_upload_concurrent_race_preserves_ready_binary_and_locator_map(
    ext_users, settings, monkeypatch
):
    from datetime import timedelta

    from botocore.exceptions import ClientError
    from django.db import connection
    from django.utils import timezone

    from apps.extended import service

    alice = ext_users["alice"]
    epub_bytes = _build_sample_epub(encrypted=False)
    epub_sha = hashlib.sha256(epub_bytes).hexdigest()

    session = service.create_document_upload(
        user=alice,
        asset_kind="epub",
        filename="race-book.epub",
        file_size_bytes=len(epub_bytes),
        sha256=epub_sha,
        idempotency_key="doc-idem-race-epub",
    )
    doc = ExtendedDocument.objects.get(id=session["document_id"])
    upload_key = document_upload_key(doc)
    document_binary_store.put_bytes(upload_key, epub_bytes)

    # 1. Single-flight PROCESSING guard: while a fresh PROCESSING claim is active,
    #    a concurrent completion call returns status=processing without touching R2.
    ExtendedDocument.objects.filter(pk=doc.pk).update(
        status=ExtendedDocument.Status.PROCESSING,
        updated_at=timezone.now(),
    )

    def forbidden_get_bytes(key: str):
        pytest.fail("Concurrent call must not touch R2 while active PROCESSING claim holds")

    with monkeypatch.context() as m:
        m.setattr(document_binary_store, "get_bytes", forbidden_get_bytes)
        in_flight = service.complete_document_upload(user=alice, document_id=doc.id)
        assert in_flight is not None
        assert in_flight.status == ExtendedDocument.Status.PROCESSING

    # 2. Stale PROCESSING lock (>5m old) can be reclaimed, and if Worker A commits READY
    #    before Worker B finishes Phase 2 (or fails in Phase 2), Worker B MUST NOT delete
    #    Worker A's live committed r2_binary_key or overwrite/delete Worker A's locator map,
    #    and any cleanup deletes MUST run OUTSIDE transaction.atomic().
    stale_time = timezone.now() - timedelta(minutes=10)
    ExtendedDocument.objects.filter(pk=doc.pk).update(
        status=ExtendedDocument.Status.PROCESSING,
        updated_at=stale_time,
    )

    orig_copy_object = document_binary_store.copy_object
    orig_cleanup = service._cleanup_phase2_document_objects
    cleanup_in_atomic: list[bool] = []
    worker_a_state: dict[str, object] = {}

    def traced_cleanup(**kwargs):
        cleanup_in_atomic.append(connection.in_atomic_block)
        return orig_cleanup(**kwargs)

    monkeypatch.setattr(service, "_cleanup_phase2_document_objects", traced_cleanup)

    # Scenario A: Worker B reaches copy_object, Worker A wins & commits READY while B is in Phase 2,
    # then Worker B finishes Phase 2 and enters Phase 3 -> returns A's READY doc, cleans only B's
    # unique keys OUTSIDE transaction.atomic(), and leaves A's binary & locator map intact.
    def copy_while_worker_a_wins(src_key: str, dst_key: str, **kwargs):
        orig_copy_object(src_key, dst_key, **kwargs)
        # Re-seed upload_key so Worker A can run end-to-end as the winning worker.
        document_binary_store.put_bytes(upload_key, epub_bytes)
        ExtendedDocument.objects.filter(pk=doc.pk).update(
            status=ExtendedDocument.Status.UPLOADING,
        )
        with monkeypatch.context() as inner:
            inner.setattr(document_binary_store, "copy_object", orig_copy_object)
            won = service.complete_document_upload(user=alice, document_id=doc.id)
        assert won is not None and won.status == ExtendedDocument.Status.READY
        worker_a_state["article_id"] = won.article_id
        worker_a_state["locator_key"] = won.r2_locator_map_key

    with monkeypatch.context() as m:
        m.setattr(document_binary_store, "copy_object", copy_while_worker_a_wins)
        loser_result = service.complete_document_upload(user=alice, document_id=doc.id)

    assert loser_result is not None
    assert loser_result.status == ExtendedDocument.Status.READY
    assert loser_result.article_id == worker_a_state["article_id"]
    assert loser_result.r2_locator_map_key == worker_a_state["locator_key"]
    assert cleanup_in_atomic == [False]
    assert document_binary_store.get_bytes(doc.r2_binary_key) == epub_bytes
    loc_payload = content_store.get_json(str(worker_a_state["locator_key"]))
    assert loc_payload is not None
    assert loc_payload["article_id"] == str(worker_a_state["article_id"])

    # Scenario B: Even if a stale worker hits an unexpected Phase 2 exception AFTER written_binary=True
    # while the document is already READY, it MUST NOT delete the live r2_binary_key or locator map.
    doc2_bytes = _build_sample_epub(encrypted=False) + b"<!-- race-b -->"
    session2 = service.create_document_upload(
        user=alice,
        asset_kind="epub",
        filename="race-b.epub",
        file_size_bytes=len(doc2_bytes),
        sha256=hashlib.sha256(doc2_bytes).hexdigest(),
        idempotency_key="doc-idem-race-epub-b",
    )
    doc2 = ExtendedDocument.objects.get(id=session2["document_id"])
    upload_key2 = document_upload_key(doc2)
    document_binary_store.put_bytes(upload_key2, doc2_bytes)

    orig_put_json = content_store.put_json
    winner2: dict[str, object] = {}

    def put_json_winner_then_boom(key: str, payload: dict):
        # Worker A finishes READY first, then Worker B crashes in Phase 2!
        if not winner2:
            document_binary_store.put_bytes(upload_key2, doc2_bytes)
            ExtendedDocument.objects.filter(pk=doc2.pk).update(
                status=ExtendedDocument.Status.UPLOADING,
            )
            with monkeypatch.context() as inner:
                inner.setattr(content_store, "put_json", orig_put_json)
                won = service.complete_document_upload(user=alice, document_id=doc2.id)
            assert won is not None and won.status == ExtendedDocument.Status.READY
            winner2["article_id"] = won.article_id
            winner2["locator_key"] = won.r2_locator_map_key
            raise OSError("Simulated late Phase 2 failure after winner committed")
        return orig_put_json(key, payload)

    with monkeypatch.context() as m:
        m.setattr(content_store, "put_json", put_json_winner_then_boom)
        with pytest.raises(OSError, match="Simulated late Phase 2 failure"):
            service.complete_document_upload(user=alice, document_id=doc2.id)

    doc2.refresh_from_db()
    assert doc2.status == ExtendedDocument.Status.READY
    assert doc2.article_id == winner2["article_id"]
    assert document_binary_store.get_bytes(doc2.r2_binary_key) == doc2_bytes
    loc2_payload = content_store.get_json(str(winner2["locator_key"]))
    assert loc2_payload is not None
    assert loc2_payload["article_id"] == str(winner2["article_id"])

    # 3. copy_object handles S3 ClientError(NoSuchKey) by falling back to fallback_data.
    import boto3

    settings.CLOUDFLARE_R2_ENDPOINT = "https://r2-copy-fallback.invalid"
    settings.CLOUDFLARE_R2_ACCESS_KEY_ID = "ak"
    settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY = "sk"
    settings.CLOUDFLARE_R2_BUCKET = "readerpod-bucket"

    put_fallbacks: list[dict] = []

    class NoSuchKeyS3:
        def copy_object(self, **kwargs):
            raise ClientError(
                {"Error": {"Code": "NoSuchKey", "Message": "Already deleted by winning worker"}},
                "CopyObject",
            )

        def put_object(self, **kwargs):
            put_fallbacks.append(kwargs)

    monkeypatch.setattr(boto3, "client", lambda *a, **kw: NoSuchKeyS3())
    r2_store = service.DocumentBinaryStore()
    r2_store.copy_object(
        "private/u1/document-uploads/x.pdf",
        "private/u1/pdfs/x.pdf",
        content_type="application/pdf",
        fallback_data=b"%PDF-fallback",
    )
    assert len(put_fallbacks) == 1
    assert put_fallbacks[0]["Key"] == "private/u1/pdfs/x.pdf"
    assert put_fallbacks[0]["Body"] == b"%PDF-fallback"
