"""Tests for Firecrawl Cloud v2 Strategy A upgrade in Django `author_enrichment.py`."""

from __future__ import annotations

import json
from pathlib import Path

import httpx
import pytest

from apps.discovery.author_enrichment import (
    FIRECRAWL_CLOUD_API_BASE,
    FIRECRAWL_TRIGGER_MIN_ARTICLES,
    MAX_FIRECRAWL_SEARCH_LIMIT,
    TARGET_INITIAL_ARTICLES,
    AuthorAcquisitionResult,
    FirecrawlCloudAuthorClient,
    canonicalize_firecrawl_url,
    classify_firecrawl_content_kind,
    fetch_next_author_archive_pages_via_firecrawl,
    parse_firecrawl_archive_markdown_and_links,
    run_layer2_firecrawl,
    should_trigger_firecrawl_fallback,
)


def _sample_archive_markdown(page_num: int, count: int, domain: str = "example-daily.org") -> str:
    start = (page_num - 1) * count + 1
    lines = [
        "# Nadia Cho | Example Daily",
        "",
        f"![Nadia Cho](https://cdn.{domain}/portraits/nadia-cho.jpg)",
        "",
        "Energy and infrastructure correspondent.",
        "",
        f"[Follow on X](https://x.com/nadiacho) · [Author RSS](https://{domain}/writers/nadia-cho/rss)",
        f"[Site RSS](https://{domain}/rss.xml) · [B | Contributors](https://{domain}/index/contributors)",
        f"[Grid Power by Nadia Cho review](https://{domain}/books/grid-power-by-nadia-cho-review)",
        "",
    ]
    for i in range(count):
        n = start + i
        day = str((i % 28) + 1).zfill(2)
        lines.append(
            f"[![Cover {n}](https://cdn.{domain}/covers/c-{n}.jpg)](https://{domain}/2026/11/{day}/grid-report-{n})\n"
            f"## [Grid Report {n}: High-Voltage Transmission Economics](https://{domain}/2026/11/{day}/grid-report-{n})\n"
            f"Nov {day}, 2026 — Investigative analysis {n}."
        )
    lines.append(
        f"[Energy Podcast Episode 14](https://podcasts.apple.com/us/podcast/energy-now/id555?i=100{page_num})"
    )
    lines.append(f"[Next page](https://{domain}/writers/nadia-cho?page={page_num + 1})")
    lines.append(f"[Page {page_num + 2}](https://{domain}/writers/nadia-cho?page={page_num + 2})")
    return "\n".join(lines)


def test_firecrawl_v2_transport_byok_primary_direct_fallback_and_fail_closed(monkeypatch):
    assert FIRECRAWL_CLOUD_API_BASE == "https://api.firecrawl.dev/v2"
    assert FIRECRAWL_TRIGGER_MIN_ARTICLES == 5
    assert TARGET_INITIAL_ARTICLES == 20
    assert MAX_FIRECRAWL_SEARCH_LIMIT == 10
    assert should_trigger_firecrawl_fallback(avatar_url="https://cdn.example/a.jpg", articles_count=5) is False
    assert should_trigger_firecrawl_fallback(avatar_url="https://cdn.example/a.jpg", articles_count=4) is True
    assert should_trigger_firecrawl_fallback(avatar_url="", articles_count=10) is True

    seen: list[tuple[str, dict[str, str], dict]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content.decode("utf-8")) if request.content else {}
        seen.append((str(request.url), {k.lower(): v for k, v in request.headers.items()}, body))
        if str(request.url).endswith("/v2/search"):
            return httpx.Response(200, json={"success": True, "data": {"web": [], "news": []}})
        if str(request.url).endswith("/v2/scrape"):
            return httpx.Response(
                200,
                json={"success": True, "data": {"markdown": _sample_archive_markdown(1, 2), "links": []}},
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))

    # 1. CF AI Gateway BYOK -> /v2, cf-aig-authorization present, Authorization strictly omitted
    monkeypatch.setenv("CF_AIG_TOKEN", "aig-tok-v2")
    monkeypatch.setenv("CF_AIG_FIRECRAWL_PROVIDER", "custom-firecrawl")
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "d8f6630c7869111a5139bc5ed4d24ace")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "readerpod-ai-gateway")
    monkeypatch.setenv("CF_AIG_BYOK_ALIAS", "default")
    monkeypatch.setenv("FIRECRAWL_API_KEY", "fc-ignored-in-byok")

    byok = FirecrawlCloudAuthorClient(http_client=mock_client)
    assert byok.routing_mode == "cf_ai_gateway_byok"
    assert (
        byok.base_url
        == "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2"
    )
    byok.search(query='"Nadia Cho"', limit=12, sources=[{"type": "web"}, {"type": "news"}])
    byok.scrape_author("https://example-daily.org/writers/nadia-cho", author_name="Nadia Cho")

    assert len(seen) == 2
    assert seen[0][0].endswith("/custom-firecrawl/v2/search")
    assert seen[0][1].get("cf-aig-authorization") == "Bearer aig-tok-v2"
    assert seen[0][1].get("cf-aig-byok-alias") == "default"
    assert "authorization" not in seen[0][1]
    assert seen[0][2]["limit"] == 5  # 10 cap split across 2 sources -> 5*2 = 10 = 2 credits!
    assert seen[0][2]["sources"] == [{"type": "web"}, {"type": "news"}]

    assert seen[1][0].endswith("/custom-firecrawl/v2/scrape")
    assert "authorization" not in seen[1][1]
    assert seen[1][2]["formats"] == ["markdown", "links"]
    assert "jsonOptions" not in seen[1][2]

    # 2. Direct /v2 fallback
    seen.clear()
    monkeypatch.delenv("CF_AIG_FIRECRAWL_PROVIDER", raising=False)
    monkeypatch.setenv("FIRECRAWL_API_KEY", "fc-direct-v2")
    direct = FirecrawlCloudAuthorClient(http_client=mock_client)
    assert direct.routing_mode == "direct_cloud"
    assert direct.base_url == "https://api.firecrawl.dev/v2"
    direct.search(query='"Nadia Cho"', limit=20)
    assert seen[0][0] == "https://api.firecrawl.dev/v2/search"
    assert seen[0][1].get("authorization") == "Bearer fc-direct-v2"
    assert seen[0][2]["limit"] == 10  # strictly capped at <= 10 (2 credits max!)

    # 3. Fail-closed when unconfigured
    seen.clear()
    monkeypatch.delenv("CF_AIG_TOKEN", raising=False)
    monkeypatch.delenv("FIRECRAWL_API_KEY", raising=False)
    unconfigured = FirecrawlCloudAuthorClient(http_client=mock_client)
    assert unconfigured.is_configured is False
    assert unconfigured.search(query='"Nadia Cho"') is None
    assert seen == []

    # 4. Firecrawl Local rejected
    with pytest.raises(ValueError, match="Firecrawl Local prohibited"):
        FirecrawlCloudAuthorClient(api_key="fc-test", base_url="http://localhost:3002/v2")


def test_parse_firecrawl_archive_markdown_and_links_extracts_works_and_filters_fetched_pages():
    md = _sample_archive_markdown(1, 22)
    parsed = parse_firecrawl_archive_markdown_and_links(
        page_url="https://example-daily.org/writers/nadia-cho",
        markdown=md,
        links=[
            "https://example-daily.org/writers/nadia-cho?page=2",
            "https://example-daily.org/writers/nadia-cho?page=3",
            "https://example-daily.org/rss.xml",
            "https://example-daily.org/writers/nadia-cho/rss",
        ],
        metadata={
            "title": "Nadia Cho | Example Daily",
            "description": "Energy and infrastructure correspondent.",
            "ogImage": "https://example-daily.org/site-logo.png",
        },
        author_name="Nadia Cho",
        is_personal_site=False,
        fetched_page_urls=["https://www.example-daily.org/writers/nadia-cho?page=2&utm_source=x"],
    )

    assert parsed["display_name"] == "Nadia Cho"
    assert parsed["avatar_url"] == "https://cdn.example-daily.org/portraits/nadia-cho.jpg"
    assert parsed["feed_url"] == "https://example-daily.org/writers/nadia-cho/rss"
    assert "https://x.com/nadiacho" in parsed["same_as"]
    # 22 articles + 1 Apple podcast = 23 works (contributors & book review excluded)
    assert len(parsed["articles"]) == 23
    assert parsed["articles"][0]["source_domain"] == "example-daily.org"
    assert parsed["articles"][0]["content_kind"] == "article"
    assert any(
        a["content_kind"] == "podcast" and a["source_domain"] == "podcasts.apple.com"
        for a in parsed["articles"]
    )
    assert not any("review" in a["title"].lower() or "contributors" in a["title"].lower() for a in parsed["articles"])
    # ?page=2 already in fetched_page_urls -> strictly excluded from next_archive_urls!
    assert parsed["next_archive_urls"] == ["https://example-daily.org/writers/nadia-cho?page=3"]


def test_run_layer2_firecrawl_v2_cross_web_dedup_and_incremental_pagination():
    recorded: list[tuple[str, dict]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        body = json.loads(request.content.decode("utf-8")) if request.content else {}
        recorded.append((url_str, body))

        if url_str == "https://api.firecrawl.dev/v2/search":
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "web": [
                            {
                                "url": "https://example-daily.org/writers/nadia-cho",
                                "title": "Nadia Cho | Example Daily",
                            },
                            {
                                "url": "https://second-journal.example/2026/11/clean-grid-essay",
                                "title": "Cross-Publication Grid Storage Essay",
                                "description": "Published on a second platform.",
                            },
                            {
                                "url": "https://open.spotify.com/episode/ep999",
                                "title": "Nadia Cho on Utility Storage Podcast",
                            },
                        ],
                        "news": [],
                    },
                },
            )
        if url_str == "https://api.firecrawl.dev/v2/scrape":
            target = body.get("url", "")
            page_num = 2 if "page=2" in target else (3 if "page=3" in target else 1)
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "markdown": _sample_archive_markdown(page_num, 20 if page_num == 1 else 3),
                        "links": [f"https://example-daily.org/writers/nadia-cho?page={page_num + 1}"],
                        "metadata": {"sourceURL": target, "author": "Nadia Cho"},
                    },
                },
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc = FirecrawlCloudAuthorClient(
        api_key="fc-v2-test",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )

    layer1 = AuthorAcquisitionResult(
        display_name="Nadia Cho",
        domain="example-daily.org",
        is_multi_author_signal=True,
    )
    res = run_layer2_firecrawl(
        layer1=layer1,
        author_name="Nadia Cho",
        domain="example-daily.org",
        firecrawl_client=fc,
    )

    # Search was cross-web (no site: lock!) with limit<=10
    search_call = next(body for url, body in recorded if url.endswith("/v2/search"))
    assert "site:" not in search_call["query"]
    assert search_call["limit"] == 5
    assert search_call["sources"] == [{"type": "web"}, {"type": "news"}]

    # Scrape used 1-credit markdown+links
    scrape_call = next(body for url, body in recorded if url.endswith("/v2/scrape"))
    assert scrape_call["formats"] == ["markdown", "links"]

    assert len(res.articles) >= 20
    assert canonicalize_firecrawl_url("https://example-daily.org/writers/nadia-cho") in res.fetched_page_urls
    assert "https://example-daily.org/writers/nadia-cho?page=2" in res.next_archive_urls
    assert res.monitor_metadata["endpoint"] == "https://api.firecrawl.dev/v2/scrape"

    # Zero duplicate credits: re-scraping already-fetched URL must perform 0 HTTP requests!
    recorded.clear()
    assert fc.scrape_author(
        "https://www.example-daily.org/writers/nadia-cho/?utm_source=abc",
        fetched_page_urls=res.fetched_page_urls,
    ) is None
    assert recorded == []

    # Incremental bottom-scroll pagination skips page 1 (in ledger), scrapes unseen page 2
    inc = fetch_next_author_archive_pages_via_firecrawl(
        [
            "https://example-daily.org/writers/nadia-cho",
            "https://example-daily.org/writers/nadia-cho?page=2",
        ],
        author_name="Nadia Cho",
        fetched_page_urls=res.fetched_page_urls,
        existing_article_urls=[a["url"] for a in res.articles],
        firecrawl_client=fc,
    )
    assert inc["used_firecrawl"] is True
    assert inc["skipped_already_fetched_count"] == 1
    assert len(recorded) == 1
    assert recorded[0][1]["url"] == "https://example-daily.org/writers/nadia-cho?page=2"
    assert len(inc["articles"]) >= 3
    assert "https://example-daily.org/writers/nadia-cho?page=3" in inc["next_archive_urls"]
    assert classify_firecrawl_content_kind("https://open.spotify.com/episode/ep999") == "podcast"

    # Cost-saving < 5 trigger gate: Layer 1 with avatar + >= 5 articles emits 0 Firecrawl requests!
    recorded.clear()
    sufficient_layer1 = AuthorAcquisitionResult(
        display_name="Nadia Cho",
        domain="example-daily.org",
        avatar_url="https://cdn.example-daily.org/portraits/nadia-cho.jpg",
        articles=[{"title": f"RSS Item {i}", "url": f"https://example-daily.org/p/{i}"} for i in range(5)],
        layer_used="rsshub",
    )
    gated_res = run_layer2_firecrawl(
        layer1=sufficient_layer1,
        author_name="Nadia Cho",
        domain="example-daily.org",
        firecrawl_client=fc,
    )
    assert gated_res.firecrawl_endpoints_used == []
    assert recorded == []


def test_author_enrichment_static_d9_and_v2_guards():
    src = (Path(__file__).resolve().parent.parent / "author_enrichment.py").read_text(encoding="utf-8").lower()
    assert "api.firecrawl.dev/v1" not in src
    assert "api.exa.ai" not in src
    assert "exa_api_key" not in src
    assert "firecrawl_local_url" not in src
    for forbidden in (
        "theguardian.com",
        "nytimes.com",
        "newyorker.com",
        "theatlantic.com",
        "washingtonpost.com",
        "wsj.com",
    ):
        assert forbidden not in src
