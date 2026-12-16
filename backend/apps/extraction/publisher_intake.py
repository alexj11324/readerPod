"""Time-coded publisher transcripts, independently approved for public redistribution.

Only a server-owned grant can start acquisition. No grant, RSS omissions, and all errors
are deliberately *not* evidence of publisher absence. Nothing here invokes a model.
"""

from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from datetime import datetime

from django.db import transaction
from django.utils import timezone

from apps.discovery.models import CatalogItem, DiscoverySource
from apps.discovery.public_metadata import public_host, publisher_domain
from apps.extraction.models import TranscriptDocument
from apps.extraction.publisher_captions import resolve_publisher_caption
from apps.extraction.reader_transcripts import _eligible_episodes, _episode
from apps.extraction.transcripts import normalize_language_tag, primary_language_subtag
from apps.library.models import CanonicalArticle
from apps.library.storage import content_store

PREFIX = "publisher-captions/v1/"
_STORED_KIND = "publisher-caption-v1"
_STORED_KEY = re.compile(re.escape(PREFIX) + r"[a-f0-9]{64}/[0-7]-([a-f0-9]{64})\.json")
MAX_TRACK_BYTES = 1024 * 1024
FORMATS = {"text/vtt": "vtt", "application/x-subrip": "srt"}


@dataclass(frozen=True)
class ApprovedTrack:
    url: str
    language: str
    mime: str
    sha256: str


@dataclass(frozen=True)
class PublisherCaptionGrant:
    article_id: str
    source_id: str
    canonical_url: str
    feed_url: str
    work: str
    revision: str
    valid_until: datetime
    tracks: tuple[ApprovedTrack, ...]


# Release-owned review records only. Never infer one from feed metadata, media playback
# or an untrusted upload. A CDN requires its own exact URL and reviewed binary digest.
APPROVED_CAPTION_GRANTS: tuple[PublisherCaptionGrant, ...] = ()


def _digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


@dataclass(frozen=True)
class _Binding:
    grant: PublisherCaptionGrant
    audio_language: str
    guid: str
    media_hash: str
    edition: str

    def key(self, track: ApprovedTrack) -> str:
        # The JSON envelope is intentionally *not* a legacy plain VTT or raw segment
        # document: older readers cannot accidentally bypass the grant on rollback.
        return f"{PREFIX}{self.edition}/{self.grant.tracks.index(track)}-{track.sha256}.json"

    def fields(self, track: ApprovedTrack) -> dict:
        return dict(
            article_id=self.grant.article_id,
            owner_user_id=None,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            audio_version_hash=self.grant.work,
            audio_language=self.audio_language,
            transcript_language=track.language,
            is_translated_track=False,
            source_kind=TranscriptDocument.SourceKind.RSS_TRANSCRIPT,
            r2_transcript_key=self.key(track),
        )

    def parse(self, track: ApprovedTrack, body: str):
        if (
            not isinstance(body, str)
            or len(body.encode()) > MAX_TRACK_BYTES
            or _digest(body) != track.sha256
        ):
            return None
        doc = TranscriptDocument(**self.fields(track))
        doc.r2_transcript_key = "reviewed." + FORMATS[track.mime]
        return resolve_publisher_caption(
            doc, body, canonical_url=self.grant.canonical_url, work=self.grant.work
        )

    def seal(self, track: ApprovedTrack, transcript: dict) -> dict:
        body = {
            "kind": _STORED_KIND,
            "article_id": self.grant.article_id,
            "source_id": self.grant.source_id,
            "work": self.grant.work,
            "track_sha256": track.sha256,
            "transcript": transcript,
        }
        return {**body, "sha256": _stored_digest(body)}


def _binding(article_id, *, locked=False):
    approved = [g for g in APPROVED_CAPTION_GRANTS if g.article_id == str(article_id)]
    if len(approved) != 1:
        return None
    grant = approved[0]
    if locked:
        # Keep object-store and HTTP operations out of the publication transaction.
        DiscoverySource.objects.select_for_update().filter(pk=grant.source_id).first()
        CanonicalArticle.objects.select_for_update().filter(pk=article_id).first()
        CatalogItem.objects.select_for_update().filter(article_id=article_id).first()
    row = (
        _eligible_episodes([article_id])
        .select_related("source", "article")
        .only(
            "id",
            "article_id",
            "source_id",
            "external_guid",
            "audio_enclosure_url",
            "article__owner_user_id",
            "article__visibility_zone",
            "article__access_state",
            "article__source_type",
            "article__detected_language",
            "article__canonical_url",
            "article__content_version",
            "source__source_category",
            "source__is_active",
            "source__is_withdrawn",
            "source__source_kind",
            "source__feed_verified_at",
            "source__display_scope",
            "source__site_domain",
            "source__feed_url",
        )
        .filter(source_id=grant.source_id)
        .first()
    )
    if not row:
        return None
    article, source = row.article, row.source
    current = _episode(article, row)
    now = timezone.now()
    if (
        not current
        or current.work != grant.work
        or article.owner_user_id is not None
        or article.visibility_zone != "public"
        or article.access_state != "public_full"
        or not source.is_active
        or source.is_withdrawn
        or source.source_kind != "rss"
        or source.source_category != "podcast_episodes"
        or not source.feed_verified_at
        or source.feed_verified_at > now
        or source.display_scope != DiscoverySource.DisplayScope.PUBLIC_FULL_AUTHORIZED
        or not public_host(grant.feed_url)
        or public_host(grant.feed_url) != publisher_domain(source.site_domain)
        or grant.feed_url != source.feed_url
        or grant.canonical_url != article.canonical_url
        or public_host(grant.canonical_url) != publisher_domain(source.site_domain)
        or not row.external_guid
        or len(row.external_guid) > 2048
        or not grant.revision.strip()
        or timezone.is_naive(grant.valid_until)
        or grant.valid_until <= now
        or not 1 <= len(grant.tracks) <= 8
        or len({t.url for t in grant.tracks}) != len(grant.tracks)
    ):
        return None
    language = normalize_language_tag(current.language)
    if primary_language_subtag(language) == "und" or any(
        not public_host(t.url)
        or t.mime not in FORMATS
        or not re.fullmatch(r"[a-f0-9]{64}", t.sha256)
        or not re.fullmatch(r"[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*", t.language)
        or len(t.language) > 16
        or primary_language_subtag(t.language) != primary_language_subtag(language)
        for t in grant.tracks
    ):
        return None
    # Do not persist signed enclosures. The work digest excludes recognized rotating
    # signature fields. The exact transport hash is for the feed check only.
    edition = _digest(
        json.dumps(
            [
                "publisher-v1",
                grant.article_id,
                grant.source_id,
                grant.work,
                grant.feed_url,
                grant.canonical_url,
                grant.revision,
                language,
                grant.valid_until.isoformat(),
                [[t.url, t.language, t.mime, t.sha256] for t in grant.tracks],
            ],
            separators=(",", ":"),
        )
    )
    return _Binding(grant, language, row.external_guid, _digest(current.media), edition)


def _stored_digest(body: dict) -> str:
    return _digest(json.dumps(body, ensure_ascii=False, sort_keys=True, separators=(",", ":")))


def _stored(doc):
    """Read the admitted bytes; neither the feed nor a current ingestion grant is an input."""
    match = _STORED_KEY.fullmatch(doc.r2_transcript_key)
    if (
        not match or doc.source_kind != TranscriptDocument.SourceKind.RSS_TRANSCRIPT
        or doc.owner_user_id is not None or doc.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
    ):
        return None
    try:
        value = content_store.get_json(doc.r2_transcript_key)
    except (ValueError, UnicodeError):
        return None
    if not isinstance(value, dict) or value.keys() != {
        "kind", "article_id", "source_id", "work", "track_sha256", "transcript", "sha256",
    }:
        return None
    payload = {k: v for k, v in value.items() if k != "sha256"}
    if (
        value["kind"] != _STORED_KIND or value["article_id"] != str(doc.article_id)
        or value["work"] != doc.audio_version_hash or value["track_sha256"] != match[1]
        or not isinstance(value["source_id"], str)
        or not re.fullmatch(r"[a-f0-9-]{36}", value["source_id"])
        or value["sha256"] != _stored_digest(payload)
    ):
        return None
    transcript = value["transcript"]
    if (
        not isinstance(transcript, dict) or transcript.keys() != {
            "source_kind", "audio_language", "transcript_language", "is_translated_track", "segments",
        }
        or transcript["source_kind"] != doc.source_kind
        or transcript["audio_language"] != normalize_language_tag(doc.audio_language)
        or transcript["transcript_language"] != normalize_language_tag(doc.transcript_language)
        or transcript["is_translated_track"] is not doc.is_translated_track
        or not isinstance(transcript["segments"], list) or not transcript["segments"]
    ):
        return None
    return value


def read_publisher_document(doc, article):
    if doc.article_id != article.pk or not article.permits_full_content:
        return None
    value = _stored(doc)
    if not value:
        return None
    # A retired feed URL can be marked withdrawn during routine replacement.
    # Caller enforces explicit item rights and owner restrictions; the source
    # identifier here is an immutable acquisition fact, not a read-time veto.
    return value["transcript"]


def _committed(article_id):
    return TranscriptDocument.objects.filter(
        article_id=article_id, visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner_user_id__isnull=True, source_kind=TranscriptDocument.SourceKind.RSS_TRANSCRIPT,
        r2_transcript_key__startswith=PREFIX,
    ).order_by("-created_at", "-id")


def _committed_result(doc):
    # No automatic re-ingest when a prior commit produced missing/corrupt
    # bytes. Transport errors still raise and the same plan may be retried
    # without origin access. Repair an actually bad commit explicitly.
    return {"status": "reused" if _stored(doc) else "repair_required"}


def plan(article_id):
    if prior := _committed(article_id).first():
        return _committed_result(prior)
    bound = _binding(article_id)
    if not bound:
        return {"status": "denied"}
    return {
        "status": "plan",
        "edition": bound.edition,
        "canonical_url": bound.grant.canonical_url,
        "guid": bound.guid,
        "media_sha256": bound.media_hash,
        "feed_url": bound.grant.feed_url,
        "tracks": [dict(url=t.url, language=t.language, mime=t.mime) for t in bound.grant.tracks],
    }


def commit(article_id, *, edition, media_sha256, url, mime, language, caption):
    if prior := _committed(article_id).first():
        return _committed_result(prior)
    bound = _binding(article_id)
    if not bound or edition != bound.edition or media_sha256 != bound.media_hash:
        return {"status": "changed"}
    track = next(
        (t for t in bound.grant.tracks if (t.url, t.mime, t.language) == (url, mime, language)),
        None,
    )
    parsed = bound.parse(track, caption) if track else None
    if not parsed:
        return {"status": "invalid"}
    # A failed first write has no committed pointer. A lost acknowledgement
    # after commitment is returned above, before any origin-based readmission.
    fields = bound.fields(track)
    envelope = bound.seal(track, parsed.to_dict())
    if content_store.get_json(bound.key(track)) != envelope:
        content_store.put_json(bound.key(track), envelope)
        if content_store.get_json(bound.key(track)) != envelope:
            return {"status": "unavailable"}
    with transaction.atomic():
        if _binding(article_id, locked=True) != bound:
            return {"status": "changed"}
        if _committed(article_id).exists():
            return {"status": "reused"}
        TranscriptDocument.objects.create(**fields)
    return {"status": "stored"}
