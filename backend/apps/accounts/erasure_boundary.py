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
    subject: str, *, email: str = "", provision_profile: bool = True,
) -> UserProfile | None:
    if not isinstance(subject, str) or not 1 <= len(subject) <= 128:
        return None
    try:
        with owner_grant(subject):
            if not provision_profile:
                return UserProfile.objects.filter(clerk_user_id=subject).first()
            profile, _ = UserProfile.objects.get_or_create(
                clerk_user_id=subject, defaults={"email": email},
            )
            return profile
    except FrozenOwner:
        return None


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
                or not UserProfile.objects.filter(id=owner_id, clerk_user_id=verified_subject).exists()
                or _is_frozen(fingerprint)):
            return False
        job.frozen_subject_sha256 = fingerprint
        job.save(update_fields=["frozen_subject_sha256", "updated_at"])
        return True
