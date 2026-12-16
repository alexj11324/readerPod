"""Keep a saved episode's identity distinct from its revocable public enclosure."""

from collections.abc import Iterable
from typing import NamedTuple
from uuid import UUID

from django.db.models import Case, F, QuerySet, Value, When

from apps.discovery.models import CatalogItem
from apps.discovery.public_metadata import public_host
from apps.discovery.service import _active_discover_base_qs
from apps.library.models import CanonicalArticle


def bookmark_catalog() -> QuerySet[CatalogItem]:
    """Whole eligible catalog, not today's edition, not a client-asserted article or media ID."""
    return _active_discover_base_qs().filter(
        source__isnull=False,
        article__url_hash=F("url_hash"),
        article__canonical_url=F("canonical_url"),
        article__content_version=F("content_version"),
        content_kind__in=[
            CatalogItem.ContentKind.ARTICLE, CatalogItem.ContentKind.X_ARTICLE,
            CatalogItem.ContentKind.X_POST, CatalogItem.ContentKind.PODCAST_EPISODE, CatalogItem.ContentKind.VIDEO,
        ],
    )


def _episodes() -> QuerySet[CatalogItem]:
    # Legacy publisher episode URLs were inferred to be web stories on ingest.
    # Their *kind* survives withdrawal; the enclosure grant below does not.
    return CatalogItem.objects.filter(
        content_kind=CatalogItem.ContentKind.PODCAST_EPISODE,
        article__source_type__in=[CanonicalArticle.SourceType.WEB, CanonicalArticle.SourceType.PODCAST],
        article__owner_user__isnull=True,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        article__url_hash=F("url_hash"),
        article__canonical_url=F("canonical_url"),
    )


def episode_article_ids() -> QuerySet:
    return _episodes().values_list("article_id", flat=True)


def _public_media_url(url: str | None) -> str | None:
    # Keep the publisher's query byte-for-byte: re-canonicalizing a CDN link
    # may invalidate it. Never promote the episode's web URL into an enclosure.
    if not url or len(url) > 1000 or "#" in url or "\\" in url:
        return None
    if any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in url):
        return None
    return url if public_host(url.partition("?")[0]) else None


def has_licensed_recording(published: CatalogItem) -> bool:
    """For a locked, current bookmark_catalog() row only. This is not a transcript grant."""
    return (
        published.content_kind == CatalogItem.ContentKind.PODCAST_EPISODE
        and published.rights_state == CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL
        and published.article.permits_full_content
        and published.article.source_type in {CanonicalArticle.SourceType.PODCAST, CanonicalArticle.SourceType.WEB}
        and _public_media_url(published.audio_enclosure_url) is not None
    )


class Episode(NamedTuple):
    enclosure_url: str | None
    duration_seconds: int | None
    withdrawn: bool = False


def episodes_for(articles: Iterable[CanonicalArticle]) -> dict[UUID, Episode]:
    """One bounded query for the response page; never place media links in the sync journal."""
    ids = [
        article.pk for article in articles
        if article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC and article.owner_user_id is None
        and article.source_type in {CanonicalArticle.SourceType.PODCAST, CanonicalArticle.SourceType.WEB}
    ]
    if not ids:
        return {}
    eligible = bookmark_catalog().filter(
        rights_state__in=[CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL, CatalogItem.RightsState.METADATA_ONLY],
        article__access_state__in=[
            CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.METADATA_ONLY,
        ],
        article_id__in=ids,
    ).values("pk")
    rows = _episodes().filter(article_id__in=ids).annotate(
        playable=Case(When(pk__in=eligible, then=F("audio_enclosure_url"))),
        terminal=Case(When(
            rights_state__in=[CatalogItem.RightsState.WITHDRAWN, CatalogItem.RightsState.ACCESS_RESTRICTED],
            then=Value(True),
        ), default=Value(False)),
    ).values_list("article_id", "playable", "duration_seconds", "terminal")
    return {key: Episode(_public_media_url(url), seconds, terminal) for key, url, seconds, terminal in rows}
