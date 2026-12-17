"""Hot-updatable, durably auditable Discover operating policy (Issue #301 / ADR-0301).

Scope:
- Publisher display tiers (`top_publishers`, `ordinary_publishers`)
- Recommendation concentration limits (`top_publisher_ceiling_pct`,
  `normal_publisher_ceiling_pct`, `independent_daily_cap`)
- Source operating overrides (`is_active` enable/pause, `feed_url` endpoint override)
  synchronized atomically with `DiscoverySource`

Out of scope by design:
- The owner-approved paywall domain list (`discover_owner_paywall.json`) and its
  separate owner-approval workflow remain untouched. Paywall exclusion stays an
  independent `#341` overlay and cannot be altered or bypassed via this policy.

Zero-migration PostgreSQL authority:
- Persists authoritative head, immutable revision snapshots, and append-only audit
  events (for both accepted and rejected actions) inside the existing
  `DiscoverRecommendationSnapshot` table under `user=None` and
  `policy_version="discover_operating_policy_v1"`, avoiding schema migrations that
  would block automatic backend deployment while keeping PostgreSQL ACID semantics.
- Projects the committed head snapshot to R2 (`discover/policy/v1/operating-policy.json`)
  on transaction commit for low-latency Edge Worker reads (verified by SHA-256 digest).
"""

from __future__ import annotations

import hashlib
import json
import logging
import re
from collections.abc import Callable, Iterable, Mapping, Sequence
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from datetime import UTC, datetime
from functools import wraps
from typing import Any
from urllib.parse import urlsplit, urlunsplit
from uuid import UUID, uuid4

from django.db import DatabaseError, IntegrityError, transaction
from django.utils import timezone

from apps.discovery.metadata_policy import discover_owner_paywall_held
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    DiscoverRecommendationSnapshot,
    DiscoverySource,
)
from apps.discovery.public_metadata import directory_feed_key, feed_identity_key
from apps.discovery.registry import normalize_domain
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import UnsafeURLError, assert_safe_public_url
from apps.library.storage import content_store

logger = logging.getLogger(__name__)

OPERATING_POLICY_SCHEMA_VERSION = 1
OPERATING_POLICY_VERSION_TAG = "discover_operating_policy_v1"
OPERATING_POLICY_R2_KEY = "discover/policy/v1/operating-policy.json"
OPERATING_POLICY_PROPAGATION_TTL_SECONDS = 60
OPERATING_POLICY_MAX_BYTES = 65_536

OPERATING_POLICY_CURRENT_KEY = "operating_policy:discover:current"
OPERATING_POLICY_REVISION_PREFIX = "operating_policy:discover:rev:"
OPERATING_POLICY_AUDIT_PREFIX = "operating_policy:discover:audit:"

RANKING_ENGINE_CURRENT = "operating_policy_authority"
RANKING_ENGINE_REVISION = "operating_policy_revision"
RANKING_ENGINE_AUDIT = "operating_policy_audit"

DEFAULT_TOP_PUBLISHERS: tuple[str, ...] = ("reuters.com",)
DEFAULT_ORDINARY_PUBLISHERS: tuple[str, ...] = ()
DEFAULT_TOP_PUBLISHER_CEILING_PCT = 10
DEFAULT_NORMAL_PUBLISHER_CEILING_PCT = 5
DEFAULT_INDEPENDENT_DAILY_CAP = 2
MAX_INDEPENDENT_DAILY_CAP = 20
MAX_TOP_PUBLISHERS = 100
MAX_ORDINARY_PUBLISHERS = 500
MAX_SOURCE_OVERRIDES = 250

_NON_EXPIRING_AT = datetime(9999, 12, 31, 0, 0, 0, tzinfo=UTC)

_DOMAIN_RE = re.compile(
    r"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$"
)
_ACTOR_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9:._/@-]{1,95}$")
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_SECRET_SNIPPET_RE = re.compile(
    r"(?:sk_live_|sk_test_|pk_live_|AIza[0-9A-Za-z_-]{20,}|AKIA[A-Z0-9]{16}|"
    r"-----BEGIN\s+[A-Z ]*PRIVATE KEY-----|Bearer\s+[A-Za-z0-9._~+/=-]{12,})",
    re.IGNORECASE,
)
_SENSITIVE_AUDIT_KEYS = frozenset(
    {
        "authorization",
        "cookie",
        "password",
        "secret",
        "token",
        "api_key",
        "apikey",
        "x-worker-secret",
        "worker_secret",
        "markdown_body",
        "content_json",
        "article_text",
        "raw_html",
        "body",
    }
)
_FORBIDDEN_PAYWALL_KEYS = frozenset(
    {
        "paywall",
        "paywall_domains",
        "owner_paywall",
        "owner_paywall_domains",
        "discover_owner_paywall",
        "paywall_allowlist",
        "known_paywalled_domains",
        "domains",
    }
)
_CANONICAL_PUBLISHER_ALIASES: dict[str, str] = {
    "bbc.co.uk": "bbc.com",
    "news.bbc.co.uk": "bbc.com",
    "edition.cnn.com": "cnn.com",
    "amp.cnn.com": "cnn.com",
    "uk.reuters.com": "reuters.com",
    "ca.reuters.com": "reuters.com",
}


class OperatingPolicyUnavailable(RuntimeError):
    """Stored runtime policy is corrupted, tampered, or unreadable (fail closed)."""


class OperatingPolicyValidationError(ValueError):
    """Proposed operating policy or source mutation failed validation."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


class OperatingPolicyConflictError(ValueError):
    """Optimistic revision or idempotency conflict blocked the mutation."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


@dataclass(frozen=True, slots=True)
class PublisherTiersSpec:
    top_publishers: tuple[str, ...]
    ordinary_publishers: tuple[str, ...]

    def to_dict(self) -> dict[str, list[str]]:
        return {
            "top_publishers": list(self.top_publishers),
            "ordinary_publishers": list(self.ordinary_publishers),
        }


@dataclass(frozen=True, slots=True)
class ConcentrationLimitsSpec:
    top_publisher_ceiling_pct: int
    normal_publisher_ceiling_pct: int
    independent_daily_cap: int

    def to_dict(self) -> dict[str, int]:
        return {
            "top_publisher_ceiling_pct": self.top_publisher_ceiling_pct,
            "normal_publisher_ceiling_pct": self.normal_publisher_ceiling_pct,
            "independent_daily_cap": self.independent_daily_cap,
        }


@dataclass(frozen=True, slots=True)
class SourceOverrideSpec:
    target_feed_url: str
    is_active: bool | None
    feed_url_override: str | None
    source_id: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "source_id": self.source_id,
            "target_feed_url": self.target_feed_url,
            "is_active": self.is_active,
            "feed_url_override": self.feed_url_override,
        }


@dataclass(frozen=True, slots=True)
class DiscoverOperatingPolicy:
    schema_version: int
    revision: int
    digest: str
    updated_at: str | None
    updated_by: str
    reason: str
    publisher_tiers: PublisherTiersSpec
    concentration_limits: ConcentrationLimitsSpec
    source_overrides: tuple[SourceOverrideSpec, ...]

    def body_dict(self) -> dict[str, Any]:
        return {
            "schema_version": self.schema_version,
            "publisher_tiers": self.publisher_tiers.to_dict(),
            "concentration_limits": self.concentration_limits.to_dict(),
            "source_overrides": [item.to_dict() for item in self.source_overrides],
        }

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema_version": self.schema_version,
            "revision": self.revision,
            "digest": self.digest,
            "updated_at": self.updated_at,
            "updated_by": self.updated_by,
            "reason": self.reason,
            "publisher_tiers": self.publisher_tiers.to_dict(),
            "concentration_limits": self.concentration_limits.to_dict(),
            "source_overrides": [item.to_dict() for item in self.source_overrides],
        }


def canonical_policy_json(payload: Mapping[str, Any]) -> str:
    return json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def compute_policy_digest(body: Mapping[str, Any]) -> str:
    return hashlib.sha256(canonical_policy_json(body).encode("utf-8")).hexdigest()


def _canonical_publisher_host(host: str) -> str:
    cleaned = host.lower().removeprefix("www.").removesuffix(".")
    if cleaned in _CANONICAL_PUBLISHER_ALIASES:
        return _CANONICAL_PUBLISHER_ALIASES[cleaned]
    if cleaned.endswith(".reuters.com"):
        return "reuters.com"
    return cleaned


def _validate_bare_domain(raw: Any, field_name: str) -> str:
    if not isinstance(raw, str):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", f"{field_name} entries must be domain strings."
        )
    if raw != raw.strip() or not raw or len(raw) > 253 or raw != raw.lower():
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"{field_name} entries must be lowercase bare domains without whitespace.",
        )
    if "://" in raw or "/" in raw or ":" in raw or raw.startswith("www."):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"{field_name} entries must be canonical bare domains (no scheme, path, port, or www prefix).",
        )
    if not _DOMAIN_RE.fullmatch(raw):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", f"Invalid publisher domain in {field_name}."
        )
    canonical = _canonical_publisher_host(raw)
    if canonical != raw:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"Use canonical publisher domain '{canonical}' instead of alias '{raw}' in {field_name}.",
        )
    return canonical


def _validate_domain_list(raw: Any, field_name: str, max_items: int) -> tuple[str, ...]:
    if not isinstance(raw, list):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", f"{field_name} must be a list of bare domains."
        )
    if len(raw) > max_items:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", f"{field_name} exceeds maximum of {max_items} domains."
        )
    normalized: list[str] = []
    seen: set[str] = set()
    for entry in raw:
        domain = _validate_bare_domain(entry, field_name)
        if domain in seen:
            raise OperatingPolicyValidationError(
                "invalid_policy_schema", f"Duplicate domain '{domain}' in {field_name}."
            )
        seen.add(domain)
        normalized.append(domain)
    return tuple(sorted(normalized))


def _validate_strict_int(raw: Any, field_name: str, low: int, high: int) -> int:
    if type(raw) is not int or not (low <= raw <= high):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"{field_name} must be an integer between {low} and {high}.",
        )
    return raw


def _validate_public_feed_url(raw: Any, field_name: str, *, enforce_content_policy: bool = True) -> str:
    if not isinstance(raw, str):
        raise OperatingPolicyValidationError("unsafe_feed_url", f"{field_name} must be a string URL.")
    candidate = raw.strip()
    if (
        not candidate
        or candidate != raw
        or len(candidate) > 2048
        or any(ord(ch) < 32 or ch.isspace() for ch in candidate)
        or "#" in candidate
        or "\\" in candidate
    ):
        raise OperatingPolicyValidationError("unsafe_feed_url", f"{field_name} is not a valid feed URL.")
    try:
        parts = urlsplit(candidate)
    except ValueError:
        raise OperatingPolicyValidationError("unsafe_feed_url", f"{field_name} cannot be parsed.") from None
    if parts.scheme != "https" or not parts.hostname:
        raise OperatingPolicyValidationError(
            "unsafe_feed_url", f"{field_name} must use https:// with a valid public hostname."
        )
    if parts.username is not None or parts.password is not None:
        raise OperatingPolicyValidationError(
            "unsafe_feed_url", f"{field_name} must not contain embedded credentials."
        )
    host = parts.hostname.lower().removesuffix(".")
    if not _DOMAIN_RE.fullmatch(host):
        raise OperatingPolicyValidationError(
            "unsafe_feed_url", f"{field_name} must target a valid public domain name."
        )
    try:
        assert_safe_public_url(candidate, resolve_dns=False)
    except (UnsafeURLError, ValueError):
        raise OperatingPolicyValidationError(
            "unsafe_feed_url", f"{field_name} failed public SSRF safety checks."
        ) from None
    if not directory_feed_key(candidate) or not feed_identity_key(candidate):
        raise OperatingPolicyValidationError("unsafe_feed_url", f"{field_name} has no valid feed identity.")
    if enforce_content_policy:
        if discover_owner_paywall_held(candidate) or discover_owner_paywall_held(host):
            raise OperatingPolicyValidationError(
                "paywall_domain_held",
                f"{field_name} targets an owner-paywall-held domain; paywall policy is managed separately.",
            )
        if evaluate_extraction_policy(candidate).is_blocklisted:
            raise OperatingPolicyValidationError(
                "blocklisted_domain",
                f"{field_name} targets an extraction-blocklisted domain.",
            )
    return candidate


def sanitize_url_for_audit(raw_url: str) -> str:
    """Strip credentials, query parameters, and fragments before writing to audit records."""
    try:
        parts = urlsplit(raw_url.strip())
    except ValueError:
        return "<invalid-url>"
    if parts.scheme not in {"http", "https"} or not parts.hostname:
        return "<invalid-url>"
    host = parts.hostname.lower()
    port = f":{parts.port}" if parts.port and parts.port not in {80, 443} else ""
    path = parts.path or "/"
    return urlunsplit((parts.scheme.lower(), f"{host}{port}", path[:240], "", ""))


def sanitize_audit_value(value: Any, *, depth: int = 0) -> Any:
    """Recursively strip secrets, credentials, and oversized text from audit snapshots."""
    if depth > 6:
        return "<truncated>"
    if value is None or isinstance(value, (bool, int, float)):
        return value
    if isinstance(value, UUID):
        return str(value)
    if isinstance(value, str):
        if _SECRET_SNIPPET_RE.search(value):
            return "<redacted>"
        if "://" in value and ("@" in value or "?" in value or "#" in value):
            return sanitize_url_for_audit(value)
        if len(value) > 300:
            return value[:297] + "..."
        return value
    if isinstance(value, (list, tuple)):
        return [sanitize_audit_value(item, depth=depth + 1) for item in value[:100]]
    if isinstance(value, Mapping):
        cleaned: dict[str, Any] = {}
        for key, item in value.items():
            key_str = str(key)
            if key_str.lower() in _SENSITIVE_AUDIT_KEYS:
                cleaned[key_str] = "<redacted>"
            else:
                cleaned[key_str] = sanitize_audit_value(item, depth=depth + 1)
        return cleaned
    return str(value)[:200]


def validate_actor(actor: Any) -> str:
    if not isinstance(actor, str):
        raise OperatingPolicyValidationError("invalid_actor", "Actor identifier is required.")
    cleaned = actor.strip()
    if not _ACTOR_RE.fullmatch(cleaned) or _SECRET_SNIPPET_RE.search(cleaned):
        raise OperatingPolicyValidationError(
            "invalid_actor",
            "Actor must be a 2-96 char non-secret operator or system identifier.",
        )
    return cleaned


def validate_reason(reason: Any) -> str:
    if not isinstance(reason, str):
        raise OperatingPolicyValidationError("invalid_reason", "A non-empty audit reason is required.")
    cleaned = reason.strip()
    if len(cleaned) < 3 or len(cleaned) > 280:
        raise OperatingPolicyValidationError(
            "invalid_reason", "Audit reason must be between 3 and 280 characters."
        )
    if any(ord(ch) < 32 for ch in cleaned):
        raise OperatingPolicyValidationError(
            "invalid_reason", "Audit reason must not contain control characters."
        )
    if _SECRET_SNIPPET_RE.search(cleaned):
        raise OperatingPolicyValidationError(
            "secret_redaction_violation",
            "Audit reason must not contain secrets, tokens, or credentials.",
        )
    return cleaned


def _check_no_forbidden_keys(mapping: Mapping[str, Any], allowed: frozenset[str], scope: str) -> None:
    keys = set(mapping.keys())
    if keys & _FORBIDDEN_PAYWALL_KEYS:
        raise OperatingPolicyValidationError(
            "paywall_policy_out_of_scope",
            "Owner paywall domains and approval rules cannot be modified through operating policy.",
        )
    unknown = sorted(keys - allowed)
    if unknown:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"Unknown field(s) in {scope}: {', '.join(unknown)}.",
        )


def validate_policy_body(
    raw: Mapping[str, Any],
    *,
    enforce_override_content_policy: bool = True,
) -> tuple[PublisherTiersSpec, ConcentrationLimitsSpec, tuple[SourceOverrideSpec, ...], str]:
    if not isinstance(raw, Mapping):
        raise OperatingPolicyValidationError("invalid_policy_schema", "Policy body must be an object.")
    _check_no_forbidden_keys(
        raw,
        frozenset({"schema_version", "publisher_tiers", "concentration_limits", "source_overrides"}),
        "operating_policy",
    )
    schema_version = raw.get("schema_version", OPERATING_POLICY_SCHEMA_VERSION)
    if type(schema_version) is not int or schema_version != OPERATING_POLICY_SCHEMA_VERSION:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"Unsupported operating policy schema_version: {schema_version!r}.",
        )

    raw_tiers = raw.get("publisher_tiers")
    if not isinstance(raw_tiers, Mapping):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", "publisher_tiers must be an object."
        )
    _check_no_forbidden_keys(
        raw_tiers, frozenset({"top_publishers", "ordinary_publishers"}), "publisher_tiers"
    )
    top_publishers = _validate_domain_list(
        raw_tiers.get("top_publishers"), "publisher_tiers.top_publishers", MAX_TOP_PUBLISHERS
    )
    ordinary_publishers = _validate_domain_list(
        raw_tiers.get("ordinary_publishers"),
        "publisher_tiers.ordinary_publishers",
        MAX_ORDINARY_PUBLISHERS,
    )
    overlap = sorted(set(top_publishers) & set(ordinary_publishers))
    if overlap:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"Publishers cannot appear in both top_publishers and ordinary_publishers: {', '.join(overlap)}.",
        )
    tiers = PublisherTiersSpec(
        top_publishers=top_publishers,
        ordinary_publishers=ordinary_publishers,
    )

    raw_limits = raw.get("concentration_limits")
    if not isinstance(raw_limits, Mapping):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", "concentration_limits must be an object."
        )
    _check_no_forbidden_keys(
        raw_limits,
        frozenset(
            {
                "top_publisher_ceiling_pct",
                "normal_publisher_ceiling_pct",
                "independent_daily_cap",
            }
        ),
        "concentration_limits",
    )
    top_pct = _validate_strict_int(
        raw_limits.get("top_publisher_ceiling_pct"),
        "concentration_limits.top_publisher_ceiling_pct",
        1,
        100,
    )
    normal_pct = _validate_strict_int(
        raw_limits.get("normal_publisher_ceiling_pct"),
        "concentration_limits.normal_publisher_ceiling_pct",
        1,
        100,
    )
    if normal_pct > top_pct:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            "normal_publisher_ceiling_pct cannot exceed top_publisher_ceiling_pct.",
        )
    independent_cap = _validate_strict_int(
        raw_limits.get("independent_daily_cap"),
        "concentration_limits.independent_daily_cap",
        1,
        MAX_INDEPENDENT_DAILY_CAP,
    )
    limits = ConcentrationLimitsSpec(
        top_publisher_ceiling_pct=top_pct,
        normal_publisher_ceiling_pct=normal_pct,
        independent_daily_cap=independent_cap,
    )

    raw_overrides = raw.get("source_overrides")
    if not isinstance(raw_overrides, list):
        raise OperatingPolicyValidationError(
            "invalid_policy_schema", "source_overrides must be a list."
        )
    if len(raw_overrides) > MAX_SOURCE_OVERRIDES:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"source_overrides exceeds maximum of {MAX_SOURCE_OVERRIDES} entries.",
        )
    overrides: list[SourceOverrideSpec] = []
    seen_targets: set[str] = set()
    seen_replacements: set[str] = set()
    for index, entry in enumerate(raw_overrides):
        if not isinstance(entry, Mapping):
            raise OperatingPolicyValidationError(
                "invalid_policy_schema", f"source_overrides[{index}] must be an object."
            )
        _check_no_forbidden_keys(
            entry,
            frozenset({"source_id", "target_feed_url", "is_active", "feed_url_override"}),
            f"source_overrides[{index}]",
        )
        raw_source_id = entry.get("source_id")
        source_id: str | None = None
        if raw_source_id is not None:
            if not isinstance(raw_source_id, str):
                raise OperatingPolicyValidationError(
                    "invalid_policy_schema", f"source_overrides[{index}].source_id must be a UUID string."
                )
            try:
                source_id = str(UUID(raw_source_id))
            except ValueError:
                raise OperatingPolicyValidationError(
                    "invalid_policy_schema", f"source_overrides[{index}].source_id is not a valid UUID."
                ) from None
        target_feed_url = _validate_public_feed_url(
            entry.get("target_feed_url"),
            f"source_overrides[{index}].target_feed_url",
            enforce_content_policy=False,
        )
        is_active = entry.get("is_active")
        if is_active is not None and type(is_active) is not bool:
            raise OperatingPolicyValidationError(
                "invalid_policy_schema", f"source_overrides[{index}].is_active must be boolean or null."
            )
        raw_override_url = entry.get("feed_url_override")
        feed_url_override: str | None = None
        if raw_override_url is not None:
            feed_url_override = _validate_public_feed_url(
                raw_override_url,
                f"source_overrides[{index}].feed_url_override",
                enforce_content_policy=enforce_override_content_policy,
            )
        if is_active is None and feed_url_override is None:
            raise OperatingPolicyValidationError(
                "invalid_policy_schema",
                f"source_overrides[{index}] must specify is_active and/or feed_url_override.",
            )
        target_key = directory_feed_key(target_feed_url)
        if target_key in seen_targets:
            raise OperatingPolicyValidationError(
                "invalid_policy_schema",
                f"Duplicate target_feed_url in source_overrides: {sanitize_url_for_audit(target_feed_url)}.",
            )
        seen_targets.add(target_key)
        if feed_url_override is not None:
            override_key = directory_feed_key(feed_url_override)
            if override_key == target_key and is_active is None:
                raise OperatingPolicyValidationError(
                    "invalid_policy_schema",
                    f"source_overrides[{index}].feed_url_override matches target_feed_url with no change.",
                )
            if override_key in seen_replacements:
                raise OperatingPolicyValidationError(
                    "feed_url_conflict",
                    f"Duplicate feed_url_override in source_overrides: {sanitize_url_for_audit(feed_url_override)}.",
                )
            seen_replacements.add(override_key)
        overrides.append(
            SourceOverrideSpec(
                source_id=source_id,
                target_feed_url=target_feed_url,
                is_active=is_active,
                feed_url_override=feed_url_override,
            )
        )

    overrides_sorted = tuple(sorted(overrides, key=lambda item: item.target_feed_url))
    body = {
        "schema_version": OPERATING_POLICY_SCHEMA_VERSION,
        "publisher_tiers": tiers.to_dict(),
        "concentration_limits": limits.to_dict(),
        "source_overrides": [item.to_dict() for item in overrides_sorted],
    }
    encoded_len = len(canonical_policy_json(body).encode("utf-8"))
    if encoded_len > OPERATING_POLICY_MAX_BYTES:
        raise OperatingPolicyValidationError(
            "invalid_policy_schema",
            f"Operating policy payload exceeds {OPERATING_POLICY_MAX_BYTES} byte limit.",
        )
    return tiers, limits, overrides_sorted, compute_policy_digest(body)


def default_operating_policy() -> DiscoverOperatingPolicy:
    tiers = PublisherTiersSpec(
        top_publishers=DEFAULT_TOP_PUBLISHERS,
        ordinary_publishers=DEFAULT_ORDINARY_PUBLISHERS,
    )
    limits = ConcentrationLimitsSpec(
        top_publisher_ceiling_pct=DEFAULT_TOP_PUBLISHER_CEILING_PCT,
        normal_publisher_ceiling_pct=DEFAULT_NORMAL_PUBLISHER_CEILING_PCT,
        independent_daily_cap=DEFAULT_INDEPENDENT_DAILY_CAP,
    )
    body = {
        "schema_version": OPERATING_POLICY_SCHEMA_VERSION,
        "publisher_tiers": tiers.to_dict(),
        "concentration_limits": limits.to_dict(),
        "source_overrides": [],
    }
    return DiscoverOperatingPolicy(
        schema_version=OPERATING_POLICY_SCHEMA_VERSION,
        revision=0,
        digest=compute_policy_digest(body),
        updated_at=None,
        updated_by="compiled_default",
        reason="Compiled default Discover operating policy",
        publisher_tiers=tiers,
        concentration_limits=limits,
        source_overrides=(),
    )


def _parse_stored_policy_row(row: DiscoverRecommendationSnapshot) -> DiscoverOperatingPolicy:
    payload = row.payload_json
    if not isinstance(payload, dict):
        raise OperatingPolicyUnavailable("Stored operating policy payload is not a JSON object.")
    revision = payload.get("revision")
    digest = payload.get("digest")
    updated_at = payload.get("updated_at")
    updated_by = payload.get("updated_by")
    reason = payload.get("reason")
    if (
        type(revision) is not int
        or revision < 1
        or not isinstance(digest, str)
        or not _HEX64_RE.fullmatch(digest)
        or not isinstance(updated_at, str)
        or not updated_at
        or not isinstance(updated_by, str)
        or not updated_by
        or not isinstance(reason, str)
        or not reason
    ):
        raise OperatingPolicyUnavailable("Stored operating policy metadata is malformed.")
    try:
        tiers, limits, overrides, computed_digest = validate_policy_body(
            {
                "schema_version": payload.get("schema_version"),
                "publisher_tiers": payload.get("publisher_tiers"),
                "concentration_limits": payload.get("concentration_limits"),
                "source_overrides": payload.get("source_overrides"),
            },
            enforce_override_content_policy=False,
        )
    except OperatingPolicyValidationError as exc:
        raise OperatingPolicyUnavailable(f"Stored operating policy failed validation: {exc.code}") from None
    if computed_digest != digest or row.catalog_version != digest or row.interest_version != f"rev:{revision}":
        raise OperatingPolicyUnavailable("Stored operating policy digest or revision integrity check failed.")
    return DiscoverOperatingPolicy(
        schema_version=OPERATING_POLICY_SCHEMA_VERSION,
        revision=revision,
        digest=digest,
        updated_at=updated_at,
        updated_by=updated_by,
        reason=reason,
        publisher_tiers=tiers,
        concentration_limits=limits,
        source_overrides=overrides,
    )


def _revision_scope_key(revision: int) -> str:
    return f"{OPERATING_POLICY_REVISION_PREFIX}{revision:012d}"


def _audit_scope_key(command_id: UUID) -> str:
    return f"{OPERATING_POLICY_AUDIT_PREFIX}{command_id}"


def read_operating_policy() -> DiscoverOperatingPolicy:
    """Load the single authoritative runtime operating policy from PostgreSQL.

    Returns compiled defaults (revision 0) ONLY when no runtime override row exists.
    Fails closed (`OperatingPolicyUnavailable`) if a stored runtime policy row is
    malformed, corrupted, tampered, or unreadable.
    """
    try:
        row = DiscoverRecommendationSnapshot.objects.filter(
            snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
            user__isnull=True,
            policy_version=OPERATING_POLICY_VERSION_TAG,
            ranking_engine=RANKING_ENGINE_CURRENT,
        ).first()
    except DatabaseError as exc:
        raise OperatingPolicyUnavailable("Operating policy database authority unavailable.") from exc
    if row is None:
        return default_operating_policy()
    return _parse_stored_policy_row(row)


_policy_context: ContextVar[DiscoverOperatingPolicy | None] = ContextVar(
    "discover_operating_policy", default=None
)


def current_operating_policy() -> DiscoverOperatingPolicy:
    scoped = _policy_context.get()
    if scoped is not None:
        return scoped
    return read_operating_policy()


@contextmanager
def operating_policy_scope(policy: DiscoverOperatingPolicy | None = None):
    token = _policy_context.set(policy if policy is not None else read_operating_policy())
    try:
        yield _policy_context.get()
    finally:
        _policy_context.reset(token)


def operating_policy_operation(fn: Callable[..., Any]) -> Callable[..., Any]:
    """Freeze one consistent operating-policy read across a single request or job."""

    @wraps(fn)
    def wrapped(*args: Any, **kwargs: Any) -> Any:
        with operating_policy_scope():
            return fn(*args, **kwargs)

    return wrapped


def _project_policy_to_r2(policy: DiscoverOperatingPolicy) -> None:
    """Materialize a verified read-only projection to R2 for low-latency Edge reads.

    PostgreSQL remains the sole authority; projection errors are logged without
    rolling back an already-committed PostgreSQL policy revision.
    """
    try:
        content_store.put_text(
            OPERATING_POLICY_R2_KEY,
            canonical_policy_json(policy.to_dict()),
            content_type="application/json; charset=utf-8",
        )
    except Exception:
        logger.warning(
            "discover_operating_policy_r2_projection_failed revision=%s",
            policy.revision,
            exc_info=True,
        )


def _source_snapshot(source: DiscoverySource) -> dict[str, Any]:
    return {
        "source_id": str(source.id),
        "name": source.name,
        "site_domain": source.site_domain,
        "feed_url": sanitize_url_for_audit(source.feed_url),
        "is_active": bool(source.is_active),
        "is_withdrawn": bool(source.is_withdrawn),
    }


def _policy_audit_snapshot(policy: DiscoverOperatingPolicy) -> dict[str, Any]:
    return {
        "revision": policy.revision,
        "digest": policy.digest,
        "publisher_tiers": policy.publisher_tiers.to_dict(),
        "concentration_limits": policy.concentration_limits.to_dict(),
        "source_overrides": [
            {
                "source_id": item.source_id,
                "target_feed_url": sanitize_url_for_audit(item.target_feed_url),
                "is_active": item.is_active,
                "feed_url_override": (
                    sanitize_url_for_audit(item.feed_url_override)
                    if item.feed_url_override is not None
                    else None
                ),
            }
            for item in policy.source_overrides
        ],
    }


def _build_audit_entry(
    *,
    command_id: UUID,
    occurred_at: datetime,
    actor: str,
    action: str,
    target: str,
    reason: str,
    outcome: str,
    rejection_code: str | None,
    expected_revision: int | None,
    observed_revision: int | None,
    resulting_revision: int | None,
    source_revision: int | None,
    correlation_id: str,
    before: Any,
    after: Any,
    request_fingerprint: str = "",
) -> dict[str, Any]:
    return {
        "schema_version": OPERATING_POLICY_SCHEMA_VERSION,
        "command_id": str(command_id),
        "occurred_at": occurred_at.astimezone(UTC).isoformat(),
        "actor": sanitize_audit_value(actor),
        "action": action,
        "target": sanitize_audit_value(target),
        "reason": sanitize_audit_value(reason),
        "outcome": outcome,
        "rejection_code": rejection_code,
        "expected_revision": expected_revision,
        "observed_revision": observed_revision,
        "resulting_revision": resulting_revision,
        "source_revision": source_revision,
        "correlation_id": sanitize_audit_value(correlation_id[:64]) if correlation_id else "",
        "before": sanitize_audit_value(before),
        "after": sanitize_audit_value(after),
        "request_fingerprint": request_fingerprint,
    }


def record_rejected_audit(
    *,
    command_id: UUID | None = None,
    actor: str,
    action: str,
    target: str,
    reason: str,
    rejection_code: str,
    expected_revision: int | None = None,
    observed_revision: int | None = None,
    source_revision: int | None = None,
    correlation_id: str = "",
    before: Any = None,
    requested: Any = None,
) -> dict[str, Any]:
    """Durably persist an append-only audit row for a rejected operating-policy action.

    Never modifies the live operating policy or `DiscoverySource`. Runs in its own
    atomic block so rejections survive outer transaction rollbacks.
    """
    audit_id = command_id or uuid4()
    now = timezone.now()
    entry = _build_audit_entry(
        command_id=audit_id,
        occurred_at=now,
        actor=actor or "unknown",
        action=action,
        target=target,
        reason=reason or "rejected_without_valid_reason",
        outcome="rejected",
        rejection_code=rejection_code,
        expected_revision=expected_revision,
        observed_revision=observed_revision,
        resulting_revision=None,
        source_revision=source_revision,
        correlation_id=correlation_id,
        before=before,
        after=None,
        request_fingerprint="",
    )
    if requested is not None:
        entry["requested"] = sanitize_audit_value(requested)
    scope_key = _audit_scope_key(audit_id)
    with transaction.atomic():
        existing = DiscoverRecommendationSnapshot.objects.filter(snapshot_scope_key=scope_key).first()
        if existing is not None:
            # Never overwrite an existing audit record; append a distinct rejection row if key collided.
            audit_id = uuid4()
            entry["command_id"] = str(audit_id)
            scope_key = _audit_scope_key(audit_id)
        DiscoverRecommendationSnapshot.objects.create(
            user=None,
            snapshot_scope_key=scope_key,
            policy_version=OPERATING_POLICY_VERSION_TAG,
            interest_version="rejected",
            catalog_version=rejection_code[:64],
            ranking_engine=RANKING_ENGINE_AUDIT,
            payload_json=entry,
            is_invalidated=False,
            generated_at=now,
            expires_at=_NON_EXPIRING_AT,
        )
    return entry


def record_unauthorized_policy_attempt(
    *,
    method: str,
    path: str,
    has_user_proxy: bool,
    correlation_id: str = "",
) -> dict[str, Any]:
    """Record a durable rejected audit event for an unauthorized mutation attempt without logging secrets."""
    actor = "unauthorized_user_proxy" if has_user_proxy else "unauthenticated"
    reason = (
        "Rejected user-proxied request to service-only Discover operating policy endpoint."
        if has_user_proxy
        else "Rejected missing or invalid service credential on Discover operating policy mutation."
    )
    return record_rejected_audit(
        actor=actor,
        action=f"unauthorized_{method.lower()}",
        target=path[:120],
        reason=reason,
        rejection_code="unauthorized_caller",
        correlation_id=correlation_id,
        before=None,
    )


def _safe_current_for_audit() -> tuple[int | None, dict[str, Any] | None]:
    try:
        current = read_operating_policy()
        return current.revision, _policy_audit_snapshot(current)
    except OperatingPolicyUnavailable:
        return None, None


def _eligible_polling_sources():
    return DiscoverySource.objects.exclude(
        source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED
    ).exclude(discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD)


def _find_locked_source(
    *, source_id: str | None, feed_url: str
) -> DiscoverySource | None:
    qs = _eligible_polling_sources().select_for_update()
    if source_id:
        row = qs.filter(pk=source_id).first()
        if row is not None:
            return row
    exact = qs.filter(feed_url=feed_url).first()
    if exact is not None:
        return exact
    target_key = directory_feed_key(feed_url)
    for row in qs.order_by("pk"):
        if directory_feed_key(row.feed_url) == target_key:
            return row
    return None


def _apply_source_overrides_to_db(
    overrides: Sequence[SourceOverrideSpec],
) -> tuple[tuple[SourceOverrideSpec, ...], dict[str, dict[str, Any]], dict[str, dict[str, Any]]]:
    """Synchronize operating policy source overrides with `DiscoverySource` inside a transaction.

    Returns `(resolved_overrides, before_sources_by_id, after_sources_by_id)`.
    """
    resolved: list[SourceOverrideSpec] = []
    before_sources: dict[str, dict[str, Any]] = {}
    after_sources: dict[str, dict[str, Any]] = {}

    for override in overrides:
        source = _find_locked_source(
            source_id=override.source_id, feed_url=override.target_feed_url
        )
        if override.source_id and source is None:
            raise OperatingPolicyValidationError(
                "source_not_found",
                f"DiscoverySource '{override.source_id}' was not found.",
            )
        if source is None:
            resolved.append(override)
            continue

        sid = str(source.id)
        before_sources[sid] = {
            "source_id": sid,
            "name": source.name,
            "site_domain": source.site_domain,
            "feed_url": source.feed_url,
            "is_active": bool(source.is_active),
            "is_withdrawn": bool(source.is_withdrawn),
        }
        if override.is_active is True and source.is_withdrawn:
            raise OperatingPolicyValidationError(
                "source_withdrawn",
                "Cannot reactivate a withdrawn DiscoverySource via operating policy.",
            )
        update_fields: list[str] = []
        if override.is_active is not None and source.is_active != override.is_active:
            source.is_active = override.is_active
            update_fields.append("is_active")
        if override.feed_url_override is not None and source.feed_url != override.feed_url_override:
            collision = (
                DiscoverySource.objects.exclude(pk=source.pk)
                .filter(feed_url=override.feed_url_override)
                .exists()
            )
            if collision:
                raise OperatingPolicyValidationError(
                    "feed_url_conflict",
                    "Another DiscoverySource already owns the requested feed_url.",
                )
            source.feed_url = override.feed_url_override
            new_host = normalize_domain(urlsplit(override.feed_url_override).hostname or "")
            if new_host and source.site_domain != new_host:
                source.site_domain = new_host
                update_fields.append("site_domain")
            update_fields.append("feed_url")
        if update_fields:
            update_fields.append("updated_at")
            source.save(update_fields=update_fields)
        after_sources[sid] = {
            "source_id": sid,
            "name": source.name,
            "site_domain": source.site_domain,
            "feed_url": source.feed_url,
            "is_active": bool(source.is_active),
            "is_withdrawn": bool(source.is_withdrawn),
        }
        resolved.append(
            SourceOverrideSpec(
                source_id=sid,
                target_feed_url=override.target_feed_url,
                is_active=override.is_active,
                feed_url_override=override.feed_url_override,
            )
        )
    return tuple(sorted(resolved, key=lambda item: item.target_feed_url)), before_sources, after_sources


def _capture_prior_baseline_sources(
    head_row: DiscoverRecommendationSnapshot | None,
    before_sources: Mapping[str, Mapping[str, Any]],
) -> dict[str, dict[str, Any]]:
    """Preserve each modified source's original pre-override state so rollback to rev 0 is exact."""
    existing_baseline: dict[str, dict[str, Any]] = {}
    if head_row is not None and isinstance(head_row.payload_json, dict):
        raw = head_row.payload_json.get("_baseline_sources")
        if isinstance(raw, dict):
            existing_baseline = {str(k): dict(v) for k, v in raw.items() if isinstance(v, dict)}
    for sid, snapshot in before_sources.items():
        if sid not in existing_baseline:
            existing_baseline[sid] = dict(snapshot)
    return existing_baseline


def _request_fingerprint(action: str, expected_revision: int, payload: Mapping[str, Any]) -> str:
    return hashlib.sha256(
        canonical_policy_json(
            {"action": action, "expected_revision": expected_revision, "payload": payload}
        ).encode("utf-8")
    ).hexdigest()


def _check_idempotent_replay(
    *,
    command_id: UUID,
    fingerprint: str,
) -> tuple[DiscoverOperatingPolicy, dict[str, Any]] | None:
    existing_audit = (
        DiscoverRecommendationSnapshot.objects.select_for_update()
        .filter(snapshot_scope_key=_audit_scope_key(command_id))
        .first()
    )
    if existing_audit is None:
        return None
    audit_payload = existing_audit.payload_json if isinstance(existing_audit.payload_json, dict) else {}
    if (
        audit_payload.get("outcome") == "accepted"
        and audit_payload.get("request_fingerprint") == fingerprint
        and isinstance(audit_payload.get("resulting_revision"), int)
    ):
        rev_row = DiscoverRecommendationSnapshot.objects.filter(
            snapshot_scope_key=_revision_scope_key(audit_payload["resulting_revision"]),
            user__isnull=True,
            policy_version=OPERATING_POLICY_VERSION_TAG,
            ranking_engine=RANKING_ENGINE_REVISION,
        ).first()
        if rev_row is not None:
            return _parse_stored_policy_row(rev_row), audit_payload
    raise OperatingPolicyConflictError(
        "command_id_conflict",
        "command_id was already recorded for a different operating policy request.",
    )


def apply_operating_policy_update(
    *,
    expected_revision: int,
    command_id: UUID,
    actor: str,
    reason: str,
    publisher_tiers: Mapping[str, Any] | None = None,
    concentration_limits: Mapping[str, Any] | None = None,
    source_overrides: list[Mapping[str, Any]] | None = None,
    correlation_id: str = "",
) -> tuple[DiscoverOperatingPolicy, dict[str, Any]]:
    """Validate and atomically commit a new Discover operating policy revision.

    Both accepted and rejected material attempts are durably written to the append-only
    audit log. Rejected attempts never mutate live policy or `DiscoverySource`.
    """
    observed_rev, before_snapshot = _safe_current_for_audit()
    try:
        validated_actor = validate_actor(actor)
        validated_reason = validate_reason(reason)
        if type(expected_revision) is not int or expected_revision < 0:
            raise OperatingPolicyValidationError(
                "invalid_expected_revision", "expected_revision must be a non-negative integer."
            )
        if publisher_tiers is None and concentration_limits is None and source_overrides is None:
            raise OperatingPolicyValidationError(
                "empty_policy_update",
                "At least one of publisher_tiers, concentration_limits, or source_overrides is required.",
            )
        base_policy = read_operating_policy()
        merged_body: dict[str, Any] = {
            "schema_version": OPERATING_POLICY_SCHEMA_VERSION,
            "publisher_tiers": (
                dict(publisher_tiers)
                if publisher_tiers is not None
                else base_policy.publisher_tiers.to_dict()
            ),
            "concentration_limits": (
                dict(concentration_limits)
                if concentration_limits is not None
                else base_policy.concentration_limits.to_dict()
            ),
            "source_overrides": (
                list(source_overrides)
                if source_overrides is not None
                else [item.to_dict() for item in base_policy.source_overrides]
            ),
        }
        tiers, limits, overrides, _ = validate_policy_body(merged_body)
    except OperatingPolicyValidationError as exc:
        record_rejected_audit(
            command_id=command_id,
            actor=str(actor) if isinstance(actor, str) else "unknown",
            action="update_policy",
            target="discover_operating_policy",
            reason=str(reason) if isinstance(reason, str) and not _SECRET_SNIPPET_RE.search(reason) else "invalid_reason",
            rejection_code=exc.code,
            expected_revision=expected_revision if type(expected_revision) is int else None,
            observed_revision=observed_rev,
            correlation_id=correlation_id,
            before=before_snapshot,
            requested={
                "publisher_tiers": publisher_tiers,
                "concentration_limits": concentration_limits,
                "source_overrides": source_overrides,
            },
        )
        raise

    fingerprint = _request_fingerprint(
        "update_policy",
        expected_revision,
        {
            "publisher_tiers": tiers.to_dict(),
            "concentration_limits": limits.to_dict(),
            "source_overrides": [item.to_dict() for item in overrides],
        },
    )

    try:
        with transaction.atomic():
            replayed = _check_idempotent_replay(command_id=command_id, fingerprint=fingerprint)
            if replayed is not None:
                return replayed

            head_row = (
                DiscoverRecommendationSnapshot.objects.select_for_update()
                .filter(
                    snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
                    user__isnull=True,
                    policy_version=OPERATING_POLICY_VERSION_TAG,
                    ranking_engine=RANKING_ENGINE_CURRENT,
                )
                .first()
            )
            current = _parse_stored_policy_row(head_row) if head_row is not None else default_operating_policy()
            if current.revision != expected_revision:
                raise OperatingPolicyConflictError(
                    "revision_conflict",
                    f"Expected revision {expected_revision}, but current revision is {current.revision}.",
                )

            resolved_overrides, before_sources, after_sources = _apply_source_overrides_to_db(overrides)
            baseline_sources = _capture_prior_baseline_sources(head_row, before_sources)
            prior_source_states = (
                dict(head_row.payload_json.get("_source_states") or {})
                if head_row is not None and isinstance(head_row.payload_json, dict)
                else {}
            )
            active_override_ids = {item.source_id for item in resolved_overrides if item.source_id}
            removed_override_ids = {
                item.source_id for item in current.source_overrides if item.source_id
            } - active_override_ids
            for sid in sorted(removed_override_ids):
                baseline = baseline_sources.get(sid)
                if not isinstance(baseline, dict):
                    continue
                row = _eligible_polling_sources().select_for_update().filter(pk=sid).first()
                if row is None:
                    continue
                desired_active = bool(baseline.get("is_active", row.is_active))
                desired_feed_url = str(baseline.get("feed_url") or row.feed_url)
                desired_domain = str(baseline.get("site_domain") or row.site_domain)
                if desired_active and row.is_withdrawn:
                    raise OperatingPolicyValidationError(
                        "source_withdrawn",
                        "Cannot reactivate a withdrawn DiscoverySource by clearing its override.",
                    )
                update_fields: list[str] = []
                if row.is_active != desired_active:
                    row.is_active = desired_active
                    update_fields.append("is_active")
                if row.feed_url != desired_feed_url:
                    if DiscoverySource.objects.exclude(pk=row.pk).filter(feed_url=desired_feed_url).exists():
                        raise OperatingPolicyValidationError(
                            "feed_url_conflict",
                            "Baseline feed_url collides with another DiscoverySource.",
                        )
                    row.feed_url = desired_feed_url
                    update_fields.append("feed_url")
                if desired_domain and row.site_domain != desired_domain:
                    row.site_domain = desired_domain
                    update_fields.append("site_domain")
                if update_fields:
                    update_fields.append("updated_at")
                    row.save(update_fields=update_fields)
                after_sources[sid] = {
                    "source_id": sid,
                    "name": row.name,
                    "site_domain": row.site_domain,
                    "feed_url": row.feed_url,
                    "is_active": bool(row.is_active),
                    "is_withdrawn": bool(row.is_withdrawn),
                }
            merged_source_states = {**prior_source_states, **after_sources}
            next_revision = current.revision + 1
            now = timezone.now()
            body = {
                "schema_version": OPERATING_POLICY_SCHEMA_VERSION,
                "publisher_tiers": tiers.to_dict(),
                "concentration_limits": limits.to_dict(),
                "source_overrides": [item.to_dict() for item in resolved_overrides],
            }
            digest = compute_policy_digest(body)
            new_policy = DiscoverOperatingPolicy(
                schema_version=OPERATING_POLICY_SCHEMA_VERSION,
                revision=next_revision,
                digest=digest,
                updated_at=now.astimezone(UTC).isoformat(),
                updated_by=validated_actor,
                reason=validated_reason,
                publisher_tiers=tiers,
                concentration_limits=limits,
                source_overrides=resolved_overrides,
            )
            stored_payload = {
                **new_policy.to_dict(),
                "_source_states": merged_source_states,
                "_baseline_sources": baseline_sources,
            }
            DiscoverRecommendationSnapshot.objects.create(
                user=None,
                snapshot_scope_key=_revision_scope_key(next_revision),
                policy_version=OPERATING_POLICY_VERSION_TAG,
                interest_version=f"rev:{next_revision}",
                catalog_version=digest,
                ranking_engine=RANKING_ENGINE_REVISION,
                payload_json=stored_payload,
                is_invalidated=False,
                generated_at=now,
                expires_at=_NON_EXPIRING_AT,
            )
            if head_row is None:
                DiscoverRecommendationSnapshot.objects.create(
                    user=None,
                    snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
                    policy_version=OPERATING_POLICY_VERSION_TAG,
                    interest_version=f"rev:{next_revision}",
                    catalog_version=digest,
                    ranking_engine=RANKING_ENGINE_CURRENT,
                    payload_json=stored_payload,
                    is_invalidated=False,
                    generated_at=now,
                    expires_at=_NON_EXPIRING_AT,
                )
            else:
                head_row.interest_version = f"rev:{next_revision}"
                head_row.catalog_version = digest
                head_row.payload_json = stored_payload
                head_row.generated_at = now
                head_row.save(
                    update_fields=[
                        "interest_version",
                        "catalog_version",
                        "payload_json",
                        "generated_at",
                        "updated_at",
                    ]
                )

            audit_entry = _build_audit_entry(
                command_id=command_id,
                occurred_at=now,
                actor=validated_actor,
                action="update_policy",
                target="discover_operating_policy",
                reason=validated_reason,
                outcome="accepted",
                rejection_code=None,
                expected_revision=expected_revision,
                observed_revision=current.revision,
                resulting_revision=next_revision,
                source_revision=None,
                correlation_id=correlation_id,
                before=_policy_audit_snapshot(current),
                after=_policy_audit_snapshot(new_policy),
                request_fingerprint=fingerprint,
            )
            DiscoverRecommendationSnapshot.objects.create(
                user=None,
                snapshot_scope_key=_audit_scope_key(command_id),
                policy_version=OPERATING_POLICY_VERSION_TAG,
                interest_version="accepted",
                catalog_version=digest,
                ranking_engine=RANKING_ENGINE_AUDIT,
                payload_json=audit_entry,
                is_invalidated=False,
                generated_at=now,
                expires_at=_NON_EXPIRING_AT,
            )
            transaction.on_commit(lambda: _project_policy_to_r2(new_policy))
            return new_policy, audit_entry
    except IntegrityError:
        # Handle concurrent first-write / revision race cleanly via PostgreSQL unique constraint.
        with transaction.atomic():
            replayed = _check_idempotent_replay(command_id=command_id, fingerprint=fingerprint)
            if replayed is not None:
                return replayed
        obs_rev, obs_before = _safe_current_for_audit()
        record_rejected_audit(
            command_id=command_id,
            actor=validated_actor,
            action="update_policy",
            target="discover_operating_policy",
            reason=validated_reason,
            rejection_code="revision_conflict",
            expected_revision=expected_revision,
            observed_revision=obs_rev,
            correlation_id=correlation_id,
            before=obs_before,
        )
        raise OperatingPolicyConflictError(
            "revision_conflict", "Concurrent operating policy revision write conflicted."
        ) from None
    except (OperatingPolicyValidationError, OperatingPolicyConflictError) as exc:
        obs_rev, obs_before = _safe_current_for_audit()
        record_rejected_audit(
            command_id=command_id,
            actor=validated_actor,
            action="update_policy",
            target="discover_operating_policy",
            reason=validated_reason,
            rejection_code=exc.code,
            expected_revision=expected_revision,
            observed_revision=obs_rev,
            correlation_id=correlation_id,
            before=obs_before,
        )
        raise


def apply_discover_source_update(
    *,
    expected_revision: int,
    command_id: UUID,
    actor: str,
    reason: str,
    source_id: UUID | None = None,
    target_feed_url: str | None = None,
    is_active: bool | None = None,
    feed_url: str | None = None,
    correlation_id: str = "",
) -> tuple[DiscoverOperatingPolicy, dict[str, Any], dict[str, Any]]:
    """Audited hot-update for a single `DiscoverySource`'s active state and/or feed endpoint.

    Preserves `#341` paywall overlay separation and refuses to reactivate withdrawn
    sources or redirect a source to an unsafe, paywall-held, or blocklisted endpoint.
    """
    target_label = f"discovery_source:{source_id}" if source_id else (
        f"discovery_source:{sanitize_url_for_audit(target_feed_url)}" if target_feed_url else "discovery_source:unknown"
    )
    observed_rev, before_policy_snap = _safe_current_for_audit()
    try:
        validated_actor = validate_actor(actor)
        validated_reason = validate_reason(reason)
        if type(expected_revision) is not int or expected_revision < 0:
            raise OperatingPolicyValidationError(
                "invalid_expected_revision", "expected_revision must be a non-negative integer."
            )
        if source_id is None and not target_feed_url:
            raise OperatingPolicyValidationError(
                "invalid_policy_schema", "Either source_id or target_feed_url must be provided."
            )
        if is_active is None and feed_url is None:
            raise OperatingPolicyValidationError(
                "empty_source_update", "Provide is_active and/or feed_url to update the source."
            )
        if is_active is not None and type(is_active) is not bool:
            raise OperatingPolicyValidationError(
                "invalid_policy_schema", "is_active must be a boolean."
            )
        validated_target_url = (
            _validate_public_feed_url(target_feed_url, "target_feed_url", enforce_content_policy=False)
            if target_feed_url is not None
            else None
        )
        validated_new_url = (
            _validate_public_feed_url(feed_url, "feed_url", enforce_content_policy=True)
            if feed_url is not None
            else None
        )
    except OperatingPolicyValidationError as exc:
        record_rejected_audit(
            command_id=command_id,
            actor=str(actor) if isinstance(actor, str) else "unknown",
            action="update_source",
            target=target_label,
            reason=str(reason) if isinstance(reason, str) and not _SECRET_SNIPPET_RE.search(reason) else "invalid_reason",
            rejection_code=exc.code,
            expected_revision=expected_revision if type(expected_revision) is int else None,
            observed_revision=observed_rev,
            correlation_id=correlation_id,
            before=before_policy_snap,
            requested={"is_active": is_active, "feed_url": feed_url},
        )
        raise

    fingerprint = _request_fingerprint(
        "update_source",
        expected_revision,
        {
            "source_id": str(source_id) if source_id else None,
            "target_feed_url": validated_target_url,
            "is_active": is_active,
            "feed_url": validated_new_url,
        },
    )

    try:
        with transaction.atomic():
            replayed = _check_idempotent_replay(command_id=command_id, fingerprint=fingerprint)
            if replayed is not None:
                policy, audit_entry = replayed
                source_after = (audit_entry.get("after") or {}).get("source") or {}
                return policy, source_after, audit_entry

            head_row = (
                DiscoverRecommendationSnapshot.objects.select_for_update()
                .filter(
                    snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
                    user__isnull=True,
                    policy_version=OPERATING_POLICY_VERSION_TAG,
                    ranking_engine=RANKING_ENGINE_CURRENT,
                )
                .first()
            )
            current = _parse_stored_policy_row(head_row) if head_row is not None else default_operating_policy()
            if current.revision != expected_revision:
                raise OperatingPolicyConflictError(
                    "revision_conflict",
                    f"Expected revision {expected_revision}, but current revision is {current.revision}.",
                )

            source = _find_locked_source(
                source_id=str(source_id) if source_id else None,
                feed_url=validated_target_url or "",
            )
            if source is None:
                raise OperatingPolicyValidationError(
                    "source_not_found", "Matching DiscoverySource was not found."
                )

            sid = str(source.id)
            target_label = f"discovery_source:{sid}"
            before_source_raw = {
                "source_id": sid,
                "name": source.name,
                "site_domain": source.site_domain,
                "feed_url": source.feed_url,
                "is_active": bool(source.is_active),
                "is_withdrawn": bool(source.is_withdrawn),
            }
            before_source_audit = _source_snapshot(source)

            if is_active is True and source.is_withdrawn:
                raise OperatingPolicyValidationError(
                    "source_withdrawn",
                    "Cannot reactivate a withdrawn DiscoverySource via operating policy.",
                )

            # Track original target_feed_url if this source was already overridden earlier so
            # embedded fallback URLs remain superseded across repeated endpoint edits.
            existing_override = next(
                (
                    item
                    for item in current.source_overrides
                    if item.source_id == sid
                    or directory_feed_key(item.target_feed_url) == directory_feed_key(source.feed_url)
                    or (
                        item.feed_url_override is not None
                        and directory_feed_key(item.feed_url_override) == directory_feed_key(source.feed_url)
                    )
                ),
                None,
            )
            canonical_target_url = (
                existing_override.target_feed_url if existing_override is not None else source.feed_url
            )
            update_fields: list[str] = []
            if is_active is not None and source.is_active != is_active:
                source.is_active = is_active
                update_fields.append("is_active")
            if validated_new_url is not None and source.feed_url != validated_new_url:
                collision = (
                    DiscoverySource.objects.exclude(pk=source.pk)
                    .filter(feed_url=validated_new_url)
                    .exists()
                )
                if collision:
                    raise OperatingPolicyValidationError(
                        "feed_url_conflict",
                        "Another DiscoverySource already owns the requested feed_url.",
                    )
                source.feed_url = validated_new_url
                new_host = normalize_domain(urlsplit(validated_new_url).hostname or "")
                if new_host and source.site_domain != new_host:
                    source.site_domain = new_host
                    update_fields.append("site_domain")
                update_fields.append("feed_url")
            if update_fields:
                update_fields.append("updated_at")
                source.save(update_fields=update_fields)

            effective_active = source.is_active if is_active is not None else (
                existing_override.is_active if existing_override is not None else source.is_active
            )
            effective_override_url = (
                validated_new_url
                if validated_new_url is not None
                else (existing_override.feed_url_override if existing_override is not None else None)
            )
            if (
                effective_override_url is not None
                and directory_feed_key(effective_override_url) == directory_feed_key(canonical_target_url)
            ):
                effective_override_url = None

            updated_overrides = [
                item
                for item in current.source_overrides
                if item is not existing_override
            ]
            updated_overrides.append(
                SourceOverrideSpec(
                    source_id=sid,
                    target_feed_url=canonical_target_url,
                    is_active=effective_active,
                    feed_url_override=effective_override_url,
                )
            )
            tiers, limits, validated_overrides, digest = validate_policy_body(
                {
                    "schema_version": OPERATING_POLICY_SCHEMA_VERSION,
                    "publisher_tiers": current.publisher_tiers.to_dict(),
                    "concentration_limits": current.concentration_limits.to_dict(),
                    "source_overrides": [item.to_dict() for item in updated_overrides],
                },
                enforce_override_content_policy=True,
            )

            next_revision = current.revision + 1
            now = timezone.now()
            new_policy = DiscoverOperatingPolicy(
                schema_version=OPERATING_POLICY_SCHEMA_VERSION,
                revision=next_revision,
                digest=digest,
                updated_at=now.astimezone(UTC).isoformat(),
                updated_by=validated_actor,
                reason=validated_reason,
                publisher_tiers=tiers,
                concentration_limits=limits,
                source_overrides=validated_overrides,
            )
            after_source_raw = {
                "source_id": sid,
                "name": source.name,
                "site_domain": source.site_domain,
                "feed_url": source.feed_url,
                "is_active": bool(source.is_active),
                "is_withdrawn": bool(source.is_withdrawn),
            }
            after_source_audit = _source_snapshot(source)
            prior_source_states = (
                dict(head_row.payload_json.get("_source_states") or {})
                if head_row is not None and isinstance(head_row.payload_json, dict)
                else {}
            )
            prior_source_states[sid] = after_source_raw
            baseline_sources = _capture_prior_baseline_sources(head_row, {sid: before_source_raw})
            stored_payload = {
                **new_policy.to_dict(),
                "_source_states": prior_source_states,
                "_baseline_sources": baseline_sources,
            }
            DiscoverRecommendationSnapshot.objects.create(
                user=None,
                snapshot_scope_key=_revision_scope_key(next_revision),
                policy_version=OPERATING_POLICY_VERSION_TAG,
                interest_version=f"rev:{next_revision}",
                catalog_version=digest,
                ranking_engine=RANKING_ENGINE_REVISION,
                payload_json=stored_payload,
                is_invalidated=False,
                generated_at=now,
                expires_at=_NON_EXPIRING_AT,
            )
            if head_row is None:
                DiscoverRecommendationSnapshot.objects.create(
                    user=None,
                    snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
                    policy_version=OPERATING_POLICY_VERSION_TAG,
                    interest_version=f"rev:{next_revision}",
                    catalog_version=digest,
                    ranking_engine=RANKING_ENGINE_CURRENT,
                    payload_json=stored_payload,
                    is_invalidated=False,
                    generated_at=now,
                    expires_at=_NON_EXPIRING_AT,
                )
            else:
                head_row.interest_version = f"rev:{next_revision}"
                head_row.catalog_version = digest
                head_row.payload_json = stored_payload
                head_row.generated_at = now
                head_row.save(
                    update_fields=[
                        "interest_version",
                        "catalog_version",
                        "payload_json",
                        "generated_at",
                        "updated_at",
                    ]
                )

            audit_entry = _build_audit_entry(
                command_id=command_id,
                occurred_at=now,
                actor=validated_actor,
                action="update_source",
                target=target_label,
                reason=validated_reason,
                outcome="accepted",
                rejection_code=None,
                expected_revision=expected_revision,
                observed_revision=current.revision,
                resulting_revision=next_revision,
                source_revision=None,
                correlation_id=correlation_id,
                before={"policy_revision": current.revision, "source": before_source_audit},
                after={"policy_revision": next_revision, "source": after_source_audit},
                request_fingerprint=fingerprint,
            )
            DiscoverRecommendationSnapshot.objects.create(
                user=None,
                snapshot_scope_key=_audit_scope_key(command_id),
                policy_version=OPERATING_POLICY_VERSION_TAG,
                interest_version="accepted",
                catalog_version=digest,
                ranking_engine=RANKING_ENGINE_AUDIT,
                payload_json=audit_entry,
                is_invalidated=False,
                generated_at=now,
                expires_at=_NON_EXPIRING_AT,
            )
            transaction.on_commit(lambda: _project_policy_to_r2(new_policy))
            return new_policy, after_source_audit, audit_entry
    except IntegrityError:
        with transaction.atomic():
            replayed = _check_idempotent_replay(command_id=command_id, fingerprint=fingerprint)
            if replayed is not None:
                policy, audit_entry = replayed
                source_after = (audit_entry.get("after") or {}).get("source") or {}
                return policy, source_after, audit_entry
        obs_rev, obs_before = _safe_current_for_audit()
        record_rejected_audit(
            command_id=command_id,
            actor=validated_actor,
            action="update_source",
            target=target_label,
            reason=validated_reason,
            rejection_code="revision_conflict",
            expected_revision=expected_revision,
            observed_revision=obs_rev,
            correlation_id=correlation_id,
            before=obs_before,
        )
        raise OperatingPolicyConflictError(
            "revision_conflict", "Concurrent operating policy revision write conflicted."
        ) from None
    except (OperatingPolicyValidationError, OperatingPolicyConflictError) as exc:
        obs_rev, obs_before = _safe_current_for_audit()
        record_rejected_audit(
            command_id=command_id,
            actor=validated_actor,
            action="update_source",
            target=target_label,
            reason=validated_reason,
            rejection_code=exc.code,
            expected_revision=expected_revision,
            observed_revision=obs_rev,
            correlation_id=correlation_id,
            before=obs_before,
        )
        raise


def rollback_operating_policy(
    *,
    target_revision: int,
    expected_revision: int,
    command_id: UUID,
    actor: str,
    reason: str,
    correlation_id: str = "",
) -> tuple[DiscoverOperatingPolicy, dict[str, Any]]:
    """Rollback/replay the Discover operating policy to a previous accepted revision.

    Creates a NEW monotonic revision (`expected_revision + 1`) matching `target_revision`
    (preserving immutable audit & revision history) and restores affected `DiscoverySource`
    rows atomically.
    """
    observed_rev, before_snapshot = _safe_current_for_audit()
    try:
        validated_actor = validate_actor(actor)
        validated_reason = validate_reason(reason)
        if type(expected_revision) is not int or expected_revision < 1:
            raise OperatingPolicyValidationError(
                "invalid_expected_revision",
                "expected_revision must be >= 1 to roll back an active policy.",
            )
        if type(target_revision) is not int or target_revision < 0 or target_revision >= expected_revision:
            raise OperatingPolicyValidationError(
                "invalid_target_revision",
                "target_revision must be an integer >= 0 and strictly less than expected_revision.",
            )
    except OperatingPolicyValidationError as exc:
        record_rejected_audit(
            command_id=command_id,
            actor=str(actor) if isinstance(actor, str) else "unknown",
            action="rollback_policy",
            target="discover_operating_policy",
            reason=str(reason) if isinstance(reason, str) and not _SECRET_SNIPPET_RE.search(reason) else "invalid_reason",
            rejection_code=exc.code,
            expected_revision=expected_revision if type(expected_revision) is int else None,
            observed_revision=observed_rev,
            source_revision=target_revision if type(target_revision) is int else None,
            correlation_id=correlation_id,
            before=before_snapshot,
        )
        raise

    fingerprint = _request_fingerprint(
        "rollback_policy",
        expected_revision,
        {"target_revision": target_revision},
    )

    try:
        with transaction.atomic():
            replayed = _check_idempotent_replay(command_id=command_id, fingerprint=fingerprint)
            if replayed is not None:
                return replayed

            head_row = (
                DiscoverRecommendationSnapshot.objects.select_for_update()
                .filter(
                    snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
                    user__isnull=True,
                    policy_version=OPERATING_POLICY_VERSION_TAG,
                    ranking_engine=RANKING_ENGINE_CURRENT,
                )
                .first()
            )
            current = _parse_stored_policy_row(head_row) if head_row is not None else default_operating_policy()
            if current.revision != expected_revision:
                raise OperatingPolicyConflictError(
                    "revision_conflict",
                    f"Expected revision {expected_revision}, but current revision is {current.revision}.",
                )

            baseline_sources = _capture_prior_baseline_sources(head_row, {})
            if target_revision == 0:
                target_policy = default_operating_policy()
                target_source_states = baseline_sources
            else:
                target_row = DiscoverRecommendationSnapshot.objects.filter(
                    snapshot_scope_key=_revision_scope_key(target_revision),
                    user__isnull=True,
                    policy_version=OPERATING_POLICY_VERSION_TAG,
                    ranking_engine=RANKING_ENGINE_REVISION,
                ).first()
                if target_row is None:
                    raise OperatingPolicyValidationError(
                        "revision_not_found",
                        f"Operating policy revision {target_revision} does not exist.",
                    )
                target_policy = _parse_stored_policy_row(target_row)
                raw_target_states = (
                    target_row.payload_json.get("_source_states")
                    if isinstance(target_row.payload_json, dict)
                    else None
                )
                target_source_states = {
                    **baseline_sources,
                    **(raw_target_states if isinstance(raw_target_states, dict) else {}),
                }

            # Restore any DiscoverySource rows modified since target_revision back to their
            # exact target state (without ever reactivating a withdrawn source).
            restored_sources: dict[str, dict[str, Any]] = {}
            for sid, desired in target_source_states.items():
                if not isinstance(desired, dict):
                    continue
                row = _eligible_polling_sources().select_for_update().filter(pk=sid).first()
                if row is None:
                    continue
                desired_active = bool(desired.get("is_active", row.is_active))
                desired_feed_url = str(desired.get("feed_url") or row.feed_url)
                desired_domain = str(desired.get("site_domain") or row.site_domain)
                if desired_active and row.is_withdrawn:
                    raise OperatingPolicyValidationError(
                        "source_withdrawn",
                        "Cannot roll back to active state for a withdrawn DiscoverySource.",
                    )
                update_fields: list[str] = []
                if row.is_active != desired_active:
                    row.is_active = desired_active
                    update_fields.append("is_active")
                if row.feed_url != desired_feed_url:
                    collision = (
                        DiscoverySource.objects.exclude(pk=row.pk)
                        .filter(feed_url=desired_feed_url)
                        .exists()
                    )
                    if collision:
                        raise OperatingPolicyValidationError(
                            "feed_url_conflict",
                            "Rollback feed_url collides with another DiscoverySource.",
                        )
                    row.feed_url = desired_feed_url
                    update_fields.append("feed_url")
                if desired_domain and row.site_domain != desired_domain:
                    row.site_domain = desired_domain
                    update_fields.append("site_domain")
                if update_fields:
                    update_fields.append("updated_at")
                    row.save(update_fields=update_fields)
                restored_sources[sid] = {
                    "source_id": sid,
                    "name": row.name,
                    "site_domain": row.site_domain,
                    "feed_url": row.feed_url,
                    "is_active": bool(row.is_active),
                    "is_withdrawn": bool(row.is_withdrawn),
                }

            next_revision = current.revision + 1
            now = timezone.now()
            digest = compute_policy_digest(target_policy.body_dict())
            rolled_policy = DiscoverOperatingPolicy(
                schema_version=OPERATING_POLICY_SCHEMA_VERSION,
                revision=next_revision,
                digest=digest,
                updated_at=now.astimezone(UTC).isoformat(),
                updated_by=validated_actor,
                reason=validated_reason,
                publisher_tiers=target_policy.publisher_tiers,
                concentration_limits=target_policy.concentration_limits,
                source_overrides=target_policy.source_overrides,
            )
            stored_payload = {
                **rolled_policy.to_dict(),
                "_source_states": restored_sources,
                "_baseline_sources": baseline_sources,
                "_rolled_back_from_revision": target_revision,
            }
            DiscoverRecommendationSnapshot.objects.create(
                user=None,
                snapshot_scope_key=_revision_scope_key(next_revision),
                policy_version=OPERATING_POLICY_VERSION_TAG,
                interest_version=f"rev:{next_revision}",
                catalog_version=digest,
                ranking_engine=RANKING_ENGINE_REVISION,
                payload_json=stored_payload,
                is_invalidated=False,
                generated_at=now,
                expires_at=_NON_EXPIRING_AT,
            )
            assert head_row is not None
            head_row.interest_version = f"rev:{next_revision}"
            head_row.catalog_version = digest
            head_row.payload_json = stored_payload
            head_row.generated_at = now
            head_row.save(
                update_fields=[
                    "interest_version",
                    "catalog_version",
                    "payload_json",
                    "generated_at",
                    "updated_at",
                ]
            )

            audit_entry = _build_audit_entry(
                command_id=command_id,
                occurred_at=now,
                actor=validated_actor,
                action="rollback_policy",
                target="discover_operating_policy",
                reason=validated_reason,
                outcome="accepted",
                rejection_code=None,
                expected_revision=expected_revision,
                observed_revision=current.revision,
                resulting_revision=next_revision,
                source_revision=target_revision,
                correlation_id=correlation_id,
                before=_policy_audit_snapshot(current),
                after=_policy_audit_snapshot(rolled_policy),
                request_fingerprint=fingerprint,
            )
            DiscoverRecommendationSnapshot.objects.create(
                user=None,
                snapshot_scope_key=_audit_scope_key(command_id),
                policy_version=OPERATING_POLICY_VERSION_TAG,
                interest_version="accepted",
                catalog_version=digest,
                ranking_engine=RANKING_ENGINE_AUDIT,
                payload_json=audit_entry,
                is_invalidated=False,
                generated_at=now,
                expires_at=_NON_EXPIRING_AT,
            )
            transaction.on_commit(lambda: _project_policy_to_r2(rolled_policy))
            return rolled_policy, audit_entry
    except IntegrityError:
        with transaction.atomic():
            replayed = _check_idempotent_replay(command_id=command_id, fingerprint=fingerprint)
            if replayed is not None:
                return replayed
        obs_rev, obs_before = _safe_current_for_audit()
        record_rejected_audit(
            command_id=command_id,
            actor=validated_actor,
            action="rollback_policy",
            target="discover_operating_policy",
            reason=validated_reason,
            rejection_code="revision_conflict",
            expected_revision=expected_revision,
            observed_revision=obs_rev,
            source_revision=target_revision,
            correlation_id=correlation_id,
            before=obs_before,
        )
        raise OperatingPolicyConflictError(
            "revision_conflict", "Concurrent operating policy revision write conflicted."
        ) from None
    except (OperatingPolicyValidationError, OperatingPolicyConflictError) as exc:
        obs_rev, obs_before = _safe_current_for_audit()
        record_rejected_audit(
            command_id=command_id,
            actor=validated_actor,
            action="rollback_policy",
            target="discover_operating_policy",
            reason=validated_reason,
            rejection_code=exc.code,
            expected_revision=expected_revision,
            observed_revision=obs_rev,
            source_revision=target_revision,
            correlation_id=correlation_id,
            before=obs_before,
        )
        raise


def list_operating_policy_revisions(*, limit: int = 20) -> list[dict[str, Any]]:
    bounded = max(1, min(limit, 100))
    rows = DiscoverRecommendationSnapshot.objects.filter(
        user__isnull=True,
        policy_version=OPERATING_POLICY_VERSION_TAG,
        ranking_engine=RANKING_ENGINE_REVISION,
    ).order_by("-snapshot_scope_key")[:bounded]
    return [_parse_stored_policy_row(row).to_dict() for row in rows]


def list_operating_policy_audit(
    *,
    limit: int = 50,
    outcome: str | None = None,
    action: str | None = None,
    target: str | None = None,
) -> list[dict[str, Any]]:
    bounded = max(1, min(limit, 200))
    qs = DiscoverRecommendationSnapshot.objects.filter(
        user__isnull=True,
        policy_version=OPERATING_POLICY_VERSION_TAG,
        ranking_engine=RANKING_ENGINE_AUDIT,
    )
    if outcome in {"accepted", "rejected"}:
        qs = qs.filter(interest_version=outcome)
    rows = qs.order_by("-generated_at", "-created_at")[: bounded * 2 if (action or target) else bounded]
    results: list[dict[str, Any]] = []
    for row in rows:
        entry = row.payload_json if isinstance(row.payload_json, dict) else {}
        if action and entry.get("action") != action:
            continue
        if target and entry.get("target") != target:
            continue
        results.append(dict(entry))
        if len(results) >= bounded:
            break
    return results


# ---------------------------------------------------------------------------
# Django-side exposure tier & concentration-ceiling parity helpers
# (mirrors `infra/workers/discover-exposure.ts` against the exact same policy)
# ---------------------------------------------------------------------------


def canonical_publisher_identity(url_or_host: str, *, content_kind: str = "article") -> str:
    """Resolve canonical publisher identity matching `discover-exposure.ts`."""
    raw = (url_or_host or "").strip()
    if not raw:
        return ""
    try:
        parsed = urlsplit(raw if "://" in raw else f"https://{raw}")
    except ValueError:
        return ""
    if not parsed.hostname or "." not in parsed.hostname or parsed.username or parsed.password:
        return ""
    host = _canonical_publisher_host(parsed.hostname)
    path_parts = [part for part in parsed.path.split("/") if part]
    first = path_parts[0].lower() if path_parts else ""
    if host in {"medium.com", "substack.com", "x.com"} and first:
        if re.fullmatch(r"(?:[a-z0-9_][a-z0-9_-]{1,64}|@[a-z0-9_][a-z0-9_.-]{1,64})", first) and first not in {
            "i",
            "p",
            "tag",
            "publication",
        }:
            return f"{host}/{first}"
    if content_kind == "podcast_episode" and host == "podcasts.apple.com":
        match = re.search(r"/id(\d+)(?:/|$)", parsed.path)
        if match:
            return f"{host}/{match.group(1)}"
    return host


def evaluate_publisher_exposure_tier(
    url_or_host: str,
    *,
    policy: DiscoverOperatingPolicy | None = None,
    ordinary_publishers: Iterable[str] = (),
    content_kind: str = "article",
) -> tuple[str, int, bool]:
    """Return `(publisher, ceiling_pct, is_independent)` using the live operating policy."""
    active = policy if policy is not None else current_operating_policy()
    publisher = canonical_publisher_identity(url_or_host, content_kind=content_kind)
    top_set = {_canonical_publisher_host(d) for d in active.publisher_tiers.top_publishers}
    ordinary_set = {
        _canonical_publisher_host(d)
        for d in (*ordinary_publishers, *active.publisher_tiers.ordinary_publishers)
    }
    is_top = publisher in top_set
    ceiling_pct = (
        active.concentration_limits.top_publisher_ceiling_pct
        if is_top
        else active.concentration_limits.normal_publisher_ceiling_pct
    )
    is_independent = (
        not is_top
        and content_kind != "podcast_episode"
        and publisher not in ordinary_set
    )
    return publisher, ceiling_pct, is_independent


def select_recommendations_with_policy(
    cards: Sequence[Mapping[str, Any]],
    *,
    policy: DiscoverOperatingPolicy | None = None,
    ordinary_publishers: Iterable[str] = (),
) -> list[Mapping[str, Any]]:
    """Apply the maximal monotone floor concentration ceiling from the live operating policy."""
    active = policy if policy is not None else current_operating_policy()
    ranked: list[tuple[Mapping[str, Any], str, int]] = []
    seen_urls: set[str] = set()
    for card in cards:
        raw_url = card.get("canonical_url") or card.get("url")
        if not isinstance(raw_url, str) or not raw_url:
            continue
        if raw_url in seen_urls:
            continue
        content_kind = str(card.get("content_kind") or "article")
        publisher, ceiling_pct, _ = evaluate_publisher_exposure_tier(
            raw_url,
            policy=active,
            ordinary_publishers=ordinary_publishers,
            content_kind=content_kind,
        )
        if not publisher:
            continue
        seen_urls.add(raw_url)
        ranked.append((card, publisher, ceiling_pct))

    groups: dict[str, tuple[int, int]] = {}
    for _, publisher, ceiling_pct in ranked:
        supply, _ = groups.get(publisher, (0, ceiling_pct))
        groups[publisher] = (supply + 1, ceiling_pct)

    final_size = len(ranked)
    while final_size > 0:
        feasible = sum(
            min(supply, (final_size * ceiling_pct) // 100)
            for supply, ceiling_pct in groups.values()
        )
        if feasible == final_size:
            break
        final_size = feasible
    if final_size == 0:
        return []

    used: dict[str, int] = {}
    selected: list[Mapping[str, Any]] = []
    for card, publisher, ceiling_pct in ranked:
        next_count = used.get(publisher, 0) + 1
        if next_count * 100 > final_size * ceiling_pct:
            continue
        used[publisher] = next_count
        selected.append(card)
    return selected
