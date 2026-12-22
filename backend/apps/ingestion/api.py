from datetime import datetime
from typing import Annotated, Any, Literal
from uuid import UUID

from django.db.models import F
from ninja import Query, Router, Schema, Status

from apps.accounts.models import UserProfile
from apps.extraction.security import UnsafeURLError
from apps.ingestion.models import FeedSourceArticle, FeedSubscription
from apps.ingestion.service import (
    FeedCadenceTier,
    FeedFetchError,
    FeedRouteKind,
    FeedSubscriptionLimitExceeded,
    InvalidFeedError,
    get_user_feed_subscription_limit,
    resolve_feed_cadence,
    resolve_feed_cadences_by_id,
    subscribe_user_to_feed,
    unsubscribe_user_from_feed,
)
from apps.library.api import (
    ArticleSummarySchema,
    ErrorResponseSchema,
    ImportStatusLiteral,
    LibraryStateLiteral,
    _serialize_article,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import is_failed_fetch

router = Router(tags=["feeds"])

FeedStatusLiteral = Literal["active", "paused", "error"]
FeedRouteKindLiteral = Literal["direct", "rsshub"]
FeedCadenceTierLiteral = Literal["free", "pro"]
MembershipTierLiteral = Literal["free", "plus", "pro", "trial"]


class FeedSubscriptionLimitErrorSchema(Schema):
    code: str
    message: str
    tier: MembershipTierLiteral
    current_count: int
    limit: int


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
    subscription_limit: int | None = None


class SubscribeFeedRequestSchema(Schema):
    feed_url: str


class FeedSubscriptionArticleSchema(Schema):
    article: ArticleSummarySchema
    feed_source_id: UUID
    published_at: datetime | None = None
    discovered_at: datetime
    library_item_id: UUID | None = None
    state: LibraryStateLiteral | None = None
    import_status: ImportStatusLiteral | None = None
    saved_at: datetime | None = None
    is_completed: bool | None = None


class FeedSubscriptionArticlesResponseSchema(Schema):
    subscription_id: UUID
    feed_source_id: UUID
    feed_url: str
    title: str
    articles: list[FeedSubscriptionArticleSchema]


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
    _, subscription_limit = get_user_feed_subscription_limit(user)
    return Status(
        200,
        FeedSubscriptionListResponseSchema(
            subscriptions=[
                _serialize_subscription(sub, cadence=cadences.get(sub.feed_id))
                for sub in subs
            ],
            subscription_limit=subscription_limit,
        ),
    )


@router.post(
    "/subscriptions",
    response={
        201: FeedSubscriptionSchema,
        402: FeedSubscriptionLimitErrorSchema,
        422: ErrorResponseSchema,
    },
    operation_id="subscribeFeed",
)
def subscribe_feed(request: Any, payload: SubscribeFeedRequestSchema):
    user = _get_current_user(request)
    try:
        sub = subscribe_user_to_feed(user=user, feed_url=payload.feed_url)
    except FeedSubscriptionLimitExceeded as exc:
        return Status(
            402,
            FeedSubscriptionLimitErrorSchema(
                code=exc.error_code,
                message=str(exc),
                tier=exc.tier,
                current_count=exc.current_count,
                limit=exc.limit,
            ),
        )
    except (UnsafeURLError, InvalidFeedError, FeedFetchError) as exc:
        code = getattr(exc, "error_code", "invalid_feed")
        return Status(422, ErrorResponseSchema(code=code, message=str(exc)))

    return Status(201, _serialize_subscription(sub, cadence=resolve_feed_cadence(sub.feed)))


@router.get(
    "/subscriptions/{subscription_id}/articles",
    response={200: FeedSubscriptionArticlesResponseSchema, 404: ErrorResponseSchema},
    operation_id="listFeedSubscriptionArticles",
)
def list_feed_subscription_articles(
    request: Any,
    subscription_id: UUID,
    limit: Annotated[int, Query(ge=1, le=100)] = 50,
):
    user = _get_current_user(request)
    sub = (
        FeedSubscription.objects.select_related("feed")
        .filter(id=subscription_id, user=user)
        .first()
    )
    if sub is None:
        return Status(
            404, ErrorResponseSchema(code="not_found", message="Feed subscription not found.")
        )

    links = list(
        FeedSourceArticle.objects.select_related("article")
        .defer("article__content_json")
        .filter(
            feed_id=sub.feed_id,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__owner_user__isnull=True,
        )
        .order_by(F("published_at").desc(nulls_last=True), "-discovered_at")[:limit]
    )

    article_ids = [link.article_id for link in links]
    items_by_article_id: dict[UUID, LibraryItem] = {}
    if article_ids:
        items_by_article_id = {
            item.article_id: item
            for item in LibraryItem.objects.filter(
                user=user,
                article_id__in=article_ids,
            ).only(
                "id",
                "article_id",
                "state",
                "import_status",
                "saved_at",
                "progress_ratio",
                "read_completed",
            )
        }

    ambiguous_failed_ids = [
        link.article_id
        for link in links
        if is_failed_fetch(link.article.access_state, link.article.fallback_reason)
        and not (link.article.r2_markdown_key or link.article.r2_content_key)
    ]
    json_ids: set[UUID] = (
        set(
            CanonicalArticle.objects.filter(
                pk__in=ambiguous_failed_ids,
                content_json__isnull=False,
            ).values_list("pk", flat=True)
        )
        if ambiguous_failed_ids
        else set()
    )

    serialized_articles: list[FeedSubscriptionArticleSchema] = []
    for link in links:
        owner_item = items_by_article_id.get(link.article_id)
        serialized_articles.append(
            FeedSubscriptionArticleSchema(
                article=_serialize_article(link.article, json_ids),
                feed_source_id=sub.feed_id,
                published_at=link.published_at,
                discovered_at=link.discovered_at,
                library_item_id=owner_item.id if owner_item is not None else None,
                state=owner_item.state if owner_item is not None else None,  # type: ignore[arg-type]
                import_status=owner_item.import_status if owner_item is not None else None,  # type: ignore[arg-type]
                saved_at=owner_item.saved_at if owner_item is not None else None,
                is_completed=owner_item.is_completed if owner_item is not None else None,
            )
        )

    return Status(
        200,
        FeedSubscriptionArticlesResponseSchema(
            subscription_id=sub.id,
            feed_source_id=sub.feed_id,
            feed_url=sub.feed.canonical_feed_url,
            title=sub.feed.title or sub.feed.canonical_feed_url,
            articles=serialized_articles,
        ),
    )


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
