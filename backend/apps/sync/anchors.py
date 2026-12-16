"""Reader anchors own rich rendering metadata. Sync owns revisions and the offline log.

Projection writes share the same UUID, owner lock and database transaction. Never
invent display metadata for a historic anchor we have not successfully matched.
"""

from typing import Any

from apps.accounts.models import UserProfile
from apps.audio.models import AnnotationNote
from apps.audio.models import Highlight as Anchor
from apps.extraction.locators import LOCATOR_ANY_RE
from apps.extraction.reader_transcripts import stored_segments
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import (
    article_content_repo,
)
from apps.sync.models import Highlight, Note


def get_valid_article_locators(article: CanonicalArticle, user: UserProfile) -> set[str]:
    valid: set[str] = set()
    if not article.permits_full_content:
        return valid
    payload = article_content_repo.read_article_content(article, requesting_user_id=user.id)
    if payload:
        for blk in payload.get("blocks") or []:
            loc = blk.get("locator_id")
            if loc:
                valid.add(str(loc))
        for alias_key, alias_target in (payload.get("locator_aliases") or {}).items():
            if alias_key:
                valid.add(str(alias_key))
            if alias_target:
                valid.add(str(alias_target))

    valid.update(seg["locator_id"] for seg in stored_segments(article, user.pk))
    return valid


def anchor_fields(anchor: Anchor | None) -> dict[str, Any]:
    if anchor is None:
        return {}
    return {
        "kind": anchor.kind,
        "content_version": anchor.content_version,
        "start_locator_id": anchor.start_locator_id,
        "end_locator_id": anchor.end_locator_id,
        "view_language": anchor.view_language,
        "view_mode": anchor.view_mode,
    }


def anchor_metadata(item: LibraryItem, payload: dict[str, Any]) -> dict[str, Any]:
    """Validate the same article/version and anchor format on direct and offline writes."""
    start = payload.get("start_locator_id", payload.get("locator_id"))
    end = payload.get("end_locator_id", start)
    version = payload.get("content_version", item.article.content_version)
    kind = payload.get("kind", Anchor.Kind.HIGHLIGHT)
    mode = payload.get("view_mode", Anchor.ViewMode.ORIGINAL)
    lang = payload.get("view_language", item.article.detected_language or "en")
    if (
        not item.permits_full_content
        or type(version) is not int
        or version != item.article.content_version
        or payload.get("locator_id", start) != start
        or kind not in Anchor.Kind.values
        or mode not in Anchor.ViewMode.values
        or not isinstance(lang, str)
        or not 0 < len(lang.strip()) <= 16
        or any(
            not isinstance(loc, str) or len(loc) > 48 or not LOCATOR_ANY_RE.fullmatch(loc)
            for loc in (start, end)
        )
        or not {start, end} <= get_valid_article_locators(item.article, item.user)
    ):
        raise ValueError("invalid_anchor")
    return {
        "kind": kind,
        "content_version": version,
        "start_locator_id": start,
        "end_locator_id": end,
        "view_mode": mode,
        "view_language": lang,
    }


def projection_fields(source: Anchor | AnnotationNote):
    identity = {
        "id": source.pk,
        "user_id": source.user_id,
        "library_item_id": source.library_item_id,
    }
    values = {"deleted_at": source.deleted_at}
    if isinstance(source, Anchor):
        identity["article_id"] = source.article_id
        values.update(
            locator_id=source.start_locator_id,
            start_offset=source.start_offset,
            end_offset=source.end_offset,
            quoted_text=source.quoted_text,
            color=source.color,
        )
        model = Highlight
    else:
        identity["highlight_id"] = source.highlight_id
        values.update(body=source.body, locator_id=source.highlight.start_locator_id)
        model = Note
    return model, identity, values


def sync_projection(source: Anchor | AnnotationNote) -> tuple[Highlight | Note, bool]:
    """Direct reader write -> revision projection. Do not bump or emit an unchanged projection."""
    model, identity, values = projection_fields(source)
    projected, created = model.objects.get_or_create(**identity, defaults=values)
    if created:
        return projected, True
    changed = [key for key, value in values.items() if getattr(projected, key) != value]
    if not changed:
        return projected, False
    for key in changed:
        setattr(projected, key, values[key])
    projected.version += 1
    projected.save(update_fields=[*changed, "version", "updated_at"])
    return projected, True


def reader_anchor(h: Highlight, metadata: dict[str, Any]) -> Anchor:
    """Offline highlight -> rich anchor. Existing display metadata is immutable."""
    anchor, _ = Anchor.objects.update_or_create(
        pk=h.pk,
        user_id=h.user_id,
        library_item_id=h.library_item_id,
        article_id=h.article_id,
        defaults={
            **metadata,
            "start_offset": h.start_offset,
            "end_offset": h.end_offset,
            "quoted_text": h.quoted_text,
            "color": h.color,
            "deleted_at": h.deleted_at,
        },
    )
    return anchor


def reader_note(n: Note) -> Anchor | None:
    if not n.highlight_id:
        return
    anchor = Anchor.objects.filter(
        pk=n.highlight_id,
        user_id=n.user_id,
        library_item_id=n.library_item_id,
    ).first()
    if anchor is None:
        # Legacy sync anchors lack rich rendering details. Never attach to an unrelated target.
        return
    AnnotationNote.objects.update_or_create(
        pk=n.pk,
        user_id=n.user_id,
        library_item_id=n.library_item_id,
        highlight=anchor,
        defaults={"body": n.body, "deleted_at": n.deleted_at},
    )
    latest = (
        anchor.notes.filter(
            user_id=n.user_id,
            library_item_id=n.library_item_id,
            deleted_at__isnull=True,
        )
        .order_by("-updated_at", "-id")
        .first()
    )
    anchor.note_body = latest.body if latest else ""
    anchor.save(update_fields=["note_body", "updated_at"])
    return anchor
