import hashlib
import io
import zipfile

import pytest

from apps.extended.models import (
    AI_PODCAST_DISCLOSURE_LABEL,
    BrowserExtensionToken,
    ExportDeliveryLog,
    ExportIntegration,
    ExtendedDocument,
    GmailConnection,
    NewsletterAlias,
)
from apps.extended.service import (
    document_binary_store,
    format_export_payload,
    resolve_cfi_to_locator,
    resolve_locator_to_cfi,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import content_store


def _auth(token: str, **extra: str) -> dict[str, str]:
    headers = {"Authorization": f"Bearer {token}"}
    headers.update(extra)
    return headers


def _build_sample_epub(*, encrypted: bool = False) -> bytes:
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
            "<html><body><h1>Chapter One</h1><p>First principles simplify hard systems.</p></body></html>",
        )
        zf.writestr(
            "OEBPS/ch2.xhtml",
            "<html><body><h1>Chapter Two</h1><p>Deterministic locators bridge CFI and TTS.</p></body></html>",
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

    bob = ext_users["bob"]
    bob_alias = ext_client.get("/newsletters/alias", headers=_auth("tok-bob"))
    assert bob_alias.status_code == 200
    assert bob_alias.json()["address"] not in {addr1, addr2}
    assert NewsletterAlias.objects.get(local_part=local2).user_id == alice.id
    assert not LibraryItem.objects.filter(user=bob, article=article).exists()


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
def test_gmail_blocks_unsafe_oauth_but_existing_disconnect_and_extension_work(ext_client, ext_users, settings):
    settings.WORKER_SHARED_SECRET = "synthetic-extension-service"
    alice = ext_users["alice"]

    # Without a verified continuation, connect must write nothing.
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
    assert conn.status_code == 503
    assert not GmailConnection.objects.filter(user=alice).exists()

    GmailConnection.objects.create(
        user=alice, status=GmailConnection.Status.ACTIVE, encrypted_refresh_token=b"synthetic-existing"
    )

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
        "/internal/extensions/imports-v1",
        json={
            "url": "https://members.example.com/essay-1",
            "capture_mode": "authorized_dom",
            "page_title": "Subscriber Essay",
            "dom_html": "<article><h1>Subscriber Essay</h1><p>Exclusive analysis.</p></article>",
            "tags": ["member"],
        },
        headers={
            "Authorization": f"Bearer {ext_token}",
            "X-Worker-Secret": "synthetic-extension-service",
            "Idempotency-Key": "ext-idem-0001",
        },
    )
    assert imp.status_code == 201
    assert imp.json()["visibility_zone"] == "private"
    assert imp.json()["import_status"] == "ready"

    # Revoke token -> subsequent import returns 401
    rev = ext_client.delete(f"/extensions/tokens/{token_id}", headers=_auth("tok-alice"))
    assert rev.status_code == 204
    imp_after = ext_client.post(
        "/internal/extensions/imports-v1",
        json={"url": "https://example.com/2", "capture_mode": "url_only"},
        headers={
            "Authorization": f"Bearer {ext_token}",
            "X-Worker-Secret": "synthetic-extension-service",
            "Idempotency-Key": "ext-idem-0002",
        },
    )
    assert imp_after.status_code == 401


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
    doc_id = up.json()["document_id"]
    doc = ExtendedDocument.objects.get(id=doc_id)
    document_binary_store.put_bytes(doc.r2_binary_key, epub_bytes)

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

    # Strict Zone C tenant isolation: Bob gets 404 on Alice's document
    bob_get = ext_client.get(f"/documents/{doc_id}", headers=_auth("tok-bob"))
    assert bob_get.status_code == 404

    # 3. DRM-encrypted EPUB -> cleanly rejected & binary deleted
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
    document_binary_store.put_bytes(drm_doc.r2_binary_key, drm_epub)
    comp_drm = ext_client.post(f"/documents/{drm_doc_id}/complete", headers=_auth("tok-alice"))
    assert comp_drm.status_code == 202
    assert comp_drm.json()["drm_status"] == "drm_rejected"
    assert comp_drm.json()["status"] == "failed"
    assert comp_drm.json()["error_code"] == "drm_encrypted_rejected"
    assert document_binary_store.get_bytes(drm_doc.r2_binary_key) is None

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
    document_binary_store.put_bytes(pdf_doc.r2_binary_key, text_pdf)
    comp_pdf = ext_client.post(f"/documents/{pdf_doc.id}/complete", headers=_auth("tok-alice"))
    assert comp_pdf.json()["status"] == "ready"
    assert comp_pdf.json()["has_text_layer"] is True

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
    document_binary_store.put_bytes(scan_doc.r2_binary_key, scanned_pdf)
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
    document_binary_store.put_bytes(enc_doc.r2_binary_key, enc_pdf)
    comp_enc = ext_client.post(f"/documents/{enc_doc.id}/complete", headers=_auth("tok-alice"))
    assert comp_enc.json()["drm_status"] == "drm_rejected"
    assert comp_enc.json()["status"] == "failed"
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

@pytest.mark.django_db
def test_private_extension_import_checks_pair_exact_scope_owner_and_revocation(
    ext_client, ext_users, settings, monkeypatch
):
    settings.WORKER_SHARED_SECRET = "synthetic-extension-service"
    artifact = "a" * 64
    monkeypatch.setattr("apps.extended.api.mounted_artifact_id", lambda: artifact)
    tokens = {}
    for owner in ("alice", "bob"):
        issued = ext_client.post(
            "/extensions/tokens", json={"browser": "safari", "label": owner},
            headers=_auth(f"tok-{owner}"),
        )
        assert issued.status_code == 201
        tokens[owner] = issued.json()["access_token"]
    tok = BrowserExtensionToken.objects.get(user=ext_users["alice"])

    def submit(token, service=settings.WORKER_SHARED_SECRET, pin=artifact):
        return ext_client.post(
            "/internal/extensions/imports-v1",
            json={
                "url": "https://members.example.com/exact-extension-fixture",
                "capture_mode": "authorized_dom",
                "page_title": "Synthetic",
                "dom_html": "<article><p>Independent synthetic content.</p></article>",
            },
            headers=_auth(token, **{
                "X-Worker-Secret": service,
                "X-ReaderPod-Expected-Django-Artifact": pin,
                "X-ReaderPod-Api-User-Id": str(ext_users["bob"].id),
                "Idempotency-Key": "same-fixture-idem-key",
            }),
        )

    assert submit(tokens["alice"], service="untrusted").status_code == 401
    assert submit(tokens["alice"], pin="b" * 64).status_code == 401
    assert submit("rp_ext_" + "Z" * 43).status_code == 401
    tok.scopes = ["read"]
    tok.save(update_fields=["scopes"])
    assert submit(tokens["alice"]).status_code == 401
    tok.refresh_from_db()
    assert tok.last_used_at is None
    assert not LibraryItem.objects.exists()
    tok.scopes = ["import:write"]
    tok.save(update_fields=["scopes"])
    first = submit(tokens["alice"])
    assert first.status_code == 201
    assert first.headers["X-ReaderPod-Django-Artifact"] == artifact
    assert LibraryItem.objects.get(pk=first.json()["library_item_id"]).user == ext_users["alice"]
    replay = submit(tokens["alice"])
    assert replay.status_code == 200
    assert replay.json() == first.json()
    second = submit(tokens["bob"])
    assert second.status_code == 201
    assert LibraryItem.objects.get(pk=second.json()["library_item_id"]).user == ext_users["bob"]
    assert second.json()["article_id"] != first.json()["article_id"]
    ext_client.delete(f"/extensions/tokens/{tok.pk}", headers=_auth("tok-alice"))
    assert submit(tokens["alice"]).status_code == 401
    assert LibraryItem.objects.count() == 2
