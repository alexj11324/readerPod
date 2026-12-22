"""Comprehensive unit & fixed-version regression fixture tests for multi-source extraction.

Covers:
- Standard web article semantic parsing (headings, paragraphs, quotes, lists, code, tables, images, locators)
- HTTP 200 incomplete detection (cookie wall, JS placeholder, thin teaser, JSON-LD paywall)
- Low-cost-first + FirecrawlProvider escalation (and Firecrawl httpx transport adapter)
- Paywall HTTP 401/403 (never bypassed, never escalated) & lawful authorized capture
- Unsupported P1 formats (PDF)
- X Post / X Article (`x_save_mode="post"` vs `"linked_article"` + SSRF guard)
- WeChat Official Account boilerplate/footer stripping & `data-src` image normalization
- YouTube & Podcast Transcript-First, STT Fallback priority (cache -> captions/RSS -> STT)
- Translated-caption non-mislabeling (`audio_language` vs `transcript_language` & `is_translated_track`)
"""

from __future__ import annotations

import json
import uuid
from dataclasses import dataclass, field

import httpx
import pytest

from apps.extraction.locators import LOCATOR_BLOCK_RE, LOCATOR_TRANSCRIPT_RE
from apps.extraction.security import UnsafeURLError
from apps.extraction.service import (
    CloudflareBrowserRunProvider,
    ContentExtractionService,
    DirectHTTPFetcher,
    FetchedDocument,
    FirecrawlLocalProvider,
    FirecrawlProvider,
    FxTwitterProvider,
    extract_podcast_media_id,
    extract_youtube_video_id,
)
from apps.extraction.transcripts import (
    InMemoryTranscriptCache,
    TranscriptResolver,
    TranscriptTrack,
)

# ---------------------------------------------------------------------------
# Fixed-Version HTML / Provider Fixtures
# ---------------------------------------------------------------------------

WEB_LONGFORM_HTML = """<!doctype html>
<html lang="en">
<head>
  <title>How to Read Deeply | Example Essays</title>
  <meta property="og:title" content="How to Read Deeply" />
  <meta name="author" content="Jane Essayist" />
  <meta property="article:published_time" content="2026-10-01T12:00:00Z" />
</head>
<body>
  <nav><a href="/">Home</a><a href="/about">About</a></nav>
  <article>
    <h1>How to Read Deeply</h1>
    <p>Deep reading requires sustained attention, structured reflection, and calm tools that keep distractions out of the way. See <a href="https://example.org/reference">the reference study</a> for details.</p>
    <h2>Why Structure Matters</h2>
    <blockquote>A good reader treats every paragraph as a stable anchor for future thought, translation, and synthesis.</blockquote>
    <ul>
      <li>Preserve semantic hierarchy across headings and lists.</li>
      <li>Keep deterministic locators stable across typography and layout changes.</li>
    </ul>
    <pre><code>def locator(pos: int, text: str) -> str:
    return f"blk_v1_{pos:04d}"</code></pre>
    <table>
      <tr><th>Stage</th><th>Responsibility</th></tr>
      <tr><td>Fetcher</td><td>Acquire raw HTML or transcript safely</td></tr>
      <tr><td>Parser</td><td>Emit deterministic ContentBlocks</td></tr>
    </table>
    <figure>
      <img src="/images/diagram.png" alt="Pipeline Diagram" />
      <figcaption>Three-stage extraction pipeline</figcaption>
    </figure>
    <hr />
    <p>When extraction separates fetching from parsing, regressions can be caught deterministically against fixed fixtures before shipping to readers.</p>
  </article>
  <footer>Copyright 2026 Example Essays</footer>
</body>
</html>
"""

HTTP200_COOKIE_WALL_HTML = """<!doctype html>
<html lang="en">
<head><title>Just a moment...</title></head>
<body>
  <main>
    <h1>Checking your browser before accessing example.com</h1>
    <p>Please enable JavaScript and cookies to continue.</p>
  </main>
</body>
</html>
"""

HTTP200_PAYWALL_TEASER_HTML = """<!doctype html>
<html lang="en">
<head>
  <title>Inside the Modern Chip Race</title>
  <script type="application/ld+json">
    {"@context": "https://schema.org", "@type": "NewsArticle", "isAccessibleForFree": false}
  </script>
</head>
<body>
  <article>
    <h1>Inside the Modern Chip Race</h1>
    <p>Semiconductor fabrication has become the defining industrial bottleneck of the decade.</p>
    <p>Subscribe to continue reading this article. Already a subscriber? Sign in to continue reading.</p>
  </article>
</body>
</html>
"""

X_POST_WITH_OUTBOUND_LINK_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta property="og:title" content="Alex on X: Great essay on reading tools" />
  <meta name="author" content="@alex" />
</head>
<body>
  <article>
    <p>Really enjoyed this deep dive on calm reading tools and deterministic locators:
      <a href="https://x.com/alex/status/12345">self</a>
      <a href="https://essays.example.com/how-to-read-deeply">https://essays.example.com/how-to-read-deeply</a>
    </p>
  </article>
</body>
</html>
"""

WECHAT_ARTICLE_HTML = """<!doctype html>
<html lang="zh-Hans">
<head><title>深度阅读与信息架构</title></head>
<body>
  <h1 id="activity-name">深度阅读与信息架构</h1>
  <a id="js_name">技术沉思录</a>
  <div id="js_content">
    <h2>一、为什么需要稳定的段落定位</h2>
    <p>在跨语言阅读、语音朗读以及 AI 共读场景中，每一段正文都需要具备确定性的定位标识。这样无论字体大小或设备屏幕如何变化，划线、笔记与对照翻译都不会错位。</p>
    <p>微信公众号文章往往包含大量尾部推荐、二维码引导以及点赞在看等噪声模块，需要在解析阶段精准清理，同时完整保留正文排版与插图。</p>
    <img data-src="https://mmbiz.qpic.cn/mmbiz_png/example_chart.png" alt="架构示意图" />
    <p>通过将获取器、解析器与渲染器严格解耦，我们可以在本地回归测试集上持续验证提取质量。</p>
    <p>长按识别二维码关注公众号</p>
    <p>点击上方蓝字设为星标，往期推荐</p>
    <p>阅读原文 点赞 在看</p>
  </div>
  <div id="js_pc_qr_code"><p>扫描二维码关注</p></div>
  <div class="rich_media_tool"><p>分享收藏在看</p></div>
</body>
</html>
"""


@dataclass
class StubFetcher:
    responses: dict[str, FetchedDocument]
    provider_name: str = "defuddle"
    calls: list[str] = field(default_factory=list)

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument:
        self.calls.append(url)
        if url in self.responses:
            return self.responses[url]
        return FetchedDocument(
            url=url,
            canonical_url=url,
            source_domain="example.com",
            status_code=404,
            provider_used=self.provider_name,
            error_category="parse_failed",
        )


@dataclass
class StubExistingTranscriptProvider:
    tracks: list[TranscriptTrack]
    provider_name: str = "youtube_captions"
    call_count: int = 0

    def fetch_tracks(
        self,
        url: str,
        *,
        external_media_id: str | None = None,
        audio_language_hint: str | None = None,
    ) -> list[TranscriptTrack]:
        self.call_count += 1
        return list(self.tracks)


@dataclass
class StubSTTProvider:
    track: TranscriptTrack
    provider_name: str = "stt_stub"
    call_count: int = 0

    def transcribe(self, audio_url: str, *, audio_language_hint: str | None = None) -> TranscriptTrack:
        self.call_count += 1
        return self.track


# ---------------------------------------------------------------------------
# 1. Standard Web Article Extraction & Deterministic Locators
# ---------------------------------------------------------------------------


def test_web_longform_article_extracts_semantic_blocks_without_firecrawl():
    url = "https://essays.example.com/how-to-read-deeply"
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="essays.example.com",
                status_code=200,
                html=WEB_LONGFORM_HTML,
                provider_used="defuddle",
            )
        }
    )
    firecrawl = StubFetcher(responses={}, provider_name="firecrawl")
    service = ContentExtractionService(primary_fetcher=primary, firecrawl_provider=firecrawl)

    result = service.extract(url)

    assert result.source_type == "web"
    assert result.access_state == "public_full"
    assert result.fallback_reason is None
    assert result.provider_used == "defuddle"
    assert result.title == "How to Read Deeply"
    assert result.authors == ["Jane Essayist"]
    assert result.published_at == "2026-10-01T12:00:00Z"
    assert result.detected_language == "en"
    assert result.word_count >= 60
    assert firecrawl.calls == []  # Low-cost primary succeeded; Firecrawl NOT called

    block_types = {b.block_type for b in result.blocks}
    assert {"heading", "paragraph", "blockquote", "list_item", "code", "table", "image", "divider"}.issubset(
        block_types
    )
    assert all(LOCATOR_BLOCK_RE.match(b.locator_id) for b in result.blocks)

    img_block = next(b for b in result.blocks if b.block_type == "image")
    assert img_block.media_ref == "https://essays.example.com/images/diagram.png"
    assert img_block.plain_text == "Pipeline Diagram"

    payload = result.to_content_payload(article_id=str(uuid.uuid4()), content_version=1)
    assert payload["schema_version"] == 1
    assert payload["transcript"] is None
    assert len(payload["blocks"]) == len(result.blocks)


# ---------------------------------------------------------------------------
# 2. HTTP 200 Incomplete Detection & Firecrawl Escalation
# ---------------------------------------------------------------------------


def _news_access(domain: str, word_count: int, notice: str = "") -> tuple[str, str | None]:
    # Keep the visible notice outside the article so it cannot move the word-count boundary.
    words = (
        "For years the local library opened its doors after the first train had already left town. "
        "Readers who worked in the city had to wait until Saturday to collect a book or ask a "
        "librarian for help with local research. "
        "That changed in March when volunteers began taking turns at the desk before sunrise. "
        "Commuters can now pick up a novel on the way to the station and return it on the same "
        "walk home when they finish reading it. "
        "The first month has already brought more than a hundred visits. Some passengers have "
        "started arriving early enough to read the paper by the window, where they can see the "
        "crossing lights before the morning train comes into view again."
    ).split()
    url = f"https://{domain}/library"
    page = FetchedDocument(
        url=url,
        canonical_url=url,
        source_domain=domain,
        status_code=200,
        html=(
            f"<div>{notice}</div><article><p>{' '.join(words[:40])}</p>"
            f"<p>{' '.join(words[40:word_count])}</p></article>"
        ),
    )
    result = ContentExtractionService(primary_fetcher=StubFetcher({url: page})).extract(url)
    assert result.word_count == word_count
    return result.access_state, result.fallback_reason


@pytest.mark.parametrize("domain", ["apple.news", "www.apple.news"])
def test_apple_news_short_pages_need_no_redirect_notice(domain):
    assert _news_access(domain, 119) == ("fetch_failed", "apple_news_interstitial")
    assert _news_access(domain, 120) == ("public_full", None)


def test_opening_story_alone_only_rejects_short_publisher_pages():
    assert _news_access("news.example.org", 79) == ("public_full", None)
    assert _news_access("news.example.org", 79, "Opening story…") == (
        "fetch_failed", "apple_news_interstitial"
    )
    assert _news_access("news.example.org", 80, "Opening story…") == ("public_full", None)


@pytest.mark.parametrize(
    "cue", ["Learn more about Apple News", "If the story doesn’t open", "Click here", "Tap here"]
)
def test_apple_news_redirect_cues_require_opening_story_on_long_publisher_pages(cue):
    assert _news_access("news.example.org", 120, cue) == ("public_full", None)
    assert _news_access("news.example.org", 120, f"Opening <b>STORY</b>… {cue}") == (
        "fetch_failed", "apple_news_interstitial"
    )


def test_http200_cookie_wall_is_never_classified_as_public_full():
    url = "https://blocked.example.com/article"
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="blocked.example.com",
                status_code=200,
                html=HTTP200_COOKIE_WALL_HTML,
                provider_used="defuddle",
            )
        }
    )
    service = ContentExtractionService(primary_fetcher=primary)

    result = service.extract(url)

    assert result.access_state == "partial_extraction"
    assert result.fallback_reason == "http200_incomplete"


def test_http200_paywall_teaser_is_classified_as_paywall_preview():
    url = "https://news.example.com/chip-race"
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="news.example.com",
                status_code=200,
                html=HTTP200_PAYWALL_TEASER_HTML,
                provider_used="defuddle",
            )
        }
    )
    service = ContentExtractionService(primary_fetcher=primary)

    result = service.extract(url)

    assert result.access_state == "paywall_preview"
    assert result.fallback_reason == "http200_incomplete"
    assert "Semiconductor fabrication" in " ".join(block.plain_text for block in result.blocks)


def test_web_partial_extraction_escalates_to_firecrawl_when_configured():
    url = "https://spa.example.com/essay"
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="spa.example.com",
                status_code=200,
                html="<html><body><div id='root'>Please enable JavaScript</div></body></html>",
                provider_used="defuddle",
            )
        }
    )
    firecrawl = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="spa.example.com",
                status_code=200,
                html=WEB_LONGFORM_HTML,
                provider_used="firecrawl",
                cost_units=1.0,
            )
        },
        provider_name="firecrawl",
    )
    # Default fail-closed: paid Firecrawl Cloud must NOT run unless explicitly opted in
    default_service = ContentExtractionService(primary_fetcher=primary, firecrawl_provider=firecrawl)
    default_result = default_service.extract(url)
    assert firecrawl.calls == []
    assert default_result.provider_used == "defuddle"

    # Discover context NEVER escalates to paid Firecrawl Cloud even when allow_paid_fallback=True
    discover_service = ContentExtractionService(
        primary_fetcher=primary,
        firecrawl_provider=firecrawl,
        allow_paid_fallback=True,
        context="discover",
    )
    discover_service.extract(url)
    assert firecrawl.calls == []

    # Explicit non-Discover reader opt-in allows paid Firecrawl Cloud fallback
    primary.calls.clear()
    service = ContentExtractionService(
        primary_fetcher=primary,
        firecrawl_provider=firecrawl,
        allow_paid_fallback=True,
        context="reader",
    )

    result = service.extract(url)

    assert primary.calls == [url]
    assert firecrawl.calls == [url]
    assert result.access_state == "public_full"
    assert result.provider_used == "firecrawl"
    assert result.cost_units == 1.0


def test_firecrawl_provider_adapter_parses_markdown_and_sends_bearer_token():
    captured_headers: dict[str, str] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured_headers.update(dict(request.headers))
        body = json.loads(request.content.decode("utf-8"))
        assert body["url"] == "https://example.com/md-post"
        return httpx.Response(
            200,
            json={
                "success": True,
                "data": {
                    "markdown": "# Markdown Title\n\nFirst paragraph with enough words to represent a full public article for extraction testing across multiple sentences and ideas.\n\nSecond paragraph confirming deterministic markdown fallback parsing when raw HTML is absent from the response payload returned by the scraping provider.",
                    "metadata": {
                        "title": "Markdown Title",
                        "sourceURL": "https://example.com/md-post",
                        "statusCode": 200,
                        "language": "en",
                    },
                },
            },
        )

    client = httpx.Client(transport=httpx.MockTransport(handler))
    provider = FirecrawlProvider(api_key="fc-test-key", client=client)
    service = ContentExtractionService(
        primary_fetcher=StubFetcher(responses={}),
        firecrawl_provider=provider,
        allow_paid_fallback=True,
        context="reader",
    )

    result = service.extract("https://example.com/md-post")

    assert captured_headers.get("authorization") == "Bearer fc-test-key"
    assert result.provider_used == "firecrawl"
    assert result.access_state == "public_full"
    assert result.blocks[0].block_type == "heading"
    assert result.blocks[0].plain_text == "Markdown Title"
    client.close()


def test_firecrawl_provider_uses_ai_gateway_byok_v2_transport(monkeypatch):
    captured: dict[str, object] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured["url"] = str(request.url)
        captured["headers"] = dict(request.headers)
        captured["body"] = json.loads(request.content.decode("utf-8"))
        return httpx.Response(
            200,
            json={
                "success": True,
                "data": {
                    "markdown": "# Gateway Title\n\nEnough public article prose for the provider adapter regression test. This paragraph contains enough words to pass the extraction quality checks.\n\nA second paragraph confirms the markdown path remains intact through the shared v2 transport.",
                    "metadata": {"title": "Gateway Title", "sourceURL": "https://example.com/gateway-post", "statusCode": 200},
                },
            },
        )

    monkeypatch.setenv("CF_AIG_TOKEN", "aig-test-token")
    monkeypatch.setenv("CF_AIG_FIRECRAWL_PROVIDER", "custom-firecrawl")
    monkeypatch.setenv("FIRECRAWL_API_KEY", "direct-key-must-not-win")
    client = httpx.Client(transport=httpx.MockTransport(handler))
    provider = FirecrawlProvider(client=client)
    service = ContentExtractionService(
        primary_fetcher=StubFetcher(responses={}),
        firecrawl_provider=provider,
        allow_paid_fallback=True,
        context="reader",
    )

    result = service.extract("https://example.com/gateway-post")

    assert captured["url"] == (
        "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/"
        "readerpod-ai-gateway/custom-firecrawl/v2/scrape"
    )
    headers = captured["headers"]
    assert headers["cf-aig-authorization"] == "Bearer aig-test-token"
    assert "authorization" not in headers
    assert captured["body"]["formats"] == ["html", "markdown"]
    assert result.provider_used == "firecrawl"
    client.close()


# ---------------------------------------------------------------------------
# 3. Paywall 401/403, Authorized Capture, and Unsupported Formats
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("status_code", [401, 403])
@pytest.mark.parametrize(
    "html", ["<html><body>Unauthorized</body></html>", WEB_LONGFORM_HTML], ids=["bare", "rich"]
)
def test_paywall_401_403_classifies_accurately_and_never_escalates(status_code, html):
    url = "https://paywalled.example.com/story"
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="paywalled.example.com",
                status_code=status_code,
                html=html,
                markdown="Access denied.",
                metadata={"x_content_kind": "x_post"},
                outbound_links=["https://example.org/help"],
                provider_used="defuddle",
            )
        }
    )
    firecrawl = StubFetcher(responses={}, provider_name="firecrawl")
    service = ContentExtractionService(
        primary_fetcher=primary, firecrawl_local_provider=firecrawl, firecrawl_provider=firecrawl
    )

    result = service.extract(url)

    assert result.access_state == "paywall_preview"
    assert result.fallback_reason == "paywall_401_403"
    assert firecrawl.calls == []  # Must NOT attempt bypass via Firecrawl
    assert result.title == url
    assert result.source_type == "web"
    assert result.authors == [] and result.published_at is None
    assert result.blocks == [] and result.word_count == 0
    assert result.outbound_links == []


@pytest.mark.parametrize("status", [404, 429, 500, 503])
def test_http_error_is_not_an_article_even_when_the_body_looks_complete(status):
    url = "https://example.org/article"
    transport = httpx.MockTransport(lambda _: httpx.Response(status, text=WEB_LONGFORM_HTML))
    with httpx.Client(transport=transport) as client:
        service = ContentExtractionService(primary_fetcher=DirectHTTPFetcher(client=client))
        result = service.extract(url)

    assert result.access_state == "fetch_failed"
    assert result.blocks == [] and result.word_count == 0
    assert result.title == url and not result.authors and not result.outbound_links
    assert result.fallback_reason == f"http_{status}"


@pytest.mark.parametrize("status", [403, 500])
def test_failed_fallback_cannot_outrank_a_real_excerpt(status):
    url = "https://example.org/article"
    primary = StubFetcher({url: FetchedDocument(
        url, url, "example.org", 200, html="<article><p>Publisher excerpt.</p></article>"
    )})
    failed = StubFetcher({url: FetchedDocument(
        url, url, "example.org", status, markdown="Error details. " * 100,
        metadata={"title": "Failure"}, provider_used="local",
    )}, provider_name="local")
    browser = StubFetcher({}, provider_name="browser")
    result = ContentExtractionService(
        primary_fetcher=primary, firecrawl_local_provider=failed, browser_run_provider=browser,
    ).extract(url)

    assert failed.calls == [url]
    assert browser.calls == ([] if status == 403 else [url])
    assert result.access_state == "partial_extraction"
    assert [block.plain_text for block in result.blocks] == ["Publisher excerpt."]


@pytest.mark.parametrize("provider", ["browser", "local", "cloud"])
@pytest.mark.parametrize(("transport_status", "source_status", "success"), [
    (302, 200, True), (200, 403, True), (200, 502, True),
    (200, "invalid", True), (200, 200, False), (200, 200, True),
])
def test_provider_transport_and_source_must_both_succeed(provider, transport_status, source_status, success):
    url = "https://example.org/essay"
    page = FetchedDocument(url, url, "example.org", 200, html="<p>Publisher excerpt.</p>")
    data = {"html": WEB_LONGFORM_HTML, "metadata": {"statusCode": source_status}}
    payload = {"html": data["html"], "statusCode": source_status} if provider == "browser" else {"data": data}
    transport = httpx.MockTransport(
        lambda _: httpx.Response(transport_status, json={"success": success, **payload})
    )
    with httpx.Client(transport=transport) as client:
        service = ContentExtractionService(
            primary_fetcher=StubFetcher({url: page}),
            browser_run_provider=CloudflareBrowserRunProvider(
                endpoint_url="https://render.example.org", client=client,
            ) if provider == "browser" else None,
            firecrawl_local_provider=FirecrawlLocalProvider(
                base_url="https://local.example.org", client=client,
            ) if provider == "local" else None,
            firecrawl_provider=FirecrawlProvider(api_key="fc-test-key", client=client) if provider == "cloud" else None,
            allow_paid_fallback=True,
        )
        result = service.extract(url)
    if transport_status == source_status == 200 and success:
        assert result.access_state == "public_full" and result.title == "How to Read Deeply"
    else:
        assert result.access_state == "partial_extraction"
        assert [block.plain_text for block in result.blocks] == ["Publisher excerpt."]


def test_failed_x_provider_result_cannot_supply_a_post():
    url = "https://x.com/author/status/123456"
    transport = httpx.MockTransport(lambda _: httpx.Response(200, json={
        "code": 404, "tweet": {"text": "This post could not be opened."},
    }))
    with httpx.Client(transport=transport) as client:
        result = ContentExtractionService(fxtwitter_provider=FxTwitterProvider(client=client)).extract(url)
    assert result.access_state == "fetch_failed" and result.blocks == []


def test_browser_run_redirect_html_is_not_a_rendered_document():
    transport = httpx.MockTransport(lambda _: httpx.Response(302, text=WEB_LONGFORM_HTML))
    with httpx.Client(transport=transport) as client:
        response = CloudflareBrowserRunProvider(
            endpoint_url="https://render.example.org", client=client
        ).fetch("https://example.org/essay")
    assert response.status_code == 302 and not response.html


@pytest.mark.parametrize("provider", ["local", "cloud"])
@pytest.mark.parametrize("status", [403, 500])
def test_firecrawl_rejects_failed_source_before_reading_its_url(provider, status):
    url = "https://example.org/article"
    payload = {"data": {"html": WEB_LONGFORM_HTML, "metadata": {"statusCode": status, "sourceURL": "about:blank"}}}
    browser = StubFetcher({}, provider_name="browser")
    primary = StubFetcher({url: FetchedDocument(url, url, "example.org", 200, html="<p>Publisher excerpt.</p>")})
    with httpx.Client(transport=httpx.MockTransport(lambda _: httpx.Response(200, json=payload))) as client:
        adapter = (
            FirecrawlLocalProvider(base_url="https://local.example.org", client=client)
            if provider == "local" else FirecrawlProvider(api_key="fc-test-key", client=client)
        )
        result = ContentExtractionService(
            primary_fetcher=primary, firecrawl_local_provider=adapter if provider == "local" else None,
            browser_run_provider=browser if provider == "local" else None,
            firecrawl_provider=adapter if provider == "cloud" else None, allow_paid_fallback=True,
        ).extract(url)
        failed = adapter.fetch(url)
    assert failed.status_code == status and failed.canonical_url == url and not failed.html
    assert [block.plain_text for block in result.blocks] == ["Publisher excerpt."]
    assert browser.calls == ([url] if provider == "local" and status == 500 else [])


@pytest.mark.parametrize("provider", ["local", "cloud"])
@pytest.mark.parametrize("malformed", [{"html": {"unexpected": "body"}}, {"markdown": ["wrong"]}])
def test_firecrawl_rejects_non_text_bodies_without_losing_excerpt(provider, malformed):
    url = "https://example.org/article"
    payload = {"data": {**malformed, "metadata": {"statusCode": 200}}}
    primary = StubFetcher({url: FetchedDocument(url, url, "example.org", 200, html="<p>Publisher excerpt.</p>")})
    with httpx.Client(transport=httpx.MockTransport(lambda _: httpx.Response(200, json=payload))) as client:
        adapter = (
            FirecrawlLocalProvider(base_url="https://local.example.org", client=client)
            if provider == "local" else FirecrawlProvider(api_key="fc-test-key", client=client)
        )
        result = ContentExtractionService(
            primary_fetcher=primary, firecrawl_local_provider=adapter if provider == "local" else None,
            firecrawl_provider=adapter if provider == "cloud" else None, allow_paid_fallback=True,
        ).extract(url)
        failed = adapter.fetch(url)
    assert failed.error_category == "parse_failed" and failed.status_code == 0
    assert failed.provider_used == adapter.provider_name
    assert [block.plain_text for block in result.blocks] == ["Publisher excerpt."]


def test_authorized_web_capture_classifies_as_authorized_full():
    url = "https://paywalled.example.com/member-story"
    service = ContentExtractionService(primary_fetcher=StubFetcher(responses={}))

    result = service.extract(url, authorized_html=WEB_LONGFORM_HTML)

    assert result.access_state == "authorized_full"
    assert result.fallback_reason is None
    assert result.provider_used == "authorized_web"


def test_pdf_url_classifies_as_unsupported_format():
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, headers={"content-type": "application/pdf"}, content=b"%PDF-1.7")

    client = httpx.Client(transport=httpx.MockTransport(handler))
    fetcher = DirectHTTPFetcher(client=client)
    service = ContentExtractionService(primary_fetcher=fetcher)

    result = service.extract("https://example.com/paper.pdf")
    assert result.access_state == "unsupported_format"
    assert result.fallback_reason == "unsupported_mime"
    client.close()


# ---------------------------------------------------------------------------
# 4. X Post / Thread & Outbound Linked Article Choice
# ---------------------------------------------------------------------------


def test_x_post_supports_post_vs_linked_article_save_mode():
    x_url = "https://x.com/alex/status/12345"
    linked_url = "https://essays.example.com/how-to-read-deeply"
    fetcher = StubFetcher(
        responses={
            x_url: FetchedDocument(
                url=x_url,
                canonical_url=x_url,
                source_domain="x.com",
                status_code=200,
                html=X_POST_WITH_OUTBOUND_LINK_HTML,
                provider_used="defuddle",
            ),
            linked_url: FetchedDocument(
                url=linked_url,
                canonical_url=linked_url,
                source_domain="essays.example.com",
                status_code=200,
                html=WEB_LONGFORM_HTML,
                provider_used="defuddle",
            ),
        }
    )
    service = ContentExtractionService(primary_fetcher=fetcher)

    # Mode 1: save the X post itself
    post_res = service.extract(x_url, x_save_mode="post")
    assert post_res.source_type == "x_post"
    assert post_res.access_state == "public_full"
    assert linked_url in post_res.outbound_links
    assert post_res.resolved_target_url is None

    # Mode 2: follow and save the linked external article
    linked_res = service.extract(x_url, x_save_mode="linked_article")
    assert linked_res.source_type == "web"
    assert linked_res.canonical_url == linked_url
    assert linked_res.resolved_target_url == linked_url
    assert linked_res.title == "How to Read Deeply"
    assert linked_res.access_state == "public_full"


def test_x_linked_article_blocks_ssrf_outbound_url():
    x_url = "https://x.com/attacker/status/999"
    fetcher = StubFetcher(
        responses={
            x_url: FetchedDocument(
                url=x_url,
                canonical_url=x_url,
                source_domain="x.com",
                status_code=200,
                html='<html><body><article><p>Click <a href="http://127.0.0.1:8080/secret">here</a></p></article></body></html>',
                provider_used="defuddle",
            )
        }
    )
    service = ContentExtractionService(primary_fetcher=fetcher)

    with pytest.raises(UnsafeURLError):
        service.extract(x_url, x_save_mode="linked_article")


# ---------------------------------------------------------------------------
# 5. WeChat Official Account Boilerplate Stripping
# ---------------------------------------------------------------------------


def test_wechat_strips_boilerplate_and_normalizes_lazy_images():
    url = "https://mp.weixin.qq.com/s/urnBmheAWXNCDM5A8tAFYg"
    fetcher = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="mp.weixin.qq.com",
                status_code=200,
                html=WECHAT_ARTICLE_HTML,
                provider_used="firecrawl",
            )
        },
        provider_name="firecrawl",
    )
    service = ContentExtractionService(primary_fetcher=fetcher, firecrawl_provider=fetcher)

    result = service.extract(url)

    assert result.source_type == "wechat"
    assert result.access_state == "public_full"
    assert result.detected_language == "zh-Hans"
    assert result.title == "深度阅读与信息架构"
    assert result.authors == ["技术沉思录"]

    joined = "\n".join(b.plain_text for b in result.blocks)
    assert "确定性的定位标识" in joined
    assert "长按识别二维码" not in joined
    assert "阅读原文" not in joined
    assert "往期推荐" not in joined
    assert "扫描二维码" not in joined

    img_blocks = [b for b in result.blocks if b.block_type == "image"]
    assert len(img_blocks) == 1
    assert img_blocks[0].media_ref == "https://mmbiz.qpic.cn/mmbiz_png/example_chart.png"


# ---------------------------------------------------------------------------
# 6. YouTube & Podcast Transcript-First, STT Fallback & Non-Mislabeling
# ---------------------------------------------------------------------------


def test_youtube_transcript_first_prefers_manual_original_and_skips_stt():
    yt_url = "https://www.youtube.com/watch?v=4leZ1Ca4f0g"
    assert extract_youtube_video_id(yt_url) == "4leZ1Ca4f0g"
    assert extract_youtube_video_id("https://youtu.be/4leZ1Ca4f0g") == "4leZ1Ca4f0g"

    cache = InMemoryTranscriptCache()
    existing_provider = StubExistingTranscriptProvider(
        tracks=[
            TranscriptTrack(
                audio_language="en",
                transcript_language="zh-Hans",
                source_kind="auto_caption",
                is_translated_track=True,
                segments=[
                    {"start_ms": 0, "end_ms": 3000, "text": "欢迎来到 CS 61A 第一讲，今天我们讨论函数抽象。"}
                ],
                provider_name="youtube_captions",
            ),
            TranscriptTrack(
                audio_language="en",
                transcript_language="en",
                source_kind="manual_caption",
                is_translated_track=False,
                segments=[
                    {"start_ms": 0, "end_ms": 3000, "speaker": "John DeNero", "text": "Welcome to CS 61A lecture one."},
                    {"start_ms": 3000, "end_ms": 6500, "speaker": "John DeNero", "text": "Today we explore functional abstraction."},
                ],
                provider_name="youtube_captions",
            ),
        ]
    )
    stt_provider = StubSTTProvider(
        track=TranscriptTrack(
            audio_language="en",
            transcript_language="en",
            source_kind="stt",
            segments=[{"start_ms": 0, "end_ms": 3000, "text": "Should never be called."}],
        )
    )
    resolver = TranscriptResolver(
        cache=cache,
        existing_providers=[existing_provider],
        stt_provider=stt_provider,
    )
    fetcher = StubFetcher(
        responses={
            yt_url: FetchedDocument(
                url=yt_url,
                canonical_url=yt_url,
                source_domain="www.youtube.com",
                status_code=200,
                html="<html><head><title>CS 61A Lecture 1</title></head><body><h1>CS 61A Lecture 1</h1></body></html>",
                provider_used="defuddle",
            )
        }
    )
    service = ContentExtractionService(primary_fetcher=fetcher, transcript_resolver=resolver)

    first = service.extract(yt_url, audio_url="https://cdn.example.com/audio.mp3", audio_lawfully_accessible=True)
    assert first.source_type == "youtube"
    assert first.external_media_id == "4leZ1Ca4f0g"
    assert first.access_state == "public_full"
    assert first.transcript is not None
    assert first.transcript.source_kind == "manual_caption"
    assert first.transcript.audio_language == "en"
    assert first.transcript.transcript_language == "en"
    assert first.transcript.is_translated_track is False
    assert first.transcript.from_cache is False
    assert len(first.transcript.segments) == 2
    assert all(LOCATOR_TRANSCRIPT_RE.match(s.locator_id) for s in first.transcript.segments)
    assert stt_provider.call_count == 0
    assert existing_provider.call_count == 1

    # Second call hits authorized cache without calling existing_provider or STT
    second = service.extract(yt_url)
    assert second.transcript is not None
    assert second.transcript.from_cache is True
    assert existing_provider.call_count == 1
    assert stt_provider.call_count == 0


def test_translated_captions_are_never_mislabeled_as_original_language():
    """Even if upstream misflags is_translated_track=False, language mismatch forces True."""
    resolver = TranscriptResolver(
        existing_providers=[
            StubExistingTranscriptProvider(
                tracks=[
                    TranscriptTrack(
                        audio_language="en",
                        transcript_language="zh-Hans",
                        source_kind="auto_caption",
                        is_translated_track=False,  # Deliberately mislabeled upstream
                        segments=[
                            {"start_ms": 0, "end_ms": 4200, "text": "  欢迎收看今天的讲座，我们讨论分布式系统。  "}
                        ],
                    )
                ]
            )
        ]
    )

    resolved = resolver.resolve(
        canonical_url="https://www.youtube.com/watch?v=translated99",
        external_media_id="translated99",
        audio_language_hint="en",
    )

    assert resolved is not None
    assert resolved.audio_language == "en"
    assert resolved.transcript_language == "zh-Hans"
    assert resolved.is_translated_track is True
    assert resolved.source_kind == "auto_caption"
    assert resolved.segments[0].text == "欢迎收看今天的讲座，我们讨论分布式系统。"


def test_podcast_stt_fallback_only_runs_when_missing_and_lawfully_accessible():
    apple_url = "https://podcasts.apple.com/us/podcast/acquired/id1050462261?i=1000650000001"
    spotify_url = "https://open.spotify.com/episode/5abcDEF12345"
    assert extract_podcast_media_id(apple_url) == "apple:id1050462261:1000650000001"
    assert extract_podcast_media_id(spotify_url) == "spotify:episode:5abcDEF12345"

    stt_provider = StubSTTProvider(
        track=TranscriptTrack(
            audio_language="en",
            transcript_language="en",
            source_kind="stt",
            segments=[
                {"start_ms": 0, "end_ms": 5000, "speaker": "Host", "text": "Welcome back to the podcast episode."}
            ],
            provider_name="whisper_v3_turbo",
        )
    )
    resolver = TranscriptResolver(existing_providers=[], stt_provider=stt_provider)

    # Not lawfully accessible -> STT MUST NOT run
    blocked = resolver.resolve(
        canonical_url=apple_url,
        external_media_id=extract_podcast_media_id(apple_url),
        audio_url="https://audio.example.com/ep1.mp3",
        audio_lawfully_accessible=False,
    )
    assert blocked is None
    assert stt_provider.call_count == 0

    # Lawfully accessible -> STT fallback runs cleanly
    allowed = resolver.resolve(
        canonical_url=apple_url,
        external_media_id=extract_podcast_media_id(apple_url),
        audio_url="https://audio.example.com/ep1.mp3",
        audio_lawfully_accessible=True,
    )
    assert allowed is not None
    assert allowed.source_kind == "stt"
    assert allowed.is_translated_track is False
    assert stt_provider.call_count == 1


def test_django_html_parser_promotes_dom_verified_cover_and_responsive_picture_srcset():
    url = "https://modern-magazine.example.org/2026/dec/08/feature"
    html = """<!doctype html>
    <html>
      <head>
        <title>Modern Feature Story</title>
        <meta property="og:image" content="https://cdn.example.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/94_0_4018_3214/master/4018.jpg?width=1200&overlay-base64=abc" />
      </head>
      <body>
        <main class="dcr-root">
          <div class="dcr-media-slot">
            <figure>
              <picture>
                <source srcset="https://cdn.example.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/0_0_4500_3214/master/4500.jpg?width=1900&dpr=2&s=none" />
                <img src="https://cdn.example.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/0_0_4500_3214/master/4500.jpg?width=480&dpr=1&s=none" alt="Lead hero" />
              </picture>
              <figcaption>Lead photo caption</figcaption>
            </figure>
          </div>
          <article>
            <h1>Modern Feature Story</h1>
            <p>First long editorial paragraph explaining the structural economics of modern digital media platforms and independent creators in detail.</p>
            <p>Second substantial paragraph adding rich reporting context so the document clearly qualifies as a complete public full-text article.</p>
            <figure>
              <picture>
                <source srcset="https://cdn.example.org/img/media/6990bd77d3a8a99be904ba15e42d5d11bd4acd96/0_0_3214_4500/master/3214.jpg?width=880&dpr=2&s=none" />
                <img src="https://cdn.example.org/img/media/6990bd77d3a8a99be904ba15e42d5d11bd4acd96/0_0_3214_4500/master/3214.jpg?width=445&dpr=1&s=none" alt="Inline studio" />
              </picture>
              <figcaption>Inline studio photo</figcaption>
            </figure>
            <p>Third substantial paragraph concluding the investigation with concrete reader takeaways and zero dropped media assets.</p>
          </article>
        </main>
      </body>
    </html>"""
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="modern-magazine.example.org",
                status_code=200,
                html=html,
                provider_used="defuddle",
            )
        }
    )
    service = ContentExtractionService(primary_fetcher=primary)
    result = service.extract(url)

    covers = [b for b in result.blocks if b.block_type == "cover"]
    images = [b for b in result.blocks if b.block_type == "image"]
    assert len(covers) == 1
    assert result.blocks[0].block_type == "cover"
    assert "width=1900" in (covers[0].media_ref or "")
    assert covers[0].plain_text == "Lead photo caption"
    assert len(images) == 1
    assert "width=880" in (images[0].media_ref or "")


def test_semantic_html_parser_strips_hidden_popovers_placeholders_avatars_duplicate_h1_and_image_captions():
    url = "https://example-digest.org/post/121051"
    html = """<!doctype html>
    <html lang="zh-Hans">
      <head>
        <meta charset="utf-8" />
        <title>回顾 2026 这一年，我的远程工作与开源 - 示例社区</title>
        <meta property="og:title" content="回顾 2026 这一年，我的远程工作与开源 - 示例社区" />
        <meta property="og:image" content="https://rssfile.example-digest.org/2026/12/19/0b3f591f672a710eee075e3577386bc4.jpeg?imageMogr2/auto-orient/ignore-error/1" />
      </head>
      <body>
        <main>
          <article class="normal-article">
            <div class="article__header">
              <div class="article__header__content">
                <div class="article__header__meta">
                  <span class="article__header__tag">
                    <img class="article__header__tag__icon" src="https://cdn-static.example-digest.org/ui/img-placeholder.png" alt="精选" />
                  </span>
                </div>
                <h1>回顾 2026 这一年，我的远程工作与开源</h1>
                <div class="el-popover author-popover" role="tooltip" aria-hidden="true" style="display:none;">
                  <div class="author-item">
                    <img src="https://cdnfile.example-digest.org/2022/04/09/9f95c026becfa98a89156fea4a0f4b29.jpeg?thumbnail/!72x72r" alt="AuthorOne" />
                    <p>Hidden tooltip bio text that must never appear.</p>
                  </div>
                </div>
                <div class="comp__user__card__popover" role="tooltip" aria-hidden="true" style="visibility: hidden;">
                  <img class="user__avatar" width="40" height="40" src="https://cdnfile.example-digest.org/2022/04/09/9f95c026becfa98a89156fea4a0f4b29.jpeg?thumbnail/!100x100r" />
                </div>
                <div hidden>
                  <p>HTML hidden attribute content that must be stripped.</p>
                </div>
                <div class="article__authors__popover__reference">
                  <div class="portrait avatar" style="--size:36px;">
                    <a href="/u/author-one" class="portrait__link">
                      <img src="https://cdnfile.example-digest.org/2022/04/09/9f95c026becfa98a89156fea4a0f4b29.jpeg?thumbnail/!72x72r" alt="AuthorOne" />
                    </a>
                  </div>
                </div>
              </div>
              <div class="article__header__banner">
                <img class="article__header__banner__image" src="https://cdnfile.example-digest.org/2026/12/19/0b3f591f672a710eee075e3577386bc4.jpeg?imageMogr2/auto-orient/thumbnail/!1374x/gravity/center/crop/1374x/ignore-error/1" alt="回顾 2026 这一年，我的远程工作与开源" />
              </div>
            </div>
            <div class="article-body">
              <p>这是文章正文第一段，详细记录了远程工作、开源项目演进以及独立商业化实践中的真实复盘与经验总结。</p>
              <figure class="image">
                <img src="https://cdnfile.example-digest.org/2026/12/19/0c8325de5b40feb78c37cc47f78d7184.jpg?imageView2/2/w/1120/q/90" />
              </figure>
              <figure class="image">
                <img src="https://cdnfile.example-digest.org/2026/12/19/0c8325de5b40feb78c37cc47f78d7184.jpg?imageView2/2/w/640/q/80" />
              </figure>
              <figure class="photo-portrait">
                <img src="https://cdnfile.example-digest.org/2026/12/19/editorial-portrait.jpg" width="1000" height="1400" alt="Workspace portrait" />
                <figcaption>Editorial studio desk portrait</figcaption>
              </figure>
              <p>这是文章正文第二段，进一步说明了产品架构设计与跨平台同步体验的迭代细节，确保正文内容完整可读。</p>
              <div class="comment__list__wrapper">
                <div class="common__comment__brief">
                  <div class="portrait-box" style="--size:16px;">
                    <img src="https://cdnfile.example-digest.org/2026/04/07/4a11a42aa777c1e896697e534417d202.png" alt="CommenterOne" />
                  </div>
                  <p>Leaked inline reader comment that must be stripped.</p>
                </div>
              </div>
            </div>
          </article>
        </main>
      </body>
    </html>"""
    primary = StubFetcher(
        responses={
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="example-digest.org",
                status_code=200,
                html=html,
                provider_used="defuddle",
            )
        }
    )
    result = ContentExtractionService(primary_fetcher=primary).extract(url)

    assert result.access_state == "public_full"
    assert result.title == "回顾 2026 这一年，我的远程工作与开源"
    assert result.blocks[0].block_type == "cover"
    assert "rssfile.example-digest.org" in (result.blocks[0].media_ref or "")

    media_blocks = [b for b in result.blocks if b.block_type in {"image", "cover"}]
    assert all(b.plain_text != "Image" for b in media_blocks)
    assert all("img-placeholder" not in (b.media_ref or "") for b in media_blocks)
    assert all("9f95c026becfa98a89156fea4a0f4b29" not in (b.media_ref or "") for b in media_blocks)
    assert all("4a11a42aa777c1e896697e534417d202" not in (b.media_ref or "") for b in media_blocks)
    assert sum(1 for b in result.blocks if b.block_type == "heading" and b.level == 1) == 0

    all_text = " ".join(b.plain_text for b in result.blocks)
    assert "Hidden tooltip bio text" not in all_text
    assert "HTML hidden attribute content" not in all_text
    assert "Leaked inline reader comment" not in all_text
    assert "AuthorOne" not in all_text

    # Duplicate editorial image URL (different resize query params) collapsed to 1;
    # editorial photo-portrait figure preserved; captionless image has "" (not "Image").
    inline_images = [b for b in result.blocks if b.block_type == "image"]
    assert len(inline_images) == 2
    assert inline_images[0].plain_text == ""
    assert "0c8325de5b40feb78c37cc47f78d7184.jpg" in (inline_images[0].media_ref or "")
    assert "editorial-portrait.jpg" in (inline_images[1].media_ref or "")


def test_semantic_html_parser_preserves_clean_og_image_fallback_and_skips_logo_og_image():
    from apps.extraction.service import SemanticHTMLParser

    parser = SemanticHTMLParser()
    clean_html = """<!doctype html>
    <html>
      <head>
        <title>Fallback Cover Essay</title>
        <meta property="og:image" content="https://cdn.example-essay.org/2026/12/cover-photo.jpg" />
      </head>
      <body>
        <article>
          <h1>Fallback Cover Essay</h1>
          <p>First editorial paragraph with rich analysis and concrete supporting evidence for readers.</p>
          <p>Second editorial paragraph expanding the argument without an inline hero image element.</p>
        </article>
      </body>
    </html>"""
    clean_doc = parser.parse(html=clean_html, base_url="https://example-essay.org/posts/1")
    assert clean_doc.blocks[0].block_type == "cover"
    assert clean_doc.blocks[0].media_ref == "https://cdn.example-essay.org/2026/12/cover-photo.jpg"
    assert clean_doc.blocks[0].plain_text == ""

    logo_html = """<!doctype html>
    <html>
      <head>
        <title>Logo Only OG Image Essay</title>
        <meta property="og:image" content="https://example-essay.org/assets/site-logo.png" />
      </head>
      <body>
        <article>
          <h1>Logo Only OG Image Essay</h1>
          <p>First editorial paragraph where og:image is only a generic site-wide brand logo.</p>
          <p>Second editorial paragraph confirming logos are never promoted as article covers.</p>
        </article>
      </body>
    </html>"""
    logo_doc = parser.parse(html=logo_html, base_url="https://example-essay.org/posts/2")
    assert all(b.block_type != "cover" for b in logo_doc.blocks)


def test_semantic_html_parser_avoids_false_positives_on_portraits_css_vars_query_images_watermarks_and_role_banner():
    from apps.extraction.service import SemanticHTMLParser

    parser = SemanticHTMLParser()
    html = """<!doctype html>
    <html lang="en">
      <head>
        <title>Visual Journalism Edge Cases</title>
        <meta property="og:image" content="https://cdn.example-journal.org/social/lead.jpg?width=1200&overlay-base64=abc" />
      </head>
      <body>
        <main>
          <article>
            <header role="banner">
              <h1>Visual Journalism Edge Cases</h1>
              <p>Important lede paragraph inside an article header banner that must stay intact.</p>
            </header>
            <div class="article-body" style="--size:16px;">
              <p>Outer body containers often declare base typographic CSS variables such as --size:16px without making nested editorial photos tiny avatars.</p>
              <p><img src="https://cdn.example-journal.org/photos/wide-feature.jpg" width="1200" height="800" alt="Wide feature photo" /></p>
              <div class="photo-portrait">
                <a href="https://cdn.example-journal.org/photos/gallery-vertical-full.jpg">
                  <img src="https://cdn.example-journal.org/photos/gallery-vertical-preview.jpg" width="1000" height="1400" alt="Clickable editorial portrait" />
                </a>
              </div>
              <figure>
                <img src="https://cdn.example-journal.org/render?file=chart-a.png&w=1200" alt="Chart A" />
              </figure>
              <figure>
                <img src="https://cdn.example-journal.org/render?file=chart-b.png&w=1200" alt="Chart B" />
              </figure>
              <figure>
                <img src="https://cdn.example-journal.org/render?file=chart-a.png&w=640" alt="Chart A duplicate rendition" />
              </figure>
            </div>
          </article>
        </main>
      </body>
    </html>"""

    doc = parser.parse(html=html, base_url="https://example-journal.org/stories/edge-cases")
    all_text = " ".join(b.plain_text for b in doc.blocks)
    assert "Important lede paragraph inside an article header banner" in all_text

    # Unverified social-watermarked og:image must NOT be promoted as a cover block
    assert all(b.block_type != "cover" for b in doc.blocks)

    image_urls = [b.media_ref for b in doc.blocks if b.block_type == "image"]
    assert "https://cdn.example-journal.org/photos/wide-feature.jpg" in image_urls
    assert "https://cdn.example-journal.org/photos/gallery-vertical-preview.jpg" in image_urls
    assert any("file=chart-a.png" in (u or "") for u in image_urls)
    assert any("file=chart-b.png" in (u or "") for u in image_urls)
    # Only the resize-only duplicate of chart-a.png is collapsed; distinct chart-b.png survives!
    assert sum(1 for u in image_urls if "file=chart-a.png" in (u or "")) == 1
    assert len(image_urls) == 4
