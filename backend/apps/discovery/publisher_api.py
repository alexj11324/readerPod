"""Django Ninja API endpoints for Publisher Brand Registry V2 (`/v1/publishers/*`)."""

from __future__ import annotations

from datetime import datetime
from typing import Any

from ninja import Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.auth import existing_product_auth
from apps.discovery.author_api import worker_or_clerk_auth
from apps.discovery.models import PublisherProfile
from apps.discovery.registry import (
    is_valid_publisher_domain,
    normalize_domain,
    resolve_or_upsert_publisher,
    serialize_publisher_brand_payload,
)
from apps.library.api import ErrorResponseSchema

router = Router(tags=["publishers"])


class BrandColorSwatchSchema(Schema):
    hex: str
    name: str | None = None
    rgb: list[int] | None = None
    role: str | None = None
    is_chromatic: bool = False


class PublisherBrandProfileSchema(Schema):
    """Canonical Publisher Brand Registry V2 wire contract shared with Cloudflare Edge Worker."""

    domain: str
    site_name: str | None = None
    brand_color_hex: str | None = None
    brand_color_source: str = "none"
    brand_colors: list[BrandColorSwatchSchema] = Field(default_factory=list)
    logo_r2_key: str | None = None
    logo_dark_r2_key: str | None = None
    logo_svg_r2_key: str | None = None
    logo_dark_svg_r2_key: str | None = None
    symbol_svg_r2_key: str | None = None
    icon_r2_key: str | None = None
    logo_source: str | None = None
    brand_description: str | None = None
    brand_industry: str | None = None
    social_links: list[str] = Field(default_factory=list)
    firecrawl_attempted_at: str | None = None
    updated_at: str | None = None


class PublisherBrandUpsertSchema(Schema):
    """Edge Worker / authenticated upsert payload for Publisher Brand Registry V2."""

    domain: str
    site_name: str | None = None
    display_name: str | None = None
    is_multi_author: bool | None = None
    rsshub_namespace: str | None = None
    feed_url: str | None = None
    brand_color_hex: str | None = None
    brand_color_source: str | None = None
    brand_colors: list[BrandColorSwatchSchema] | None = None
    logo_source_url: str | None = None
    logo_r2_key: str | None = None
    logo_light_r2_key: str | None = None
    logo_dark_r2_key: str | None = None
    logo_svg_r2_key: str | None = None
    logo_light_svg_r2_key: str | None = None
    logo_dark_svg_r2_key: str | None = None
    symbol_svg_r2_key: str | None = None
    icon_r2_key: str | None = None
    logo_source: str | None = None
    logo_cache_allowed: bool | None = None
    brand_description: str | None = None
    brand_industry: str | None = None
    social_links: list[str] | None = None
    firecrawl_attempted_at: datetime | str | None = None
    verified_at: datetime | str | None = None


@router.get(
    "/brand",
    auth=existing_product_auth,
    response={
        200: PublisherBrandProfileSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
    },
    operation_id="getPublisherBrand",
)
def get_publisher_brand(
    request: Any,
    domain: str | None = Query(default=None),
):
    """Read-only lookup of a persisted Publisher Brand Registry profile by normalized domain."""
    norm_domain = normalize_domain(domain)
    if not is_valid_publisher_domain(norm_domain):
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_domain",
                message="Provide a valid publisher domain.",
            ),
        )

    publisher = PublisherProfile.objects.filter(domain=norm_domain).first()
    if publisher is None:
        return Status(
            404,
            ErrorResponseSchema(
                code="publisher_not_found",
                message=f"Publisher brand for '{norm_domain}' was not found.",
            ),
        )

    return Status(200, PublisherBrandProfileSchema(**serialize_publisher_brand_payload(publisher)))


@router.post(
    "/upsert",
    auth=worker_or_clerk_auth,
    response={200: PublisherBrandProfileSchema, 400: ErrorResponseSchema},
    operation_id="upsertPublisherBrand",
)
def upsert_publisher_brand(request: Any, payload: PublisherBrandUpsertSchema):
    """Fail-closed write/sync endpoint for Edge Worker -> PostgreSQL Publisher Brand Registry."""
    norm_domain = normalize_domain(payload.domain)
    if not is_valid_publisher_domain(norm_domain):
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_domain",
                message="Provide a valid publisher domain.",
            ),
        )

    effective_display_name = (payload.site_name or payload.display_name or "").strip()
    effective_logo_r2_key = (payload.logo_r2_key or payload.logo_light_r2_key or "").strip()
    effective_logo_svg_r2_key = (
        payload.logo_svg_r2_key or payload.logo_light_svg_r2_key or ""
    ).strip()

    publisher, _ = resolve_or_upsert_publisher(
        domain=norm_domain,
        display_name=effective_display_name,
        is_multi_author=payload.is_multi_author,
        rsshub_namespace=(payload.rsshub_namespace or "").strip(),
        logo_source_url=(payload.logo_source_url or "").strip(),
        logo_r2_key=effective_logo_r2_key,
        logo_source=(payload.logo_source or "").strip(),
        logo_cache_allowed=payload.logo_cache_allowed,
        feed_url=(payload.feed_url or "").strip(),
        verified_at=payload.verified_at,
        brand_color_hex=(payload.brand_color_hex or "").strip(),
        brand_colors=(
            [swatch.model_dump() for swatch in payload.brand_colors]
            if payload.brand_colors
            else None
        ),
        brand_color_source=(payload.brand_color_source or "").strip(),
        logo_svg_r2_key=effective_logo_svg_r2_key,
        logo_dark_r2_key=(payload.logo_dark_r2_key or "").strip(),
        logo_dark_svg_r2_key=(payload.logo_dark_svg_r2_key or "").strip(),
        symbol_svg_r2_key=(payload.symbol_svg_r2_key or "").strip(),
        icon_r2_key=(payload.icon_r2_key or "").strip(),
        brand_description=(payload.brand_description or "").strip(),
        brand_industry=(payload.brand_industry or "").strip(),
        social_links=payload.social_links,
        firecrawl_attempted_at=payload.firecrawl_attempted_at,
    )

    return Status(200, PublisherBrandProfileSchema(**serialize_publisher_brand_payload(publisher)))
