from uuid import UUID


class TenantIsolationError(PermissionError):
    """Raised when a Zone C private asset is accessed without matching owner."""


def build_r2_content_key(
    *,
    article_id: UUID | str,
    content_version: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate strict Zone A vs. Zone C Cloudflare R2 object keys."""
    if visibility_zone == "public":
        return f"public-catalog/{article_id}/v{content_version}.json"
    if visibility_zone == "private":
        if not owner_user_id:
            raise TenantIsolationError("Zone C private article requires owner_user_id")
        return f"private/{owner_user_id}/{article_id}/v{content_version}.json"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def assert_can_read_article(
    *,
    visibility_zone: str,
    owner_user_id: UUID | str | None,
    requesting_user_id: UUID | str,
) -> None:
    """Enforce Constitution Principle IV: zero cross-tenant Zone C reads."""
    if visibility_zone == "public":
        return
    if not owner_user_id or str(owner_user_id) != str(requesting_user_id):
        raise TenantIsolationError("Unauthorized access to Zone C private article")
