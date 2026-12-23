"""Multi-source content acquisition, semantic parsing, access-state classification, and routing.

Implements ADR 0005 strict separation:
  Fetcher (DirectHTTPFetcher / FirecrawlProvider)
    -> Parser (SemanticHTMLParser / WeChat cleaner / Markdown fallback -> ContentBlock via locators.py)
    -> Access-State Classifier (never equates HTTP 200 with public_full)
    -> Multi-source Router (web, x_post, x_article, wechat, youtube, podcast)
"""

from __future__ import annotations

import html as html_lib
import json
import os
import re
import time
from contextlib import nullcontext
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import TYPE_CHECKING, Any, Literal, Protocol, runtime_checkable
from urllib.parse import parse_qs, parse_qsl, urlencode, urljoin, urlsplit

import httpx

if TYPE_CHECKING:
    from bs4 import BeautifulSoup, Tag

from apps.core.provider_governance import (
    PaidFallbackNotApprovedError,
    TranscriptAvailabilityState,
    assert_billing_allowed,
)
from apps.extraction.locators import ContentBlock, build_content_blocks
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.extraction.transcripts import (
    ResolvedTranscript,
    TranscriptResolver,
    TranscriptTrack,
    normalize_language_tag,
)

MAX_RESPONSE_BYTES = 5 * 1024 * 1024  # 5 MiB safety cap
MAX_REDIRECT_HOPS = 5

UNSUPPORTED_MIME_PREFIXES = (
    "application/pdf",
    "application/epub+zip",
    "application/octet-stream",
    "application/zip",
    "audio/",
    "video/",
    "image/",
)
UNSUPPORTED_EXTENSIONS = (
    ".pdf",
    ".epub",
    ".zip",
    ".mp3",
    ".m4a",
    ".wav",
    ".ogg",
    ".aac",
    ".mp4",
    ".mov",
    ".webm",
    ".png",
    ".jpg",
    ".jpeg",
)

PAYWALL_TEXT_MARKERS = (
    "subscribe to continue reading",
    "already a subscriber",
    "sign in to continue reading",
    "log in to continue reading",
    "this post is for paid subscribers",
    "for paid subscribers only",
    "members-only story",
    "member-only story",
    "create a free account to continue",
    "you have reached your article limit",
    "you've reached your limit",
    "unlock this article",
    "become a member to read",
    "subscribe now to keep reading",
)

# Mirrors Edge Worker `PUBLIC_PAYWALL_PHRASE_RE` in infra/workers/extract.ts
PUBLIC_PAYWALL_PHRASE_RE = re.compile(
    r"\b(?:subscribe|sign in|register|log in)(?:\s+[^\s.,;!?]+){0,7}\s+to\s+"
    r"(?:(?:continue|keep|finish)\s+(?:reading|read)|read\s+(?:the\s+)?(?:full|rest|entire)\b)"
    r"|\bsubscribers?\s+only\b"
    r"|\bunlock\s+(?:the|this)\s+(?:full\s+)?article\b"
    r"|\b(?:sign in|log in|register)(?:\s+[^\s.,;!?]+){0,7}\s+to\s+(?:continue|keep|finish|read)\b",
    re.IGNORECASE,
)
_PAYWALL_DOM_BANNER_SELECTOR = '.paywall, .paywall-banner, [data-paywall="true"]'
_PAID_ACCESS_META_NAMES = (
    "article.access",
    "article:access",
    "lp.article:access",
    "article:content_tier",
    "article.content_tier",
)
_PAID_ACCESS_META_VALUE_RE = re.compile(
    r"(?:^|[^a-z])(?:paid|subscriber|subscribers|premium|metered|locked)(?:$|[^a-z])",
    re.IGNORECASE,
)

COOKIE_OR_JS_WALL_MARKERS = (
    "please enable javascript",
    "enable javascript and cookies",
    "javascript is required",
    "checking your browser before accessing",
    "just a moment...",
    "verify you are human",
    "accept all cookies to continue",
    "we value your privacy",
    "please turn javascript on",
    "browser does not support javascript",
)

WECHAT_BOILERPLATE_SELECTORS = (
    "#js_pc_qr_code",
    ".qr_code_pc",
    ".qr_code_pc_outer",
    "#js_tags",
    "#content_bottom_area",
    ".rich_media_tool",
    ".rich_media_extra",
    ".original_area_primary",
    ".like_area",
    ".reward_area",
    ".function_mod",
    ".weui-msg",
)

WECHAT_BOILERPLATE_PHRASES = (
    "长按识别二维码",
    "扫描二维码",
    "点击上方蓝字",
    "关注公众号",
    "阅读原文",
    "喜欢此内容的人还喜欢",
    "往期推荐",
    "点赞",
    "在看",
    "分享收藏",
    "星标公众号",
    "设为星标",
)

X_INTERNAL_HOSTS = frozenset(
    {
        "x.com",
        "www.x.com",
        "twitter.com",
        "www.twitter.com",
        "mobile.twitter.com",
        "pic.twitter.com",
        "t.co",
    }
)

_CJK_CHAR_RE = re.compile(r"[\u4e00-\u9fff]")
_WORD_RE = re.compile(r"[A-Za-z0-9_]+|[\u4e00-\u9fff]")


def _count_words(text: str) -> int:
    """Count words for both Latin and CJK text (each CJK ideograph counts as 1 token)."""
    return len(_WORD_RE.findall(text))


def _detect_language(html_lang: str | None, text_sample: str) -> str:
    if html_lang and html_lang.strip():
        return normalize_language_tag(html_lang, default="en")
    cjk_count = len(_CJK_CHAR_RE.findall(text_sample))
    if cjk_count >= 12 and cjk_count / max(len(text_sample), 1) > 0.15:
        return "zh-Hans"
    return "en"


def _is_unsupported_url_or_mime(url: str, content_type: str) -> bool:
    ct = (content_type or "").split(";", 1)[0].strip().lower()
    if any(ct.startswith(prefix) for prefix in UNSUPPORTED_MIME_PREFIXES):
        return True
    path = urlsplit(url).path.lower()
    return any(path.endswith(ext) for ext in UNSUPPORTED_EXTENSIONS)


def extract_youtube_video_id(url: str) -> str | None:
    """Extract normalized 11-char YouTube video ID from watch/youtu.be/shorts/embed URLs."""
    parsed = urlsplit(url)
    host = (parsed.hostname or "").lower()
    path_parts = [p for p in parsed.path.split("/") if p]
    if host == "youtu.be" and path_parts:
        return path_parts[0]
    if host in {"youtube.com", "www.youtube.com", "m.youtube.com"}:
        qs = parse_qs(parsed.query)
        if qs.get("v"):
            return qs["v"][0]
        if len(path_parts) >= 2 and path_parts[0] in {"shorts", "embed", "live"}:
            return path_parts[1]
    return None


def extract_podcast_media_id(url: str) -> str | None:
    """Normalize Apple Podcasts or Spotify Podcast episode URLs to an external_media_id."""
    parsed = urlsplit(url)
    host = (parsed.hostname or "").lower()
    path_parts = [p for p in parsed.path.split("/") if p]
    if host == "open.spotify.com" and len(path_parts) >= 2 and path_parts[0] == "episode":
        return f"spotify:episode:{path_parts[1]}"
    if host == "podcasts.apple.com":
        show_id = next((p for p in path_parts if p.startswith("id") and p[2:].isdigit()), None)
        qs = parse_qs(parsed.query)
        episode_id = qs.get("i", [None])[0]
        if show_id and episode_id:
            return f"apple:{show_id}:{episode_id}"
        if show_id:
            return f"apple:{show_id}"
    return None


# ---------------------------------------------------------------------------
# Fetcher Layer
# ---------------------------------------------------------------------------


@dataclass
class FetchedDocument:
    """Raw output of the Fetcher stage before parsing or access-state classification."""

    url: str
    canonical_url: str
    source_domain: str
    status_code: int
    content_type: str = "text/html"
    html: str = ""
    markdown: str | None = None
    metadata: dict[str, Any] = field(default_factory=dict)
    provider_used: str = "defuddle"
    outbound_links: list[str] = field(default_factory=list)
    error_category: str | None = None
    latency_ms: int = 0
    cost_units: float = 0.0
    paywall_policy: str = "open_web"
    is_paywall_allowlisted: bool = False
    authorized: bool = False
    transcript_tracks: list[TranscriptTrack] = field(default_factory=list)
    audio_url: str | None = None
    audio_lawfully_accessible: bool = False


@runtime_checkable
class ContentAcquisitionProvider(Protocol):
    """Narrow content acquisition interface (ADR 0005)."""

    provider_name: str

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument: ...


def _provider_source_status(payload: Any, status: Any) -> int:
    """An invalid source result uses the same no-response status as a transport failure."""
    if isinstance(status, str) and len(status) == 3 and status.isascii() and status.isdecimal():
        status = int(status)
    if not isinstance(status, int) or not 100 <= status < 600:
        return 0
    if status >= 300:
        return status
    return status if isinstance(payload, dict) and payload.get("success", True) is True else 0


class DirectHTTPFetcher:
    """Low-cost primary HTTP fetcher with SSRF guards, redirect hop limits, and size caps."""

    provider_name = "defuddle"

    def __init__(
        self,
        *,
        client: httpx.Client | None = None,
        resolve_dns: bool = False,
        max_bytes: int = MAX_RESPONSE_BYTES,
        max_redirects: int = MAX_REDIRECT_HOPS,
    ) -> None:
        self._client = client
        self.resolve_dns = resolve_dns
        self.max_bytes = max_bytes
        self.max_redirects = max_redirects

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument:
        started = time.monotonic()
        current_url = assert_safe_public_url(url, resolve_dns=self.resolve_dns)
        domain = (urlsplit(current_url).hostname or "").lower()

        if _is_unsupported_url_or_mime(current_url, ""):
            return FetchedDocument(
                url=url,
                canonical_url=current_url,
                source_domain=domain,
                status_code=200,
                content_type="application/octet-stream",
                provider_used=self.provider_name,
                error_category="unsupported_mime",
                latency_ms=int((time.monotonic() - started) * 1000),
            )

        client_cm = (
            nullcontext(self._client)
            if self._client is not None
            else httpx.Client(
                timeout=timeout_seconds,
                follow_redirects=False,
                headers={"User-Agent": "ReaderPodBot/0.1 (+https://readerpod.example)"},
            )
        )
        try:
            with client_cm as client:
                hops = 0
                response: httpx.Response | None = None
                while True:
                    response = client.get(current_url)
                    if response.status_code in {301, 302, 303, 307, 308} and response.headers.get("location"):
                        hops += 1
                        if hops > self.max_redirects:
                            return FetchedDocument(
                                url=url,
                                canonical_url=current_url,
                                source_domain=domain,
                                status_code=response.status_code,
                                provider_used=self.provider_name,
                                error_category="too_many_redirects",
                                latency_ms=int((time.monotonic() - started) * 1000),
                            )
                        next_url = urljoin(current_url, response.headers["location"])
                        current_url = assert_safe_public_url(next_url, resolve_dns=self.resolve_dns)
                        domain = (urlsplit(current_url).hostname or "").lower()
                        continue
                    break

                assert response is not None
                canonical_url, _ = canonicalize_url(current_url)
                domain = (urlsplit(canonical_url).hostname or "").lower()
                content_type = response.headers.get("content-type", "text/html")

                if _is_unsupported_url_or_mime(canonical_url, content_type):
                    return FetchedDocument(
                        url=url,
                        canonical_url=canonical_url,
                        source_domain=domain,
                        status_code=response.status_code,
                        content_type=content_type,
                        provider_used=self.provider_name,
                        error_category="unsupported_mime",
                        latency_ms=int((time.monotonic() - started) * 1000),
                    )

                raw_bytes = response.content
                if len(raw_bytes) > self.max_bytes:
                    return FetchedDocument(
                        url=url,
                        canonical_url=canonical_url,
                        source_domain=domain,
                        status_code=response.status_code,
                        content_type=content_type,
                        provider_used=self.provider_name,
                        error_category="response_too_large",
                        latency_ms=int((time.monotonic() - started) * 1000),
                    )

                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=response.status_code,
                    content_type=content_type,
                    html=response.text if response.is_success else "",
                    provider_used=self.provider_name,
                    latency_ms=int((time.monotonic() - started) * 1000),
                    cost_units=0.0,
                )
        except UnsafeURLError:
            raise
        except httpx.TimeoutException:
            return FetchedDocument(
                url=url,
                canonical_url=current_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="timeout",
                latency_ms=int((time.monotonic() - started) * 1000),
            )
        except httpx.HTTPError:
            return FetchedDocument(
                url=url,
                canonical_url=current_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="network_error",
                latency_ms=int((time.monotonic() - started) * 1000),
            )


class FxTwitterProvider:
    """Free server-side FxTwitter JSON API adapter for X Posts & X Long Articles (Issue #9/#11, ADR-0011).

    Reuses the exact Draft.js blocks / cover_media / media_entities / quote contract from
    `ios/Apps/ReaderPodApp/Services/LiveWebArticleExtractor.swift` without paid TwitterAPI.io
    or X Official Paid API dependencies.
    """

    provider_name = "fxtwitter"

    def __init__(
        self,
        *,
        base_url: str = "https://api.fxtwitter.com",
        client: httpx.Client | None = None,
        resolve_dns: bool = False,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self._client = client
        self.resolve_dns = resolve_dns

    @staticmethod
    def parse_x_status(url: str) -> tuple[str, str] | None:
        parsed = urlsplit(url.strip())
        host = (parsed.hostname or "").lower()
        if host not in {
            "x.com",
            "www.x.com",
            "mobile.x.com",
            "twitter.com",
            "www.twitter.com",
            "mobile.twitter.com",
            "fxtwitter.com",
            "vxtwitter.com",
        }:
            return None
        parts = [p for p in parsed.path.split("/") if p]
        for idx, part in enumerate(parts):
            if part.lower() in {"status", "statuses"} and idx + 1 < len(parts):
                sid = parts[idx + 1]
                if sid.isdigit():
                    screen_name = parts[idx - 1] if idx > 0 else "i"
                    return screen_name, sid
        return None

    def fetch(self, url: str, *, timeout_seconds: float = 12.0) -> FetchedDocument:
        started = time.monotonic()
        safe_url = assert_safe_public_url(url, resolve_dns=self.resolve_dns)
        canonical_url, _ = canonicalize_url(safe_url)
        domain = (urlsplit(canonical_url).hostname or "").lower()
        parsed_ref = self.parse_x_status(canonical_url)
        if parsed_ref is None:
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="unsupported_x_url",
                latency_ms=int((time.monotonic() - started) * 1000),
            )

        screen_name, status_id = parsed_ref
        api_url = f"{self.base_url}/{screen_name}/status/{status_id}"
        client_cm = (
            nullcontext(self._client)
            if self._client is not None
            else httpx.Client(
                timeout=timeout_seconds,
                headers={"User-Agent": "ReaderPod/1.0", "Accept": "application/json"},
            )
        )
        try:
            with client_cm as client:
                resp = client.get(api_url)
            latency_ms = int((time.monotonic() - started) * 1000)
            if resp.status_code != 200:
                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=resp.status_code,
                    provider_used=self.provider_name,
                    error_category="provider_http_error",
                    latency_ms=latency_ms,
                )
            payload = resp.json()
            if not isinstance(payload, dict):
                raise ValueError("Invalid FxTwitter response")
            tweet = payload.get("tweet")
            source_status = _provider_source_status(payload, payload.get("code"))
            if not isinstance(tweet, dict) or source_status != 200:
                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=source_status if source_status != 200 else 404,
                    provider_used=self.provider_name,
                    error_category="parse_failed",
                    latency_ms=latency_ms,
                )

            author_obj = tweet.get("author") if isinstance(tweet.get("author"), dict) else {}
            resolved_screen = str(author_obj.get("screen_name") or screen_name).strip() or "i"
            author_name = str(author_obj.get("name") or "").strip() or f"@{resolved_screen}"
            resolved_url = f"https://x.com/{resolved_screen}/status/{tweet.get('id') or status_id}"
            article = tweet.get("article")

            if isinstance(article, dict):
                title = str(article.get("title") or "").strip() or f"X Article by {author_name}"
                cover_url = (
                    ((article.get("cover_media") or {}).get("media_info") or {}).get("original_img_url")
                    or ""
                )
                media_lookup = {
                    str(ent.get("media_id")): ent.get("media_info")
                    for ent in (article.get("media_entities") or [])
                    if isinstance(ent, dict) and ent.get("media_id") and isinstance(ent.get("media_info"), dict)
                }
                entity_lookup = {
                    str(ent.get("key")): ent.get("value")
                    for ent in ((article.get("content") or {}).get("entityMap") or [])
                    if isinstance(ent, dict) and ent.get("key") is not None and isinstance(ent.get("value"), dict)
                }
                html_parts: list[str] = []
                if cover_url:
                    html_parts.append(f'<img src="{html_lib.escape(str(cover_url))}" alt="{html_lib.escape(title)}" />')
                for block in (article.get("content") or {}).get("blocks") or []:
                    if not isinstance(block, dict):
                        continue
                    btype = str(block.get("type") or "unstyled").lower()
                    btext = str(block.get("text") or "")
                    if btype == "atomic":
                        for er in block.get("entityRanges") or []:
                            if not isinstance(er, dict) or er.get("key") is None:
                                continue
                            ent_val = entity_lookup.get(str(er["key"])) or {}
                            etype = str(ent_val.get("type") or "").upper()
                            edata = ent_val.get("data") if isinstance(ent_val.get("data"), dict) else {}
                            if etype == "MEDIA":
                                for mitem in edata.get("mediaItems") or []:
                                    mid = str(mitem.get("mediaId") or "") if isinstance(mitem, dict) else ""
                                    info = media_lookup.get(mid) or {}
                                    img = info.get("original_img_url") or (info.get("preview_image") or {}).get("original_img_url")
                                    if img:
                                        html_parts.append(f'<img src="{html_lib.escape(str(img))}" alt="Media" />')
                            elif etype == "DIVIDER":
                                html_parts.append("<hr/>")
                            elif etype == "MARKDOWN" and edata.get("markdown"):
                                html_parts.append(f"<pre>{html_lib.escape(str(edata['markdown']))}</pre>")
                        continue
                    trimmed = btext.strip()
                    if not trimmed:
                        continue
                    esc = html_lib.escape(trimmed)
                    if btype == "header-one":
                        html_parts.append(f"<h1>{esc}</h1>")
                    elif btype == "header-two":
                        html_parts.append(f"<h2>{esc}</h2>")
                    elif btype == "header-three":
                        html_parts.append(f"<h3>{esc}</h3>")
                    elif btype in {"unordered-list-item", "ordered-list-item"}:
                        html_parts.append(f"<li>{esc}</li>")
                    elif btype == "blockquote":
                        html_parts.append(f"<blockquote>{esc}</blockquote>")
                    elif btype == "code-block":
                        html_parts.append(f"<pre>{esc}</pre>")
                    else:
                        for para in [p.strip() for p in btext.splitlines() if p.strip()]:
                            html_parts.append(f"<p>{html_lib.escape(para)}</p>")

                pub_iso = article.get("created_at")
                if not pub_iso and isinstance(tweet.get("created_timestamp"), (int, float)):
                    pub_iso = datetime.fromtimestamp(tweet["created_timestamp"], tz=UTC).isoformat()
                x_identity = f"article:{article['id']}" if article.get("id") else f"status:{tweet.get('id') or status_id}"
                rendered_html = (
                    f'<!doctype html><html lang="en"><head>'
                    f'<title>{html_lib.escape(title)}</title>'
                    f'<meta name="author" content="{html_lib.escape(author_name)}"/>'
                    + (f'<meta property="article:published_time" content="{html_lib.escape(str(pub_iso))}"/>' if pub_iso else "")
                    + f"</head><body><article>{''.join(html_parts)}</article></body></html>"
                )
                return FetchedDocument(
                    url=url,
                    canonical_url=resolved_url,
                    source_domain="x.com",
                    status_code=200,
                    content_type="text/html",
                    html=rendered_html,
                    metadata={
                        "title": title,
                        "author": author_name,
                        "publishedTime": pub_iso,
                        "x_content_kind": "x_article",
                        "x_identity": x_identity,
                    },
                    provider_used=self.provider_name,
                    latency_ms=latency_ms,
                    cost_units=0.0,
                )

            # Case B: Regular X Post / Thread
            text = str(tweet.get("text") or "").strip()
            paragraphs = [p.strip() for p in text.splitlines() if p.strip()]
            post_parts = [f"<p>{html_lib.escape(p)}</p>" for p in paragraphs]
            for photo in (tweet.get("media") or {}).get("photos") or []:
                if isinstance(photo, dict) and photo.get("url"):
                    post_parts.append(
                        f'<img src="{html_lib.escape(str(photo["url"]))}" alt="{html_lib.escape(str(photo.get("altText") or "Photo"))}" />'
                    )
            quote = tweet.get("quote")
            if isinstance(quote, dict) and quote.get("text"):
                post_parts.append(f'<blockquote>{html_lib.escape(str(quote["text"]).strip())}</blockquote>')

            title = (paragraphs[0][:90] if paragraphs else f"Post by {author_name}")
            pub_iso = (
                datetime.fromtimestamp(tweet["created_timestamp"], tz=UTC).isoformat()
                if isinstance(tweet.get("created_timestamp"), (int, float))
                else None
            )
            rendered_html = (
                f'<!doctype html><html lang="en"><head>'
                f'<title>{html_lib.escape(title)}</title>'
                f'<meta name="author" content="{html_lib.escape(author_name)}"/>'
                + (f'<meta property="article:published_time" content="{html_lib.escape(str(pub_iso))}"/>' if pub_iso else "")
                + f"</head><body><article>{''.join(post_parts)}</article></body></html>"
            )
            return FetchedDocument(
                url=url,
                canonical_url=resolved_url,
                source_domain="x.com",
                status_code=200,
                content_type="text/html",
                html=rendered_html,
                metadata={
                    "title": title,
                    "author": author_name,
                    "publishedTime": pub_iso,
                    "x_content_kind": "x_post",
                    "x_identity": f"status:{tweet.get('id') or status_id}",
                },
                provider_used=self.provider_name,
                latency_ms=latency_ms,
                cost_units=0.0,
            )
        except httpx.TimeoutException:
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="timeout",
                latency_ms=int((time.monotonic() - started) * 1000),
            )
        except (httpx.HTTPError, ValueError):
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="network_error",
                latency_ms=int((time.monotonic() - started) * 1000),
            )


def _firecrawl_document(
    url: str, canonical_url: str, payload: Any, provider: str, latency_ms: int, cost_units: float,
) -> FetchedDocument:
    data = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(data, dict):
        data = {}
    metadata = data.get("metadata") if isinstance(data.get("metadata"), dict) else {}
    status = _provider_source_status(payload, metadata.get("statusCode"))
    error = None
    # Error responses may contain an unusable sourceURL such as about:blank.
    if not 200 <= status < 300:
        data, metadata = {}, {}
    elif any(data.get(field) is not None and not isinstance(data[field], str) for field in ("html", "markdown")):
        status, data, metadata, error = 0, {}, {}, "parse_failed"
    else:
        source_url = metadata.get("sourceURL") or canonical_url
        try:
            canonical_url = assert_safe_public_url(source_url) if isinstance(source_url, str) else canonical_url
        except UnsafeURLError:
            status, data, metadata = 0, {}, {}
    return FetchedDocument(
        url=url, canonical_url=canonical_url, source_domain=(urlsplit(canonical_url).hostname or "").lower(),
        status_code=status, html=data.get("html") or "", markdown=data.get("markdown"),
        metadata=metadata, provider_used=provider, latency_ms=latency_ms, cost_units=cost_units, error_category=error,
    )


class FirecrawlLocalProvider:
    """On-demand Firecrawl Local container adapter (Issue #9/#11, ADR-0011).

    Strictly rejects Firecrawl Cloud endpoints (`api.firecrawl.dev` / `*.firecrawl.dev`) so
    local container extraction can NEVER accidentally incur cloud API billing.
    """

    provider_name = "firecrawl_local"

    def __init__(
        self,
        *,
        base_url: str | None = None,
        token: str | None = None,
        client: httpx.Client | None = None,
        resolve_dns: bool = False,
    ) -> None:
        raw = base_url if base_url is not None else os.environ.get("FIRECRAWL_LOCAL_URL", "")
        self.base_url = raw.strip().rstrip("/")
        raw_token = token if token is not None else os.environ.get("FIRECRAWL_LOCAL_TOKEN", "")
        self.token = raw_token.strip()
        self._client = client
        self.resolve_dns = resolve_dns

    @staticmethod
    def is_cloud_host(url: str) -> bool:
        host = (urlsplit(url.strip()).hostname or "").lower()
        return not host or host == "api.firecrawl.dev" or host.endswith(".firecrawl.dev")

    @staticmethod
    def resolve_scrape_url(base_url: str) -> str:
        """Resolve Firecrawl Local v2 `/v2/scrape` endpoint (official `firecrawl-local` serves v2 only)."""
        normalized = re.sub(r"/v[12](?:/scrape)?$", "", base_url.strip().rstrip("/"), flags=re.IGNORECASE)
        return f"{normalized}/v2/scrape"

    @property
    def is_configured(self) -> bool:
        return bool(self.base_url) and not self.is_cloud_host(self.base_url)

    def fetch(self, url: str, *, timeout_seconds: float = 20.0) -> FetchedDocument:
        started = time.monotonic()
        canonical_url = assert_safe_public_url(url, resolve_dns=self.resolve_dns)
        domain = (urlsplit(canonical_url).hostname or "").lower()
        if not self.is_configured:
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="provider_unconfigured",
                latency_ms=int((time.monotonic() - started) * 1000),
            )
        client_cm = (
            nullcontext(self._client)
            if self._client is not None
            else httpx.Client(timeout=timeout_seconds)
        )
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json",
        }
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        try:
            with client_cm as client:
                resp = client.post(
                    self.resolve_scrape_url(self.base_url),
                    headers=headers,
                    json={"url": canonical_url, "formats": ["html", "markdown"], "onlyMainContent": True},
                )
            latency_ms = int((time.monotonic() - started) * 1000)
            if not resp.is_success:
                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=resp.status_code,
                    provider_used=self.provider_name,
                    error_category="provider_http_error",
                    latency_ms=latency_ms,
                )
            return _firecrawl_document(url, canonical_url, resp.json(), self.provider_name, latency_ms, 0.0)
        except httpx.TimeoutException:
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="timeout",
                latency_ms=int((time.monotonic() - started) * 1000),
            )
        except (httpx.HTTPError, ValueError):
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="parse_failed",
                latency_ms=int((time.monotonic() - started) * 1000),
            )


class CloudflareBrowserRunProvider:
    """Bounded Cloudflare Browser Run dynamic-rendering fallback (Issue #9/#11, ADR-0011)."""

    provider_name = "cf_browser_run"

    def __init__(
        self,
        *,
        endpoint_url: str | None = None,
        token: str | None = None,
        client: httpx.Client | None = None,
        resolve_dns: bool = False,
    ) -> None:
        self.endpoint_url = (
            endpoint_url.strip()
            if endpoint_url is not None
            else os.environ.get("CF_BROWSER_RUN_URL", "").strip()
        )
        self._token = token.strip() if token is not None else os.environ.get("CF_BROWSER_RUN_TOKEN", "").strip()
        self._client = client
        self.resolve_dns = resolve_dns

    @property
    def is_configured(self) -> bool:
        return bool(self.endpoint_url)

    def fetch(self, url: str, *, timeout_seconds: float = 12.0) -> FetchedDocument:
        started = time.monotonic()
        canonical_url = assert_safe_public_url(url, resolve_dns=self.resolve_dns)
        domain = (urlsplit(canonical_url).hostname or "").lower()
        if not self.is_configured:
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="provider_unconfigured",
                latency_ms=int((time.monotonic() - started) * 1000),
            )
        client_cm = (
            nullcontext(self._client)
            if self._client is not None
            else httpx.Client(timeout=timeout_seconds)
        )
        try:
            headers = {"Content-Type": "application/json"}
            if self._token:
                headers["Authorization"] = f"Bearer {self._token}"
            with client_cm as client:
                resp = client.post(self.endpoint_url, headers=headers, json={"url": canonical_url})
            latency_ms = int((time.monotonic() - started) * 1000)
            if not resp.is_success:
                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=resp.status_code,
                    provider_used=self.provider_name,
                    error_category="provider_http_error",
                    latency_ms=latency_ms,
                )
            ct = (resp.headers.get("content-type") or "").lower()
            source_status = resp.status_code
            if "application/json" in ct:
                payload = resp.json()
                if not isinstance(payload, dict):
                    raise ValueError("Invalid Browser Run response")
                source_status = _provider_source_status(payload, payload.get("statusCode", resp.status_code))
                html_out = payload.get("html", "") if 200 <= source_status < 300 else ""
            else:
                html_out = resp.text
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=source_status,
                content_type="text/html",
                html=html_out if isinstance(html_out, str) else "",
                provider_used=self.provider_name,
                latency_ms=latency_ms,
                cost_units=0.0,
            )
        except (httpx.HTTPError, ValueError):
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="network_error",
                latency_ms=int((time.monotonic() - started) * 1000),
            )


class FirecrawlProvider:
    """Firecrawl Cloud v2 scrape adapter implementing ContentAcquisitionProvider (ADR 0005)."""

    provider_name = "firecrawl"

    def __init__(
        self,
        *,
        api_key: str | None = None,
        base_url: str = "https://api.firecrawl.dev/v2",
        client: httpx.Client | None = None,
        resolve_dns: bool = False,
    ) -> None:
        from apps.discovery.author_enrichment import FirecrawlCloudAuthorClient

        normalized_base = base_url.strip().rstrip("/")
        if normalized_base.endswith("/scrape"):
            normalized_base = normalized_base[: -len("/scrape")]
        self.base_url = normalized_base
        self._client = client
        self.resolve_dns = resolve_dns
        self._cloud_client = FirecrawlCloudAuthorClient(
            api_key=api_key,
            base_url=normalized_base,
            http_client=client,
            timeout=25.0,
        )

    @property
    def is_configured(self) -> bool:
        return self._cloud_client.is_configured

    def fetch(self, url: str, *, timeout_seconds: float = 25.0) -> FetchedDocument:
        started = time.monotonic()
        canonical_url = assert_safe_public_url(url, resolve_dns=self.resolve_dns)
        domain = (urlsplit(canonical_url).hostname or "").lower()

        if not self.is_configured:
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=0,
                provider_used=self.provider_name,
                error_category="provider_unconfigured",
                latency_ms=int((time.monotonic() - started) * 1000),
            )

        payload, provider_status, provider_error = self._cloud_client.scrape(
            canonical_url,
            formats=["html", "markdown"],
            only_main_content=True,
            timeout=timeout_seconds,
        )
        latency_ms = int((time.monotonic() - started) * 1000)
        if payload is None or not 200 <= provider_status < 300:
            error_category = "provider_http_error"
            if provider_error == "timeout":
                error_category = "timeout"
            elif provider_error == "unconfigured":
                error_category = "provider_unconfigured"
            elif provider_status in {401, 403}:
                error_category = "provider_auth_error"
            elif provider_status == 0:
                error_category = "parse_failed"
            return FetchedDocument(
                url=url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=provider_status,
                provider_used=self.provider_name,
                error_category=error_category,
                latency_ms=latency_ms,
            )

        return _firecrawl_document(url, canonical_url, payload, self.provider_name, latency_ms, 1.0)


# ---------------------------------------------------------------------------
# Parser Layer (BeautifulSoup / Defuddle-style + WeChat cleaner + Markdown)
# ---------------------------------------------------------------------------


@dataclass
class ParsedDocument:
    """Output of the Parser stage prior to access-state classification."""

    title: str
    authors: list[str]
    published_at: str | None
    detected_language: str
    blocks: list[ContentBlock]
    word_count: int
    outbound_links: list[str]
    raw_text_lower: str
    jsonld_accessible_for_free: bool | None = None
    duration_seconds: int | None = None
    has_paywall_dom_banner: bool = False
    visible_text_lower: str = ""
    has_paid_access_meta: bool = False


def clean_wechat_html(raw_html: str) -> str:
    """Strip WeChat Official Account boilerplate/footer noise and normalize data-src images."""
    from bs4 import BeautifulSoup

    soup = BeautifulSoup(raw_html or "", "html.parser")

    for selector in WECHAT_BOILERPLATE_SELECTORS:
        for node in soup.select(selector):
            node.decompose()

    # WeChat lazy-loads inline images via `data-src`
    for img in soup.find_all("img"):
        data_src = img.get("data-src")
        if data_src and not img.get("src"):
            img["src"] = data_src

    # Remove standalone boilerplate paragraphs/sections (QR prompts, footer CTAs)
    for tag in list(soup.find_all(["p", "section", "div", "span"])):
        if tag.find(["h1", "h2", "h3", "article", "table", "pre"]):
            continue
        text = re.sub(r"\s+", " ", tag.get_text(" ", strip=True))
        if not text:
            continue
        if len(text) <= 80 and any(phrase in text for phrase in WECHAT_BOILERPLATE_PHRASES):
            tag.decompose()

    return str(soup)


def parse_markdown_to_blocks(markdown_text: str) -> list[ContentBlock]:
    """Convert provider Markdown into canonical deterministic ContentBlocks via `markdown-it-py`."""
    from apps.extraction.markdown_content import parse_markdown_to_canonical_document

    doc = parse_markdown_to_canonical_document(markdown_text or "")
    return [
        ContentBlock(
            locator_id=str(blk["locator_id"]),
            position=int(blk["position"]),
            block_type=str(blk["block_type"]),
            plain_text=str(blk.get("plain_text") or ""),
            level=blk.get("level"),
            rich_spans=list(blk.get("rich_spans") or []),
            media_ref=blk.get("media_ref"),
        )
        for blk in doc["blocks"]
    ]


class SemanticHTMLParser:
    """Defuddle-style semantic HTML parser producing deterministic ContentBlocks."""

    REMOVE_TAGS = (
        "script", "style", "noscript", "template", "iframe", "svg", "canvas",
        "nav", "footer", "aside", "form", "button",
    )
    REMOVE_ROLES = frozenset({"tooltip", "dialog", "menu", "menubar", "navigation", "complementary", "contentinfo"})
    _HIDDEN_STYLE_RE = re.compile(r"(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\b", re.IGNORECASE)
    _CSS_SIZE_VAR_RE = re.compile(r"(?:^|;)\s*--size\s*:\s*(\d+(?:\.\d+)?)px", re.IGNORECASE)
    _INLINE_DIM_STYLE_RE = re.compile(r"(?:^|;)\s*(width|height)\s*:\s*(\d+(?:\.\d+)?)px", re.IGNORECASE)
    _BARE_CDN_TRANSFORM_QUERY_RE = re.compile(r"^(?:imageView2|imageMogr2|x-oss-process)\b", re.IGNORECASE)
    _RESIZE_ONLY_QUERY_KEYS = frozenset(
        {
            "w",
            "width",
            "h",
            "height",
            "q",
            "quality",
            "dpr",
            "fit",
            "crop",
            "auto",
            "fm",
            "format",
            "fl",
            "s",
            "resize",
            "zoom",
            "strip",
            "lossy",
            "ssl",
            "x-oss-process",
        }
    )
    _COMMENT_WIDGET_CLASS_ID_RE = re.compile(
        r"(?:^|[\s_-])(comments?[-_]{0,2}(?:section|list|area|box|wrap(?:per)?|container|thread|feed|brief|item|card|footer|header|dialog|modal|form|reply|replies|more|count|panel|drawer|preview)|emoji[-_]{1,2}reactions?(?:[-_]{1,2}(?:list|item|bar|box|wrap(?:per)?|btn))?|reactions?[-_]{1,2}(?:list|bar|box|wrap(?:per)?|container|panel|buttons?)|disqus[-_]{0,2}thread)(?:$|[\s_-])",
        re.IGNORECASE,
    )
    _CHROME_SUBTREE_CLASS_ID_RE = re.compile(
        r"(?:^|[\s_-])(popovers?|tooltips?|hover[-_]{0,2}cards?|user[-_]{0,2}cards?|author[-_]{0,2}(?:popover|bio|card|box|info)|byline[-_]{0,2}card|article[-_]{1,2}header[-_]{1,2}(?:meta|author|authors|footer|tag|tags|actions?)|qrcode|qr[-_]{0,2}code|share[-_]{0,2}(?:bar|box|buttons?|links?)|social[-_]{0,2}(?:share|links?|bar)|related[-_]{0,2}(?:posts?|articles?|stories|links?)|recommended[-_]{0,2}(?:posts?|articles?)|more[-_]{0,2}stories|read[-_]{0,2}next|newsletter[-_]{0,2}(?:signup|box|form|cta)|subscribe[-_]{0,2}(?:box|form|banner|cta)|footer[-_]{0,2}widget|sidebar|promo[-_]{0,2}box|ad[-_]{0,2}slot|advertisement)(?:$|[\s_-])",
        re.IGNORECASE,
    )
    _NOISE_IMAGE_URL_RE = re.compile(
        r"(\.svg(?:[?#]|$)|\.ico(?:[?#]|$)|wx_fmt=svg|/(?:avatar|avatars|emoji|emojis|badge|badges)/|(?:^|[/_-])(?:img[-_]?placeholder|placeholder\.|avatar[-_]?placeholder|default[-_]?avatar|avatar[-_]?default|user[-_]?avatar|author[-_]?avatar|profile[-_]?avatar|spacer\.|pixel\.gif|blank\.gif|1x1\.)|gravatar\.com/avatar|qrcode|qr_code|doubleclick\.net|google-analytics\.com|facebook\.com/tr)",
        re.IGNORECASE,
    )
    _SOCIAL_SHARE_CARD_URL_RE = re.compile(
        r"(?:^https?://opengraph\.|/(?:og[-_]?image|social[-_]?card|share[-_]?card|twitter[-_]?card)(?:/|\.|$)|[-_/](?:site[-_]?)?logo(?:[-_.]|$))",
        re.IGNORECASE,
    )
    _NOISE_IMAGE_CLASS_ID_RE = re.compile(
        r"(?:^|[\s_-])(avatars?|user[-_]{0,2}(?:avatar|portrait|pic|photo|icon)|author[-_]{0,2}(?:avatar|portrait|pic|photo|icon)|profile[-_]{0,2}(?:avatar|portrait|pic|photo|icon)|comment(?:er)?[-_]{0,2}(?:author|avatar|portrait|pic|photo|icon)|head[-_]{0,2}img|tag[-_]{0,2}icons?|badges?|emojis?|emoticons?|favicons?|site[-_]{0,2}logo|brand[-_]{0,2}logo)(?:$|[\s_-])",
        re.IGNORECASE,
    )
    _COMPACT_PORTRAIT_WRAPPER_RE = re.compile(r"(?:^|[\s_-])portraits?(?:$|[\s_-])", re.IGNORECASE)
    _PORTRAIT_AVATAR_HINT_RE = re.compile(
        r"(?:^|[\s_-])(link|author|user|member|comment|icon|mini|small|thumb|circle|round|badge|byline)(?:$|[\s_-])",
        re.IGNORECASE,
    )
    _SHARED_HOSTING_APEX_HOSTS = frozenset(
        {
            "cloudfront.net",
            "amazonaws.com",
            "googleusercontent.com",
            "gstatic.com",
            "github.io",
            "githubusercontent.com",
            "fastly.net",
            "akamaized.net",
            "imgix.net",
            "cloudinary.com",
            "wp.com",
            "wordpress.com",
            "blogspot.com",
            "tumblr.com",
            "medium.com",
            "substack.com",
            "substackcdn.com",
            "cdninstagram.com",
            "fbcdn.net",
            "twimg.com",
        }
    )
    _CROPPED_THUMBNAIL_TRANSFORM_RE = re.compile(r"(?:^|[/?&_-])(?:thumbnail|crop)/!?\d+x\d+", re.IGNORECASE)
    _TINY_THUMBNAIL_URL_RE = re.compile(r"(?:^|[/?&_-])(?:thumbnail|crop)/!?(\d+)x(\d+)", re.IGNORECASE)
    _TITLE_SITE_SEPARATORS = (" - ", " | ", " — ", " – ", " · ", " :: ")

    _PRIMARY_ARTICLE_JSONLD_TYPE_RE = re.compile(
        r"^(?:https?://schema\.org/)?(?:[a-z]*Article|BlogPosting|WebPage|CreativeWork)$",
        re.IGNORECASE,
    )

    def _extract_jsonld_info(self, soup: BeautifulSoup) -> tuple[bool | None, int | None]:
        saw_article_node = False
        article_accessible_for_free: bool | None = None
        fallback_typeless_accessible: bool | None = None
        duration_seconds: int | None = None
        visited: set[int] = set()

        def _parse_flag(val: Any) -> bool | None:
            if isinstance(val, bool):
                return val
            if isinstance(val, str):
                lower = val.strip().lower()
                if lower == "false":
                    return False
                if lower == "true":
                    return True
            return None

        def _is_primary_article(raw_type: Any) -> bool:
            types = raw_type if isinstance(raw_type, list) else [raw_type]
            return any(
                isinstance(t, str) and bool(self._PRIMARY_ARTICLE_JSONLD_TYPE_RE.match(t.strip()))
                for t in types
            )

        def _visit(node: Any, depth: int = 0) -> None:
            nonlocal saw_article_node, article_accessible_for_free, fallback_typeless_accessible, duration_seconds
            if depth > 8:
                return
            if isinstance(node, list):
                for item in node:
                    _visit(item, depth + 1)
                return
            if not isinstance(node, dict):
                return
            node_id = id(node)
            if node_id in visited:
                return
            visited.add(node_id)
            graph = node.get("@graph")
            if isinstance(graph, (list, dict)):
                _visit(graph, depth + 1)
            main_entity = node.get("mainEntity")
            if isinstance(main_entity, (list, dict)):
                _visit(main_entity, depth + 1)
            main_entity_of_page = node.get("mainEntityOfPage")
            if isinstance(main_entity_of_page, (list, dict)):
                _visit(main_entity_of_page, depth + 1)

            is_article = _is_primary_article(node.get("@type"))
            if is_article:
                saw_article_node = True

            if "isAccessibleForFree" in node:
                flag = _parse_flag(node["isAccessibleForFree"])
                if flag is not None:
                    if is_article:
                        if flag is False or article_accessible_for_free is None:
                            article_accessible_for_free = flag
                    elif "@type" not in node:
                        if flag is False or fallback_typeless_accessible is None:
                            fallback_typeless_accessible = flag

            if "duration" in node and isinstance(node["duration"], str):
                m = re.match(r"^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$", node["duration"])
                if m:
                    hours = int(m.group(1) or 0)
                    mins = int(m.group(2) or 0)
                    secs = int(m.group(3) or 0)
                    duration_seconds = hours * 3600 + mins * 60 + secs

        for script in soup.find_all("script", attrs={"type": "application/ld+json"}):
            try:
                data = json.loads(script.string or "")
            except (ValueError, TypeError):
                continue
            _visit(data)

        accessible_for_free = article_accessible_for_free if saw_article_node else fallback_typeless_accessible
        return accessible_for_free, duration_seconds

    def _extract_meta(self, soup: BeautifulSoup, metadata: dict[str, Any]) -> tuple[str, list[str], str | None, str | None]:
        title = ""
        for attr, val in (("property", "og:title"), ("name", "twitter:title")):
            tag = soup.find("meta", attrs={attr: val})
            if tag and tag.get("content"):
                title = str(tag["content"]).strip()
                break
        if not title:
            wechat_title = soup.find(id="activity-name")
            if wechat_title:
                title = wechat_title.get_text(" ", strip=True)
        if not title and soup.find("h1"):
            title = soup.find("h1").get_text(" ", strip=True)
        if not title and soup.title and soup.title.string:
            title = soup.title.string.strip()
        if not title:
            title = str(metadata.get("title") or "").strip()

        authors: list[str] = []
        for selector in (
            'meta[name="author"]',
            'meta[property="article:author"]',
            "#js_name",
            '[rel="author"]',
        ):
            for node in soup.select(selector):
                val = str(node.get("content") or node.get_text(" ", strip=True)).strip()
                if val and val not in authors:
                    authors.append(val)
        if not authors and metadata.get("author"):
            authors.append(str(metadata["author"]).strip())

        published_at: str | None = None
        for selector in (
            'meta[property="article:published_time"]',
            'meta[name="publish-date"]',
            "time[datetime]",
        ):
            node = soup.select_one(selector)
            if node:
                published_at = str(node.get("content") or node.get("datetime") or "").strip() or None
                if published_at:
                    break
        if not published_at and metadata.get("publishedTime"):
            published_at = str(metadata["publishedTime"]).strip()

        html_tag = soup.find("html")
        html_lang = str(html_tag.get("lang")).strip() if html_tag and html_tag.get("lang") else None
        if not html_lang and metadata.get("language"):
            html_lang = str(metadata["language"]).strip()

        return title, authors, published_at, html_lang

    def _find_main_container(self, soup: BeautifulSoup) -> Tag:
        for selector in (
            "#js_content",
            "article",
            "main",
            '[role="main"]',
            ".post-content",
            ".entry-content",
            ".article-content",
        ):
            node = soup.select_one(selector)
            if node is not None:
                return node
        return soup.body or soup

    def _extract_links_from_node(self, node: Tag, base_url: str) -> list[dict[str, Any]]:
        spans: list[dict[str, Any]] = []
        for a in node.find_all("a", href=True):
            href = urljoin(base_url, str(a["href"]).strip())
            if href.startswith(("http://", "https://")):
                text = a.get_text(" ", strip=True)
                spans.append({"type": "link", "href": href, "text": text})
        return spans

    @staticmethod
    def _pick_best_srcset(srcset: str | None, base_url: str) -> str | None:
        if not srcset:
            return None
        parts = re.split(r",(?=\s*(?:https?://|//|/|\.\.?/))", srcset.strip(), flags=re.I)
        best_url: str | None = None
        best_score = -1
        for idx, raw in enumerate(parts, start=1):
            tokens = raw.strip().split()
            if not tokens:
                continue
            cand = urljoin(base_url, tokens[0])
            if not cand.startswith(("http://", "https://")):
                continue
            score = idx
            if len(tokens) > 1:
                wm = re.match(r"^(\d+)w$", tokens[1], flags=re.I)
                dm = re.match(r"^(\d+(?:\.\d+)?)x$", tokens[1], flags=re.I)
                if wm:
                    score = int(wm.group(1))
                elif dm:
                    score = int(float(dm.group(1)) * 1000)
            if score == idx:
                parsed = urlsplit(cand)
                qs = dict(
                    pair.split("=", 1) for pair in parsed.query.split("&") if "=" in pair
                )
                w_raw = qs.get("width") or qs.get("w")
                dpr_raw = qs.get("dpr")
                if w_raw and w_raw.isdigit():
                    dpr = float(dpr_raw) if dpr_raw and re.match(r"^\d+(?:\.\d+)?$", dpr_raw) else 1.0
                    score = int(int(w_raw) * max(1.0, min(3.0, dpr)))
            if score >= best_score:
                best_score = score
                best_url = cand
        return best_url

    @classmethod
    def _resolve_img_src(cls, node: Tag, base_url: str) -> str | None:
        for attr in ("data-src", "data-original", "data-lazy-src", "data-actualsrc", "data-url"):
            val = str(node.get(attr) or "").strip()
            if val and not val.startswith("data:"):
                resolved = urljoin(base_url, val)
                if resolved.startswith(("http://", "https://")):
                    return resolved
        pic = node.find_parent("picture")
        if pic is not None:
            best_non_avif: str | None = None
            best_w = -1
            fallback: str | None = None
            for src_tag in pic.find_all("source"):
                srcset = src_tag.get("data-srcset") or src_tag.get("srcset")
                cand = cls._pick_best_srcset(str(srcset) if srcset else None, base_url)
                if not cand:
                    continue
                t_attr = str(src_tag.get("type") or "").lower()
                if "avif" not in t_attr and not re.search(r"\.avif(?:[?#]|$)", cand, flags=re.I):
                    parsed = urlsplit(cand)
                    qs = dict(p.split("=", 1) for p in parsed.query.split("&") if "=" in p)
                    w_raw = qs.get("width") or qs.get("w")
                    dpr_raw = qs.get("dpr")
                    w = 0
                    if w_raw and w_raw.isdigit():
                        dpr = float(dpr_raw) if dpr_raw and re.match(r"^\d+(?:\.\d+)?$", dpr_raw) else 1.0
                        w = int(int(w_raw) * max(1.0, min(3.0, dpr)))
                    if best_non_avif is None or w > best_w:
                        best_non_avif = cand
                        best_w = w
                elif fallback is None:
                    fallback = cand
            if best_non_avif or fallback:
                return best_non_avif or fallback
        img_srcset = cls._pick_best_srcset(
            str(node.get("data-srcset") or node.get("srcset") or "") or None, base_url
        )
        if img_srcset:
            return img_srcset
        src = str(node.get("src") or "").strip()
        if src and not src.startswith("data:"):
            resolved = urljoin(base_url, src)
            if resolved.startswith(("http://", "https://")):
                return resolved
        return None

    @staticmethod
    def _node_class_and_id(node: Tag) -> str:
        raw_classes = node.get("class")
        if isinstance(raw_classes, list):
            cls_str = " ".join(str(c) for c in raw_classes if c)
        else:
            cls_str = str(raw_classes or "")
        node_id = str(node.get("id") or "")
        return f"{cls_str} {node_id}".strip()

    @classmethod
    def _contains_primary_article_structure(cls, node: Tag) -> bool:
        if node.name in {"html", "body", "main", "article"}:
            return True
        if str(node.get("id") or "") == "js_content":
            return True
        if str(node.get("role") or "").strip().lower() == "main":
            return True
        if node.find(["main", "h1"]) is not None or node.find(attrs={"role": "main"}) is not None:
            return True
        for nested_article in node.find_all("article"):
            nested_cls_id = cls._node_class_and_id(nested_article)
            if not re.search(r"(?:^|[\s_-])comments?(?:$|[\s_-])", nested_cls_id, flags=re.I):
                return True
        return False

    def _strip_hidden_and_chrome_subtrees(self, root: BeautifulSoup | Tag) -> None:
        for node in list(root.find_all(True)):
            if node.parent is None:
                continue
            if node.name in {"html", "head", "body", "pre", "code"}:
                continue
            if node.find_parent(["pre", "code"]) is not None:
                continue

            role = str(node.get("role") or "").strip().lower()
            aria_hidden = str(node.get("aria-hidden") or "").strip().lower()
            style = str(node.get("style") or "")
            is_explicitly_hidden = (
                role in self.REMOVE_ROLES
                or aria_hidden == "true"
                or node.has_attr("hidden")
                or bool(style and self._HIDDEN_STYLE_RE.search(style))
            )
            if is_explicitly_hidden:
                if not self._contains_primary_article_structure(node):
                    node.decompose()
                continue

            if node.name in {"figure", "figcaption", "img"}:
                continue
            class_and_id = self._node_class_and_id(node)
            if not class_and_id or self._contains_primary_article_structure(node):
                continue
            if self._COMMENT_WIDGET_CLASS_ID_RE.search(class_and_id):
                node.decompose()
                continue
            if self._CHROME_SUBTREE_CLASS_ID_RE.search(class_and_id):
                if len(node.get_text(" ", strip=True)) < 1200:
                    node.decompose()

    @staticmethod
    def _parse_px_dimension(raw: Any) -> int | None:
        if raw is None:
            return None
        m = re.match(r"^\s*(\d+(?:\.\d+)?)\s*(?:px)?\s*$", str(raw), flags=re.I)
        if not m:
            return None
        return int(float(m.group(1)))

    @classmethod
    def _has_tiny_inline_style_dimension(cls, style: str, max_px: int) -> bool:
        if not style:
            return False
        size_match = cls._CSS_SIZE_VAR_RE.search(style)
        if size_match and float(size_match.group(1)) <= max_px:
            return True
        for dim_match in cls._INLINE_DIM_STYLE_RE.finditer(style):
            if float(dim_match.group(2)) <= max_px:
                return True
        return False

    @classmethod
    def _is_noise_image(cls, node: Tag, abs_src: str) -> bool:
        if cls._NOISE_IMAGE_URL_RE.search(abs_src):
            return True

        width = cls._parse_px_dimension(node.get("width") or node.get("data-w"))
        height = cls._parse_px_dimension(node.get("height") or node.get("data-h"))
        img_style = str(node.get("style") or "")
        if img_style:
            for dim_match in cls._INLINE_DIM_STYLE_RE.finditer(img_style):
                dim_name = dim_match.group(1).lower()
                dim_val = int(float(dim_match.group(2)))
                if dim_name == "width" and width is None:
                    width = dim_val
                elif dim_name == "height" and height is None:
                    height = dim_val
            size_match = cls._CSS_SIZE_VAR_RE.search(img_style)
            if size_match and float(size_match.group(1)) <= 48:
                return True

        if width is not None and height is not None and width <= 64 and height <= 64:
            return True
        if (width is not None and width <= 32) or (height is not None and height <= 32):
            return True

        img_cls_id = cls._node_class_and_id(node)
        if img_cls_id and cls._NOISE_IMAGE_CLASS_ID_RE.search(img_cls_id):
            return True

        has_large_explicit_dimension = (width is not None and width > 128) or (
            height is not None and height > 128
        )

        # Mirror infra/workers/extract.ts:3004-3036: inspect at most 3 non-landmark ancestors,
        # never stripping editorial <figure>/figcaption portraits or large (>128px) images
        # based on wrapper heuristics or outer body CSS --size variables.
        cur = node.parent if getattr(node.parent, "name", None) else None
        for _depth in range(3):
            if cur is None or cur.name in {"[document]", "body", "html", "main", "article"}:
                break
            anc_text_len = len(cur.get_text(" ", strip=True))
            anc_style = str(cur.get("style") or "")
            if (
                cur.name != "figure"
                and not has_large_explicit_dimension
                and anc_text_len <= 80
                and cls._has_tiny_inline_style_dimension(anc_style, 48)
            ):
                return True
            if has_large_explicit_dimension or cur.name == "figure" or cur.find("figcaption") is not None:
                cur = cur.parent if getattr(cur.parent, "name", None) else None
                continue
            anc_cls_id = cls._node_class_and_id(cur)
            if anc_cls_id and anc_text_len <= 80:
                if cls._NOISE_IMAGE_CLASS_ID_RE.search(anc_cls_id):
                    return True
                if (
                    anc_text_len <= 40
                    and cls._COMPACT_PORTRAIT_WRAPPER_RE.search(anc_cls_id)
                    and (
                        cls._has_tiny_inline_style_dimension(anc_style, 64)
                        or node.find_parent("a") is not None
                        or cls._PORTRAIT_AVATAR_HINT_RE.search(anc_cls_id)
                    )
                ):
                    return True
            cur = cur.parent if getattr(cur.parent, "name", None) else None
        return False

    @classmethod
    def _is_likely_social_or_logo_url(cls, url: str) -> bool:
        return bool(cls._NOISE_IMAGE_URL_RE.search(url) or cls._SOCIAL_SHARE_CARD_URL_RE.search(url))

    @classmethod
    def _has_social_overlay_watermark(cls, url: str) -> bool:
        parsed = urlsplit(url)
        if "facebookjumbo" in parsed.path.lower():
            return True
        for pair in parsed.query.split("&"):
            key = pair.split("=", 1)[0].strip().lower()
            if key.startswith("overlay-"):
                return True
        return False

    @classmethod
    def _has_tiny_thumbnail_url_hint(cls, url: str) -> bool:
        m = cls._TINY_THUMBNAIL_URL_RE.search(url)
        if not m:
            return False
        return max(int(m.group(1)), int(m.group(2))) <= 128

    @classmethod
    def _registrable_base_host(cls, host: str) -> str:
        clean = host.lower().strip(".").removeprefix("www.")
        labels = [p for p in clean.split(".") if p]
        if len(labels) < 2:
            return clean
        if len(labels) >= 3 and len(labels[-1]) == 2 and labels[-2] in {"co", "com", "org", "net", "gov", "edu", "ac"}:
            return ".".join(labels[-3:])
        return ".".join(labels[-2:])

    @classmethod
    def _same_publisher_media_host(cls, host_a: str, host_b: str) -> bool:
        if not host_a or not host_b:
            return False
        if host_a == host_b:
            return True
        apex_a = cls._registrable_base_host(host_a)
        apex_b = cls._registrable_base_host(host_b)
        if not apex_a or apex_a != apex_b:
            return False
        return apex_a not in cls._SHARED_HOSTING_APEX_HOSTS

    @classmethod
    def _normalized_identity_query(cls, parsed_query: str) -> str:
        """Strip only known resize/format/transform parameters; preserve all unrecognized key=value params."""
        if not parsed_query:
            return ""
        if "=" not in parsed_query and cls._BARE_CDN_TRANSFORM_QUERY_RE.match(parsed_query):
            return ""
        kept: list[tuple[str, str]] = []
        for key, value in parse_qsl(parsed_query, keep_blank_values=True):
            if key.strip().lower() in cls._RESIZE_ONLY_QUERY_KEYS:
                continue
            kept.append((key, value))
        return urlencode(kept) if kept else ""

    @classmethod
    def _canonical_image_dedupe_key(cls, url: str) -> str:
        parsed = urlsplit(url)
        host = (parsed.hostname or "").lower().removeprefix("www.")
        path = parsed.path.rstrip("/")
        norm_query = cls._normalized_identity_query(parsed.query)
        if norm_query:
            return f"{host}{path}?{norm_query}"
        return f"{host}{path}"

    @staticmethod
    def _opaque_media_id(url: str) -> tuple[str, str] | None:
        parsed = urlsplit(url)
        host = (parsed.hostname or "").lower().removeprefix("www.")
        for seg in parsed.path.split("/"):
            clean = re.sub(r"\.[a-z0-9]{2,5}$", "", seg, flags=re.I).lower()
            if re.match(r"^[0-9a-f]{16,64}$", clean) or re.match(
                r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", clean
            ):
                return (host, clean)
        return None

    @classmethod
    def _images_match(cls, url_a: str, url_b: str) -> bool:
        if url_a == url_b:
            return True
        pa, pb = urlsplit(url_a), urlsplit(url_b)
        host_a = (pa.hostname or "").lower().removeprefix("www.")
        host_b = (pb.hostname or "").lower().removeprefix("www.")
        path_a = pa.path.rstrip("/")
        path_b = pb.path.rstrip("/")
        norm_qa = cls._normalized_identity_query(pa.query)
        norm_qb = cls._normalized_identity_query(pb.query)
        if path_a and path_a == path_b and norm_qa == norm_qb:
            if host_a == host_b:
                return True
            segs = [s for s in path_a.split("/") if s]
            has_img_ext = bool(segs and re.search(r"\.(?:avif|gif|jpe?g|png|webp)$", segs[-1], flags=re.I))
            if (
                not norm_qa
                and cls._same_publisher_media_host(host_a, host_b)
                and has_img_ext
                and (len(segs) >= 2 or len(re.sub(r"\.[a-z0-9]{2,5}$", "", segs[-1], flags=re.I)) >= 12)
            ):
                return True
        ida, idb = cls._opaque_media_id(url_a), cls._opaque_media_id(url_b)
        return bool(ida and idb and ida[1] == idb[1] and cls._same_publisher_media_host(ida[0], idb[0]))

    @classmethod
    def _choose_preferred_hero_url(cls, dom_url: str, og_hero_url: str) -> str:
        if not dom_url:
            return og_hero_url
        if cls._has_social_overlay_watermark(og_hero_url) or cls._is_likely_social_or_logo_url(og_hero_url):
            return dom_url
        dom_host = (urlsplit(dom_url).hostname or "").lower().removeprefix("www.")
        og_host = (urlsplit(og_hero_url).hostname or "").lower().removeprefix("www.")
        if (
            dom_host != og_host
            and cls._same_publisher_media_host(dom_host, og_host)
            and not cls._has_tiny_thumbnail_url_hint(og_hero_url)
            and (
                not cls._CROPPED_THUMBNAIL_TRANSFORM_RE.search(og_hero_url)
                or cls._CROPPED_THUMBNAIL_TRANSFORM_RE.search(dom_url)
            )
        ):
            return og_hero_url
        return dom_url

    def parse(
        self,
        *,
        html: str,
        base_url: str,
        markdown: str | None = None,
        metadata: dict[str, Any] | None = None,
        source_type: str = "web",
    ) -> ParsedDocument:
        meta = metadata or {}
        if source_type == "wechat" and html:
            html = clean_wechat_html(html)

        from bs4 import BeautifulSoup

        soup = BeautifulSoup(html or "", "html.parser")
        jsonld_free, duration_seconds = self._extract_jsonld_info(soup)
        title, authors, published_at, html_lang = self._extract_meta(soup, meta)
        og_hero_url: str | None = None
        for meta_key in ("og:image:secure_url", "og:image", "twitter:image"):
            m = soup.find("meta", attrs={"property": meta_key}) or soup.find("meta", attrs={"name": meta_key})
            if m and m.get("content"):
                cand = urljoin(base_url, str(m["content"]).strip())
                if cand.startswith(("http://", "https://")):
                    og_hero_url = cand
                    break

        # Capture full visible text before stripping for accurate paywall/cookie-wall detection
        soup_for_text = BeautifulSoup(html or "", "html.parser")
        for t in soup_for_text.find_all(["script", "style"]):
            t.decompose()
        raw_text_lower = re.sub(r"\s+", " ", soup_for_text.get_text(" ", strip=True)).lower()
        if not raw_text_lower and markdown:
            raw_text_lower = re.sub(r"\s+", " ", markdown).lower()

        # Visible DOM paywall banner, Schema.org Microdata paid declaration, explicit paid
        # access/tier meta tags, and visible body text (excluding script/style/noscript/template
        # before Microdata/meta scanning, then hidden elements before banner/visible-text scanning)
        # mirroring Edge Worker `extractArticleFromHtml` / `inspectPublicHtml`.
        soup_for_paywall = BeautifulSoup(html or "", "html.parser")
        for non_live_node in soup_for_paywall.select("script, style, noscript, template"):
            non_live_node.decompose()

        has_microdata_paid = False
        for md_node in soup_for_paywall.find_all(
            attrs={
                "itemprop": lambda v: isinstance(v, str) and v.strip().lower() == "isaccessibleforfree",
                "content": lambda v: isinstance(v, str) and v.strip().lower() == "false",
            }
        ):
            in_excluded_widget = False
            for ancestor in (md_node, *md_node.parents):
                a_itemprop = ancestor.get("itemprop") if hasattr(ancestor, "get") else None
                a_classes = ancestor.get("class") if hasattr(ancestor, "get") else None
                if (isinstance(a_itemprop, str) and a_itemprop.lower() == "haspart") or (
                    isinstance(a_classes, list) and "emailwall" in a_classes
                ):
                    in_excluded_widget = True
                    break
            if not in_excluded_widget:
                has_microdata_paid = True
                break
        if has_microdata_paid:
            jsonld_free = False

        has_paid_access_meta = False
        for meta_tag in soup_for_paywall.find_all("meta"):
            meta_key = (meta_tag.get("name") or meta_tag.get("property") or "").strip().lower()
            if meta_key in _PAID_ACCESS_META_NAMES:
                meta_val = str(meta_tag.get("content") or "").strip()
                if meta_val and _PAID_ACCESS_META_VALUE_RE.search(meta_val):
                    has_paid_access_meta = True
                    break

        for hidden_node in soup_for_paywall.select('[hidden], [aria-hidden="true"]'):
            hidden_node.decompose()
        has_paywall_dom_banner = bool(soup_for_paywall.select_one(_PAYWALL_DOM_BANNER_SELECTOR))
        visible_text_lower = re.sub(r"\s+", " ", soup_for_paywall.get_text(" ", strip=True)).lower()
        if not visible_text_lower and markdown:
            visible_text_lower = re.sub(r"\s+", " ", markdown).lower()

        for tag_name in self.REMOVE_TAGS:
            for node in soup.find_all(tag_name):
                node.decompose()

        self._strip_hidden_and_chrome_subtrees(soup)

        container = self._find_main_container(soup)

        # Collect outbound links from the container
        outbound_links: list[str] = []
        base_host = (urlsplit(base_url).hostname or "").lower()
        for a in container.find_all("a", href=True):
            resolved = urljoin(base_url, str(a["href"]).strip())
            parsed_link = urlsplit(resolved)
            if parsed_link.scheme in {"http", "https"} and parsed_link.hostname:
                link_host = parsed_link.hostname.lower()
                if link_host != base_host and resolved not in outbound_links:
                    outbound_links.append(resolved)

        raw_blocks: list[dict[str, Any]] = []
        seen_image_keys: set[str] = set()
        semantic_tags = [
            "h1", "h2", "h3", "h4", "h5", "h6",
            "p", "blockquote", "li", "pre", "table", "img", "hr", "math",
        ]
        for node in container.find_all(semantic_tags):
            # Avoid double-counting nested elements (e.g., <p> inside <blockquote> or <li>)
            if node.name == "p" and node.find_parent(["blockquote", "li", "table"]):
                continue
            if node.name == "img" and node.find_parent("pre"):
                continue

            if node.name in {"h1", "h2", "h3", "h4", "h5", "h6"}:
                text = re.sub(r"\s+", " ", node.get_text(" ", strip=True))
                if text:
                    raw_blocks.append(
                        {"block_type": "heading", "level": int(node.name[1]), "plain_text": text}
                    )
            elif node.name == "p":
                text = re.sub(r"\s+", " ", node.get_text(" ", strip=True))
                if text:
                    raw_blocks.append(
                        {
                            "block_type": "paragraph",
                            "plain_text": text,
                            "rich_spans": self._extract_links_from_node(node, base_url),
                        }
                    )
            elif node.name == "blockquote":
                text = re.sub(r"\s+", " ", node.get_text(" ", strip=True))
                if text:
                    raw_blocks.append(
                        {
                            "block_type": "blockquote",
                            "plain_text": text,
                            "rich_spans": self._extract_links_from_node(node, base_url),
                        }
                    )
            elif node.name == "li":
                text = re.sub(r"\s+", " ", node.get_text(" ", strip=True))
                if text:
                    raw_blocks.append(
                        {
                            "block_type": "list_item",
                            "plain_text": text,
                            "rich_spans": self._extract_links_from_node(node, base_url),
                        }
                    )
            elif node.name == "pre":
                text = node.get_text().strip("\n")
                if text.strip():
                    raw_blocks.append({"block_type": "code", "plain_text": text})
            elif node.name == "table":
                rows: list[str] = []
                for tr in node.find_all("tr"):
                    cells = [re.sub(r"\s+", " ", c.get_text(" ", strip=True)) for c in tr.find_all(["th", "td"])]
                    if any(cells):
                        rows.append(" | ".join(cells))
                if rows:
                    raw_blocks.append({"block_type": "table", "plain_text": "\n".join(rows)})
            elif node.name == "math":
                text = re.sub(r"\s+", " ", node.get_text(" ", strip=True))
                if text:
                    raw_blocks.append({"block_type": "formula", "plain_text": text})
            elif node.name == "img":
                abs_src = self._resolve_img_src(node, base_url)
                if not abs_src or self._is_noise_image(node, abs_src):
                    continue
                dedupe_key = self._canonical_image_dedupe_key(abs_src)
                if dedupe_key in seen_image_keys:
                    continue
                seen_image_keys.add(dedupe_key)
                caption = str(node.get("alt") or "").strip()
                fig = node.find_parent("figure")
                if not caption and fig and fig.find("figcaption"):
                    caption = fig.find("figcaption").get_text(" ", strip=True)
                raw_blocks.append(
                    {
                        "block_type": "image",
                        "plain_text": caption,
                        "media_ref": abs_src,
                    }
                )
            elif node.name == "hr":
                raw_blocks.append({"block_type": "divider", "plain_text": "---"})

        # Strip duplicate leading <h1> matching document title (or clean title prefix before site suffix)
        norm_title = re.sub(r"\s+", " ", (title or "")).strip()
        for idx, blk in enumerate(raw_blocks):
            btype = blk.get("block_type")
            if btype in {"image", "cover"}:
                continue
            if btype == "heading" and blk.get("level") == 1:
                h1_text = re.sub(r"\s+", " ", str(blk.get("plain_text") or "")).strip()
                if h1_text and norm_title:
                    if h1_text.casefold() == norm_title.casefold():
                        raw_blocks.pop(idx)
                    elif len(h1_text) >= 4 and any(
                        norm_title.casefold().startswith(h1_text.casefold() + sep)
                        for sep in self._TITLE_SITE_SEPARATORS
                    ):
                        title = h1_text
                        raw_blocks.pop(idx)
            break

        # Signal-driven DOM hero promotion + clean sibling-CDN / og:image cover fallback
        if og_hero_url:
            dom_hero_url: str | None = None
            dom_hero_caption = ""
            for img_node in soup.find_all("img"):
                if img_node.find_parent(["nav", "footer", "aside"]):
                    continue
                resolved = self._resolve_img_src(img_node, base_url)
                if resolved and not self._is_noise_image(img_node, resolved) and self._images_match(resolved, og_hero_url):
                    dom_hero_url = resolved
                    fig = img_node.find_parent("figure")
                    if fig and fig.find("figcaption"):
                        dom_hero_caption = fig.find("figcaption").get_text(" ", strip=True)
                    break
            cover_url: str | None = None
            if dom_hero_url:
                cover_url = self._choose_preferred_hero_url(dom_hero_url, og_hero_url)
            elif (
                not self._is_likely_social_or_logo_url(og_hero_url)
                and not self._has_social_overlay_watermark(og_hero_url)
                and not self._has_tiny_thumbnail_url_hint(og_hero_url)
            ):
                cover_url = og_hero_url

            if cover_url:
                raw_blocks = [
                    b
                    for b in raw_blocks
                    if not (
                        b.get("block_type") == "image"
                        and b.get("media_ref")
                        and (
                            self._images_match(str(b["media_ref"]), cover_url)
                            or (dom_hero_url and self._images_match(str(b["media_ref"]), dom_hero_url))
                        )
                    )
                ]
                raw_blocks.insert(
                    0,
                    {
                        "block_type": "cover",
                        "plain_text": dom_hero_caption,
                        "media_ref": cover_url,
                    },
                )

        blocks = build_content_blocks(raw_blocks) if raw_blocks else []
        if not blocks and markdown:
            blocks = parse_markdown_to_blocks(markdown)

        all_text = " ".join(
            b.plain_text for b in blocks if b.block_type not in {"image", "cover", "divider"}
        )
        word_count = _count_words(all_text)
        detected_language = _detect_language(html_lang, all_text or title)

        return ParsedDocument(
            title=title or base_url,
            authors=authors,
            published_at=published_at,
            detected_language=detected_language,
            blocks=blocks,
            word_count=word_count,
            outbound_links=outbound_links,
            raw_text_lower=raw_text_lower,
            jsonld_accessible_for_free=jsonld_free,
            duration_seconds=duration_seconds,
            has_paywall_dom_banner=has_paywall_dom_banner,
            visible_text_lower=visible_text_lower,
            has_paid_access_meta=has_paid_access_meta,
        )


# ---------------------------------------------------------------------------
# Access-State Classifier (NEVER equates HTTP 200 with public_full)
# ---------------------------------------------------------------------------


def classify_access_state(
    *,
    fetched: FetchedDocument,
    parsed: ParsedDocument,
    source_type: str,
    transcript: ResolvedTranscript | None = None,
) -> tuple[str, str | None]:
    """Classify extraction outcome into explicit access_state + fallback_reason."""
    if fetched.status_code in {401, 402, 403}:
        return "paywall_preview", "paywall_402" if fetched.status_code == 402 else "paywall_401_403"
    if fetched.status_code >= 300:
        return "fetch_failed", f"http_{fetched.status_code}"

    if fetched.error_category == "unsupported_mime" or _is_unsupported_url_or_mime(
        fetched.canonical_url, fetched.content_type
    ):
        return "unsupported_format", "unsupported_mime"

    if fetched.status_code < 200 or fetched.error_category in {
        "timeout",
        "network_error",
        "too_many_redirects",
        "response_too_large",
        "provider_http_error",
        "provider_auth_error",
        "parse_failed",
    }:
        reason = fetched.error_category if fetched.error_category in {"timeout", "parse_failed"} else "parse_failed"
        if fetched.error_category == "timeout":
            reason = "timeout"
        return "fetch_failed", reason

    # For YouTube & Podcast, a resolved transcript satisfies content completeness.
    if source_type in {"youtube", "podcast"} and transcript is not None and len(transcript.segments) > 0:
        return ("authorized_full", None) if fetched.authorized else ("public_full", None)

    combined_text = parsed.raw_text_lower

    # Reject Apple News / redirect interstitial shells (never classify as public_full)
    if (
        ("opening story" in combined_text and (
            "learn more about apple news" in combined_text
            or "if the story doesn" in combined_text
            or "click here" in combined_text
            or "tap here" in combined_text
            or parsed.word_count < 80
        ))
        or (fetched.source_domain in {"apple.news", "www.apple.news"} and parsed.word_count < 120)
    ):
        return "fetch_failed", "apple_news_interstitial"

    # Detect HTTP 200 paywall teasers / subscriber walls (never classify as public_full;
    # mirrors Edge Worker `classifyExtractedAccessState` while preserving Zone C authorized captures).
    extracted_prose_lower = " ".join(
        b.plain_text for b in parsed.blocks if b.block_type not in {"image", "cover", "divider"}
    ).lower()
    visible_text_lower = parsed.visible_text_lower if parsed.visible_text_lower else combined_text
    paywall_scan_text = " ".join(part for part in (visible_text_lower, extracted_prose_lower) if part)
    has_paywall_marker = any(marker in paywall_scan_text for marker in PAYWALL_TEXT_MARKERS)
    has_explicit_paywall_phrase = bool(PUBLIC_PAYWALL_PHRASE_RE.search(paywall_scan_text))
    has_explicit_paywall_wall = parsed.has_paywall_dom_banner or has_explicit_paywall_phrase
    if (
        not fetched.authorized
        and (has_paywall_marker or parsed.has_paywall_dom_banner or has_explicit_paywall_phrase)
        and (parsed.word_count < 180 or parsed.jsonld_accessible_for_free is False)
    ):
        return "paywall_preview", "http200_incomplete"
    if parsed.jsonld_accessible_for_free is False and not fetched.authorized:
        if parsed.word_count < 120:
            return "paywall_preview", "http200_incomplete"
        return "paywall_preview", "paywall_jsonld_declared"
    if parsed.has_paid_access_meta and not fetched.authorized:
        return "paywall_preview", "publisher_paid_metadata"
    if not fetched.authorized and has_explicit_paywall_wall:
        return "paywall_preview", "paywall_teaser_detected"

    # Detect HTTP 200 cookie-wall / JS-placeholder / bot-challenge pages
    has_cookie_or_js_wall = any(marker in combined_text for marker in COOKIE_OR_JS_WALL_MARKERS)
    if has_cookie_or_js_wall and parsed.word_count < 120:
        return "partial_extraction", "http200_incomplete"

    # Minimum substantive content thresholds by source type
    substantive_blocks = [b for b in parsed.blocks if b.block_type not in {"image", "cover", "divider"}]
    if source_type == "x_post":
        if parsed.word_count < 3 and not substantive_blocks:
            return "partial_extraction", "http200_incomplete"
    elif source_type in {"youtube", "podcast"}:
        if transcript is None and parsed.word_count < 15:
            return "partial_extraction", "http200_incomplete"
    else:
        # web, wechat, x_article: HTTP 200 with thin/empty body is partial_extraction, NOT public_full
        # Note: stripping a redundant leading <h1> matching the document title can leave a single
        # long prose paragraph (>= 100 words), which is still substantive full text.
        if parsed.word_count < 40 or (len(substantive_blocks) < 2 and parsed.word_count < 100):
            return "partial_extraction", "http200_incomplete"

    if fetched.authorized:
        return "authorized_full", None
    return "public_full", None


# ---------------------------------------------------------------------------
# Multi-Source Extraction Router
# ---------------------------------------------------------------------------


@dataclass
class ExtractedContent:
    """Canonical result returned by ContentExtractionService."""

    canonical_url: str
    source_type: str
    source_domain: str
    title: str
    authors: list[str]
    published_at: str | None
    detected_language: str
    access_state: str
    fallback_reason: str | None
    blocks: list[ContentBlock]
    word_count: int
    provider_used: str
    duration_seconds: int | None = None
    external_media_id: str | None = None
    transcript: ResolvedTranscript | None = None
    transcript_availability: TranscriptAvailabilityState | None = None
    outbound_links: list[str] = field(default_factory=list)
    resolved_target_url: str | None = None
    latency_ms: int = 0
    cost_units: float = 0.0
    paywall_policy: str = "open_web"
    is_paywall_allowlisted: bool = False
    http_status: int | None = None

    def to_content_payload(self, article_id: str, content_version: int = 1) -> dict[str, Any]:
        """Serialize to OpenAPI ArticleContentPayload schema (v1)."""
        return {
            "schema_version": 1,
            "article_id": str(article_id),
            "content_version": content_version,
            "detected_language": self.detected_language,
            "blocks": [b.to_dict() for b in self.blocks],
            "transcript": self.transcript.to_dict() if self.transcript is not None else None,
        }


class ContentExtractionService:
    """Unified multi-source extraction service with free-first routing (Issue #9/#11, ADR-0011):
      - X Posts & X Long Articles: Free FxTwitter (`api.fxtwitter.com`) first; zero paid auto-fallback.
      - Standard Web: DirectHTTP -> Firecrawl Local (non-cloud container) -> CF Browser Run ->
        Firecrawl Cloud ONLY when explicitly approved (`allow_paid_fallback=True` & non-Discover context).
    """

    def __init__(
        self,
        *,
        primary_fetcher: ContentAcquisitionProvider | None = None,
        fxtwitter_provider: FxTwitterProvider | ContentAcquisitionProvider | None = None,
        firecrawl_local_provider: FirecrawlLocalProvider | ContentAcquisitionProvider | None = None,
        browser_run_provider: CloudflareBrowserRunProvider | ContentAcquisitionProvider | None = None,
        firecrawl_provider: FirecrawlProvider | ContentAcquisitionProvider | None = None,
        parser: SemanticHTMLParser | None = None,
        transcript_resolver: TranscriptResolver | None = None,
        resolve_dns: bool = False,
        allow_paid_fallback: bool | None = None,
        context: Literal["reader", "discover"] = "reader",
        firecrawl_budget_cap_usd: float | None = None,
    ) -> None:
        self.primary_fetcher: ContentAcquisitionProvider = primary_fetcher or DirectHTTPFetcher(
            resolve_dns=resolve_dns
        )
        self.fxtwitter_provider = fxtwitter_provider
        self.firecrawl_local_provider = firecrawl_local_provider
        self.browser_run_provider = browser_run_provider
        self.firecrawl_provider = firecrawl_provider
        self.parser = parser or SemanticHTMLParser()
        self.transcript_resolver = transcript_resolver or TranscriptResolver(
            resolve_dns_for_audio=resolve_dns
        )
        self.resolve_dns = resolve_dns
        self.context = context
        # Discover context ALWAYS blocks paid cloud fallback; reader context is fail-closed by default
        # unless `allow_paid_fallback=True` is explicitly approved.
        if context == "discover":
            self.allow_paid_fallback = False
        elif allow_paid_fallback is not None:
            self.allow_paid_fallback = allow_paid_fallback
        else:
            self.allow_paid_fallback = (
                os.environ.get("ALLOW_PAID_EXTRACTION_FALLBACK", "").strip().lower() == "true"
            )
        self.firecrawl_budget_cap_usd = firecrawl_budget_cap_usd

    def _firecrawl_available(self) -> bool:
        if self.context == "discover" or not self.allow_paid_fallback:
            return False
        if self.firecrawl_provider is None:
            return False
        if not getattr(self.firecrawl_provider, "is_configured", True):
            return False
        try:
            assert_billing_allowed(
                "firecrawl:cloud",
                allow_paid_fallback=self.allow_paid_fallback,
                estimated_cost_usd=0.001,
                budget_cap_usd=self.firecrawl_budget_cap_usd,
            )
            return True
        except PaidFallbackNotApprovedError:
            return False

    def _fetch_for_source(self, url: str, source_type: str) -> FetchedDocument:
        # X Posts & X Long Articles: free FxTwitter first when provider configured (zero paid X API / Firecrawl Cloud default)
        if source_type in {"x_post", "x_article"} and self.fxtwitter_provider is not None:
            return self.fxtwitter_provider.fetch(url)
        if source_type in {"x_post", "x_article", "wechat"} and self._firecrawl_available():
            assert self.firecrawl_provider is not None
            return self.firecrawl_provider.fetch(url)
        return self.primary_fetcher.fetch(url)

    def _pick_x_outbound_link(self, outbound_links: list[str]) -> str | None:
        for link in outbound_links:
            host = (urlsplit(link).hostname or "").lower()
            if host and host not in X_INTERNAL_HOSTS:
                return link
        return None

    def _parse_response(self, fetched: FetchedDocument, source_type: str) -> ParsedDocument:
        # Providers can return plausible HTML, Markdown and links alongside an HTTP error.
        if not 200 <= fetched.status_code < 300 or fetched.error_category:
            return ParsedDocument(
                title=fetched.canonical_url, authors=[], published_at=None, detected_language="und",
                blocks=[], word_count=0, outbound_links=[], raw_text_lower="",
            )
        parsed = self.parser.parse(
            html=fetched.html,
            base_url=fetched.canonical_url,
            markdown=fetched.markdown,
            metadata=fetched.metadata,
            source_type=source_type,
        )
        parsed.outbound_links = list(dict.fromkeys([*fetched.outbound_links, *parsed.outbound_links]))
        return parsed

    def extract(
        self,
        raw_url: str,
        *,
        x_save_mode: Literal["post", "linked_article"] = "post",
        linked_article_url: str | None = None,
        authorized_html: str | None = None,
        inline_transcript_tracks: list[TranscriptTrack] | None = None,
        audio_url: str | None = None,
        audio_lawfully_accessible: bool = False,
    ) -> ExtractedContent:
        """Extract canonical structured blocks and/or transcript for any P0 source."""
        safe_url = assert_safe_public_url(raw_url, resolve_dns=self.resolve_dns)
        canonical_url, _ = canonicalize_url(safe_url)
        source_type = detect_source_type(canonical_url)
        domain = (urlsplit(canonical_url).hostname or "").lower()

        # Admin Extraction Blocklist — short-circuit BEFORE any HTTP fetch
        policy = evaluate_extraction_policy(domain)
        if policy.decision == "blocklisted":
            return ExtractedContent(
                canonical_url=canonical_url,
                source_type=source_type,
                source_domain=domain,
                title=canonical_url,
                authors=[],
                published_at=None,
                detected_language="und",
                access_state="paywall_preview",
                fallback_reason="domain_blocklisted",
                blocks=[],
                word_count=0,
                provider_used="domain_blocklist",
                latency_ms=0,
                cost_units=0.0,
                paywall_policy=policy.paywall_policy,
                is_paywall_allowlisted=False,
            )

        # Optional lawful user-authorized capture (Zone C)
        if authorized_html is not None:
            fetched = FetchedDocument(
                url=raw_url,
                canonical_url=canonical_url,
                source_domain=domain,
                status_code=200,
                content_type="text/html",
                html=authorized_html,
                provider_used="authorized_web",
                authorized=True,
            )
        else:
            fetched = self._fetch_for_source(canonical_url, source_type)

        # Propagate FxTwitter detected `x_article` vs `x_post` identity instead of trusting `/status/` path alone
        if (
            200 <= fetched.status_code < 300
            and isinstance(fetched.metadata, dict)
            and fetched.metadata.get("x_content_kind") in {"x_article", "x_post"}
        ):
            source_type = str(fetched.metadata["x_content_kind"])

        parsed = self._parse_response(fetched, source_type)

        # X Post outbound-link choice (`x_save_mode == "linked_article"`)
        if source_type in {"x_post", "x_article"} and x_save_mode == "linked_article":
            target_url = linked_article_url or self._pick_x_outbound_link(parsed.outbound_links)
            if target_url:
                linked_result = self.extract(target_url, x_save_mode="post")
                linked_result.resolved_target_url = linked_result.canonical_url
                return linked_result

        # Transcript-First resolution for YouTube & Podcast
        external_media_id: str | None = None
        transcript: ResolvedTranscript | None = None
        transcript_availability: TranscriptAvailabilityState | None = None
        if source_type == "youtube":
            external_media_id = extract_youtube_video_id(fetched.canonical_url)
            transcript, transcript_availability = self.transcript_resolver.resolve_with_status(
                canonical_url=fetched.canonical_url,
                external_media_id=external_media_id,
                audio_language_hint=parsed.detected_language if parsed.detected_language != "und" else None,
                audio_url=audio_url or fetched.audio_url,
                audio_lawfully_accessible=audio_lawfully_accessible or fetched.audio_lawfully_accessible,
                inline_tracks=[*fetched.transcript_tracks, *(inline_transcript_tracks or [])],
            )
        elif source_type == "podcast":
            external_media_id = extract_podcast_media_id(fetched.canonical_url)
            transcript, transcript_availability = self.transcript_resolver.resolve_with_status(
                canonical_url=fetched.canonical_url,
                external_media_id=external_media_id,
                audio_language_hint=parsed.detected_language if parsed.detected_language != "und" else None,
                audio_url=audio_url or fetched.audio_url,
                audio_lawfully_accessible=audio_lawfully_accessible or fetched.audio_lawfully_accessible,
                inline_tracks=[*fetched.transcript_tracks, *(inline_transcript_tracks or [])],
            )

        access_state, fallback_reason = classify_access_state(
            fetched=fetched,
            parsed=parsed,
            source_type=source_type,
            transcript=transcript,
        )

        # Free-first fallback chain for standard web articles when Stage 1 is partial/failed
        # (NEVER escalate 401/403 paywalls or unsupported formats):
        #   Stage 2a: Firecrawl Local (non-cloud container)
        #   Stage 2b: Cloudflare Browser Run (bounded dynamic rendering)
        #   Stage 3: Firecrawl Cloud (ONLY if explicitly approved & non-Discover)
        if source_type == "web" and authorized_html is None and access_state in {"partial_extraction", "fetch_failed"}:
            escalation_chain: list[ContentAcquisitionProvider] = []
            if (
                self.firecrawl_local_provider is not None
                and getattr(self.firecrawl_local_provider, "is_configured", True)
            ):
                escalation_chain.append(self.firecrawl_local_provider)
            if (
                self.browser_run_provider is not None
                and getattr(self.browser_run_provider, "is_configured", True)
            ):
                escalation_chain.append(self.browser_run_provider)
            if self._firecrawl_available() and self.firecrawl_provider is not None:
                escalation_chain.append(self.firecrawl_provider)

            for fallback_provider in escalation_chain:
                if access_state in {"public_full", "authorized_full", "paywall_preview", "paywall_direct"}:
                    break
                if fetched.provider_used == fallback_provider.provider_name:
                    continue
                escalated_fetched = fallback_provider.fetch(fetched.canonical_url)
                if escalated_fetched.status_code in {401, 402, 403}:
                    is_provider_error = escalated_fetched.error_category in {
                        "provider_http_error",
                        "provider_auth_error",
                    }
                    if not is_provider_error and (
                        access_state == "fetch_failed" or escalated_fetched.status_code in {401, 402}
                    ):
                        paywall_reason = (
                            "paywall_402" if escalated_fetched.status_code == 402 else "paywall_401_403"
                        )
                        if access_state == "fetch_failed":
                            fetched = escalated_fetched
                            parsed = self._parse_response(escalated_fetched, source_type)
                        access_state, fallback_reason = "paywall_preview", paywall_reason
                    break
                escalated_parsed = self._parse_response(escalated_fetched, source_type)
                esc_state, esc_reason = classify_access_state(
                    fetched=escalated_fetched,
                    parsed=escalated_parsed,
                    source_type=source_type,
                    transcript=None,
                )
                # Constitution IV: immediately lock factual paywall regardless of word count and halt escalation.
                if esc_state in {"paywall_preview", "paywall_direct"}:
                    fetched = escalated_fetched
                    parsed = escalated_parsed
                    access_state, fallback_reason = esc_state, esc_reason
                    break
                if esc_state in {"public_full", "authorized_full"} or escalated_parsed.word_count > parsed.word_count:
                    fetched = escalated_fetched
                    parsed = escalated_parsed
                    access_state, fallback_reason = esc_state, esc_reason

        detected_lang = parsed.detected_language
        if transcript is not None and (not parsed.blocks or parsed.word_count < 15):
            detected_lang = transcript.audio_language

        return ExtractedContent(
            canonical_url=fetched.canonical_url,
            source_type=source_type,
            source_domain=fetched.source_domain,
            title=parsed.title,
            authors=parsed.authors,
            published_at=parsed.published_at,
            detected_language=detected_lang,
            access_state=access_state,
            fallback_reason=fallback_reason,
            blocks=parsed.blocks,
            word_count=parsed.word_count,
            provider_used=fetched.provider_used,
            duration_seconds=parsed.duration_seconds,
            external_media_id=external_media_id,
            transcript=transcript,
            transcript_availability=transcript_availability,
            outbound_links=parsed.outbound_links,
            http_status=fetched.status_code or None,
            resolved_target_url=None,
            latency_ms=fetched.latency_ms,
            cost_units=fetched.cost_units,
            paywall_policy=policy.paywall_policy,
            is_paywall_allowlisted=policy.is_paywall_allowlisted,
        )
