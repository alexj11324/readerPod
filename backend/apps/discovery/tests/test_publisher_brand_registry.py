"""Tests for Publisher Brand Registry V2: model, partial merge, serialization, admin & Ninja API."""

from __future__ import annotations

from datetime import UTC, datetime

import pytest
from django.contrib import admin
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.models import PublisherProfile
from apps.discovery.publisher_api import router as publishers_router
from apps.discovery.registry import (
    is_valid_publisher_domain,
    normalize_brand_color_hex,
    resolve_or_upsert_publisher,
    serialize_publisher_brand_payload,
)

pytestmark = pytest.mark.django_db

REQUIRED_PUBLISHER_BRAND_WIRE_KEYS = frozenset(
    {
        "domain",
        "site_name",
        "brand_color_hex",
        "brand_color_source",
        "brand_colors",
        "logo_r2_key",
        "logo_dark_r2_key",
        "logo_svg_r2_key",
        "logo_dark_svg_r2_key",
        "symbol_svg_r2_key",
        "icon_r2_key",
        "logo_source",
        "brand_description",
        "brand_industry",
        "social_links",
        "firecrawl_attempted_at",
        "updated_at",
    }
)


@pytest.fixture
def publisher_api_client(monkeypatch, db):
    alice = UserProfile.objects.create(clerk_user_id="pub_brand_alice", email="alice@example.com")
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-publisher-worker-secret")
    monkeypatch.setattr(
        ClerkBearerAuth,
        "authenticate",
        lambda self, request, token: alice if token == "tok-alice" else None,
    )

    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_publisher_brand_api")
    test_api.add_router("/publishers", publishers_router)
    class SignedProductReads(TestClient):
        def get(self, path, *args, **kwargs):
            kwargs.setdefault("headers", {"Authorization": "Bearer tok-alice"})
            return super().get(path, *args, **kwargs)

    return SignedProductReads(test_api)


def test_publisher_profile_brand_defaults_and_admin_configuration():
    pub = PublisherProfile.objects.create(
        domain="theverge.com",
        display_name="The Verge",
    )
    assert pub.brand_color_hex == ""
    assert pub.brand_colors == []
    assert pub.brand_color_source == ""
    assert pub.logo_svg_r2_key == ""
    assert pub.logo_dark_r2_key == ""
    assert pub.logo_dark_svg_r2_key == ""
    assert pub.symbol_svg_r2_key == ""
    assert pub.icon_r2_key == ""
    assert pub.brand_description == ""
    assert pub.brand_industry == ""
    assert pub.social_links == []
    assert pub.firecrawl_attempted_at is None

    pub_admin = admin.site._registry[PublisherProfile]
    for field_name in (
        "brand_color_hex",
        "brand_color_source",
        "logo_source",
        "firecrawl_attempted_at",
    ):
        assert field_name in pub_admin.list_display
    for field_name in ("brand_color_hex", "brand_color_source", "logo_source"):
        assert field_name in pub_admin.search_fields
    assert "firecrawl_attempted_at" in pub_admin.readonly_fields


def test_brand_color_hex_and_domain_validation_helpers():
    assert normalize_brand_color_hex("#3CFFD0") == "#3cffd0"
    assert normalize_brand_color_hex("  #F0A  ") == "#ff00aa"
    assert normalize_brand_color_hex("#131313") == "#131313"
    assert normalize_brand_color_hex("") == ""
    assert normalize_brand_color_hex("3cffd0") == ""
    assert normalize_brand_color_hex("facade") == ""
    assert normalize_brand_color_hex("#12345") == ""
    assert normalize_brand_color_hex("#gggggg") == ""
    assert normalize_brand_color_hex("rgb(60, 255, 208)") == ""

    assert is_valid_publisher_domain("theverge.com") is True
    assert is_valid_publisher_domain("https://www.TheVerge.com/2026/story") is True
    assert is_valid_publisher_domain("x.com") is True
    assert is_valid_publisher_domain("news.ycombinator.com") is True
    assert is_valid_publisher_domain("") is False
    assert is_valid_publisher_domain("   ") is False
    assert is_valid_publisher_domain("localhost") is False
    assert is_valid_publisher_domain("not a domain.com") is False
    assert is_valid_publisher_domain("127.0.0.1") is False
    assert is_valid_publisher_domain("http://[::1") is False
    assert is_valid_publisher_domain("-bad.com") is False


def test_resolve_or_upsert_publisher_partial_merge_preserves_verified_fields():
    # Pass 1: Layer 1 Brandfetch Logo API persists wordmark + SVG + icon without color yet
    pub, created = resolve_or_upsert_publisher(
        domain="https://www.TheVerge.com/tech",
        display_name="The Verge",
        logo_r2_key="publishers/assets/aaaa1111.png",
        logo_svg_r2_key="publishers/assets/aaaa2222.svg",
        icon_r2_key="publishers/assets/aaaa3333.png",
        logo_source="brandfetch_logo_api",
        logo_cache_allowed=True,
    )
    assert created is True
    assert pub.domain == "theverge.com"
    assert pub.display_name == "The Verge"
    assert pub.logo_r2_key == "publishers/assets/aaaa1111.png"
    assert pub.logo_svg_r2_key == "publishers/assets/aaaa2222.svg"
    assert pub.icon_r2_key == "publishers/assets/aaaa3333.png"
    assert pub.brand_color_hex == ""

    # Pass 2: Layer 2 Firecrawl adds chromatic color, palette, dark variants, description, socials
    firecrawl_ts = datetime(2026, 12, 9, 14, 0, tzinfo=UTC)
    updated, created_again = resolve_or_upsert_publisher(
        domain="theverge.com",
        brand_color_hex=" #3CFFD0 ",
        brand_color_source="firecrawl_brandfetch",
        brand_colors=[
            {
                "hex": "#3CFFD0",
                "name": "Aquamarine",
                "rgb": [60, 255, 208],
                "role": "accent",
                "is_chromatic": True,
            },
            {
                "hex": "#131313",
                "name": "Cod Gray",
                "rgb": [19, 19, 19],
                "role": "dark",
                "is_chromatic": False,
            },
            {"hex": "not-a-color", "name": "Ignored"},
        ],
        logo_dark_r2_key="publishers/assets/bbbb1111.png",
        logo_dark_svg_r2_key="publishers/assets/bbbb2222.svg",
        symbol_svg_r2_key="publishers/assets/bbbb3333.svg",
        brand_description="The Verge covers technology, science, art, and culture.",
        brand_industry="Media & Publishing",
        social_links=[
            "https://x.com/verge",
            "https://www.x.com/verge/",
            "javascript:alert(1)",
            "https://www.youtube.com/@TheVerge",
        ],
        firecrawl_attempted_at=firecrawl_ts,
    )
    assert created_again is False
    assert updated.id == pub.id
    # Existing verified fields MUST be preserved
    assert updated.display_name == "The Verge"
    assert updated.logo_r2_key == "publishers/assets/aaaa1111.png"
    assert updated.logo_svg_r2_key == "publishers/assets/aaaa2222.svg"
    assert updated.icon_r2_key == "publishers/assets/aaaa3333.png"
    assert updated.logo_source == "brandfetch_logo_api"
    assert updated.logo_cache_allowed is True
    # New Layer 2 brand fields MUST be normalized and merged
    assert updated.brand_color_hex == "#3cffd0"
    assert updated.brand_color_source == "firecrawl_brandfetch"
    assert updated.brand_colors == [
        {
            "hex": "#3cffd0",
            "name": "Aquamarine",
            "rgb": [60, 255, 208],
            "role": "accent",
            "is_chromatic": True,
        },
        {
            "hex": "#131313",
            "name": "Cod Gray",
            "rgb": [19, 19, 19],
            "role": "dark",
            "is_chromatic": False,
        },
    ]
    assert updated.logo_dark_r2_key == "publishers/assets/bbbb1111.png"
    assert updated.logo_dark_svg_r2_key == "publishers/assets/bbbb2222.svg"
    assert updated.symbol_svg_r2_key == "publishers/assets/bbbb3333.svg"
    assert updated.brand_description == "The Verge covers technology, science, art, and culture."
    assert updated.brand_industry == "Media & Publishing"
    assert updated.social_links == [
        "https://x.com/verge",
        "https://www.youtube.com/@TheVerge",
    ]
    assert updated.firecrawl_attempted_at == firecrawl_ts

    # Pass 3: Empty strings, bare-domain fallback display_name, invalid hex, and "none" source
    # MUST NOT clobber existing verified values!
    untouched, _ = resolve_or_upsert_publisher(
        domain="theverge.com",
        display_name="theverge.com",
        brand_color_hex="not-a-valid-hex",
        brand_color_source="none",
        brand_colors=[],
        logo_r2_key="",
        logo_svg_r2_key="",
        brand_description="",
        social_links=[],
    )
    untouched.refresh_from_db()
    assert untouched.display_name == "The Verge"
    assert untouched.brand_color_hex == "#3cffd0"
    assert untouched.brand_color_source == "firecrawl_brandfetch"
    assert len(untouched.brand_colors) == 2
    assert untouched.logo_r2_key == "publishers/assets/aaaa1111.png"
    assert untouched.brand_description == "The Verge covers technology, science, art, and culture."
    assert len(untouched.social_links) == 2

    payload = serialize_publisher_brand_payload(untouched)
    assert set(payload.keys()) == REQUIRED_PUBLISHER_BRAND_WIRE_KEYS
    assert payload["domain"] == "theverge.com"
    assert payload["site_name"] == "The Verge"
    assert payload["brand_color_hex"] == "#3cffd0"
    assert payload["brand_color_source"] == "firecrawl_brandfetch"
    assert payload["firecrawl_attempted_at"] == firecrawl_ts.isoformat()
    assert payload["updated_at"] is not None


def test_get_publisher_brand_endpoint_hit_miss_and_validation(publisher_api_client):
    # 400 on missing or invalid domain
    assert publisher_api_client.get("/publishers/brand").status_code == 400
    assert publisher_api_client.get("/publishers/brand?domain=").status_code == 400
    assert publisher_api_client.get("/publishers/brand?domain=not-a-domain").status_code == 400
    assert publisher_api_client.get("/publishers/brand?domain=127.0.0.1").status_code == 400

    # 404 on valid domain not yet stored in Postgres
    miss = publisher_api_client.get("/publishers/brand?domain=unknown-outlet.example")
    assert miss.status_code == 404
    assert miss.json()["code"] == "publisher_not_found"

    # Seed record and verify 200 hit (anonymous access allowed via optional_clerk_auth)
    resolve_or_upsert_publisher(
        domain="wired.com",
        display_name="WIRED",
        brand_color_hex="#000000",
        brand_color_source="first_party_html",
        logo_r2_key="publishers/assets/wired-light.png",
        logo_svg_r2_key="publishers/assets/wired-light.svg",
        icon_r2_key="publishers/assets/wired-icon.png",
        logo_source="brandfetch_logo_api",
    )

    hit = publisher_api_client.get(
        "/publishers/brand?domain=https://WWW.WIRED.COM/story/ai-chips"
    )
    assert hit.status_code == 200
    data = hit.json()
    assert set(data.keys()) == REQUIRED_PUBLISHER_BRAND_WIRE_KEYS
    assert data["domain"] == "wired.com"
    assert data["site_name"] == "WIRED"
    assert data["brand_color_hex"] == "#000000"
    assert data["brand_color_source"] == "first_party_html"
    assert data["logo_r2_key"] == "publishers/assets/wired-light.png"
    assert data["logo_svg_r2_key"] == "publishers/assets/wired-light.svg"
    assert data["icon_r2_key"] == "publishers/assets/wired-icon.png"
    assert data["logo_source"] == "brandfetch_logo_api"


def test_post_publisher_upsert_fail_closed_auth_and_idempotent_persistence(
    publisher_api_client, monkeypatch
):
    payload = {
        "domain": "https://www.theverge.com/",
        "site_name": "The Verge",
        "brand_color_hex": "#3CFFD0",
        "brand_color_source": "firecrawl_brandfetch",
        "brand_colors": [
            {
                "hex": "#3CFFD0",
                "name": "Aquamarine",
                "rgb": [60, 255, 208],
                "role": "accent",
                "is_chromatic": True,
            },
            {
                "hex": "#FFFFFF",
                "name": "White",
                "rgb": [255, 255, 255],
                "role": "light",
                "is_chromatic": False,
            },
        ],
        "logo_light_r2_key": "publishers/assets/verge-light.png",
        "logo_dark_r2_key": "publishers/assets/verge-dark.png",
        "logo_light_svg_r2_key": "publishers/assets/verge-light.svg",
        "logo_dark_svg_r2_key": "publishers/assets/verge-dark.svg",
        "symbol_svg_r2_key": "publishers/assets/verge-symbol.svg",
        "icon_r2_key": "publishers/assets/verge-icon.png",
        "logo_source": "brandfetch_logo_api",
        "brand_description": "Technology and culture publication.",
        "brand_industry": "Technology Media",
        "social_links": ["https://x.com/verge", "https://instagram.com/verge"],
        "firecrawl_attempted_at": "2026-12-09T14:30:00Z",
    }

    # 1. Fail-closed: rejects anonymous requests (401)
    anon = publisher_api_client.post("/publishers/upsert", json=payload)
    assert anon.status_code == 401

    # 2. Fail-closed: rejects wrong X-Worker-Secret (401)
    bad_secret = publisher_api_client.post(
        "/publishers/upsert",
        headers={"X-Worker-Secret": "wrong-secret"},
        json=payload,
    )
    assert bad_secret.status_code == 401

    # 3. Accepts valid X-Worker-Secret -> 200 and persists all brand fields
    first = publisher_api_client.post(
        "/publishers/upsert",
        headers={"X-Worker-Secret": "test-publisher-worker-secret"},
        json=payload,
    )
    assert first.status_code == 200
    body = first.json()
    assert set(body.keys()) == REQUIRED_PUBLISHER_BRAND_WIRE_KEYS
    assert body["domain"] == "theverge.com"
    assert body["site_name"] == "The Verge"
    assert body["brand_color_hex"] == "#3cffd0"
    assert body["brand_color_source"] == "firecrawl_brandfetch"
    assert len(body["brand_colors"]) == 2
    assert body["brand_colors"][0]["hex"] == "#3cffd0"
    assert body["logo_r2_key"] == "publishers/assets/verge-light.png"
    assert body["logo_dark_r2_key"] == "publishers/assets/verge-dark.png"
    assert body["logo_svg_r2_key"] == "publishers/assets/verge-light.svg"
    assert body["logo_dark_svg_r2_key"] == "publishers/assets/verge-dark.svg"
    assert body["symbol_svg_r2_key"] == "publishers/assets/verge-symbol.svg"
    assert body["icon_r2_key"] == "publishers/assets/verge-icon.png"
    assert body["logo_source"] == "brandfetch_logo_api"
    assert body["brand_description"] == "Technology and culture publication."
    assert body["brand_industry"] == "Technology Media"
    assert body["social_links"] == ["https://x.com/verge", "https://instagram.com/verge"]
    assert body["firecrawl_attempted_at"] == "2026-12-09T14:30:00+00:00"
    assert PublisherProfile.objects.filter(domain="theverge.com").count() == 1

    # 4. Idempotent repeat upsert with null optional fields preserves everything without duplicates
    repeat = publisher_api_client.post(
        "/publishers/upsert",
        headers={"X-Worker-Secret": "test-publisher-worker-secret"},
        json={
            "domain": "theverge.com",
            "site_name": None,
            "brand_color_hex": "#3cffd0",
            "brand_colors": payload["brand_colors"],
            "brand_description": None,
            "social_links": ["https://www.x.com/verge/"],
        },
    )
    assert repeat.status_code == 200
    repeat_body = repeat.json()
    assert PublisherProfile.objects.filter(domain="theverge.com").count() == 1
    assert repeat_body["site_name"] == "The Verge"
    assert len(repeat_body["brand_colors"]) == 2
    assert repeat_body["social_links"] == ["https://x.com/verge", "https://instagram.com/verge"]
    assert repeat_body["logo_r2_key"] == "publishers/assets/verge-light.png"

    # 5. Authenticated Clerk user can also upsert, and invalid domain returns 400
    clerk_resp = publisher_api_client.post(
        "/publishers/upsert",
        headers={"Authorization": "Bearer tok-alice"},
        json={
            "domain": "stratechery.com",
            "site_name": "Stratechery",
            "brand_color_hex": "#0f4c81",
            "brand_color_source": "first_party_html",
        },
    )
    assert clerk_resp.status_code == 200
    assert clerk_resp.json()["domain"] == "stratechery.com"
    assert clerk_resp.json()["brand_color_hex"] == "#0f4c81"

    invalid_domain_resp = publisher_api_client.post(
        "/publishers/upsert",
        headers={"X-Worker-Secret": "test-publisher-worker-secret"},
        json={"domain": "not-a-domain"},
    )
    assert invalid_domain_resp.status_code == 400
    assert invalid_domain_resp.json()["code"] == "invalid_domain"

    # 6. Fail-closed when WORKER_SHARED_SECRET is unset
    monkeypatch.delenv("WORKER_SHARED_SECRET", raising=False)
    monkeypatch.delenv("INTERNAL_WORKER_SECRET", raising=False)
    unset_resp = publisher_api_client.post(
        "/publishers/upsert",
        headers={"X-Worker-Secret": "test-publisher-worker-secret"},
        json={"domain": "aeon.co", "site_name": "Aeon"},
    )
    assert unset_resp.status_code == 401


def test_openapi_schema_exposes_publisher_brand_routes():
    from readerpod.api import api

    schema = api.get_openapi_schema()
    paths = schema.get("paths") or {}
    assert "/v1/publishers/brand" in paths
    assert "/v1/publishers/upsert" in paths

    components = (schema.get("components") or {}).get("schemas") or {}
    brand_props = (components.get("PublisherBrandProfileSchema") or {}).get("properties") or {}
    assert REQUIRED_PUBLISHER_BRAND_WIRE_KEYS.issubset(set(brand_props.keys()))
