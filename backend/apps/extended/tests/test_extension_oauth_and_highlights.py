import base64
import hashlib
import secrets
import uuid
from datetime import timedelta

import pytest
from django.utils import timezone
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.audio.models import Highlight
from apps.extended.models import BrowserExtensionToken, ExtensionOAuthCode
from apps.extended.service import (
    DEFAULT_EXTENSION_LABEL,
    EXTENSION_DOM_HTML_MAX_BYTES,
    import_from_browser_extension,
    is_allowed_oauth_redirect_uri,
)
from apps.extraction.locators import build_content_blocks
from apps.extraction.models import ImportJob
from apps.extraction.service import ExtractedContent
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo
from apps.sync.models import ErasureRequest, SyncChangeLog, SyncCursor
from apps.sync.service import _purge_extended_app_rows_if_present
from readerpod.api import api as unified_api


def _pkce_pair() -> tuple[str, str]:
    verifier = secrets.token_urlsafe(48)
    challenge = (
        base64.urlsafe_b64encode(hashlib.sha256(verifier.encode("ascii")).digest())
        .rstrip(b"=")
        .decode("ascii")
    )
    return verifier, challenge


@pytest.fixture
def unified_client(monkeypatch, settings, ext_users):
    settings.DEBUG = True
    settings.WORKER_SHARED_SECRET = "test-worker-shared-secret"
    token_map = {
        "clerk-alice": ext_users["alice"],
        "clerk-bob": ext_users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    return TestClient(unified_api)


def _issue_full_oauth_token(client: TestClient, clerk_token: str = "clerk-alice", scopes=None) -> dict:
    verifier, challenge = _pkce_pair()
    requested_scopes = scopes or ["import:write", "highlights:read", "highlights:write"]
    auth_resp = client.post(
        "/extended/extensions/oauth/authorize",
        json={
            "client_id": "readerpod-chromium",
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "scopes": requested_scopes,
            "browser": "chrome",
            "label": "Chrome Desktop",
        },
        headers={"Authorization": f"Bearer {clerk_token}"},
    )
    assert auth_resp.status_code == 201, auth_resp.content
    code = auth_resp.json()["code"]
    tok_resp = client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
        },
    )
    assert tok_resp.status_code == 200, tok_resp.content
    return tok_resp.json()


@pytest.mark.django_db
def test_saved_via_browser_extension_and_newsletter_serialize_cleanly_in_library_api(
    unified_client, ext_users
):
    """Regression test: extension and newsletter items MUST serialize through GET/PATCH /v1/library/items without Pydantic 500."""
    alice = ext_users["alice"]
    token_data = _issue_full_oauth_token(unified_client)
    ext_token = token_data["access_token"]

    imp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": "https://engineering.example.org/deep-systems",
            "capture_mode": "authorized_dom",
            "page_title": "Deep Systems Architecture",
            "dom_html": "<article><h1>Deep Systems Architecture</h1><p>Reliable systems keep wire contracts aligned.</p></article>",
            "tags": ["Systems", "Reading"],
            "note": "Saved from Chrome",
        },
        headers={
            "Authorization": f"Bearer {ext_token}",
            "Idempotency-Key": "ext-saved-via-reg-01",
        },
    )
    assert imp.status_code == 201
    item_id = imp.json()["library_item_id"]

    # Also seed a newsletter_forwarding item to verify both new SavedVia values
    nl_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://newsletter.example.org/issue-42",
        url_hash=hashlib.sha256(b"https://newsletter.example.org/issue-42").hexdigest(),
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        source_domain="newsletter.example.org",
        title="Weekly Dispatch #42",
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    nl_item = LibraryItem.objects.create(
        user=alice,
        article=nl_article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.NEWSLETTER_FORWARDING,
        tags=["systems", "weekly"],
        import_status=LibraryItem.ImportStatus.READY,
    )

    # DB stores canonical browser_extension; wire serialization uses client_saved_via
    # backward-compatibility mapping ("authorized_web" for private captures) so shipped
    # iOS 1.0.x clients never fail Codable decoding.
    assert LibraryItem.objects.get(id=item_id).saved_via == LibraryItem.SavedVia.BROWSER_EXTENSION

    # GET /v1/library/items
    list_resp = unified_client.get(
        "/library/items", headers={"Authorization": "Bearer clerk-alice"}
    )
    assert list_resp.status_code == 200
    by_id = {row["id"]: row for row in list_resp.json()["items"]}
    assert by_id[item_id]["saved_via"] == "authorized_web"
    assert by_id[str(nl_item.id)]["saved_via"] == "newsletter_forwarding"

    # GET /v1/library/items/{id}
    get_resp = unified_client.get(
        f"/library/items/{item_id}", headers={"Authorization": "Bearer clerk-alice"}
    )
    assert get_resp.status_code == 200
    assert get_resp.json()["saved_via"] == "authorized_web"

    # PATCH /v1/library/items/{id}
    patch_resp = unified_client.patch(
        f"/library/items/{item_id}",
        json={"is_favorite": True, "tags": ["systems", "reading", "favorite"]},
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert patch_resp.status_code == 200
    assert patch_resp.json()["saved_via"] == "authorized_web"
    assert patch_resp.json()["is_favorite"] is True

    # GET /v1/library/tags returns sorted counts isolated to user
    tags_resp = unified_client.get(
        "/library/tags", headers={"Authorization": "Bearer clerk-alice"}
    )
    assert tags_resp.status_code == 200
    tags_list = tags_resp.json()["tags"]
    assert tags_list[0] == {"name": "systems", "count": 2}
    assert {"name": "reading", "count": 1} in tags_list
    assert {"name": "weekly", "count": 1} in tags_list

    bob_tags = unified_client.get(
        "/library/tags", headers={"Authorization": "Bearer clerk-bob"}
    )
    assert bob_tags.status_code == 200
    assert bob_tags.json()["tags"] == []


@pytest.mark.django_db
def test_pure_oauth_pkce_lifecycle_validation_and_erasure(unified_client, settings, ext_users):
    alice = ext_users["alice"]
    verifier, challenge = _pkce_pair()

    # 1. Unauthenticated /oauth/authorize -> 401
    unauth = unified_client.post(
        "/extended/extensions/oauth/authorize",
        json={
            "client_id": "readerpod-chromium",
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "scopes": ["import:write"],
        },
    )
    assert unauth.status_code == 401

    # 2. Invalid client_id / redirect_uri / challenge_method / scope -> 400
    assert (
        unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "unknown-client",
                "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "scopes": ["import:write"],
            },
            headers={"Authorization": "Bearer clerk-alice"},
        ).status_code
        == 400
    )
    assert (
        unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "readerpod-chromium",
                "redirect_uri": "https://evil.example/oauth/callback",
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "scopes": ["import:write"],
            },
            headers={"Authorization": "Bearer clerk-alice"},
        ).status_code
        == 400
    )
    settings.DEBUG = False
    assert (
        unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "readerpod-chromium",
                "redirect_uri": "http://localhost:5173/oauth/callback",
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "scopes": ["import:write"],
            },
            headers={"Authorization": "Bearer clerk-alice"},
        ).status_code
        == 400
    )
    settings.DEBUG = True
    assert (
        unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "readerpod-chromium",
                "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
                "code_challenge": challenge,
                "code_challenge_method": "plain",
                "scopes": ["import:write"],
            },
            headers={"Authorization": "Bearer clerk-alice"},
        ).status_code
        == 400
    )
    assert (
        unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "readerpod-chromium",
                "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "scopes": ["admin:all"],
            },
            headers={"Authorization": "Bearer clerk-alice"},
        ).status_code
        == 400
    )

    # 3. Valid authorize -> 201 with private, no-store and SHA-256 hash stored
    auth_resp = unified_client.post(
        "/extended/extensions/oauth/authorize",
        json={
            "client_id": "readerpod-chromium",
            "redirect_uri": "http://localhost:5173/oauth/callback",
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "scopes": ["import:write", "highlights:read", "highlights:write"],
            "browser": "chrome",
            "label": "Work Chrome",
        },
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert auth_resp.status_code == 201
    assert "no-store" in auth_resp.headers["Cache-Control"]
    code = auth_resp.json()["code"]
    assert code.startswith("rp_code_")
    assert auth_resp.json()["expires_in"] == 120
    code_row = ExtensionOAuthCode.objects.get(
        code_hash=hashlib.sha256(code.encode("utf-8")).hexdigest()
    )
    assert code_row.consumed_at is None

    # 4. Wrong verifier -> 400 invalid_grant (code remains unconsumed or rejected)
    wrong_v, _ = _pkce_pair()
    bad_ver = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": code,
            "code_verifier": wrong_v,
            "redirect_uri": "http://localhost:5173/oauth/callback",
        },
    )
    assert bad_ver.status_code == 400
    assert bad_ver.json()["error_code"] == "invalid_grant"

    # 5. Wrong redirect_uri -> 400 invalid_grant
    bad_redir = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
        },
    )
    assert bad_redir.status_code == 400
    assert bad_redir.json()["error_code"] == "invalid_grant"

    # 6. Valid exchange -> 200 { access_token, token_type, scopes, token_info, user: { email } }
    ok_tok = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": "http://localhost:5173/oauth/callback",
        },
    )
    assert ok_tok.status_code == 200
    assert "no-store" in ok_tok.headers["Cache-Control"]
    tok_body = ok_tok.json()
    assert tok_body["access_token"].startswith("rp_ext_")
    assert tok_body["token_type"] == "Bearer"
    assert tok_body["scopes"] == ["import:write", "highlights:read", "highlights:write"]
    assert tok_body["user"]["email"] == "alice@example.com"

    # 7. Replay of consumed code -> 400 invalid_grant
    replay = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": "http://localhost:5173/oauth/callback",
        },
    )
    assert replay.status_code == 400
    assert replay.json()["error_code"] == "invalid_grant"

    # 8. Expired code -> 400 invalid_grant
    v2, c2 = _pkce_pair()
    auth2 = unified_client.post(
        "/extended/extensions/oauth/authorize",
        json={
            "client_id": "readerpod-chromium",
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
            "code_challenge": c2,
            "code_challenge_method": "S256",
            "scopes": ["import:write"],
        },
        headers={"Authorization": "Bearer clerk-alice"},
    )
    exp_code = auth2.json()["code"]
    ExtensionOAuthCode.objects.filter(
        code_hash=hashlib.sha256(exp_code.encode("utf-8")).hexdigest()
    ).update(expires_at=timezone.now() - timedelta(seconds=5))
    exp_resp = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": exp_code,
            "code_verifier": v2,
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
        },
    )
    assert exp_resp.status_code == 400
    assert exp_resp.json()["error_code"] == "invalid_grant"

    # 9. GET /extensions/me & POST /extensions/oauth/revoke
    ext_token = tok_body["access_token"]
    me_resp = unified_client.get(
        "/extended/extensions/me",
        headers={"Authorization": f"Bearer {ext_token}"},
    )
    assert me_resp.status_code == 200
    assert "no-store" in me_resp.headers["Cache-Control"]
    assert me_resp.json()["user"]["email"] == "alice@example.com"
    assert me_resp.json()["token_info"]["id"] == tok_body["token_info"]["id"]

    rev_resp = unified_client.post(
        "/extended/extensions/oauth/revoke",
        headers={"Authorization": f"Bearer {ext_token}"},
    )
    assert rev_resp.status_code == 204
    assert "no-store" in rev_resp.headers["Cache-Control"]
    assert (
        unified_client.get(
            "/extended/extensions/me",
            headers={"Authorization": f"Bearer {ext_token}"},
        ).status_code
        == 401
    )

    # 10. Held/erased user fails closed on /oauth/token & erasure helper purges ExtensionOAuthCode rows
    v3, c3 = _pkce_pair()
    auth3 = unified_client.post(
        "/extended/extensions/oauth/authorize",
        json={
            "client_id": "readerpod-chromium",
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
            "code_challenge": c3,
            "code_challenge_method": "S256",
            "scopes": ["import:write"],
        },
        headers={"Authorization": "Bearer clerk-bob"},
    )
    bob = ext_users["bob"]
    ErasureRequest.objects.create(user_id=bob.id, clerk_user_id=bob.clerk_user_id)
    held_resp = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": auth3.json()["code"],
            "code_verifier": v3,
            "redirect_uri": "https://app.getreaderpod.app/oauth/callback",
        },
    )
    assert held_resp.status_code == 400
    assert held_resp.json()["error_code"] == "invalid_grant"

    deleted_counts = _purge_extended_app_rows_if_present(alice.id)
    assert deleted_counts.get("extended_oauth_code", 0) >= 2
    assert ExtensionOAuthCode.objects.filter(user=alice).count() == 0
    assert BrowserExtensionToken.objects.filter(user=alice).count() == 0


@pytest.mark.django_db
def test_extension_scope_enforcement_fails_closed(unified_client):
    import_only = _issue_full_oauth_token(unified_client, scopes=["import:write"])["access_token"]
    read_only = _issue_full_oauth_token(unified_client, scopes=["highlights:read"])["access_token"]

    # import:write token cannot lookup or read/write highlights
    assert (
        unified_client.get(
            "/extended/extensions/lookup?url=https://example.org/a",
            headers={"Authorization": f"Bearer {import_only}"},
        ).status_code
        == 403
    )
    assert (
        unified_client.get(
            "/extended/extensions/highlights?url=https://example.org/a",
            headers={"Authorization": f"Bearer {import_only}"},
        ).status_code
        == 403
    )
    assert (
        unified_client.post(
            "/extended/extensions/highlights",
            json={"url": "https://example.org/a", "quoted_text": "hello"},
            headers={
                "Authorization": f"Bearer {import_only}",
                "Idempotency-Key": "scope-hl-0001",
            },
        ).status_code
        == 403
    )

    # highlights:read token can lookup, cannot import or write highlights
    assert (
        unified_client.get(
            "/extended/extensions/lookup?url=https://example.org/a",
            headers={"Authorization": f"Bearer {read_only}"},
        ).status_code
        == 200
    )
    assert (
        unified_client.post(
            "/extended/extensions/imports",
            json={"url": "https://example.org/a", "capture_mode": "url_only"},
            headers={
                "Authorization": f"Bearer {read_only}",
                "Idempotency-Key": "scope-imp-0001",
            },
        ).status_code
        == 403
    )


@pytest.mark.django_db
def test_extension_imports_edge_ssot_dom_validation_ssrf_blocklist_and_fallback(
    unified_client, ext_users, monkeypatch
):
    alice = ext_users["alice"]
    ext_token = _issue_full_oauth_token(unified_client)["access_token"]

    # 1. authorized_dom without dom_html -> 400 missing_dom_html
    missing_dom = unified_client.post(
        "/extended/extensions/imports",
        json={"url": "https://example.org/private-1", "capture_mode": "authorized_dom"},
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-dom-missing"},
    )
    assert missing_dom.status_code == 400
    assert missing_dom.json()["error_code"] == "missing_dom_html"

    # 2. dom_html > 2 MB UTF-8 -> 413 payload_too_large
    oversized = "a" * (EXTENSION_DOM_HTML_MAX_BYTES + 10)
    too_big = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": "https://example.org/huge-dom",
            "capture_mode": "authorized_dom",
            "dom_html": f"<p>{oversized}</p>",
        },
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-dom-oversized"},
    )
    assert too_big.status_code == 413
    assert too_big.json()["error_code"] == "payload_too_large"

    # 3. SSRF loopback blocked -> 400 invalid_url
    ssrf = unified_client.post(
        "/extended/extensions/imports",
        json={"url": "http://127.0.0.1/admin", "capture_mode": "url_only"},
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-ssrf-001"},
    )
    assert ssrf.status_code == 400
    assert ssrf.json()["error_code"] == "invalid_url"

    # 4. Explicit extraction blocklist -> 403 domain_blocklisted
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "blocked-site.example")
    blocked = unified_client.post(
        "/extended/extensions/imports",
        json={"url": "https://news.blocked-site.example/story", "capture_mode": "url_only"},
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-block-001"},
    )
    assert blocked.status_code == 403
    assert blocked.json()["error_code"] == "domain_blocklisted"
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)

    # 5. url_only ignores stray dom_html (fixes service.py:829-831 bug!)
    url_only_stray = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": "https://blog.example.org/stray-dom",
            "capture_mode": "url_only",
            "dom_html": "<p>Stray HTML must be ignored in url_only mode</p>",
            "state": "archive",
        },
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-stray-001"},
    )
    assert url_only_stray.status_code == 201
    stray_body = url_only_stray.json()
    assert stray_body["visibility_zone"] == "public"
    assert stray_body["import_status"] == "queued"
    assert stray_body["state"] == "archive"
    assert stray_body["deduplicated"] is False

    # 6. url_only with trusted Edge pre_extracted persists markdown_v1 + sidecar -> ready
    edge_md = "# Edge Extracted Essay\n\nCloudflare Defuddle produces canonical markdown blocks."
    edge_imp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": "https://journal.example.org/edge-pre",
            "capture_mode": "url_only",
            "tags": ["edge"],
            "pre_extracted": {
                "title": "Edge Extracted Essay",
                "authors": ["Grace Hopper"],
                "content_format": "markdown_v1",
                "markdown_body": edge_md,
                "extractor_provider": "dom_defuddle",
                "access_state": "public_full",
            },
        },
        headers={
            "Authorization": f"Bearer {ext_token}",
            "Idempotency-Key": "imp-edge-pre-01",
            "X-Worker-Secret": "test-worker-shared-secret",
        },
    )
    assert edge_imp.status_code == 201
    assert edge_imp.json()["import_status"] == "ready"
    assert edge_imp.json()["visibility_zone"] == "public"
    edge_article = CanonicalArticle.objects.get(id=edge_imp.json()["article_id"])
    assert edge_article.title == "Edge Extracted Essay"
    assert edge_article.content_format == "markdown_v1"
    assert edge_article.r2_markdown_key.startswith("public-catalog/")
    # Non-Blocking #2: verify follow-up SyncChangeLog upsert reflects ready status after Edge pre_extracted
    edge_sync_entries = list(
        SyncChangeLog.objects.filter(
            user=alice,
            entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
            entity_id=edge_imp.json()["library_item_id"],
        ).order_by("seq")
    )
    assert len(edge_sync_entries) >= 2
    assert edge_sync_entries[-1].payload_json.get("import_status") == "ready"

    # Re-save merges tags, note, state and appends SyncChangeLog
    resave = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": "https://journal.example.org/edge-pre?utm_source=twitter&fbclid=xyz",
            "capture_mode": "url_only",
            "tags": ["architecture"],
            "note": "Must re-read section 2",
            "state": "archive",
        },
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-edge-resave-02"},
    )
    assert resave.status_code == 200
    assert resave.json()["deduplicated"] is True
    assert resave.json()["state"] == "archive"
    resaved_item = LibraryItem.objects.get(id=resave.json()["library_item_id"])
    assert sorted(resaved_item.tags) == ["architecture", "edge"]
    assert resaved_item.note == "Must re-read section 2"
    assert SyncChangeLog.objects.filter(
        user=alice, entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM, entity_id=resaved_item.id
    ).count() >= 2

    # 7. authorized_dom direct Django fallback resolves relative links + detects CJK + Zone C storage
    cjk_dom = (
        '<article><h1>中文深度长文测试</h1>'
        '<p>这是一段用于验证中文字符统计与相对链接解析的私密文章内容，包含完整的阅读段落。'
        '<a href="/docs/guide">阅读指南</a></p>'
        '<img src="/images/diagram.png" alt="架构图" /></article>'
    )
    dom_resp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": "https://members.example.org/posts/cjk-story",
            "capture_mode": "authorized_dom",
            "page_title": "中文深度长文测试",
            "dom_html": cjk_dom,
        },
        headers={"Authorization": f"Bearer {ext_token}", "Idempotency-Key": "imp-dom-cjk-01"},
    )
    assert dom_resp.status_code == 201
    assert dom_resp.json()["visibility_zone"] == "private"
    assert dom_resp.json()["import_status"] == "ready"
    priv_article = CanonicalArticle.objects.get(id=dom_resp.json()["article_id"])
    assert priv_article.detected_language == "zh-Hans"
    assert priv_article.word_count > 20
    assert priv_article.r2_markdown_key.startswith(f"private/{alice.id}/")
    stored = article_content_repo.read_article_content(priv_article, requesting_user_id=alice.id)
    assert stored is not None
    assert "https://members.example.org/docs/guide" in (stored.get("markdown_body") or "")
    assert "https://members.example.org/images/diagram.png" in (stored.get("markdown_body") or "")

    # 8. Direct Django url_only fallback runs ImportJob + ContentExtractionService cleanly
    class FakeExtractor:
        def extract(self, url: str) -> ExtractedContent:
            return ExtractedContent(
                canonical_url=url,
                source_type="web",
                source_domain="direct.example.org",
                title="Fallback Extracted Article",
                authors=["Alan Turing"],
                published_at=None,
                detected_language="en",
                access_state="public_full",
                fallback_reason=None,
                blocks=build_content_blocks(
                    [
                        {"block_type": "heading", "level": 1, "plain_text": "Fallback Extracted Article"},
                        {"block_type": "paragraph", "plain_text": "Extracted directly without Edge."},
                    ]
                ),
                word_count=8,
                provider_used="readability",
                latency_ms=12,
            )

    fb_item, fb_dedup = import_from_browser_extension(
        user=alice,
        url="https://direct.example.org/fallback-post",
        capture_mode="url_only",
        page_title=None,
        dom_html=None,
        tags=["fallback"],
        note="",
        idempotency_key="imp-direct-fallback-01",
        extraction_service=FakeExtractor(),
    )
    assert fb_dedup is False
    assert fb_item.import_status == LibraryItem.ImportStatus.READY
    assert fb_item.article.title == "Fallback Extracted Article"
    assert ImportJob.objects.filter(user=alice, idempotency_key="imp-direct-fallback-01", status=ImportJob.Status.COMPLETED).exists()


@pytest.mark.django_db
def test_open_web_highlights_lookup_sync_and_reader_annotations_unification(
    unified_client, ext_users
):
    alice = ext_users["alice"]
    alice_ext = _issue_full_oauth_token(unified_client, "clerk-alice")["access_token"]
    bob_ext = _issue_full_oauth_token(unified_client, "clerk-bob")["access_token"]

    # Seed an article with markdown_v1 content including emoji (tests UTF-16 offset accuracy!)
    article_url = "https://essays.example.org/distributed-truth"
    imp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": article_url,
            "capture_mode": "authorized_dom",
            "page_title": "Distributed Truth",
            "dom_html": (
                "<article><h1>Distributed Truth</h1>"
                "<p>🚀 Deterministic locators keep highlights anchored across surfaces.</p>"
                "<p>Ambiguous word repeat repeat inside this paragraph.</p></article>"
            ),
            "tags": ["distributed"],
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "hl-seed-0001"},
    )
    assert imp.status_code == 201
    item_id = imp.json()["library_item_id"]

    # 1. Create open-web highlight with unique quote -> resolves exact locator_id + UTF-16 offsets!
    hl1 = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "url": f"{article_url}?utm_medium=social&ref=hn",
            "quoted_text": "Deterministic locators",
            "prefix_context": "🚀 ",
            "suffix_context": " keep highlights",
            "note_body": "Crucial invariant",
            "color": "yellow",
            "web_selector": {
                "type": "TextQuoteSelector",
                "exact": "Deterministic locators",
                "prefix": "🚀 ",
                "suffix": " keep highlights",
                "start_pos": 3,
                "end_pos": 25,
                "page_url": article_url,
            },
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "ext-hl-0001"},
    )
    assert hl1.status_code == 201
    hl1_data = hl1.json()["highlight"]
    assert hl1.json()["library_item_id"] == item_id
    assert hl1_data["source_context"] == "web"
    assert hl1_data["start_locator_id"].startswith("blk_v1_")
    # '🚀' is 2 UTF-16 code units + ' ' is 1 -> start_offset == 3!
    assert hl1_data["start_offset"] == 3
    assert hl1_data["end_offset"] == 3 + len("Deterministic locators")
    assert hl1_data["prefix_context"] == "🚀 "
    assert hl1_data["suffix_context"] == " keep highlights"
    assert hl1_data["web_selector"]["type"] == "TextQuoteSelector"

    # Idempotent replay returns 200 with same highlight
    hl1_replay = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "url": article_url,
            "quoted_text": "Deterministic locators",
            "prefix_context": "🚀 ",
            "suffix_context": " keep highlights",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "ext-hl-0001"},
    )
    assert hl1_replay.status_code == 200
    assert hl1_replay.json()["highlight"]["id"] == hl1_data["id"]

    # 2. Ambiguous / unresolved quote fails closed to empty locator_id while preserving web_selector
    hl2 = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "url": article_url,
            "quoted_text": "repeat",
            "note_body": "",
            "color": "blue",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "ext-hl-0002"},
    )
    assert hl2.status_code == 201
    hl2_data = hl2.json()["highlight"]
    assert hl2_data["start_locator_id"] == ""
    assert hl2_data["end_locator_id"] == ""
    assert hl2_data["source_context"] == "web"
    assert hl2_data["web_selector"]["exact"] == "repeat"

    # 3. Highlighting an UNSAVED URL auto-saves it into user's queue!
    auto_hl = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "url": "https://new-site.example.org/essay-1?fbclid=999",
            "page_title": "Auto-Saved Essay",
            "quoted_text": "First highlight auto-saves the page.",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "ext-hl-auto-01"},
    )
    assert auto_hl.status_code == 201
    auto_item = LibraryItem.objects.get(id=auto_hl.json()["library_item_id"])
    assert auto_item.state == LibraryItem.State.QUEUE
    assert auto_item.saved_via == LibraryItem.SavedVia.BROWSER_EXTENSION

    # 4. GET /v1/extended/extensions/lookup normalizes tracking params and returns highlights
    lookup = unified_client.get(
        f"/extended/extensions/lookup?url={article_url}%3Futm_source%3Dnewsletter%26gclid%3D123%26ref_src%3Dweb",
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert lookup.status_code == 200
    lk = lookup.json()
    assert lk["saved"] is True
    assert lk["normalized_url"] == article_url
    assert lk["library_item_id"] == item_id
    assert len(lk["highlights"]) == 2

    # 5. Unified Reader & Notebook endpoints expose ADR-0047 fields + article_url & article_domain
    reader_list = unified_client.get(
        f"/reader-audio/library/items/{item_id}/annotations",
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert reader_list.status_code == 200
    assert len(reader_list.json()["items"]) == 2
    assert reader_list.json()["items"][0]["source_context"] == "web"

    notebook = unified_client.get(
        "/reader-audio/notebook/annotations",
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert notebook.status_code == 200
    nb_entry = next(e for e in notebook.json()["items"] if e["annotation"]["id"] == hl1_data["id"])
    assert nb_entry["article_title"] == "Distributed Truth"
    assert nb_entry["article_url"] == article_url
    assert nb_entry["article_domain"] == "essays.example.org"

    # 6. PATCH & DELETE extension highlight strictly tenant-scoped + emit SyncChangeLog
    assert (
        unified_client.patch(
            f"/extended/extensions/highlights/{hl1_data['id']}",
            json={"note_body": "Bob cannot edit"},
            headers={"Authorization": f"Bearer {bob_ext}"},
        ).status_code
        == 404
    )
    assert (
        unified_client.delete(
            f"/extended/extensions/highlights/{hl1_data['id']}",
            headers={"Authorization": f"Bearer {bob_ext}"},
        ).status_code
        == 404
    )

    patched = unified_client.patch(
        f"/extended/extensions/highlights/{hl1_data['id']}",
        json={"note_body": "Updated from webpage popover", "color": "green"},
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert patched.status_code == 200
    assert patched.json()["highlight"]["note_body"] == "Updated from webpage popover"
    assert patched.json()["highlight"]["color"] == "green"

    deleted = unified_client.delete(
        f"/extended/extensions/highlights/{hl2_data['id']}",
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert deleted.status_code == 204
    assert Highlight.objects.get(id=hl2_data["id"]).deleted_at is not None

    # 7. GET /v1/sync/pull reflects highlight upsert/delete deltas AND POST /v1/sync/push accepts platform="web"
    pull = unified_client.get(
        "/sync/pull?cursor=0&device_id=web-client-device-01",
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert pull.status_code == 200
    changes = pull.json()["changes"]
    assert any(
        c["entity_type"] == "highlight" and c["entity_id"] == hl1_data["id"] and c["operation"] == "upsert"
        for c in changes
    )
    assert any(
        c["entity_type"] == "highlight" and c["entity_id"] == hl2_data["id"] and c["operation"] == "delete"
        for c in changes
    )

    push = unified_client.post(
        "/sync/push",
        json={
            "device_id": "web-client-device-01",
            "platform": "web",
            "device_name": "ReaderPod Web",
            "app_version": "1.0.0",
            "mutations": [
                {
                    "mutation_id": str(uuid.uuid4()),
                    "entity_type": "library_item",
                    "entity_id": item_id,
                    "operation": "upsert",
                    "client_ts": timezone.now().isoformat(),
                    "payload": {"is_favorite": True},
                }
            ],
        },
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert push.status_code == 200
    assert SyncCursor.objects.get(user=alice, device_id="web-client-device-01").platform == "web"

    # 8. Reader POST annotation rejects blank locator for source_context="reader" but accepts ADR-0047 fields
    bad_reader_hl = unified_client.post(
        f"/reader-audio/library/items/{item_id}/annotations",
        json={
            "id": str(uuid.uuid4()),
            "kind": "highlight",
            "content_version": 1,
            "start_locator_id": "",
            "end_locator_id": "",
            "start_offset": 0,
            "end_offset": 5,
            "quoted_text": "hello",
            "view_language": "en",
            "source_context": "reader",
        },
        headers={
            "Authorization": "Bearer clerk-alice",
            "Idempotency-Key": "reader-hl-bad-loc",
        },
    )
    assert bad_reader_hl.status_code == 400

    good_reader_hl = unified_client.post(
        f"/reader-audio/library/items/{item_id}/annotations",
        json={
            "id": str(uuid.uuid4()),
            "kind": "highlight",
            "content_version": 1,
            "start_locator_id": hl1_data["start_locator_id"],
            "end_locator_id": hl1_data["end_locator_id"],
            "start_offset": 3,
            "end_offset": 25,
            "quoted_text": "Deterministic locators",
            "prefix_context": "🚀 ",
            "suffix_context": " keep highlights",
            "track": "translation",
            "presentation_style": "underline",
            "source_context": "reader",
            "view_language": "zh-Hans",
        },
        headers={
            "Authorization": "Bearer clerk-alice",
            "Idempotency-Key": "reader-hl-adr47-01",
        },
    )
    assert good_reader_hl.status_code == 201
    body = good_reader_hl.json()
    assert body["track"] == "translation"
    assert body["presentation_style"] == "underline"
    assert body["prefix_context"] == "🚀 "
    assert body["suffix_context"] == " keep highlights"

    # 9. Finding #5: PATCH presentation_style on BOTH reader-audio and extension highlight endpoints
    reader_patch = unified_client.patch(
        f"/reader-audio/library/items/{item_id}/annotations/{body['id']}",
        json={"presentation_style": "highlight", "note_body": "Reader updated style"},
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert reader_patch.status_code == 200
    assert reader_patch.json()["presentation_style"] == "highlight"
    assert reader_patch.json()["note_body"] == "Reader updated style"

    ext_style_patch = unified_client.patch(
        f"/extended/extensions/highlights/{hl1_data['id']}",
        json={"presentation_style": "underline"},
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert ext_style_patch.status_code == 200
    assert ext_style_patch.json()["highlight"]["presentation_style"] == "underline"

    # 10. Finding #5: POST /extended/extensions/highlights allows url=None when library_item_id is given,
    #     honors presentation_style on create, and fails closed (400) when BOTH url & library_item_id omitted
    missing_target = unified_client.post(
        "/extended/extensions/highlights",
        json={"quoted_text": "No url and no item id"},
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "ext-hl-missing-tgt"},
    )
    assert missing_target.status_code == 400
    assert missing_target.json()["error_code"] == "missing_target"

    by_item_only = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "library_item_id": item_id,
            "quoted_text": "Deterministic locators",
            "presentation_style": "underline",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "ext-hl-by-item-01"},
    )
    assert by_item_only.status_code == 201
    by_item_body = by_item_only.json()["highlight"]
    assert by_item_body["presentation_style"] == "underline"
    assert by_item_body["web_selector"]["page_url"] == article_url

    # 11. Finding #5: GET /extended/extensions/highlights returns 400 when BOTH url & library_item_id omitted
    missing_filter = unified_client.get(
        "/extended/extensions/highlights",
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert missing_filter.status_code == 400
    assert missing_filter.json()["error_code"] == "missing_filter"

    # 12. Finding #2: PATCH /extended/extensions/items/{item_id} replaces tags (including []) & clears note to ""
    read_only_ext = _issue_full_oauth_token(
        unified_client, "clerk-alice", scopes=["highlights:read"]
    )["access_token"]
    assert (
        unified_client.patch(
            f"/extended/extensions/items/{item_id}",
            json={"tags": []},
            headers={"Authorization": f"Bearer {read_only_ext}"},
        ).status_code
        == 403
    )
    assert (
        unified_client.patch(
            f"/extended/extensions/items/{item_id}",
            json={"tags": []},
            headers={"Authorization": f"Bearer {bob_ext}"},
        ).status_code
        == 404
    )

    seed_meta = unified_client.patch(
        f"/extended/extensions/items/{item_id}",
        json={"tags": ["systems", "distributed"], "note": "Keep for architecture review", "state": "archive"},
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert seed_meta.status_code == 200
    assert seed_meta["Cache-Control"] == "private, no-store"
    seed_json = seed_meta.json()
    assert seed_json["library_item_id"] == item_id
    assert seed_json["state"] == "archive"
    assert sorted(seed_json["tags"]) == ["distributed", "systems"]
    assert seed_json["note"] == "Keep for architecture review"
    assert seed_json["updated_at"]

    # Remove one tag -> only remaining tag persists
    drop_one = unified_client.patch(
        f"/extended/extensions/items/{item_id}",
        json={"tags": ["systems"]},
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert drop_one.status_code == 200
    assert drop_one.json()["tags"] == ["systems"]
    assert drop_one.json()["note"] == "Keep for architecture review"

    # Clear all tags to [] AND clear note to "" AND restore state="queue"
    cleared = unified_client.patch(
        f"/extended/extensions/items/{item_id}",
        json={"tags": [], "note": "", "state": "queue"},
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert cleared.status_code == 200
    assert cleared.json()["tags"] == []
    assert cleared.json()["note"] == ""
    assert cleared.json()["state"] == "queue"

    # Lookup reflects the cleared metadata cleanly
    after_clear_lookup = unified_client.get(
        f"/extended/extensions/lookup?url={article_url}",
        headers={"Authorization": f"Bearer {alice_ext}"},
    )
    assert after_clear_lookup.status_code == 200
    assert after_clear_lookup.json()["tags"] == []
    assert after_clear_lookup.json()["note"] == ""
    assert after_clear_lookup.json()["state"] == "queue"
    assert SyncChangeLog.objects.filter(
        user=alice,
        entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
        entity_id=item_id,
    ).count() >= 4


@pytest.mark.django_db
def test_oauth_redirect_uri_strict_environment_isolation_and_browser_neutral_label(
    unified_client, settings, monkeypatch
):
    """Staging and Production OAuth callback origins are strictly isolated with zero wildcards."""
    staging_cb = "https://readerpod-web-staging.orvilo-preview.workers.dev/oauth/callback"
    prod_app_cb = "https://app.getreaderpod.app/oauth/callback"
    prod_root_cb = "https://getreaderpod.app/oauth/callback"
    evil_workers_cb = "https://evil.orvilo-preview.workers.dev/oauth/callback"
    local_cb = "http://localhost:5173/oauth/callback"

    # 1. Staging (DEBUG=False): exact staging callback allowed; prod, wildcards, ports, query/frag, localhost rejected
    settings.READERPOD_ENVIRONMENT = "staging"
    settings.READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS = ""
    settings.DEBUG = False
    monkeypatch.delenv("READERPOD_ENVIRONMENT", raising=False)
    monkeypatch.delenv("READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS", raising=False)

    assert is_allowed_oauth_redirect_uri(staging_cb) is True
    assert is_allowed_oauth_redirect_uri(prod_app_cb) is False
    assert is_allowed_oauth_redirect_uri(prod_root_cb) is False
    assert is_allowed_oauth_redirect_uri(evil_workers_cb) is False
    assert is_allowed_oauth_redirect_uri(local_cb) is False
    assert is_allowed_oauth_redirect_uri(f"{staging_cb}?next=https://evil.example") is False
    assert is_allowed_oauth_redirect_uri(f"{staging_cb}#frag") is False
    assert is_allowed_oauth_redirect_uri("https://readerpod-web-staging.orvilo-preview.workers.dev:8443/oauth/callback") is False
    assert is_allowed_oauth_redirect_uri("https://*.orvilo-preview.workers.dev/oauth/callback") is False

    # Optional explicit non-wildcard HTTPS extra origin works in staging, while wildcards and prod origins stay blocked
    settings.READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS = (
        "https://preview-branch.example.org,https://*.orvilo-preview.workers.dev,https://app.getreaderpod.app"
    )
    assert is_allowed_oauth_redirect_uri("https://preview-branch.example.org/oauth/callback") is True
    assert is_allowed_oauth_redirect_uri("https://preview-branch.example.org:8443/oauth/callback") is False
    assert is_allowed_oauth_redirect_uri(evil_workers_cb) is False
    assert is_allowed_oauth_redirect_uri(prod_app_cb) is False

    # Localhost allowed in staging ONLY when DEBUG=True
    settings.DEBUG = True
    assert is_allowed_oauth_redirect_uri(local_cb) is True
    assert is_allowed_oauth_redirect_uri(prod_app_cb) is False

    # Live HTTP /authorize in staging accepts staging callback & mints browser-neutral default label
    settings.DEBUG = False
    settings.READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS = ""
    verifier, challenge = _pkce_pair()
    staging_ok = unified_client.post(
        "/extended/extensions/oauth/authorize",
        json={
            "client_id": "readerpod-chromium",
            "redirect_uri": staging_cb,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "scopes": ["import:write", "highlights:read", "highlights:write"],
        },
        headers={"Authorization": "Bearer clerk-alice"},
    )
    assert staging_ok.status_code == 201, staging_ok.content
    exchanged = unified_client.post(
        "/extended/extensions/oauth/token",
        json={
            "grant_type": "authorization_code",
            "client_id": "readerpod-chromium",
            "code": staging_ok.json()["code"],
            "code_verifier": verifier,
            "redirect_uri": staging_cb,
        },
    )
    assert exchanged.status_code == 200
    assert exchanged.json()["token_info"]["label"] == DEFAULT_EXTENSION_LABEL
    assert "Chrome" not in exchanged.json()["token_info"]["label"]

    for rejected_uri in (prod_app_cb, prod_root_cb, evil_workers_cb):
        _, c = _pkce_pair()
        resp = unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "readerpod-chromium",
                "redirect_uri": rejected_uri,
                "code_challenge": c,
                "code_challenge_method": "S256",
            },
            headers={"Authorization": "Bearer clerk-alice"},
        )
        assert resp.status_code == 400, f"Staging must reject {rejected_uri}"
        assert resp.json()["error_code"] == "invalid_redirect_uri"

    # 2. Production: accepts exact prod origins; strictly rejects staging, *.workers.dev, and localhost
    settings.READERPOD_ENVIRONMENT = "production"
    settings.DEBUG = False
    assert is_allowed_oauth_redirect_uri(prod_app_cb) is True
    assert is_allowed_oauth_redirect_uri(prod_root_cb) is True
    assert is_allowed_oauth_redirect_uri(staging_cb) is False
    assert is_allowed_oauth_redirect_uri(evil_workers_cb) is False
    assert is_allowed_oauth_redirect_uri(local_cb) is False

    # Even if DEBUG were toggled, explicit READERPOD_ENVIRONMENT="production" stays closed
    settings.DEBUG = True
    assert is_allowed_oauth_redirect_uri(staging_cb) is False
    assert is_allowed_oauth_redirect_uri(local_cb) is False

    # Unset READERPOD_ENVIRONMENT with DEBUG=False defaults to strict production mode
    settings.READERPOD_ENVIRONMENT = ""
    settings.DEBUG = False
    assert is_allowed_oauth_redirect_uri(prod_app_cb) is True
    assert is_allowed_oauth_redirect_uri(staging_cb) is False
    assert is_allowed_oauth_redirect_uri(evil_workers_cb) is False
    assert is_allowed_oauth_redirect_uri(local_cb) is False

    for rejected_uri in (staging_cb, evil_workers_cb):
        _, c = _pkce_pair()
        resp = unified_client.post(
            "/extended/extensions/oauth/authorize",
            json={
                "client_id": "readerpod-chromium",
                "redirect_uri": rejected_uri,
                "code_challenge": c,
                "code_challenge_method": "S256",
            },
            headers={"Authorization": "Bearer clerk-alice"},
        )
        assert resp.status_code == 400, f"Production must reject {rejected_uri}"
        assert resp.json()["error_code"] == "invalid_redirect_uri"

    # 3. Local dev (DEBUG=True, env unset): preserves prod + localhost while still rejecting staging workers.dev
    settings.READERPOD_ENVIRONMENT = ""
    settings.DEBUG = True
    assert is_allowed_oauth_redirect_uri(prod_app_cb) is True
    assert is_allowed_oauth_redirect_uri(local_cb) is True
    assert is_allowed_oauth_redirect_uri(staging_cb) is False
    assert is_allowed_oauth_redirect_uri(evil_workers_cb) is False


@pytest.mark.django_db
def test_authorized_dom_preextracted_replaces_failed_stored_edition_and_emits_sync_deltas(
    unified_client, ext_users, settings
):
    """Regression test for Findings #2, #3, #4:
    1) Trusted Edge pre_extracted replaces an existing failed stored private edition (content_version 1 -> 2).
    2) authorized_dom create, public->private upgrade (including re-pointed Highlight), emit SyncChangeLog deltas.
    3) POST /extensions/highlights auto-save with unreadable media-only dom_html returns HTTP 400 (never 500).
    """
    from apps.extraction.markdown_content import sha256_text
    from apps.extraction.security import canonicalize_url

    settings.WORKER_SHARED_SECRET = "edge-regression-secret"
    alice = ext_users["alice"]
    alice_ext = _issue_full_oauth_token(unified_client, "clerk-alice")["access_token"]

    # 1. Seed a failed stored private v1 edition (stored=True, access_state=FETCH_FAILED)
    target_url = "https://private-briefing.example.org/issue-42"
    canonical_url, url_hash = canonicalize_url(target_url)
    article = CanonicalArticle.objects.create(
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        url_hash=url_hash,
        canonical_url=canonical_url,
        source_domain="private-briefing.example.org",
        source_type=CanonicalArticle.SourceType.WEB,
        title="Broken Placeholder",
        access_state=CanonicalArticle.AccessState.FETCH_FAILED,
        fallback_reason="http_403",
        content_version=1,
    )
    article_content_repo.write_article_content(
        article,
        markdown_body="# Old broken stub\n",
        sidecar={"schema_version": 1, "blocks": []},
        detected_language="en",
        save_article=True,
    )
    existing_item = LibraryItem.objects.create(
        user=alice,
        article=article,
        state=LibraryItem.State.QUEUE,
        saved_via=LibraryItem.SavedVia.BROWSER_EXTENSION,
        import_status=LibraryItem.ImportStatus.FAILED,
        idempotency_key="seed-failed-priv-01",
    )

    fresh_md = "# Recovered Subscriber Issue\n\nFull member-only analysis captured from the browser.\n"
    replace_resp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": target_url,
            "capture_mode": "authorized_dom",
            "page_title": "Recovered Subscriber Issue",
            "tags": ["briefing"],
            "pre_extracted": {
                "canonical_url": canonical_url,
                "title": "Recovered Subscriber Issue",
                "authors": ["Elena Rostova"],
                "detected_language": "en",
                "word_count": 12,
                "access_state": "public_full",
                "content_format": "markdown_v1",
                "markdown_body": fresh_md,
                "content_sha256": sha256_text(fresh_md),
                "extractor_provider": "edge_defuddle",
                "blocks": [
                    {
                        "locator_id": "blk_v1_0000_00000001",
                        "block_type": "heading",
                        "plain_text": "Recovered Subscriber Issue",
                        "level": 1,
                    },
                    {
                        "locator_id": "blk_v1_0001_00000002",
                        "block_type": "paragraph",
                        "plain_text": "Full member-only analysis captured from the browser.",
                    },
                ],
            },
        },
        headers={
            "Authorization": f"Bearer {alice_ext}",
            "Idempotency-Key": "replace-failed-priv-02",
            "X-Worker-Secret": "edge-regression-secret",
        },
    )
    assert replace_resp.status_code == 200, replace_resp.content
    assert replace_resp.json()["import_status"] == "ready"
    assert replace_resp.json()["visibility_zone"] == "private"
    article.refresh_from_db()
    existing_item.refresh_from_db()
    assert article.content_version == 2
    assert article.access_state == CanonicalArticle.AccessState.AUTHORIZED_FULL
    assert article.fallback_reason is None
    assert article.title == "Recovered Subscriber Issue"
    assert article.authors == ["Elena Rostova"]
    assert existing_item.import_status == LibraryItem.ImportStatus.READY
    stored_v2 = article_content_repo.read_article_content(article, requesting_user_id=alice.id)
    assert stored_v2 is not None
    assert any(
        "Full member-only analysis captured from the browser." in str(b.get("plain_text", ""))
        for b in stored_v2["blocks"]
    )
    assert SyncChangeLog.objects.filter(
        user=alice,
        entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
        entity_id=existing_item.id,
        operation=SyncChangeLog.Operation.UPSERT,
    ).exists()

    # 2. Public url_only save + highlight -> authorized_dom upgrade emits SyncChangeLog for item AND re-pointed highlight
    upgrade_url = "https://hybrid-journal.example.org/deep-dive"
    pub_resp = unified_client.post(
        "/extended/extensions/imports",
        json={"url": upgrade_url, "capture_mode": "url_only", "page_title": "Hybrid Essay"},
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "hybrid-pub-01"},
    )
    assert pub_resp.status_code == 201
    pub_item_id = pub_resp.json()["library_item_id"]
    pub_article_id = pub_resp.json()["article_id"]

    hl_resp = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "library_item_id": pub_item_id,
            "quoted_text": "Important thesis from the public preview.",
            "color": "blue",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "hybrid-hl-01"},
    )
    assert hl_resp.status_code == 201
    hl_id = hl_resp.json()["highlight"]["id"]

    before_upgrade_seq = (
        SyncChangeLog.objects.filter(user=alice).order_by("-seq").values_list("seq", flat=True).first()
        or 0
    )
    upgrade_resp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": upgrade_url,
            "capture_mode": "authorized_dom",
            "page_title": "Hybrid Essay",
            "dom_html": "<article><h1>Hybrid Essay</h1><p>Important thesis from the public preview. Full subscriber body follows.</p></article>",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "hybrid-priv-02"},
    )
    assert upgrade_resp.status_code == 200, upgrade_resp.content
    priv_article_id = upgrade_resp.json()["article_id"]
    assert priv_article_id != pub_article_id

    post_upgrade_changes = list(
        SyncChangeLog.objects.filter(user=alice, seq__gt=before_upgrade_seq).order_by("seq")
    )
    assert any(
        c.entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM
        and str(c.entity_id) == pub_item_id
        and c.payload_json.get("article_id") == priv_article_id
        for c in post_upgrade_changes
    ), "Upgraded authorized_dom library_item must emit SyncChangeLog with new private article_id"
    assert any(
        c.entity_type == SyncChangeLog.EntityType.HIGHLIGHT
        and str(c.entity_id) == hl_id
        and c.payload_json.get("article_id") == priv_article_id
        for c in post_upgrade_changes
    ), "Re-pointed highlight must emit SyncChangeLog with new private article_id"

    # 3. POST /extensions/highlights auto-save with media-only unreadable dom_html returns 400 (never 500)
    bad_hl_resp = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "url": "https://media-only.example.org/gallery-9",
            "page_title": "Gallery",
            "quoted_text": "Caption text",
            "dom_html": "<div><img src='https://media-only.example.org/photo.jpg' alt='' /></div>",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "media-only-hl-01"},
    )
    assert bad_hl_resp.status_code == 400, bad_hl_resp.content
    assert bad_hl_resp.json()["error_code"] == "content_not_ready"
    assert bad_hl_resp["Cache-Control"] == "private, no-store"


@pytest.mark.django_db
def test_url_only_resave_recovers_unstored_failed_article_under_disabled_django_scraping(
    unified_client, ext_users, settings, monkeypatch
):
    """Finding #2 regression: under DISABLE_DJANGO_PUBLIC_WEB_SCRAPING=true, an unsaved
    public article left unstored/FAILED can be cleanly recovered when a subsequent Edge-SSOT
    url_only save supplies trusted pre_extracted, while once stored it stays immutable (#910).
    """
    from apps.extraction.markdown_content import sha256_text
    from apps.extraction.security import canonicalize_url

    settings.WORKER_SHARED_SECRET = "edge-recovery-secret"
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)

    alice = ext_users["alice"]
    alice_ext = _issue_full_oauth_token(unified_client, "clerk-alice")["access_token"]
    page_url = "https://open-essays.example.org/recovery-case"
    canonical_url, _ = canonicalize_url(page_url)

    # 1. Direct POST /highlights without prior Edge pre-extraction fails extraction (unstored)
    hl_resp = unified_client.post(
        "/extended/extensions/highlights",
        json={
            "url": page_url,
            "page_title": "Recovery Essay",
            "quoted_text": "Edge SSOT recovers unstored articles cleanly.",
        },
        headers={"Authorization": f"Bearer {alice_ext}", "Idempotency-Key": "rec-hl-01"},
    )
    assert hl_resp.status_code == 201, hl_resp.content
    item_id = hl_resp.json()["library_item_id"]
    item = LibraryItem.objects.select_related("article").get(id=item_id)
    assert item.import_status == LibraryItem.ImportStatus.FAILED
    assert item.article.access_state == CanonicalArticle.AccessState.FETCH_FAILED
    assert item.article.fallback_reason == "edge_preextraction_required"

    # 2. Subsequent Edge-SSOT url_only save with trusted pre_extracted recovers the unstored article
    recovered_md = "# Recovery Essay\n\nEdge SSOT recovers unstored articles cleanly.\n"
    before_seq = (
        SyncChangeLog.objects.filter(user=alice).order_by("-seq").values_list("seq", flat=True).first()
        or 0
    )
    recover_resp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": page_url,
            "capture_mode": "url_only",
            "page_title": "Recovery Essay",
            "pre_extracted": {
                "canonical_url": canonical_url,
                "title": "Recovery Essay",
                "authors": ["Ada Lovelace"],
                "detected_language": "en",
                "word_count": 8,
                "access_state": "public_full",
                "content_format": "markdown_v1",
                "markdown_body": recovered_md,
                "content_sha256": sha256_text(recovered_md),
                "extractor_provider": "edge_defuddle",
                "blocks": [
                    {
                        "locator_id": "blk_v1_0000_00000001",
                        "block_type": "heading",
                        "plain_text": "Recovery Essay",
                        "level": 1,
                    },
                    {
                        "locator_id": "blk_v1_0001_00000002",
                        "block_type": "paragraph",
                        "plain_text": "Edge SSOT recovers unstored articles cleanly.",
                    },
                ],
            },
        },
        headers={
            "Authorization": f"Bearer {alice_ext}",
            "Idempotency-Key": "rec-save-02",
            "X-Worker-Secret": "edge-recovery-secret",
        },
    )
    assert recover_resp.status_code == 200, recover_resp.content
    assert recover_resp.json()["deduplicated"] is True
    assert recover_resp.json()["import_status"] == "ready"
    item.refresh_from_db()
    item.article.refresh_from_db()
    assert item.import_status == LibraryItem.ImportStatus.READY
    assert item.article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
    assert item.article.fallback_reason is None
    assert SyncChangeLog.objects.filter(
        user=alice,
        seq__gt=before_seq,
        entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
        entity_id=item.id,
        operation=SyncChangeLog.Operation.UPSERT,
    ).exists()

    # 3. Third save with different pre_extracted MUST NOT overwrite stored accepted content (#910)
    overwrite_md = "# Tampered Title\n\nShould never overwrite accepted edition.\n"
    resave_resp = unified_client.post(
        "/extended/extensions/imports",
        json={
            "url": page_url,
            "capture_mode": "url_only",
            "pre_extracted": {
                "canonical_url": canonical_url,
                "title": "Tampered Title",
                "detected_language": "en",
                "word_count": 7,
                "access_state": "public_full",
                "content_format": "markdown_v1",
                "markdown_body": overwrite_md,
                "content_sha256": sha256_text(overwrite_md),
                "extractor_provider": "edge_defuddle",
                "blocks": [
                    {
                        "locator_id": "blk_v1_0000_00000099",
                        "block_type": "paragraph",
                        "plain_text": "Should never overwrite accepted edition.",
                    },
                ],
            },
        },
        headers={
            "Authorization": f"Bearer {alice_ext}",
            "Idempotency-Key": "rec-save-03",
            "X-Worker-Secret": "edge-recovery-secret",
        },
    )
    assert resave_resp.status_code == 200
    item.article.refresh_from_db()
    assert item.article.title == "Recovery Essay"
