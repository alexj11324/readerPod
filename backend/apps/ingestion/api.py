from datetime import datetime
from typing import Any, Literal
from uuid import UUID

from ninja import Router, Schema, Status

from apps.accounts.models import UserProfile
from apps.extraction.security import UnsafeURLError
from apps.ingestion.models import FeedSubscription
from apps.ingestion.service import (
    FeedCadenceTier,
    FeedFetchError,
    FeedRouteKind,
    InvalidFeedError,
    resolve_feed_cadence,
    resolve_feed_cadences_by_id,
    subscribe_user_to_feed,
    unsubscribe_user_from_feed,
)
from apps.library.api import ErrorResponseSchema

router = Router(tags=["feeds"])

FeedStatusLiteral = Literal["active", "paused", "error"]
FeedRouteKindLiteral = Literal["direct", "rsshub"]
FeedCadenceTierLiteral = Literal["free", "pro"]


class FeedSubscriptionSchema(Schema):
    id: UUID
    feed_url: str
    title: str
    status: FeedStatusLiteral
    last_error_code: str | None = None
    feed_source_id: UUID | None = None
    site_url: str | None = None
    route_kind: FeedRouteKindLiteral | None = None
    poll_cadence_tier: FeedCadenceTierLiteral | None = None
    poll_interval_minutes: int | None = None
    last_polled_at: datetime | None = None
    next_poll_at: datetime | None = None
    consecutive_failures: int = 0


class FeedSubscriptionListResponseSchema(Schema):
    subscriptions: list[FeedSubscriptionSchema]


class SubscribeFeedRequestSchema(Schema):
    feed_url: str


def _get_current_user(request: Any) -> UserProfile:
    user = getattr(request, "auth", None)
    if not isinstance(user, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return user


def _serialize_subscription(
    sub: FeedSubscription,
    *,
    cadence: tuple[FeedCadenceTier, FeedRouteKind, int] | None = None,
) -> FeedSubscriptionSchema:
    resolved_tier, resolved_route_kind, resolved_interval = (
        cadence if cadence is not None else resolve_feed_cadence(sub.feed)
    )
    return FeedSubscriptionSchema(
        id=sub.id,
        feed_url=sub.feed.canonical_feed_url,
        title=sub.feed.title or sub.feed.canonical_feed_url,
        status=sub.status,  # type: ignore[arg-type]
        last_error_code=sub.feed.last_error_code or None,
        feed_source_id=sub.feed_id,
        site_url=sub.feed.site_url or None,
        route_kind=resolved_route_kind,
        poll_cadence_tier=resolved_tier,
        poll_interval_minutes=resolved_interval,
        last_polled_at=sub.feed.last_polled_at,
        next_poll_at=sub.feed.next_poll_at,
        consecutive_failures=sub.feed.consecutive_failures,
    )


@router.get(
    "/subscriptions",
    response={200: FeedSubscriptionListResponseSchema},
    operation_id="listFeedSubscriptions",
)
def list_feed_subscriptions(request: Any):
    user = _get_current_user(request)
    subs = list(
        FeedSubscription.objects.select_related("feed")
        .filter(user=user)
        .order_by("-created_at")
    )
    cadences = resolve_feed_cadences_by_id([sub.feed for sub in subs])
    return Status(
        200,
        FeedSubscriptionListResponseSchema(
            subscriptions=[
                _serialize_subscription(sub, cadence=cadences.get(sub.feed_id))
                for sub in subs
            ]
        ),
    )


@router.post(
    "/subscriptions",
    response={201: FeedSubscriptionSchema, 422: ErrorResponseSchema},
    operation_id="subscribeFeed",
)
def subscribe_feed(request: Any, payload: SubscribeFeedRequestSchema):
    user = _get_current_user(request)
    try:
        sub = subscribe_user_to_feed(user=user, feed_url=payload.feed_url)
    except (UnsafeURLError, InvalidFeedError, FeedFetchError) as exc:
        code = getattr(exc, "error_code", "invalid_feed")
        return Status(422, ErrorResponseSchema(code=code, message=str(exc)))

    return Status(201, _serialize_subscription(sub, cadence=resolve_feed_cadence(sub.feed)))


@router.delete(
    "/subscriptions/{subscription_id}",
    response={204: None, 404: ErrorResponseSchema},
    operation_id="unsubscribeFeed",
)
def unsubscribe_feed(request: Any, subscription_id: UUID):
    user = _get_current_user(request)
    deleted = unsubscribe_user_from_feed(user=user, subscription_id=subscription_id)
    if not deleted:
        return Status(
            404, ErrorResponseSchema(code="not_found", message="Feed subscription not found.")
        )
    return Status(204, None)
