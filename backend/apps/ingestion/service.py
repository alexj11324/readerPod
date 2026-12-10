import calendar
import re
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from html import unescape as html_unescape
from typing import Any
from urllib.parse import urljoin, urlsplit, urlunsplit
from uuid import UUID

import feedparser
import httpx
from django.db import transaction
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.extraction.models import ImportJob
from apps.extraction.security import UnsafeURLError, canonicalize_url, detect_source_type
from apps.extraction.service import SemanticHTMLParser
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.library.api import validate_safe_public_url
from apps.library.import_processing import article_has_stored_content
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo

MAX_BACKOFF_MINUTES = 24 * 60
ERROR_STATUS_FAILURE_THRESHOLD = 3
DEFAULT_USER_AGENT = "ReaderPodBot/0.2 (+https://readerpod.example/bot)"
MAX_FEED_RESPONSE_BYTES = 1024 * 1024
MAX_FEED_REDIRECT_HOPS = 5


class InvalidFeedError(ValueError):
    """Raised when a URL does not return a valid RSS/Atom feed."""


class FeedFetchError(RuntimeError):
    """Raised when fetching an RSS/Atom feed fails over HTTP/network."""

    def __init__(self, message: str, *, error_code: str = "fetch_failed") -> None:
        super().__init__(message)
        self.error_code = error_code


@dataclass(frozen=True)
class FetchedFeedResponse:
    status_code: int
    body: str = ""
    etag: str = ""
    last_modified: str = ""


FeedFetcher = Callable[[str, str, str], FetchedFeedResponse]


@dataclass(frozen=True)
class PollResult:
    status: str  # "ok" | "not_modified" | "error"
    entries_created: int = 0
    entries_skipped: int = 0
    new_import_jobs: list[dict[str, str]] | None = None
    error_code: str | None = None
    consecutive_failures: int = 0
    next_poll_at: datetime | None = None


def validate_feed_fetch_url(raw_url: str) -> str:
    """Validate SSRF safety while preserving the origin server's exact redirect path spelling."""
    validate_safe_public_url(raw_url, resolve_dns=True)
    parsed = urlsplit(raw_url)
    if parsed.username is not None or parsed.password is not None:
        raise UnsafeURLError("Feed URL must not embed credentials")
    return urlunsplit((parsed.scheme.lower(), parsed.netloc, parsed.path or "/", parsed.query, ""))


def default_feed_fetcher(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
    """Fetch an RSS/Atom feed with conditional headers, redirect SSRF checks, and a byte cap."""
    headers = {"User-Agent": DEFAULT_USER_AGENT, "Accept": "application/rss+xml, application/atom+xml, application/xml, text/xml"}
    if etag:
        headers["If-None-Match"] = etag
    if last_modified:
        headers["If-Modified-Since"] = last_modified

    try:
        current_url = validate_feed_fetch_url(url)
    except UnsafeURLError as exc:
        raise FeedFetchError(f"Unsafe feed URL: {exc}", error_code="unsafe_url") from exc

    try:
        with httpx.Client(timeout=10.0, follow_redirects=False) as client:
            response: httpx.Response | None = None
            for _hop in range(MAX_FEED_REDIRECT_HOPS + 1):
                with client.stream("GET", current_url, headers=headers) as resp:
                    if resp.status_code in {301, 302, 303, 307, 308} and resp.headers.get("location"):
                        try:
                            current_url = validate_feed_fetch_url(
                                urljoin(current_url, resp.headers["location"])
                            )
                        except UnsafeURLError as exc:
                            raise FeedFetchError(
                                f"Unsafe feed redirect: {exc}", error_code="unsafe_redirect"
                            ) from exc
                        continue

                    body = ""
                    if resp.status_code == 200:
                        chunks: list[bytes] = []
                        total = 0
                        for chunk in resp.iter_bytes(chunk_size=64 * 1024):
                            total += len(chunk)
                            if total > MAX_FEED_RESPONSE_BYTES:
                                raise FeedFetchError(
                                    f"Feed response exceeded {MAX_FEED_RESPONSE_BYTES} bytes",
                                    error_code="response_too_large",
                                )
                            chunks.append(chunk)
                        encoding = resp.encoding or "utf-8"
                        body = b"".join(chunks).decode(encoding, errors="replace")
                    response = resp
                    break
            else:
                raise FeedFetchError("Feed redirect limit exceeded", error_code="too_many_redirects")
    except httpx.TimeoutException as exc:
        raise FeedFetchError(f"Feed request timed out: {url}", error_code="timeout") from exc
    except httpx.HTTPError as exc:
        raise FeedFetchError(f"Feed request failed: {exc}", error_code="network_error") from exc

    assert response is not None
    return FetchedFeedResponse(
        status_code=response.status_code,
        body=body,
        etag=response.headers.get("ETag", ""),
        last_modified=response.headers.get("Last-Modified", ""),
    )


def compute_backoff_minutes(poll_interval_minutes: int, consecutive_failures: int) -> int:
    """Exponential backoff capped at MAX_BACKOFF_MINUTES (24h)."""
    base = max(1, poll_interval_minutes)
    exponent = max(1, consecutive_failures)
    return min(base * (2**exponent), MAX_BACKOFF_MINUTES)


def _parse_entry_published(entry: Any) -> datetime | None:
    struct_time = entry.get("published_parsed") or entry.get("updated_parsed")
    if not struct_time:
        return None
    try:
        ts = calendar.timegm(struct_time)
        return datetime.fromtimestamp(ts, tz=UTC)
    except (OverflowError, TypeError, ValueError):
        return None


def _extract_entry_authors(entry: Any) -> list[dict[str, str]]:
    authors: list[dict[str, str]] = []
    if entry.get("authors"):
        for a in entry.get("authors", []):
            name = (a.get("name") or "").strip() if isinstance(a, dict) else str(a).strip()
            if name:
                authors.append({"name": name})
    elif entry.get("author"):
        name = str(entry.get("author")).strip()
        if name:
            authors.append({"name": name})
    return authors


_UNSAFE_XML_DECL_RE = re.compile(r"<!DOCTYPE\b[\s\S]*?(?:\]\s*>|>)|<!ENTITY\b[^>]*>", re.IGNORECASE)
_HTML_TAG_RE = re.compile(r"<script[\s\S]*?</script>|<style[\s\S]*?</style>|<[^>]+>", re.IGNORECASE)
_RAW_URL_RE = re.compile(r"https?://\S+", re.IGNORECASE)
_CJK_CHAR_RE = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]")


def strip_unsafe_xml_declarations(raw_body: str) -> str:
    """Remove DOCTYPE/ENTITY declarations before XML parsing (Content G security contract)."""
    return _UNSAFE_XML_DECL_RE.sub("", raw_body or "")


_TRUNCATION_TEXT_SUFFIX_RE = re.compile(
    r"(?:\.\.\.|…|\[\.\.\.\]|\[…\]|\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*)\s*$",
    re.IGNORECASE,
)
_TRUNCATION_LINK_HTML_RE = re.compile(
    r"<a\b[^>]*>\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*\s*</a>\s*(?:</(?:p|div|span)>\s*)*$",
    re.IGNORECASE,
)


def has_truncation_signal(raw_html: str, plain_text: str) -> bool:
    """Detect explicit summary truncation markers (ellipsis, 查看全文, Read more)."""
    trimmed = (plain_text or "").strip()
    if not trimmed:
        return False
    if _TRUNCATION_TEXT_SUFFIX_RE.search(trimmed):
        return True
    if raw_html and _TRUNCATION_LINK_HTML_RE.search(raw_html.strip()):
        return True
    return False


def classify_body_completeness(
    content_html: str,
    content_text: str,
    summary_text: str,
) -> tuple[bool, str]:
    """
    Parity with Edge `feed-parser.ts`: classify feed entry body completeness as
    'full' | 'partial' | 'summary_only' | 'empty'. Never marks truncated content:encoded
    or summary-only RSS items as full.
    """
    c_text = (content_text or "").strip()
    s_text = (summary_text or "").strip()
    if c_text and has_truncation_signal(content_html, c_text):
        return False, ("partial" if len(c_text) >= 240 else "summary_only")
    if len(c_text) >= 120 and len(c_text) >= len(s_text):
        return True, "full"
    if c_text and not s_text:
        return False, ("partial" if len(c_text) >= 60 else "summary_only")
    if s_text:
        return False, "summary_only"
    return False, "empty"


def extract_visible_entry_text(entry: Any) -> tuple[str, bool, str]:
    """
    Prefer `content:encoded` / Atom `<content>` over `<summary>` when richer, strip HTML
    markup and raw URLs so word_count reflects visible body prose (Content G — Issue #38).
    Returns `(plain_text, has_full_content, content_html)`.
    """
    content_html = ""
    raw_content = entry.get("content")
    if isinstance(raw_content, list):
        for part in raw_content:
            if isinstance(part, dict) and part.get("value"):
                candidate = str(part.get("value") or "").strip()
                if len(candidate) > len(content_html):
                    content_html = candidate
    summary_html = str(entry.get("summary") or entry.get("description") or "").strip()

    def _clean(html_or_text: str) -> str:
        text = html_unescape(_HTML_TAG_RE.sub(" ", html_or_text))
        return " ".join(text.split()).strip()

    content_text = _clean(content_html) if content_html else ""
    summary_text = _clean(summary_html) if summary_html else ""
    has_full, _completeness = classify_body_completeness(content_html, content_text, summary_text)
    primary = content_text if len(content_text) >= len(summary_text) else summary_text
    return primary, has_full, content_html


def count_visible_prose_words(text: str) -> int:
    """Count visible prose words excluding raw URL strings (parity with Edge feed/newsletter parser)."""
    if not text:
        return 0
    without_urls = _RAW_URL_RE.sub(" ", text)
    cjk_count = len(_CJK_CHAR_RE.findall(without_urls))
    non_cjk = _CJK_CHAR_RE.sub(" ", without_urls)
    latin_words = sum(1 for tok in non_cjk.split() if any(ch.isalnum() for ch in tok))
    return latin_words + (cjk_count + 1) // 2


def _persist_full_feed_entry_content(
    article: CanonicalArticle,
    *,
    content_html: str,
    canonical_url: str,
    title: str,
    author_names: list[str],
    source_type: str,
) -> bool:
    """Persist verified full RSS/Atom body through the shared semantic parser + Markdown repository."""
    if not content_html or article_has_stored_content(article):
        return article_has_stored_content(article)

    parsed_doc = SemanticHTMLParser().parse(
        html=content_html,
        base_url=canonical_url,
        metadata={
            "title": title,
            "author": author_names[0] if author_names else "",
        },
        source_type=source_type,
    )
    if not parsed_doc.blocks:
        return False

    article_content_repo.write_article_content(
        article,
        blocks=[block.to_dict() for block in parsed_doc.blocks],
        detected_language=parsed_doc.detected_language or "en",
        save_article=False,
    )
    article.title = title or parsed_doc.title or article.title
    article.word_count = parsed_doc.word_count
    article.detected_language = parsed_doc.detected_language or "en"
    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.fallback_reason = None
    article.save(
        update_fields=[
            "title",
            "word_count",
            "detected_language",
            "access_state",
            "fallback_reason",
            "r2_content_key",
            "content_json",
            "content_format",
            "r2_markdown_key",
            "r2_sidecar_key",
            "content_sha256",
            "updated_at",
        ]
    )
    return True


def _ingest_parsed_entries(
    feed: FeedSource,
    parsed: Any,
    subscriptions: list[FeedSubscription],
    *,
    import_jobs_out: list[dict[str, str]] | None = None,
) -> tuple[int, int]:
    entries_created = 0
    entries_skipped = 0

    feed_meta = getattr(parsed, "feed", {}) or {}
    feed_base = (feed_meta.get("link") or feed.canonical_feed_url or "").strip()

    for entry in getattr(parsed, "entries", []):
        raw_link = (entry.get("link") or "").strip()
        if not raw_link:
            guid = (entry.get("id") or "").strip()
            if guid.startswith(("http://", "https://")):
                raw_link = guid
        if not raw_link:
            continue
        if feed_base and not raw_link.startswith(("http://", "https://")):
            raw_link = urljoin(feed_base, raw_link)
        try:
            safe_link = validate_safe_public_url(raw_link, resolve_dns=False)
            canonical_url, url_hash = canonicalize_url(safe_link)
        except UnsafeURLError:
            continue

        title = html_unescape(_HTML_TAG_RE.sub(" ", str(entry.get("title") or canonical_url))).strip()
        title = " ".join(title.split()) or canonical_url
        visible_text, has_full, content_html = extract_visible_entry_text(entry)
        word_count = count_visible_prose_words(visible_text)
        published_at = _parse_entry_published(entry)
        authors = _extract_entry_authors(entry)
        source_type = detect_source_type(canonical_url)

        article, _ = CanonicalArticle.objects.get_or_create(
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            url_hash=url_hash,
            defaults={
                "source_type": source_type,
                "canonical_url": canonical_url,
                "owner_user": None,
                "source_domain": urlsplit(canonical_url).hostname or "",
                "title": title,
                "authors": authors,
                "published_at": published_at,
                "detected_language": "en",
                "access_state": (
                    CanonicalArticle.AccessState.PUBLIC_FULL
                    if has_full
                    else CanonicalArticle.AccessState.PARTIAL_EXTRACTION
                ),
                "word_count": word_count,
            },
        )

        full_content_persisted = False
        if has_full:
            full_content_persisted = _persist_full_feed_entry_content(
                article,
                content_html=content_html,
                canonical_url=canonical_url,
                title=title,
                author_names=[a["name"] for a in authors if a.get("name")],
                source_type=source_type,
            )

        if has_full and not full_content_persisted and not article_has_stored_content(article):
            article.access_state = CanonicalArticle.AccessState.PARTIAL_EXTRACTION
            article.save(update_fields=["access_state", "updated_at"])

        for sub in subscriptions:
            _item, created = LibraryItem.objects.get_or_create(
                user=sub.user,
                article=article,
                defaults={
                    "state": LibraryItem.State.INBOX,
                    "saved_via": LibraryItem.SavedVia.RSS,
                    "import_status": (
                        LibraryItem.ImportStatus.READY
                        if full_content_persisted
                        else LibraryItem.ImportStatus.QUEUED
                    ),
                },
            )
            if created:
                entries_created += 1
            else:
                entries_skipped += 1

            if import_jobs_out is not None and not article_has_stored_content(article):
                idempotency_key = f"rss:{feed.id}:{url_hash}"[:128]
                job, job_created = ImportJob.objects.get_or_create(
                    user=sub.user,
                    idempotency_key=idempotency_key,
                    defaults={
                        "submitted_url": canonical_url,
                        "source_type": source_type,
                        "status": ImportJob.Status.QUEUED,
                    },
                )
                active_statuses = {
                    ImportJob.Status.QUEUED,
                    ImportJob.Status.FETCHING,
                    ImportJob.Status.PARSING,
                }
                already_listed = any(
                    existing["job_id"] == str(job.id) for existing in import_jobs_out
                )
                if (job_created or job.status in active_statuses) and not already_listed:
                    import_jobs_out.append(
                        {
                            "job_id": str(job.id),
                            "url": canonical_url,
                            "user_id": str(sub.user.id),
                            "source_type": source_type,
                        }
                    )

    return entries_created, entries_skipped


def _apply_poll_failure(feed: FeedSource, *, error_code: str, now: datetime) -> PollResult:
    feed.consecutive_failures += 1
    feed.last_error_code = error_code
    feed.last_polled_at = now
    backoff = compute_backoff_minutes(feed.poll_interval_minutes, feed.consecutive_failures)
    feed.next_poll_at = now + timedelta(minutes=backoff)
    feed.save(
        update_fields=[
            "consecutive_failures",
            "last_error_code",
            "last_polled_at",
            "next_poll_at",
        ]
    )

    if feed.consecutive_failures >= ERROR_STATUS_FAILURE_THRESHOLD:
        FeedSubscription.objects.filter(
            feed=feed, status=FeedSubscription.Status.ACTIVE
        ).update(status=FeedSubscription.Status.ERROR)

    return PollResult(
        status="error",
        error_code=error_code,
        consecutive_failures=feed.consecutive_failures,
        next_poll_at=feed.next_poll_at,
    )


def poll_feed_source(
    feed: FeedSource,
    *,
    fetcher: FeedFetcher | None = None,
    now: datetime | None = None,
    create_import_jobs: bool = False,
) -> PollResult:
    """Poll a FeedSource with ETag/Last-Modified, deduplicate entries into Inbox, and backoff on failures."""
    current_time = now or timezone.now()
    fetch_fn = fetcher or default_feed_fetcher

    try:
        validate_safe_public_url(feed.canonical_feed_url, resolve_dns=False)
    except UnsafeURLError:
        return _apply_poll_failure(feed, error_code="unsafe_url", now=current_time)

    try:
        response = fetch_fn(feed.canonical_feed_url, feed.etag, feed.last_modified)
    except FeedFetchError as exc:
        return _apply_poll_failure(feed, error_code=exc.error_code, now=current_time)
    except (OSError, RuntimeError, ValueError):
        return _apply_poll_failure(feed, error_code="fetch_exception", now=current_time)

    if response.status_code == 304:
        with transaction.atomic():
            feed.consecutive_failures = 0
            feed.last_error_code = ""
            feed.last_polled_at = current_time
            feed.next_poll_at = current_time + timedelta(minutes=feed.poll_interval_minutes)
            feed.save(
                update_fields=[
                    "consecutive_failures",
                    "last_error_code",
                    "last_polled_at",
                    "next_poll_at",
                ]
            )
            FeedSubscription.objects.filter(
                feed=feed, status=FeedSubscription.Status.ERROR
            ).update(status=FeedSubscription.Status.ACTIVE)
        return PollResult(
            status="not_modified",
            entries_created=0,
            entries_skipped=0,
            consecutive_failures=0,
            next_poll_at=feed.next_poll_at,
        )

    if response.status_code >= 400 or response.status_code < 200:
        return _apply_poll_failure(
            feed, error_code=f"http_{response.status_code}", now=current_time
        )

    parsed = feedparser.parse(strip_unsafe_xml_declarations(response.body))
    feed_meta = getattr(parsed, "feed", {}) or {}
    feed_title = (feed_meta.get("title") or "").strip()
    entries = getattr(parsed, "entries", [])
    if getattr(parsed, "bozo", False) and not feed_title and not entries:
        return _apply_poll_failure(feed, error_code="invalid_feed", now=current_time)

    with transaction.atomic():
        if feed_title:
            feed.title = feed_title[:255]
        site_url = (feed_meta.get("link") or "").strip()
        if site_url:
            feed.site_url = site_url
        if response.etag:
            feed.etag = response.etag[:255]
        if response.last_modified:
            feed.last_modified = response.last_modified[:255]

        feed.consecutive_failures = 0
        feed.last_error_code = ""
        feed.last_polled_at = current_time
        feed.next_poll_at = current_time + timedelta(minutes=feed.poll_interval_minutes)
        feed.save(
            update_fields=[
                "title",
                "site_url",
                "etag",
                "last_modified",
                "consecutive_failures",
                "last_error_code",
                "last_polled_at",
                "next_poll_at",
            ]
        )

        FeedSubscription.objects.filter(
            feed=feed, status=FeedSubscription.Status.ERROR
        ).update(status=FeedSubscription.Status.ACTIVE)

        active_subs = list(
            FeedSubscription.objects.select_related("user").filter(
                feed=feed, status=FeedSubscription.Status.ACTIVE
            )
        )
        import_jobs: list[dict[str, str]] = []
        created_count, skipped_count = _ingest_parsed_entries(
            feed,
            parsed,
            active_subs,
            import_jobs_out=import_jobs if create_import_jobs else None,
        )

    return PollResult(
        status="ok",
        entries_created=created_count,
        entries_skipped=skipped_count,
        new_import_jobs=import_jobs if create_import_jobs else None,
        consecutive_failures=0,
        next_poll_at=feed.next_poll_at,
    )


def subscribe_user_to_feed(
    user: UserProfile,
    feed_url: str,
    *,
    fetcher: FeedFetcher | None = None,
    now: datetime | None = None,
) -> FeedSubscription:
    """Validate and subscribe a user to an RSS/Atom feed, ingesting initial entries into Inbox."""
    safe_url = validate_safe_public_url(feed_url, resolve_dns=False)
    canonical_feed_url, _ = canonicalize_url(safe_url)
    current_time = now or timezone.now()

    feed = FeedSource.objects.filter(canonical_feed_url=canonical_feed_url).first()
    parsed: Any = None
    response: FetchedFeedResponse | None = None

    if feed is None:
        fetch_fn = fetcher or default_feed_fetcher
        response = fetch_fn(canonical_feed_url, "", "")
        if response.status_code != 200:
            raise FeedFetchError(
                f"Feed returned HTTP {response.status_code}",
                error_code=f"http_{response.status_code}",
            )
        parsed = feedparser.parse(strip_unsafe_xml_declarations(response.body))
        feed_meta = getattr(parsed, "feed", {}) or {}
        feed_title = (feed_meta.get("title") or "").strip()
        entries = getattr(parsed, "entries", [])
        if getattr(parsed, "bozo", False) and not feed_title and not entries:
            raise InvalidFeedError("URL did not return a valid RSS or Atom feed.")
        if not feed_title and not entries:
            raise InvalidFeedError("Feed is empty or not a recognized RSS/Atom document.")

    with transaction.atomic():
        if feed is None:
            feed_meta = getattr(parsed, "feed", {}) or {}
            feed = FeedSource.objects.create(
                canonical_feed_url=canonical_feed_url,
                title=(feed_meta.get("title") or canonical_feed_url).strip()[:255],
                site_url=(feed_meta.get("link") or "").strip(),
                etag=(response.etag if response else "")[:255],
                last_modified=(response.last_modified if response else "")[:255],
                last_polled_at=current_time,
                next_poll_at=current_time + timedelta(minutes=60),
            )

        subscription, _ = FeedSubscription.objects.get_or_create(
            user=user,
            feed=feed,
            defaults={"status": FeedSubscription.Status.ACTIVE},
        )
        subscription.feed = feed

        if parsed is not None:
            _ingest_parsed_entries(feed, parsed, [subscription])

    return subscription


def unsubscribe_user_from_feed(user: UserProfile, subscription_id: UUID) -> bool:
    """Unsubscribe from a feed while preserving all existing Queue/Archive/Library items."""
    deleted_count, _ = FeedSubscription.objects.filter(id=subscription_id, user=user).delete()
    return deleted_count > 0
