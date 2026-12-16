"""Discover V2 Free-First Extraction Tests: FxTwitter (X Articles & Posts), Firecrawl Local, CF Browser Run."""

from __future__ import annotations

import json

import httpx
import pytest

from apps.extraction.security import assert_safe_public_url
from apps.extraction.service import (
    CloudflareBrowserRunProvider,
    ContentExtractionService,
    FetchedDocument,
    FirecrawlLocalProvider,
    FxTwitterProvider,
)


class _StubFetcher:
    def __init__(self, responses: dict[str, FetchedDocument], provider_name: str = "defuddle") -> None:
        self.responses = responses
        self.provider_name = provider_name
        self.calls: list[str] = []

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument:
        self.calls.append(url)
        if url in self.responses:
            return self.responses[url]
        return FetchedDocument(
            url=url,
            canonical_url=url,
            source_domain="example.com",
            status_code=502,
            provider_used=self.provider_name,
            error_category="network_error",
        )


def test_fxtwitter_extracts_x_long_article_draftjs_blocks_and_cover_media() -> None:
    fx_payload = {
        "code": 200,
        "tweet": {
            "id": "2129225587289890865",
            "url": "https://x.com/0xMovez/status/2129225587289890865",
            "author": {"name": "Movez", "screen_name": "0xMovez"},
            "created_timestamp": 1765200000,
            "article": {
                "id": "art-99",
                "title": "Why Local-First Reading Tools Win Long Term",
                "preview_text": "An architectural retrospective on durable reader caches.",
                "cover_media": {
                    "media_info": {"original_img_url": "https://pbs.twimg.com/media/cover-1.jpg"}
                },
                "media_entities": [
                    {
                        "media_id": "m1",
                        "media_info": {"original_img_url": "https://pbs.twimg.com/media/diagram-1.png"},
                    }
                ],
                "content": {
                    "entityMap": [
                        {"key": "0", "value": {"type": "MEDIA", "data": {"mediaItems": [{"mediaId": "m1"}]}}}
                    ],
                    "blocks": [
                        {"type": "header-two", "text": "1. The Storage Boundary"},
                        {
                            "type": "unstyled",
                            "text": (
                                "Modern reading software needs clean separation between public catalog metadata "
                                "and private user libraries so costs remain predictable even at tens of thousands "
                                "of indexed articles per month across multiple languages and publication formats."
                            ),
                        },
                        {"type": "atomic", "text": "", "entityRanges": [{"key": 0}]},
                        {"type": "blockquote", "text": "Keep deterministic rules in code; ask models only for judgment."},
                        {"type": "unordered-list-item", "text": "SQL-bounded candidate recall with indexed limits"},
                        {"type": "unordered-list-item", "text": "Zero background translation or TTS pre-warming"},
                    ],
                },
            },
        },
    }

    requested_urls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requested_urls.append(str(request.url))
        return httpx.Response(200, json=fx_payload)

    client = httpx.Client(transport=httpx.MockTransport(handler))
    fx = FxTwitterProvider(client=client)
    paid_firecrawl = _StubFetcher({}, provider_name="firecrawl")
    service = ContentExtractionService(
        primary_fetcher=_StubFetcher({}),
        fxtwitter_provider=fx,
        firecrawl_provider=paid_firecrawl,
        context="discover",
    )

    result = service.extract("https://x.com/0xMovez/status/2129225587289890865")
    client.close()

    assert requested_urls == ["https://api.fxtwitter.com/0xMovez/status/2129225587289890865"]
    assert paid_firecrawl.calls == []
    assert result.provider_used == "fxtwitter"
    assert result.source_type == "x_article"
    assert result.cost_units == 0.0
    assert result.title == "Why Local-First Reading Tools Win Long Term"
    assert result.authors == ["Movez"]
    assert any(b.block_type == "heading" and "Storage Boundary" in b.plain_text for b in result.blocks)
    assert any(b.block_type == "image" and "diagram-1.png" in (b.media_ref or "") for b in result.blocks)
    assert any(
        b.block_type in {"blockquote", "quote"} and "deterministic rules" in b.plain_text
        for b in result.blocks
    )


def test_fxtwitter_extracts_standard_x_post_with_quote_and_never_falls_back_to_paid() -> None:
    fx_payload = {
        "code": 200,
        "tweet": {
            "id": "1900000000000000001",
            "url": "https://x.com/karpathy/status/1900000000000000001",
            "author": {"name": "Andrej Karpathy", "screen_name": "karpathy"},
            "text": "Writing clear unit tests for structured extraction saves weeks of debugging later.",
            "quote": {"text": "Always keep a golden corpus of real pages."},
            "media": {"photos": [{"url": "https://pbs.twimg.com/media/shot.jpg", "altText": "Diagram"}]},
            "created_timestamp": 1765200000,
        },
    }

    client = httpx.Client(transport=httpx.MockTransport(lambda req: httpx.Response(200, json=fx_payload)))
    fx = FxTwitterProvider(client=client)
    paid_firecrawl = _StubFetcher({}, provider_name="firecrawl")
    service = ContentExtractionService(
        primary_fetcher=_StubFetcher({}),
        fxtwitter_provider=fx,
        firecrawl_provider=paid_firecrawl,
        allow_paid_fallback=False,
    )

    result = service.extract("https://x.com/karpathy/status/1900000000000000001")
    client.close()

    assert result.provider_used == "fxtwitter"
    assert result.source_type == "x_post"
    assert result.cost_units == 0.0
    assert paid_firecrawl.calls == []
    assert any("golden corpus" in b.plain_text for b in result.blocks)


def test_firecrawl_local_rejects_cloud_host_and_runs_local_container_before_browser_run() -> None:
    # 1. FirecrawlLocalProvider MUST reject api.firecrawl.dev & *.firecrawl.dev
    assert FirecrawlLocalProvider.is_cloud_host("https://api.firecrawl.dev") is True
    assert FirecrawlLocalProvider.is_cloud_host("https://eu.firecrawl.dev/v2/scrape") is True
    assert FirecrawlLocalProvider.is_cloud_host("http://firecrawl-local.internal:3002") is False

    # Official `firecrawl-local` serves Firecrawl v2 only (`/v2/scrape`); v0/v1 return 404.
    assert (
        FirecrawlLocalProvider.resolve_scrape_url("http://firecrawl-local.internal:3002")
        == "http://firecrawl-local.internal:3002/v2/scrape"
    )
    assert (
        FirecrawlLocalProvider.resolve_scrape_url("http://firecrawl-local.internal:3002/v2/")
        == "http://firecrawl-local.internal:3002/v2/scrape"
    )
    assert (
        FirecrawlLocalProvider.resolve_scrape_url("http://firecrawl-local.internal:3002/v2/scrape")
        == "http://firecrawl-local.internal:3002/v2/scrape"
    )
    assert (
        FirecrawlLocalProvider.resolve_scrape_url("http://firecrawl-local.internal:3002/v1/scrape")
        == "http://firecrawl-local.internal:3002/v2/scrape"
    )

    cloud_blocked = FirecrawlLocalProvider(base_url="https://api.firecrawl.dev")
    assert cloud_blocked.is_configured is False

    # 2. Local container endpoint succeeds cleanly at $0 API cost via /v2/scrape + Bearer token
    local_calls: list[str] = []
    local_auth_headers: list[str | None] = []

    def local_handler(request: httpx.Request) -> httpx.Response:
        local_calls.append(str(request.url))
        local_auth_headers.append(request.headers.get("authorization"))
        body = json.loads(request.content.decode("utf-8"))
        assert body["url"] == "https://spa-essay.example.org/post"
        return httpx.Response(
            200,
            json={
                "success": True,
                "data": {
                    "html": (
                        "<html><head><title>Local Firecrawl Rendered Essay</title></head>"
                        "<body><article><h1>Local Firecrawl Rendered Essay</h1>"
                        "<p>" + ("Deep systems analysis paragraph with concrete evidence. " * 25) + "</p>"
                        "</article></body></html>"
                    ),
                    "metadata": {
                        "title": "Local Firecrawl Rendered Essay",
                        "sourceURL": "https://spa-essay.example.org/post",
                        "statusCode": 200,
                    },
                },
            },
        )

    local_client = httpx.Client(transport=httpx.MockTransport(local_handler))
    local_provider = FirecrawlLocalProvider(
        base_url="http://firecrawl-local.internal:3002",
        token="fc-local-secret",
        client=local_client,
    )
    browser_stub = _StubFetcher({}, provider_name="cf_browser_run")
    paid_stub = _StubFetcher({}, provider_name="firecrawl")
    primary_spa = _StubFetcher(
        {
            "https://spa-essay.example.org/post": FetchedDocument(
                url="https://spa-essay.example.org/post",
                canonical_url="https://spa-essay.example.org/post",
                source_domain="spa-essay.example.org",
                status_code=200,
                html="<html><body><div id='root'>Please enable JavaScript</div></body></html>",
                provider_used="defuddle",
            )
        }
    )

    service = ContentExtractionService(
        primary_fetcher=primary_spa,
        firecrawl_local_provider=local_provider,
        browser_run_provider=browser_stub,
        firecrawl_provider=paid_stub,
        context="discover",
    )
    res = service.extract("https://spa-essay.example.org/post")
    local_client.close()

    assert local_calls == ["http://firecrawl-local.internal:3002/v2/scrape"]
    assert local_auth_headers == ["Bearer fc-local-secret"]
    assert res.provider_used == "firecrawl_local"
    assert res.access_state == "public_full"
    assert res.cost_units == 0.0
    assert browser_stub.calls == []
    assert paid_stub.calls == []


@pytest.mark.parametrize("outcome", ["same", "no_origin", "different_article", "held_origin", "origin_denied"])
def test_cf_browser_run_fallback_requires_exact_origin_after_free_stages(monkeypatch, outcome) -> None:
    url = "https://dynamic-app.example.org/article"
    dns_contract = []

    def check_public_url(address, *, resolve_dns):
        dns_contract.append((address, resolve_dns))
        # Exercise the provider's DNS guard configuration without doing DNS.
        return assert_safe_public_url(address, resolve_dns=False)

    monkeypatch.setattr("apps.extraction.service.assert_safe_public_url", check_public_url)
    primary = _StubFetcher(
        {
            url: FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="dynamic-app.example.org",
                status_code=200,
                html="<html><body><div id='app'>Loading...</div></body></html>",
                provider_used="defuddle",
            )
        }
    )
    failing_local = _StubFetcher({}, provider_name="firecrawl_local")

    browser_calls: list[str] = []

    def browser_handler(request: httpx.Request) -> httpx.Response:
        browser_calls.append(str(request.url))
        assert request.headers.get("authorization") == "Bearer br-tok"
        html = (
            "<html><head><title>Browser Run Rendered</title></head>"
            "<body><article><h1>Browser Run Rendered</h1>"
            "<p>" + ("Comprehensive engineering essay rendered dynamically. " * 25) + "</p>"
            "</article></body></html>"
        )
        if outcome == "no_origin":
            return httpx.Response(200, json={"html": html})
        final_url = {
            "different_article": "https://dynamic-app.example.org/other",
            "held_origin": "https://www.ft.com/content/synthetic",
        }.get(outcome, url)
        return httpx.Response(200, json={
            "success": True,
            "result": html,
            "meta": {"finalUrl": final_url, "status": 403 if outcome == "origin_denied" else 200},
        })

    br_client = httpx.Client(transport=httpx.MockTransport(browser_handler))
    browser_provider = CloudflareBrowserRunProvider(
        endpoint_url="https://browser-run.internal/render",
        token="br-tok",
        client=br_client,
        resolve_dns=True,
    )
    paid_stub = _StubFetcher({}, provider_name="firecrawl")

    service = ContentExtractionService(
        primary_fetcher=primary,
        firecrawl_local_provider=failing_local,
        browser_run_provider=browser_provider,
        firecrawl_provider=paid_stub,
        context="discover",
    )
    res = service.extract(url)
    br_client.close()

    assert primary.calls == [url]
    assert failing_local.calls == [url]
    assert browser_calls == ["https://browser-run.internal/render"]
    assert paid_stub.calls == []
    # The configured DNS requirement applies at both request and resolved response boundaries.
    assert [enabled for _, enabled in dns_contract[1:]] == ([True] if outcome == "no_origin" else [True, True])
    if outcome == "same":
        assert res.provider_used == "cf_browser_run"
        assert res.access_state == "public_full"
        assert res.blocks
    elif outcome == "no_origin":
        assert res.provider_used != "cf_browser_run"
        assert res.access_state not in {"public_full", "authorized_full", "paywall_preview"}
        assert res.paywall_policy == "open_web"
        assert all("rendered dynamically" not in block.plain_text for block in res.blocks)
    else:
        assert res.access_state == "fetch_failed"
        assert res.fallback_reason == ("publisher_restricted" if outcome == "origin_denied" else "article_identity_conflict")
        assert res.blocks == []
