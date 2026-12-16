"""Application-owner admission fence; this module does not erase or contact an issuer."""

import hashlib
from collections.abc import Iterator
from contextlib import contextmanager
from uuid import UUID

from django.db import connection, transaction

from apps.accounts.models import UserProfile
from apps.sync.models import ErasureRequest


class FrozenOwner(PermissionError):
    """The current account must not be given any new application grant."""


def _subject_fingerprint(subject: str) -> str:
    return hashlib.sha256(f"readerpod-erasure-subject-v1\0{subject}".encode()).hexdigest()


@contextmanager
def _locked_subject(subject: str) -> Iterator[str]:
    fingerprint = _subject_fingerprint(subject)
    with transaction.atomic():
        if connection.vendor == "postgresql":
            # Hold only the local DB transaction. The same key serializes
            # admission versus profile provisioning and private upload grants.
            key = int.from_bytes(bytes.fromhex(fingerprint[:16]), "big", signed=True)
            with connection.cursor() as cursor:
                cursor.execute("SELECT pg_advisory_xact_lock(%s)", [key])
        yield fingerprint


def _is_frozen(fingerprint: str) -> bool:
    return ErasureRequest.objects.filter(frozen_subject_sha256=fingerprint).exists()


@contextmanager
def owner_grant(subject: str) -> Iterator[None]:
    with _locked_subject(subject) as fingerprint:
        if _is_frozen(fingerprint):
            raise FrozenOwner
        yield


def profile_for_verified_subject(
    subject: str, *, email: str = "", provision_profile: bool = False,
) -> UserProfile | None:
    if not isinstance(subject, str) or not 1 <= len(subject) <= 128:
        return None
    try:
        with owner_grant(subject):
            profile = UserProfile.objects.filter(clerk_user_id=subject).first()
            if profile is not None or not provision_profile:
                return profile
            # An old erasure row is not a deletion receipt. It does, however,
            # make recreating a missing owner unsafe until identity is resolved.
            if ErasureRequest.objects.filter(clerk_user_id=subject).exists():
                return None
            profile, _ = UserProfile.objects.get_or_create(
                clerk_user_id=subject, defaults={"email": email},
            )
            return profile
    except FrozenOwner:
        return None


def _lock_existing_profile(owner_id: UUID, subject: str) -> bool:
    return UserProfile.objects.select_for_update(no_key=True).filter(
        pk=owner_id, clerk_user_id=subject,
    ).values_list("pk", flat=True).first() is not None


def lock_active_change_owner(user: UserProfile) -> None:
    """Recheck a previously authenticated subject at the ordinary stream write lock."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Sync writers require an atomic transaction")
    if not _lock_existing_profile(user.id, user.clerk_user_id) or _is_frozen(
        _subject_fingerprint(user.clerk_user_id),
    ):
        raise FrozenOwner


def freeze_admitted_erasure_owner(*, job_id: UUID, owner_id: UUID, verified_subject: str) -> bool:
    """Record an internal, already-authorized job's fence on its exact owner.

    Not public admission. Does not create a job, resolve current credentials,
    purge data, or certify issuer completion. Public POST remains on hold.
    """
    with _locked_subject(verified_subject) as fingerprint:
        job = ErasureRequest.objects.select_for_update().filter(pk=job_id, user_id=owner_id).first()
        if job is None:
            return False
        if job.frozen_subject_sha256 == fingerprint:
            return True  # Replay after the original profile has been removed.
        if (job.frozen_subject_sha256 is not None or job.status != ErasureRequest.Status.PENDING
                or _is_frozen(fingerprint)):
            return False
        # Join the existing per-owner database change stream: earlier database
        # writers commit first, and later writers recheck the committed fence.
        if not _lock_existing_profile(owner_id, verified_subject):
            return False
        job.frozen_subject_sha256 = fingerprint
        job.save(update_fields=["frozen_subject_sha256", "updated_at"])
        return True
