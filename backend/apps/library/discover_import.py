"""One existing Library import endpoint's explicitly authorized Discover branch."""
from __future__ import annotations

from django.db import transaction
from django.db.models import Max
from django.utils import timezone

from apps.discovery.models import CatalogItem
from apps.discovery.service import _WRITTEN_CONTENT
from apps.extraction.models import ImportJob
from apps.library.discover_binding import (
    LINK_KEY, OFFER_LINK, PENDING, UNAVAILABLE, bind, check_save, link_receipt,
)
from apps.library.discover_bookmark import bookmark_catalog, has_licensed_recording
from apps.library.models import LibraryItem
from apps.sync.models import ErasureRequest
from apps.sync.service import append_direct_library_change, lock_change_stream


def _failure(code, status=409):
    messages = {
        UNAVAILABLE: "This item is no longer available to save from Discover.",
        PENDING: "This item is not ready to save. Try again later.",
        "invalid_discover_request": "Save only the original Discover item.",
        "idempotency_key_conflict": "Use a fresh operation for a new save.",
    }
    return status, {"code": code, "message": messages.get(code, "This item couldn't be saved.")}


@transaction.atomic
def save_discover_item(request, user, payload, key, canonical, url_hash, tags, serialize):
    """No extraction, edition promotion, receipt renewal or public row mutations."""
    if key != key.strip():
        return _failure("invalid_discover_request", 400)
    link = payload.saved_via == "discover_verified_link_v1"
    internal = payload.saved_via in ("discover_verified_v1", "discover_verified_link_v1")
    if (
        link != key.startswith("discover-link-")
        or (link and (not LINK_KEY.fullmatch(key) or payload.note or payload.tags))
        or internal != (payload.discover_proof is not None)
        or internal != (payload.publication_version is not None)
        or (not internal and payload.saved_via != "manual")
        or payload.preextracted_content is not None
        or payload.x_save_mode is not None
        or payload.original_url not in (None, canonical)
        or payload.url != canonical
    ):
        return _failure("invalid_discover_request", 400)
    lock_change_stream(user)
    if ErasureRequest.objects.filter(user_id=user.pk).exists():
        return _failure(UNAVAILABLE)
    published = bookmark_catalog().select_related("source").select_for_update(
        of=("self", "article", "source"),
    ).filter(url_hash=url_hash, canonical_url=canonical).first()
    if published is None:
        return _failure(UNAVAILABLE if CatalogItem.objects.filter(url_hash=url_hash).exists() else PENDING)
    job = ImportJob.objects.filter(user=user, idempotency_key=key).first()
    visible = LibraryItem.readable_by(user).select_for_update(of=("self",)).filter(article_id=published.article_id).first()
    if not internal:
        if not has_licensed_recording(published):
            return _failure(PENDING)
        proof = None
    else:
        if published.content_kind not in _WRITTEN_CONTENT:
            return _failure(UNAVAILABLE)
        proof, failure = check_save(request, user, key, payload, published, link=link)
        if failure == OFFER_LINK:
            if visible is not None or job is not None or proof is None:
                return _failure(UNAVAILABLE)
            return 409, {
                "code":OFFER_LINK, "save_mode":"link_only",
                "message":"Only the publisher link can be saved. No article copy will be saved.",
                "publication_version":proof.publication_version, "canonical_url":canonical,
            }
        if failure or proof is None:
            return _failure(failure or UNAVAILABLE)

    def receipt(item, job, *, duplicate):
        return 200 if duplicate else 201, {
            "publication_version":proof.publication_version if proof else None,
            "save_mode":"link_only" if link else None,
            "deduplicated":duplicate,
            "import_job_id":job.id,
            "library_item":serialize(item, verified=proof is not None and not link),
        }

    if job is not None:
        if job.submitted_url != canonical or visible is None or visible.idempotency_key != key:
            return _failure("idempotency_key_conflict", 400)
        if visible.is_discover_link != link:
            return _failure(UNAVAILABLE)
        if link:
            if visible.discover_read_grant != link_receipt(user, visible, proof):
                return _failure(UNAVAILABLE)
        elif proof is not None:
            if visible.permits_full_content:
                if visible.discover_read_grant or visible.article.content_sha256 != proof.content_sha256:
                    return _failure(UNAVAILABLE)
            elif visible.discover_read_grant != bind(user,visible,proof):
                return _failure(UNAVAILABLE)
        return receipt(visible, job, duplicate=True)
    if visible is not None:
        # Never silently upgrade, convert, or rotate another operation.
        return _failure(UNAVAILABLE)
    maximum = LibraryItem.objects.filter(user=user).aggregate(order=Max("queue_order"))["order"] or 0
    status = LibraryItem.ImportStatus.READY if published.article.permits_full_content and not link else LibraryItem.ImportStatus.FALLBACK
    now = timezone.now()
    job=ImportJob.objects.create(
        user=user, idempotency_key=key, submitted_url=canonical, source_type=published.article.source_type,
        status=ImportJob.Status.COMPLETED if status == LibraryItem.ImportStatus.READY else ImportJob.Status.FALLBACK,
        completed_at=now,
    )
    item=LibraryItem.objects.create(
        user=user, article=published.article, idempotency_key=key, queue_order=maximum + 1000.0,
        state=LibraryItem.State.QUEUE, import_status=status, saved_via=LibraryItem.SavedVia.MANUAL,
        tags=tags, note=payload.note,
    )
    if link:
        item.discover_read_grant=link_receipt(user,item,proof)
        item.save(update_fields=["discover_read_grant"])
    elif proof:
        if not item.permits_full_content:
            item.discover_read_grant=bind(user,item,proof)
        # This only inherits pre-existing same-owner positive history under
        # the original read receipt; saving never creates a reading event.
        from apps.sync.service import captured_completion

        captured_completion(user,item,proof)
        item.save(update_fields=["discover_read_grant","read_revision","read_completed","progress_observed_at"])
    append_direct_library_change(item)
    return receipt(item,job,duplicate=False)
