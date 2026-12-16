"""One access, language and provenance policy for stored transcripts. Never initiates inference."""

import hashlib
import json
import re
from collections import defaultdict
from dataclasses import dataclass
from urllib.parse import parse_qsl, urlsplit

from apps.audio.transcript_cache import ConditionalReceipt
from apps.discovery.models import CatalogItem
from apps.extraction.locators import build_transcript_segments
from apps.extraction.models import TranscriptDocument
from apps.extraction.publisher_captions import resolve_publisher_caption
from apps.extraction.transcripts import clean_transcript_text, primary_language_subtag
from apps.library.discover_bookmark import _public_media_url, bookmark_catalog
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import content_store
from apps.sync.models import ErasureRequest


@dataclass(frozen=True)
class Episode:
    work: str
    media: str
    language: str


def _media_identity(url: str):
    parsed = urlsplit(url)
    # Ignore proven rotating CDN signatures only. Query parameters such as ?episode=
    # can identify a different work, so never drop all parameters indiscriminately.
    ephemeral = {"signature", "expires", "key-pair-id", "policy"}
    signed = {
        "signature",
        "date",
        "expires",
        "credential",
        "signedheaders",
        "algorithm",
        "security-token",
    }
    ephemeral.update(prefix + token for prefix in ("x-amz-", "x-goog-") for token in signed)
    query = [
        (k, v)
        for k, v in parse_qsl(parsed.query, keep_blank_values=True)
        if k.lower() not in ephemeral
    ]
    return [parsed.scheme, parsed.netloc.lower(), parsed.path, query]


def _episode(article, item_row):
    if not article.permits_full_content or article.source_type not in {
        CanonicalArticle.SourceType.WEB,
        CanonicalArticle.SourceType.PODCAST,
    }:
        return None
    if not item_row:
        return None
    url = _public_media_url(item_row.audio_enclosure_url)
    if not url:
        return None
    identity = [
        "episode-v1",
        str(article.pk),
        article.content_version,
        str(item_row.pk),
        str(item_row.source_id),
        item_row.external_guid,
        _media_identity(url),
    ]
    return Episode(
        hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode()).hexdigest(),
        url,
        article.detected_language or "und",
    )


def _eligible_episodes(ids):
    return (
        bookmark_catalog()
        .filter(
            article_id__in=ids,
            content_kind=CatalogItem.ContentKind.PODCAST_EPISODE,
            rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
        )
        .select_related(None)
        .only("id", "article_id", "source_id", "external_guid", "audio_enclosure_url")
    )


def current_episode(item: LibraryItem) -> Episode | None:
    if not item.permits_full_content:
        return None
    return _episode(item.article, _eligible_episodes([item.article_id]).first())


def terminal_transcript_restrictions(ids):
    """Enforce explicit restrictions, not RSS recency or Discover eligibility."""
    return CatalogItem.objects.filter(
        article_id__in=ids,
        content_kind=CatalogItem.ContentKind.PODCAST_EPISODE,
        rights_state__in=[CatalogItem.RightsState.WITHDRAWN, CatalogItem.RightsState.ACCESS_RESTRICTED],
    ).values_list("article_id", flat=True)


class TranscriptIndex:
    """Batch visibility and explicit rights checks; only read existing stored bytes.

    A public translation or shared audio track must use owner=None, even if a signed
    reader has an additional private transcript for that same public episode.
    """

    def __init__(self, articles, owner):
        self.owner = owner
        self.docs = defaultdict(list)
        ids = [
            article.pk
            for article in articles
            if article.permits_full_content
            and (article.owner_user_id is None or article.owner_user_id == owner)
        ]
        if owner is not None and ErasureRequest.objects.filter(user_id=owner).exists():
            ids = []
        for doc in TranscriptDocument.readable_by(owner).filter(article_id__in=ids):
            self.docs[doc.article_id].append(doc)
        self.blocked = set(terminal_transcript_restrictions(self.docs.keys())) if self.docs else set()

    def resolve(self, article, *, include_receipts=True):
        if article.pk in self.blocked:
            return None, True
        candidates = self.docs.get(article.pk, ())
        if not include_receipts:
            candidates = [
                doc
                for doc in candidates
                if not doc.r2_transcript_key.startswith(f"private/{self.owner}/stt/v4/")
            ]
        if not candidates:
            return None, False
        return _stored_document(article, self.owner, candidates)

    def segments(self, article):
        transcript, _ = self.resolve(article)
        return transcript["segments"] if transcript else []


def stored_segments(article, owner):
    return TranscriptIndex([article], owner).segments(article)


def render_generated(episode, raw):
    rows = raw["segments"] or [{"start_ms": 0, "end_ms": 0, "text": raw["text"]}]
    return {
        "audio_language": episode.language,
        "transcript_language": raw["language"] or episode.language,
        "source_kind": "stt",
        "is_translated_track": False,
        "segments": [row.to_dict() for row in build_transcript_segments(rows)],
    }


def _stored_document(article, owner, docs):
    from apps.extraction.publisher_intake import PREFIX, read_publisher_document

    rank = {
        "manual_caption": 0,
        "rss_transcript": 1,
        "authorized_provider": 2,
        "auto_caption": 3,
        "stt": 4,
    }

    def order(doc):
        audio = primary_language_subtag(doc.audio_language or article.detected_language or "und")
        lang = primary_language_subtag(doc.transcript_language or "und")
        translated = doc.is_translated_track or (lang != audio and "und" not in (lang, audio))
        return translated, rank.get(doc.source_kind, 5)

    for doc in sorted(docs, key=order):
        key = doc.r2_transcript_key
        if (
            not key
            or key.startswith("exports/")
            or (
                key.startswith("private/")
                and (not doc.owner_user_id or not key.startswith(f"private/{owner}/"))
            )
        ):
            continue
        try:
            if key.startswith(PREFIX):
                resolved = read_publisher_document(doc, article)
                if resolved:
                    return resolved, True
                continue
            pinned_work = isinstance(doc.audio_version_hash, str) and re.fullmatch(r"[a-f0-9]{64}", doc.audio_version_hash)
            if key.startswith(f"private/{owner}/stt/v4/"):
                if not pinned_work or doc.source_kind != "stt" or doc.owner_user_id != owner:
                    continue
                slot = ConditionalReceipt(owner, doc.audio_version_hash)
                if key != slot.key:
                    continue
                snapshot = slot.read()
                if snapshot.status == "ready":
                    stored = Episode(doc.audio_version_hash, "", doc.audio_language or "und")
                    return render_generated(stored, snapshot.state.result.model_dump()), True
                continue
            if key.endswith((".vtt", ".srt")) and pinned_work:
                resolved = resolve_publisher_caption(
                    doc,
                    content_store.get_text(key),
                    canonical_url=article.canonical_url,
                    work=doc.audio_version_hash,
                )
                if resolved:
                    return resolved.to_dict(), True
                continue
            if not pinned_work and doc.owner_user_id is None and article.content_version != 1:
                # Old unversioned shared records never established an admitted
                # snapshot. They are not proof for a changed article body.
                continue
            raw = content_store.get_json(key)
            rows = raw["segments"]
            if not isinstance(rows, list) or not rows:
                continue
            segments = []
            for row in rows:
                start, end = row["start_ms"], row["end_ms"]
                text = clean_transcript_text(row["text"])
                locator = row["locator_id"]
                if (
                    not text
                    or type(start) is not int
                    or type(end) is not int
                    or not 0 <= start <= end
                    or not isinstance(locator, str)
                    or not locator.strip()
                    or (row.get("speaker") is not None and not isinstance(row["speaker"], str))
                ):
                    break
                segments.append(
                    {
                        "locator_id": locator,
                        "start_ms": start,
                        "end_ms": end,
                        "text": text,
                        "speaker": row.get("speaker"),
                    }
                )
            if len(segments) != len(rows):
                continue
            return {
                "source_kind": doc.source_kind if doc.source_kind in rank else "unknown",
                "audio_language": doc.audio_language,
                "transcript_language": doc.transcript_language,
                "is_translated_track": bool(order(doc)[0]),
                "segments": segments,
            }, True
        except Exception:
            # Try the other authorized candidates, never interpret a broken one as absence.
            continue
    return None, bool(docs)
