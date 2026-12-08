"""Multi-source content acquisition, semantic parsing, access-state classification, and routing.

Implements ADR 0005 strict separation:
  Fetcher (DirectHTTPFetcher / FirecrawlProvider)
    -> Parser (SemanticHTMLParser / WeChat cleaner / Markdown fallback -> ContentBlock via locators.py)
    -> Access-State Classifier (never equates HTTP 200 with public_full)
    -> Multi-source Router (web, x_post, x_article, wechat, youtube, podcast)
"""

from __future__ import annotations

import json
import os
import re
import time
from dataclasses import dataclass, field
from typing import Any, Literal, Protocol, runtime_checkable
from urllib.parse import parse_qs, urljoin, urlsplit

import httpx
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
UNSUPPORTED_EXTENSIONS = (".pdf", ".epub", ".zip", ".mp3", ".mp4", ".mov", ".png", ".jpg", ".jpeg")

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

        owns_client = self._client is None
        client = self._client or httpx.Client(
            timeout=timeout_seconds,
            follow_redirects=False,
            headers={"User-Agent": "ReaderPodBot/0.1 (+https://readerpod.example)"},
        )
        try:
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
                html=response.text,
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
        finally:
            if owns_client:
                client.close()


class FirecrawlProvider:
    """Clean Firecrawl Scrape adapter implementing ContentAcquisitionProvider (ADR 0005)."""

    provider_name = "firecrawl"

    def __init__(
        self,
        *,
        api_key: str | None = None,
        base_url: str = "https://api.firecrawl.dev/v1/scrape",
        client: httpx.Client | None = None,
        resolve_dns: bool = False,
    ) -> None:
        if api_key is None:
            api_key = os.environ.get("FIRECRAWL_API_KEY", "")
            if not api_key:
                try:
                    from django.conf import settings
                    from django.core.exceptions import ImproperlyConfigured

                    api_key = getattr(settings, "FIRECRAWL_API_KEY", "")
                except (ImportError, ImproperlyConfigured):
                    api_key = ""
        self._api_key = api_key
        self.base_url = base_url
        self._client = client
        self.resolve_dns = resolve_dns

    @property
    def is_configured(self) -> bool:
        return bool(self._api_key)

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

        owns_client = self._client is None
        client = self._client or httpx.Client(timeout=timeout_seconds)
        try:
            response = client.post(
                self.base_url,
                headers={
                    "Authorization": f"Bearer {self._api_key}",
                    "Content-Type": "application/json",
                },
                json={
                    "url": canonical_url,
                    "formats": ["html", "markdown"],
                    "onlyMainContent": True,
                },
            )
            latency_ms = int((time.monotonic() - started) * 1000)
            if response.status_code in {401, 403}:
                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=response.status_code,
                    provider_used=self.provider_name,
                    error_category="provider_auth_error",
                    latency_ms=latency_ms,
                )
            if response.status_code >= 400:
                return FetchedDocument(
                    url=url,
                    canonical_url=canonical_url,
                    source_domain=domain,
                    status_code=response.status_code,
                    provider_used=self.provider_name,
                    error_category="provider_http_error",
                    latency_ms=latency_ms,
                )

            payload = response.json()
            data = payload.get("data") if isinstance(payload, dict) else {}
            if not isinstance(data, dict):
                data = {}
            metadata = data.get("metadata") if isinstance(data.get("metadata"), dict) else {}
            source_status = int(metadata.get("statusCode", 200))
            source_url = metadata.get("sourceURL") or canonical_url
            resolved_canonical, _ = canonicalize_url(source_url)
            resolved_domain = (urlsplit(resolved_canonical).hostname or "").lower()

            return FetchedDocument(
                url=url,
                canonical_url=resolved_canonical,
                source_domain=resolved_domain,
                status_code=source_status,
                content_type="text/html",
                html=data.get("html") or "",
                markdown=data.get("markdown"),
                metadata=metadata,
                provider_used=self.provider_name,
                latency_ms=latency_ms,
                cost_units=1.0,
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
                error_category="parse_failed",
                latency_ms=int((time.monotonic() - started) * 1000),
            )
        finally:
            if owns_client:
                client.close()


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


def clean_wechat_html(raw_html: str) -> str:
    """Strip WeChat Official Account boilerplate/footer noise and normalize data-src images."""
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
    """Convert provider Markdown into deterministic ContentBlocks when HTML is unavailable."""
    raw_blocks: list[dict[str, Any]] = []
    lines = (markdown_text or "").splitlines()
    in_code = False
    code_lines: list[str] = []
    para_lines: list[str] = []

    def flush_para() -> None:
        if para_lines:
            text = " ".join(para_lines).strip()
            if text:
                raw_blocks.append({"block_type": "paragraph", "plain_text": text})
            para_lines.clear()

    for line in lines:
        stripped = line.strip()
        if stripped.startswith("```"):
            flush_para()
            if in_code:
                raw_blocks.append({"block_type": "code", "plain_text": "\n".join(code_lines).strip()})
                code_lines.clear()
                in_code = False
            else:
                in_code = True
            continue
        if in_code:
            code_lines.append(line)
            continue
        if not stripped:
            flush_para()
            continue
        if stripped in {"---", "***", "___"}:
            flush_para()
            raw_blocks.append({"block_type": "divider", "plain_text": "---"})
            continue
        heading_match = re.match(r"^(#{1,6})\s+(.+)$", stripped)
        if heading_match:
            flush_para()
            raw_blocks.append(
                {
                    "block_type": "heading",
                    "level": len(heading_match.group(1)),
                    "plain_text": heading_match.group(2).strip(),
                }
            )
            continue
        if stripped.startswith("> "):
            flush_para()
            raw_blocks.append({"block_type": "blockquote", "plain_text": stripped[2:].strip()})
            continue
        list_match = re.match(r"^(?:[-*+]|\d+\.)\s+(.+)$", stripped)
        if list_match:
            flush_para()
            raw_blocks.append({"block_type": "list_item", "plain_text": list_match.group(1).strip()})
            continue
        img_match = re.match(r"^!\[([^\]]*)\]\((https?://[^)\s]+)\)$", stripped)
        if img_match:
            flush_para()
            raw_blocks.append(
                {
                    "block_type": "image",
                    "plain_text": img_match.group(1).strip() or "Image",
                    "media_ref": img_match.group(2).strip(),
                }
            )
            continue
        para_lines.append(stripped)

    flush_para()
    if code_lines:
        raw_blocks.append({"block_type": "code", "plain_text": "\n".join(code_lines).strip()})
    return build_content_blocks(raw_blocks)


class SemanticHTMLParser:
    """Defuddle-style semantic HTML parser producing deterministic ContentBlocks."""

    REMOVE_TAGS = ("script", "style", "noscript", "iframe", "svg", "canvas", "nav", "footer", "aside", "form", "button")

    def _extract_jsonld_info(self, soup: BeautifulSoup) -> tuple[bool | None, int | None]:
        accessible_for_free: bool | None = None
        duration_seconds: int | None = None
        for script in soup.find_all("script", attrs={"type": "application/ld+json"}):
            try:
                data = json.loads(script.string or "")
            except (ValueError, TypeError):
                continue
            items = data if isinstance(data, list) else [data]
            for entry in items:
                if not isinstance(entry, dict):
                    continue
                if "isAccessibleForFree" in entry:
                    val = entry["isAccessibleForFree"]
                    if isinstance(val, bool):
                        accessible_for_free = val
                    elif isinstance(val, str):
                        accessible_for_free = val.lower() == "true"
                if "duration" in entry and isinstance(entry["duration"], str):
                    m = re.match(r"^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$", entry["duration"])
                    if m:
                        hours = int(m.group(1) or 0)
                        mins = int(m.group(2) or 0)
                        secs = int(m.group(3) or 0)
                        duration_seconds = hours * 3600 + mins * 60 + secs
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

        soup = BeautifulSoup(html or "", "html.parser")
        jsonld_free, duration_seconds = self._extract_jsonld_info(soup)
        title, authors, published_at, html_lang = self._extract_meta(soup, meta)

        # Capture full visible text before stripping for accurate paywall/cookie-wall detection
        soup_for_text = BeautifulSoup(html or "", "html.parser")
        for t in soup_for_text.find_all(["script", "style"]):
            t.decompose()
        raw_text_lower = re.sub(r"\s+", " ", soup_for_text.get_text(" ", strip=True)).lower()
        if not raw_text_lower and markdown:
            raw_text_lower = re.sub(r"\s+", " ", markdown).lower()

        for tag_name in self.REMOVE_TAGS:
            for node in soup.find_all(tag_name):
                node.decompose()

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
                src = str(node.get("src") or node.get("data-src") or "").strip()
                if not src or src.startswith("data:"):
                    continue
                abs_src = urljoin(base_url, src)
                if not abs_src.startswith(("http://", "https://")):
                    continue
                caption = str(node.get("alt") or "").strip()
                fig = node.find_parent("figure")
                if not caption and fig and fig.find("figcaption"):
                    caption = fig.find("figcaption").get_text(" ", strip=True)
                raw_blocks.append(
                    {
                        "block_type": "image",
                        "plain_text": caption or "Image",
                        "media_ref": abs_src,
                    }
                )
            elif node.name == "hr":
                raw_blocks.append({"block_type": "divider", "plain_text": "---"})

        blocks = build_content_blocks(raw_blocks) if raw_blocks else []
        if not blocks and markdown:
            blocks = parse_markdown_to_blocks(markdown)

        all_text = " ".join(b.plain_text for b in blocks if b.block_type not in {"image", "divider"})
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
    if fetched.error_category == "unsupported_mime" or _is_unsupported_url_or_mime(
        fetched.canonical_url, fetched.content_type
    ):
        return "unsupported_format", "unsupported_mime"

    if fetched.status_code in {401, 403}:
        return "paywall_preview", "paywall_401_403"

    if fetched.status_code == 0 or fetched.status_code >= 400 or fetched.error_category in {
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

    # Detect HTTP 200 paywall teasers / subscriber walls (never classify as public_full)
    has_paywall_marker = any(marker in combined_text for marker in PAYWALL_TEXT_MARKERS)
    if has_paywall_marker and (parsed.word_count < 180 or parsed.jsonld_accessible_for_free is False):
        return "paywall_preview", "http200_incomplete"
    if parsed.jsonld_accessible_for_free is False and parsed.word_count < 120:
        return "paywall_preview", "http200_incomplete"

    # Detect HTTP 200 cookie-wall / JS-placeholder / bot-challenge pages
    has_cookie_or_js_wall = any(marker in combined_text for marker in COOKIE_OR_JS_WALL_MARKERS)
    if has_cookie_or_js_wall and parsed.word_count < 120:
        return "partial_extraction", "http200_incomplete"

    # Minimum substantive content thresholds by source type
    substantive_blocks = [b for b in parsed.blocks if b.block_type not in {"image", "divider"}]
    if source_type == "x_post":
        if parsed.word_count < 3 and not substantive_blocks:
            return "partial_extraction", "http200_incomplete"
    elif source_type in {"youtube", "podcast"}:
        if transcript is None and parsed.word_count < 15:
            return "partial_extraction", "http200_incomplete"
    else:
        # web, wechat, x_article: HTTP 200 with thin/empty body is partial_extraction, NOT public_full
        if parsed.word_count < 40 or len(substantive_blocks) < 2:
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
    """Unified multi-source extraction service with low-cost-first + Firecrawl escalation."""

    def __init__(
        self,
        *,
        primary_fetcher: ContentAcquisitionProvider | None = None,
        firecrawl_provider: FirecrawlProvider | ContentAcquisitionProvider | None = None,
        parser: SemanticHTMLParser | None = None,
        transcript_resolver: TranscriptResolver | None = None,
        resolve_dns: bool = False,
        allow_paid_fallback: bool = True,
        firecrawl_budget_cap_usd: float | None = None,
    ) -> None:
        self.primary_fetcher: ContentAcquisitionProvider = primary_fetcher or DirectHTTPFetcher(
            resolve_dns=resolve_dns
        )
        self.firecrawl_provider = firecrawl_provider
        self.parser = parser or SemanticHTMLParser()
        self.transcript_resolver = transcript_resolver or TranscriptResolver(
            resolve_dns_for_audio=resolve_dns
        )
        self.resolve_dns = resolve_dns
        self.allow_paid_fallback = allow_paid_fallback
        self.firecrawl_budget_cap_usd = firecrawl_budget_cap_usd

    def _firecrawl_available(self) -> bool:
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
        # ADR 0005: Complex P0 multi-source targets route through Firecrawl when configured;
        # standard web articles always try low-cost primary extraction first.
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

        # ADR 0004: Extraction Domain Policy (Admin Blocklist & Paywall Allowlist) — short-circuit BEFORE any HTTP fetch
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

        if policy.decision == "paywall_handoff" and authorized_html is None:
            return ExtractedContent(
                canonical_url=canonical_url,
                source_type=source_type,
                source_domain=domain,
                title=canonical_url,
                authors=[],
                published_at=None,
                detected_language="und",
                access_state="paywall_preview",
                fallback_reason="paywall_allowlist_handoff",
                blocks=[],
                word_count=0,
                provider_used="paywall_allowlist_policy",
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

        # Parse initial response
        parsed = self.parser.parse(
            html=fetched.html,
            base_url=fetched.canonical_url,
            markdown=fetched.markdown,
            metadata=fetched.metadata,
            source_type=source_type,
        )

        # Merge any fetcher-provided outbound links
        all_outbound = list(dict.fromkeys([*fetched.outbound_links, *parsed.outbound_links]))

        # X Post outbound-link choice (`x_save_mode == "linked_article"`)
        if source_type in {"x_post", "x_article"} and x_save_mode == "linked_article":
            target_url = linked_article_url or self._pick_x_outbound_link(all_outbound)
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

        # Escalate standard web articles to Firecrawl ONLY when low-cost extraction is
        # partial or failed (NEVER escalate paywall 401/403 or unsupported formats).
        if (
            source_type == "web"
            and authorized_html is None
            and access_state in {"partial_extraction", "fetch_failed"}
            and self._firecrawl_available()
            and fetched.provider_used != "firecrawl"
        ):
            assert self.firecrawl_provider is not None
            escalated_fetched = self.firecrawl_provider.fetch(fetched.canonical_url)
            escalated_parsed = self.parser.parse(
                html=escalated_fetched.html,
                base_url=escalated_fetched.canonical_url,
                markdown=escalated_fetched.markdown,
                metadata=escalated_fetched.metadata,
                source_type=source_type,
            )
            esc_state, esc_reason = classify_access_state(
                fetched=escalated_fetched,
                parsed=escalated_parsed,
                source_type=source_type,
                transcript=None,
            )
            # Adopt escalated result if it improved access state or word count
            if esc_state in {"public_full", "authorized_full"} or escalated_parsed.word_count > parsed.word_count:
                fetched = escalated_fetched
                parsed = escalated_parsed
                access_state, fallback_reason = esc_state, esc_reason
                all_outbound = list(dict.fromkeys([*fetched.outbound_links, *parsed.outbound_links]))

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
            outbound_links=all_outbound,
            resolved_target_url=None,
            latency_ms=fetched.latency_ms,
            cost_units=fetched.cost_units,
            paywall_policy=policy.paywall_policy,
            is_paywall_allowlisted=policy.is_paywall_allowlisted,
        )
