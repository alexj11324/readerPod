"""One article projection for Library and authenticated, on-demand sync snapshots."""

import hashlib
from datetime import datetime
from typing import Any, Literal
from uuid import UUID

from ninja import Schema

from apps.library.discover_bookmark import Episode, episodes_for
from apps.library.models import CanonicalArticle, LibraryItem

SourceTypeLiteral = Literal[
    "web",
    "x_post",
    "x_article",
    "wechat",
    "youtube",
    "podcast",
    "newsletter",
    "pdf",
    "epub",
]
AccessStateLiteral = Literal[
    "public_full",
    "metadata_only",
    "authorized_full",
    "paywall_preview",
    "partial_extraction",
    "fetch_failed",
    "unsupported_format",
]


def normalize_authors(raw_authors: Any) -> list[str]:
    if not isinstance(raw_authors, list):
        return []
    result: list[str] = []
    for entry in raw_authors:
        if isinstance(entry, str) and entry.strip():
            result.append(entry.strip())
        elif isinstance(entry, dict):
            name = str(entry.get("name", "")).strip()
            if name:
                result.append(name)
    return result


class ArticleSummarySchema(Schema):
    id: UUID
    source_type: SourceTypeLiteral
    canonical_url: str
    source_domain: str
    title: str
    authors: list[str]
    published_at: datetime | None = None
    detected_language: str
    access_state: AccessStateLiteral
    fallback_reason: str | None = None
    word_count: int
    duration_seconds: int | None = None
    content_version: int
    audio_enclosure_url: str | None = None


def serialize_article(
    article: CanonicalArticle, *, episodes: dict[UUID, Episode] | None = None,
) -> ArticleSummarySchema:
    episode = (episodes_for([article]) if episodes is None else episodes).get(article.pk)
    return ArticleSummarySchema(
        id=article.id,
        source_type="podcast" if episode else article.source_type,  # type: ignore[arg-type]
        canonical_url=article.canonical_url,
        source_domain=article.source_domain,
        title=article.title,
        authors=normalize_authors(article.authors),
        published_at=article.published_at,
        detected_language=article.detected_language,
        access_state="metadata_only" if episode and episode.withdrawn else article.access_state,  # type: ignore[arg-type]
        fallback_reason=article.fallback_reason or None,
        word_count=article.word_count,
        duration_seconds=article.duration_seconds or (episode.duration_seconds if episode else None),
        audio_enclosure_url=episode.enclosure_url if episode else None,
        content_version=article.content_version,
    )


def serialize_saved_article(
    item: LibraryItem, *, episodes: dict[UUID, Episode] | None = None,
) -> ArticleSummarySchema:
    if not item.is_discover_link:
        return serialize_article(item.article, episodes=episodes)
    # The shared catalog record can subsequently acquire rights or a new
    # locator. This explicit choice was to retain the original link only.
    article = item.article
    summary = serialize_article(article, episodes={})
    marker = item.discover_read_grant
    if marker.get("url_hash") != hashlib.sha256(article.canonical_url.encode()).hexdigest():
        from apps.extraction.models import ImportJob

        original = ImportJob.objects.filter(
            user_id=item.user_id, idempotency_key=item.idempotency_key,
        ).values_list("submitted_url", flat=True).first()
        if original and hashlib.sha256(original.encode()).hexdigest() != marker.get("url_hash"):
            original = None
        summary = summary.model_copy(update={"canonical_url": original or ""})
    return summary.model_copy(update={"access_state": "metadata_only", "audio_enclosure_url": None})
