"""Owner-scoped foreground observations shared by Recently Read and Discover."""

from django.db.models import Exists, F, OuterRef, Q

from apps.library.models import CanonicalArticle, LibraryItem
from apps.sync.models import ReadingHistoryEvent


def verified_read_visits(user):
    return ReadingHistoryEvent.objects.filter(
        user=user, verified_article__isnull=False,
        event_type__in=[ReadingHistoryEvent.EventType.READ_SESSION, ReadingHistoryEvent.EventType.COMPLETED],
    )


def discover_recent_visits(user):
    """Genuine written visits, strictly newer than any surviving explicit unread fence.

    Legacy or rollback unread revisions with no matching fence still override
    retained history. We do not substitute a seek's mutable observed timestamp.
    No time-based expiry is imposed on the first-screen rule.
    """
    unread_blocks = LibraryItem.objects.filter(
        user=user, article_id=OuterRef("verified_article_id"), read_revision__gt=0, read_completed=False,
    ).filter(
        Q(marked_unread_at__isnull=True) | Q(marked_unread_revision__isnull=True)
        | ~Q(marked_unread_revision=F("read_revision"))
        | Q(marked_unread_at__gte=OuterRef("occurred_at"))
    )
    return verified_read_visits(user).filter(
        duration_seconds__gte=15,
        verified_article__owner_user__isnull=True,
        verified_article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
    ).exclude(
        verified_article__source_type__in=[CanonicalArticle.SourceType.PODCAST, CanonicalArticle.SourceType.YOUTUBE],
    ).filter(~Exists(unread_blocks))
