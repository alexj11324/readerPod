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
    _count_textual_author_articles,
    _has_dated_or_deep_article_slug,
    _is_chrome_or_boilerplate_title,
    _is_non_media_event_notice,
    _is_retail_bookstore_catalog_url,
    _is_undated_department_research_area_url,
    canonicalize_firecrawl_url,
    classify_firecrawl_content_kind,
    fetch_next_author_archive_pages_via_firecrawl,
    parse_feed_payload,
    parse_firecrawl_archive_markdown_and_links,
    run_layer2_firecrawl,
    should_trigger_firecrawl_fallback,
)
from apps.discovery.registry import normalize_content_kind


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


def test_firecrawl_v2_only_main_content_true_on_scrape_batch_and_crawl():
    recorded: list[tuple[str, dict]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content.decode("utf-8")) if request.content else {}
        url_str = str(request.url)
        recorded.append((url_str, body))
        if url_str.endswith("/v2/scrape"):
            return httpx.Response(200, json={"success": True, "data": {"markdown": "", "links": []}})
        if url_str.endswith("/v2/batch/scrape"):
            return httpx.Response(200, json={"success": True, "data": [{"markdown": "", "links": []}]})
        if url_str.endswith("/v2/crawl"):
            return httpx.Response(200, json={"success": True, "data": [{"markdown": "", "links": []}]})
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc = FirecrawlCloudAuthorClient(
        api_key="fc-only-main-test",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )

    fc.scrape_author("https://example-daily.org/profile/oliver-bullough", author_name="Oliver Bullough")
    fc.batch_scrape(
        ["https://example-daily.org/profile/oliver-bullough?page=2"],
        author_name="Oliver Bullough",
    )
    fc.crawl_archive("https://example-daily.org/profile/oliver-bullough?page=3")

    assert len(recorded) == 3
    assert recorded[0][0] == "https://api.firecrawl.dev/v2/scrape"
    assert recorded[0][1]["onlyMainContent"] is True
    assert recorded[0][1]["formats"] == ["markdown", "links"]

    assert recorded[1][0] == "https://api.firecrawl.dev/v2/batch/scrape"
    assert recorded[1][1]["onlyMainContent"] is True
    assert recorded[1][1]["formats"] == ["markdown", "links"]

    assert recorded[2][0] == "https://api.firecrawl.dev/v2/crawl"
    assert recorded[2][1]["scrapeOptions"]["onlyMainContent"] is True
    assert recorded[2][1]["scrapeOptions"]["formats"] == ["markdown", "links"]


def test_parse_firecrawl_rejects_live_navbar_storefront_and_department_junk_while_keeping_real_works():
    junk_titles = [
        "Reading Lists",
        "50 Years of BR",
        "Browse All Issues",
        "Subscribe now",
        "Biography & Memoir",
        "Health & Wellness",
        "Mind, Body, Spirit",
        "Mystery & Thriller",
        "Sci-Fi & Fantasy",
        "Accessibility Statement",
        "Press & Publicity",
        "eCommerce Order Support",
        "Contact HBG",
        "Research Overview",
        "Conversation Analysis",
        "Gender and Sexuality",
        "Global Studies",
        "Race, Ethnicity, Nation",
    ]
    markdown = "\n".join(
        [
            "# Oliver Bullough | Example Daily",
            "",
            "![Oliver Bullough](https://cdn.example-daily.org/portraits/oliver-bullough.jpg)",
            "",
            # Navbar / storefront / helpdesk / academic-department junk (including tricky URLs)
            "- [Reading Lists](https://review-site.example/reading-lists)",
            "- [50 Years of BR](https://review-site.example/50-years-of-br)",
            "- [Browse All Issues](https://review-site.example/issues)",
            "- [Subscribe now](https://subscribe.review-site.example/offer)",
            "- [Biography & Memoir](https://book-store.example/books/biography-and-memoir)",
            "- [Health & Wellness](https://book-store.example/genres/health-wellness)",
            "- [Mind, Body, Spirit](https://book-store.example/books/mind-body-spirit)",
            "- [Mystery & Thriller](https://book-store.example/books/mystery-and-thriller)",
            "- [Sci-Fi & Fantasy](https://book-store.example/books/sci-fi-and-fantasy)",
            "- [Accessibility Statement](https://book-store.example/accessibility-statement)",
            "- [Press & Publicity](https://book-store.example/publicity)",
            "- [eCommerce Order Support](https://support.book-store.example/order-support)",
            "- [Order Tracking Helpdesk](https://bookstore.zendesk.com/hc/en-us/articles/998877-order-tracking-help)",
            "- [Customer Portal Guide](https://portal.freshdesk.com/support/solutions/articles/12345-customer-guide)",
            "- [Help Documentation Home](https://org.helpscoutdocs.com/article/42-getting-started-guide)",
            "- [Contact HBG](https://book-store.example/contact)",
            "- [Research Overview](https://dept.univ.example/research/overview)",
            "- [Conversation Analysis](https://dept.univ.example/research/conversation-analysis)",
            "- [Gender and Sexuality](https://dept.univ.example/research/gender-and-sexuality)",
            "- [Global Studies](https://dept.univ.example/research/global-studies)",
            "- [Race, Ethnicity, Nation](https://dept.univ.example/research/race-ethnicity-nation)",
            "- [Department Faculty Directory](https://dept.univ.example/faculty/directory)",
            "- [Explore Opinion Section](https://example-daily.org/opinion)",
            "- [Explore Culture Section](https://example-daily.org/culture)",
            "- [Explore Books Section](https://example-daily.org/books)",
            "- [Explore Research Section](https://dept.univ.example/research)",
            "",
            # Genuine multi-author works that MUST pass
            "## [How Offshore Shell Companies Evade Western Sanctions](https://example-daily.org/world/2026/nov/14/offshore-shell-companies)",
            "Nov 14, 2026 — Investigative report on kleptocratic money pipelines.",
            "",
            "## [Why Global Enablers Keep Dirty Money Moving](https://example-daily.org/investigations/global-enablers)",
            "",
            "## [Dark Money Pipelines](https://example-daily.org/investigations/how-dark-money-pipelines-work)",
            "",
            "## [全球离岸金融网络如何规避跨境监管审查](https://example-cn.example/p/88412)",
            "",
            "## [能源转型深度分析](https://example-cn.example/articles/grid-cn)",
            "",
            "- [Butler to the World Podcast Episode](https://podcasts.apple.com/us/podcast/moneyland/id991?i=42)",
            "- [Investigative Journalism Lecture](https://www.youtube.com/watch?v=abc123xyz)",
            "- [Sanctions Enforcement Thread](https://x.com/oliverbullough/status/1900000000000000777)",
            "",
            "[Next page](https://example-daily.org/profile/oliver-bullough?page=2)",
        ]
    )

    parsed = parse_firecrawl_archive_markdown_and_links(
        page_url="https://example-daily.org/profile/oliver-bullough",
        markdown=markdown,
        links=["https://example-daily.org/profile/oliver-bullough?page=2"],
        metadata={"title": "Oliver Bullough | Example Daily"},
        author_name="Oliver Bullough",
        is_personal_site=False,
    )

    extracted_titles = {a["title"] for a in parsed["articles"]}
    for junk in junk_titles:
        assert junk not in extracted_titles, f"Live junk title leaked into articles: {junk!r}"
    assert "Order Tracking Helpdesk" not in extracted_titles
    assert "Customer Portal Guide" not in extracted_titles
    assert "Help Documentation Home" not in extracted_titles
    assert "Department Faculty Directory" not in extracted_titles
    assert "Explore Opinion Section" not in extracted_titles
    assert "Explore Culture Section" not in extracted_titles
    assert "Explore Books Section" not in extracted_titles
    assert "Explore Research Section" not in extracted_titles

    assert extracted_titles == {
        "How Offshore Shell Companies Evade Western Sanctions",
        "Why Global Enablers Keep Dirty Money Moving",
        "Dark Money Pipelines",
        "全球离岸金融网络如何规避跨境监管审查",
        "能源转型深度分析",
        "Butler to the World Podcast Episode",
        "Investigative Journalism Lecture",
        "Sanctions Enforcement Thread",
    }
    assert parsed["next_archive_urls"] == ["https://example-daily.org/profile/oliver-bullough?page=2"]

    # Personal-site short essay titles MUST still pass when is_personal_site=True, while chrome is rejected
    personal_md = "\n".join(
        [
            "# Indie Essayist",
            "",
            "- [Beating the Averages](https://indie-essays.example/avg.html)",
            "- [Life is Short](https://indie-essays.example/vb.html)",
            "- [Taste for Makers](https://indie-essays.example/taste.html)",
            "- [Subscribe now](https://indie-essays.example/subscribe)",
            "- [Accessibility Statement](https://indie-essays.example/accessibility)",
            "- [Reading Lists](https://indie-essays.example/reading-lists)",
            "- [Contact Us](https://indie-essays.example/contact)",
        ]
    )
    personal_parsed = parse_firecrawl_archive_markdown_and_links(
        page_url="https://indie-essays.example/",
        markdown=personal_md,
        links=[],
        author_name="Indie Essayist",
        is_personal_site=True,
    )
    assert {a["title"] for a in personal_parsed["articles"]} == {
        "Beating the Averages",
        "Life is Short",
        "Taste for Makers",
    }


def test_run_layer2_firecrawl_prefers_effective_domain_profile_over_third_party_contributor_storefront():
    scraped_urls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        body = json.loads(request.content.decode("utf-8")) if request.content else {}
        if url_str == "https://api.firecrawl.dev/v2/search":
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "web": [
                            # Third-party book-publisher storefront /contributor/ comes FIRST
                            {
                                "url": "https://book-storefront.example/contributor/oliver-bullough",
                                "title": "Oliver Bullough | Book Storefront",
                            },
                            {
                                "url": "https://other-review.example/contributor/oliver-bullough",
                                "title": "Oliver Bullough — Contributor",
                            },
                            # Primary effective_domain profile comes AFTER third-party /contributor/
                            {
                                "url": "https://example-daily.org/profile/oliver-bullough",
                                "title": "Oliver Bullough | Example Daily",
                            },
                            # Junk storefront/helpdesk/category search rows MUST be filtered out too
                            {
                                "url": "https://book-storefront.example/books/biography-and-memoir",
                                "title": "Biography & Memoir",
                                "description": "Browse bestselling biography and memoir titles.",
                            },
                            {
                                "url": "https://support.book-storefront.example/order-support",
                                "title": "eCommerce Order Support",
                                "description": "Track your bookstore order.",
                            },
                            {
                                "url": "https://other-review.example/50-years-of-br",
                                "title": "50 Years of BR",
                                "description": "Celebrating fifty years of publishing.",
                            },
                        ],
                        "news": [],
                    },
                },
            )
        if url_str == "https://api.firecrawl.dev/v2/scrape":
            target = body.get("url", "")
            scraped_urls.append(target)
            assert body.get("onlyMainContent") is True
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "markdown": _sample_archive_markdown(1, 20, domain="example-daily.org"),
                        "links": [],
                        "metadata": {"sourceURL": target, "author": "Oliver Bullough"},
                    },
                },
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc = FirecrawlCloudAuthorClient(
        api_key="fc-profile-priority",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )
    layer1 = AuthorAcquisitionResult(
        display_name="Oliver Bullough",
        domain="example-daily.org",
        is_multi_author_signal=True,
    )
    res = run_layer2_firecrawl(
        layer1=layer1,
        author_name="Oliver Bullough",
        domain="example-daily.org",
        firecrawl_client=fc,
    )

    assert res.profile_url == "https://example-daily.org/profile/oliver-bullough"
    assert scraped_urls == ["https://example-daily.org/profile/oliver-bullough"]
    titles = {a["title"] for a in res.articles}
    assert "Biography & Memoir" not in titles
    assert "eCommerce Order Support" not in titles
    assert "50 Years of BR" not in titles
    assert len(res.articles) >= 20


def test_parse_firecrawl_rejects_office_documents_cvs_and_retail_bookstore_links():
    markdown = "\n".join(
        [
            "# Hannah Wohl | Example Daily",
            "",
            "![Hannah Wohl](https://cdn.example-daily.org/portraits/hannah-wohl.jpg)",
            "",
            # Office / document downloads (including URL-encoded filenames)
            "- [See Hannah Wohl's CV](https://dept.univ.example/files/Wohl%20CV%20Nov%202025.docx)",
            "- [HANNAH WOHL - Sociology - University](https://dept.univ.example/files/Hannah%20Wohl%20CV.pdf)",
            "- [Updated Resume Document](https://dept.univ.example/files/Hannah%20Wohl%20CV.pdf%20)",
            "- [Complete Publication List Archive](https://dept.univ.example/files/pubs-2026.doc)",
            "- [Annual Conference Slide Deck](https://dept.univ.example/files/keynote-slides.pptx)",
            "- [Legacy Lecture Presentation](https://dept.univ.example/files/lecture.ppt)",
            "- [Fieldwork Survey Dataset Workbook](https://dept.univ.example/files/dataset.xlsx)",
            "- [Historical Tables Spreadsheet](https://dept.univ.example/files/tables.xls)",
            "- [Working Paper Rich Text Draft](https://dept.univ.example/files/paper.rtf)",
            "- [OpenDocument Research Notes](https://dept.univ.example/files/notes.odt)",
            "- [Downloadable Monograph Edition](https://dept.univ.example/files/monograph.epub)",
            # Retail bookstore search & product catalog URLs
            "- [Oliver Bullough: Books](https://retail-books.example/Books-Oliver-Bullough/s?rh=n%3A283155%2Cp_27%3AOliver+Bullough)",
            "- [All Titles by Author in Bookstore](https://retail-books.example/s?k=Hannah+Wohl&i=stripbooks)",
            "- [Catalog Search Results for Author](https://retail-books.example/s?field-keywords=Hannah+Wohl)",
            "- [Hardcover Monograph Product Page](https://retail-books.example/Bound-by-Creativity/dp/0226797252)",
            "- [Paperback Edition Store Listing](https://retail-books.example/gp/product/0226797252)",
            # HTML CV / book-list titles on non-document URLs
            "- [Curriculum Vitae](https://dept.univ.example/faculty-vita/hannah-wohl-vita)",
            "- [See Hannah Wohl's CV](https://dept.univ.example/faculty-vita/view-profile-cv)",
            "- [Hannah Wohl CV](https://dept.univ.example/faculty-vita/latest)",
            "- [Hannah Wohl: Books](https://catalog-site.example/listings/hannah-wohl)",
            "",
            # Genuine articles and publisher audio podcasts that MUST pass
            "## [How Creative Judgment Works in Contemporary Art Markets](https://example-daily.org/culture/2026/10/14/creative-judgment-art-markets)",
            "Oct 14, 2026 — Ethnographic study of gallery valuations.",
            "",
            "## [How to Write a Stronger CV for Academic Markets](https://example-daily.org/essays/2026/10/18/stronger-cv-academic-markets)",
            "",
            "## [Why Print Books Keep Outselling Digital Predictions](https://example-daily.org/culture/2026/10/20/why-print-books-outsell-predictions)",
            "",
            "## [The other Post Office scandal – podcast](https://example-daily.org/news/audio/2026/sep/25/the-other-post-office-scandal-podcast)",
            "Sep 25, 2026 — Audio investigation into institutional accountability.",
            "",
            "## [Inside the Gallery Economy — Podcast](https://example-daily.org/culture/2026/oct/01/inside-the-gallery-economy)",
        ]
    )

    parsed = parse_firecrawl_archive_markdown_and_links(
        page_url="https://example-daily.org/profile/hannah-wohl",
        markdown=markdown,
        links=[],
        metadata={"title": "Hannah Wohl | Example Daily"},
        author_name="Hannah Wohl",
        is_personal_site=False,
    )

    by_title = {a["title"]: a for a in parsed["articles"]}
    assert set(by_title) == {
        "How Creative Judgment Works in Contemporary Art Markets",
        "How to Write a Stronger CV for Academic Markets",
        "Why Print Books Keep Outselling Digital Predictions",
        "The other Post Office scandal – podcast",
        "Inside the Gallery Economy — Podcast",
    }
    assert by_title["How Creative Judgment Works in Contemporary Art Markets"]["content_kind"] == "article"
    assert by_title["How to Write a Stronger CV for Academic Markets"]["content_kind"] == "article"
    assert by_title["Why Print Books Keep Outselling Digital Predictions"]["content_kind"] == "article"
    assert by_title["The other Post Office scandal – podcast"]["content_kind"] == "podcast"
    assert by_title["Inside the Gallery Economy — Podcast"]["content_kind"] == "podcast"


def test_run_layer2_firecrawl_search_rejects_documents_and_retail_and_classifies_audio_podcasts():
    scraped_urls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        body = json.loads(request.content.decode("utf-8")) if request.content else {}
        if url_str == "https://api.firecrawl.dev/v2/search":
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "web": [
                            # .pdf CV inside /people/ must NEVER be selected as profile_url or article
                            {
                                "url": "https://dept.univ.example/people/hannah-wohl/Hannah%20Wohl%20CV.pdf",
                                "title": "HANNAH WOHL - Sociology - University",
                                "description": "Curriculum vitae PDF download.",
                            },
                            # .docx CV download
                            {
                                "url": "https://dept.univ.example/sites/default/files/Wohl%20CV%20Nov%202025.docx",
                                "title": "See Hannah Wohl's CV",
                                "description": "Downloadable Word document CV.",
                            },
                            # Office / ebook downloads
                            {
                                "url": "https://dept.univ.example/files/seminar-slides.pptx",
                                "title": "Sociology of Aesthetics Seminar Slides",
                                "description": "Presentation deck.",
                            },
                            {
                                "url": "https://dept.univ.example/files/book-sample.epub",
                                "title": "Bound by Creativity Sample Chapters",
                                "description": "EPUB download.",
                            },
                            # Retail bookstore search & product catalog URLs
                            {
                                "url": "https://retail-books.example/Books-Hannah-Wohl/s?rh=n%3A283155%2Cp_27%3AHannah+Wohl",
                                "title": "Hannah Wohl: Books",
                                "description": "Shop books by Hannah Wohl.",
                            },
                            {
                                "url": "https://retail-books.example/s?k=Hannah+Wohl",
                                "title": "Search Books by Hannah Wohl",
                                "description": "Online retail catalog search.",
                            },
                            {
                                "url": "https://retail-books.example/Bound-by-Creativity/dp/0226797252",
                                "title": "Bound by Creativity Hardcover Edition",
                                "description": "Buy new or used.",
                            },
                            {
                                "url": "https://retail-books.example/gp/product/0226797252",
                                "title": "Bound by Creativity Product Listing",
                                "description": "Bookstore product details.",
                            },
                            # HTML CV / book-list title without document extension
                            {
                                "url": "https://dept.univ.example/hannah-wohl-academic-record",
                                "title": "Hannah Wohl — Curriculum Vitae",
                                "description": "Academic CV page.",
                            },
                            # Real author profile on primary domain
                            {
                                "url": "https://example-daily.org/profile/hannah-wohl",
                                "title": "Hannah Wohl | Example Daily",
                            },
                            # Real cross-web publisher audio podcast + article
                            {
                                "url": "https://other-daily.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
                                "title": "The other Post Office scandal – podcast",
                                "description": "Long-form audio report.",
                            },
                            {
                                "url": "https://other-daily.example/culture/2026/nov/10/creative-vision-in-art-worlds",
                                "title": "Creative Vision in Contemporary Art Worlds",
                                "description": "Essay on aesthetic consensus.",
                            },
                        ],
                        "news": [],
                    },
                },
            )
        if url_str == "https://api.firecrawl.dev/v2/scrape":
            target = body.get("url", "")
            scraped_urls.append(target)
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "markdown": "\n".join(
                            [
                                "# Hannah Wohl | Example Daily",
                                "",
                                "![Hannah Wohl](https://cdn.example-daily.org/portraits/hannah-wohl.jpg)",
                                "",
                                "## [How Galleries Price Emerging Artists](https://example-daily.org/culture/2026/11/01/how-galleries-price-emerging-artists)",
                                "Nov 01, 2026 — Market sociology essay.",
                            ]
                        ),
                        "links": [],
                        "metadata": {"sourceURL": target, "author": "Hannah Wohl"},
                    },
                },
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc = FirecrawlCloudAuthorClient(
        api_key="fc-doc-retail-test",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )
    layer1 = AuthorAcquisitionResult(
        display_name="Hannah Wohl",
        domain="example-daily.org",
        is_multi_author_signal=True,
    )
    res = run_layer2_firecrawl(
        layer1=layer1,
        author_name="Hannah Wohl",
        domain="example-daily.org",
        firecrawl_client=fc,
    )

    assert res.profile_url == "https://example-daily.org/profile/hannah-wohl"
    assert scraped_urls == ["https://example-daily.org/profile/hannah-wohl"]

    by_title = {a["title"]: a for a in res.articles}
    assert set(by_title) == {
        "How Galleries Price Emerging Artists",
        "The other Post Office scandal – podcast",
        "Creative Vision in Contemporary Art Worlds",
    }
    assert by_title["The other Post Office scandal – podcast"]["content_kind"] == "podcast"
    assert by_title["Creative Vision in Contemporary Art Worlds"]["content_kind"] == "article"
    assert not any(
        any(ext in a["url"].lower() for ext in (".docx", ".pdf", ".pptx", ".epub"))
        or "/s?" in a["url"].lower()
        or "/dp/" in a["url"].lower()
        or "/gp/product/" in a["url"].lower()
        for a in res.articles
    )


def test_editorial_book_metadata_event_classification_and_textual_count():
    publisher_book_url = "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/"
    assert classify_firecrawl_content_kind(publisher_book_url, title="Empire of Cotton") == "book"
    assert (
        classify_firecrawl_content_kind(
            "https://www.nytimes.com/2025/11/04/opinion/the-old-order-is-dead.html",
            title="The Old Order Is Dead. Do Not Resuscitate.",
        )
        == "article"
    )

    assert _is_retail_bookstore_catalog_url("https://www.goodreads.com/book/show/20758057-global-history-globally")
    assert _is_retail_bookstore_catalog_url("https://www.goodreads.com/work/editions/32645067-empire-of-cotton")
    assert _is_retail_bookstore_catalog_url("https://archive.org/details/empireofcottongl0000beck")
    assert not _is_retail_bookstore_catalog_url(publisher_book_url)
    assert normalize_content_kind("article", url=publisher_book_url) == "book"

    assert _is_chrome_or_boilerplate_title("More Info | Mysite - Sven Beckert", url="https://www.svenbeckert.com/more-info")
    assert _is_chrome_or_boilerplate_title("49 editions", url="https://www.goodreads.com/work/editions/32645067-empire-of-cotton")
    assert _is_non_media_event_notice("Book Talk: Capitalism. A Global History", "article")
    assert not _is_non_media_event_notice("Book Talk: Capitalism. A Global History", "video")

    assert (
        _count_textual_author_articles(
            [
                {
                    "content_kind": "article",
                    "title": "A Real Essay About Capitalism",
                    "url": "https://example.com/2026/01/01/a-real-essay-about-capitalism",
                },
                {"content_kind": "book"},
                {"content_kind": "podcast"},
                {
                    "content_kind": "newsletter",
                    "title": "A Real Newsletter About Capitalism",
                    "url": "https://example.com/newsletters/a-real-newsletter-about-capitalism",
                },
                {
                    "content_kind": "x_article",
                    "x_article_verified": True,
                    "title": "A Real X Article About Capitalism",
                    "url": "https://x.com/Sven_Beckert/article/123456789",
                },
                {"content_kind": "x_article", "url": "https://x.com/Sven_Beckert/status/123"},
                {"url": publisher_book_url, "title": "Empire of Cotton"},
                {
                    "url": "https://uzh.example/events/book-talk-capitalism",
                    "title": "Book Talk: Capitalism. A Global History",
                    "content_kind": "article",
                },
            ]
        )
        == 3
    )


def test_rss_feed_event_notices_are_excluded_before_sufficiency():
    xml = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>Sven Beckert</title>
<item><title>Essay One About Global Capitalism</title><link>https://writer.example/2026/01/01/essay-one-about-global-capitalism</link><pubDate>Thu, 01 Jan 2026 00:00:00 GMT</pubDate></item>
<item><title>Essay Two About Global Capitalism</title><link>https://writer.example/2026/01/02/essay-two-about-global-capitalism</link><pubDate>Fri, 02 Jan 2026 00:00:00 GMT</pubDate></item>
<item><title>Book Talk: Capitalism. A Global History</title><link>https://writer.example/events/book-talk-capitalism</link><pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate></item>
</channel></rss>"""
    parsed = parse_feed_payload(
        xml,
        feed_url="https://writer.example/feed.xml",
        requested_author="Sven Beckert",
        is_author_scoped_feed=True,
    )
    assert len(parsed["articles"]) == 2
    assert all("Book Talk" not in article["title"] for article in parsed["articles"])
    assert all(article["evidence_url"] == "https://writer.example/feed.xml" for article in parsed["articles"])
    result = AuthorAcquisitionResult(
        avatar_url="https://writer.example/portrait.jpg",
        articles=parsed["articles"],
    )
    assert result.textual_articles_count == 2
    assert not result.is_sufficient, "a filtered book-talk notice must not satisfy the editorial article threshold"


def test_json_feed_filtered_noise_does_not_consume_work_slots():
    items = [
        {
            "url": f"https://writer.example/events/book-talk-{index}",
            "title": f"Book Talk: Event {index}",
            "date_published": "2026-01-05T00:00:00Z",
        }
        for index in range(40)
    ]
    items.append(
        {
            "url": "https://writer.example/2026/01/08/a-real-essay-about-capitalism",
            "title": "A Real Essay About Capitalism",
            "date_published": "2026-01-08T00:00:00Z",
        }
    )
    parsed = parse_feed_payload(
        json.dumps({"version": "https://jsonfeed.org/version/1.1", "title": "Sven Beckert", "items": items}),
        feed_url="https://writer.example/feed.json",
        requested_author="Sven Beckert",
        is_author_scoped_feed=True,
    )
    assert len(parsed["articles"]) == 1
    assert parsed["articles"][0]["title"] == "A Real Essay About Capitalism"
    assert parsed["articles"][0]["evidence_url"] == "https://writer.example/feed.json"


def test_feed_event_recordings_with_audio_attachments_remain_media_works():
    rss_xml = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>Sven Beckert</title>
<item><title>Book Talk: Capitalism. A Global History</title><link>https://writer.example/events/book-talk-capitalism</link><pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate><enclosure url="https://cdn.writer.example/audio/book-talk-capitalism.mp3" type="audio/mpeg"/></item>
</channel></rss>"""
    rss_parsed = parse_feed_payload(
        rss_xml,
        feed_url="https://writer.example/feed.xml",
        requested_author="Sven Beckert",
        is_author_scoped_feed=True,
    )
    assert len(rss_parsed["articles"]) == 1
    assert rss_parsed["articles"][0]["content_kind"] == "podcast"
    assert rss_parsed["articles"][0]["audio_url"] == "https://cdn.writer.example/audio/book-talk-capitalism.mp3"

    rss_video_xml = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>Sven Beckert</title>
<item><title>Book Talk: Capitalism. A Global History</title><link>https://writer.example/events/book-talk-capitalism-video</link><pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate><enclosure url="https://cdn.writer.example/video/book-talk-capitalism.mp4" type="video/mp4"/></item>
</channel></rss>"""
    rss_video_parsed = parse_feed_payload(
        rss_video_xml,
        feed_url="https://writer.example/feed.xml",
        requested_author="Sven Beckert",
        is_author_scoped_feed=True,
    )
    assert len(rss_video_parsed["articles"]) == 1
    assert rss_video_parsed["articles"][0]["content_kind"] == "video"

    atom_xml = """<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom"><title>Sven Beckert</title>
<entry><title>Book Talk: Capitalism. A Global History</title><link rel="alternate" href="https://writer.example/events/book-talk"/><link rel="enclosure" href="/audio/book-talk.mp3" type="audio/mpeg"/><published>2026-01-05T00:00:00Z</published></entry>
</feed>"""
    atom_parsed = parse_feed_payload(
        atom_xml,
        feed_url="https://writer.example/feed.atom",
        requested_author="Sven Beckert",
        is_author_scoped_feed=True,
    )
    assert len(atom_parsed["articles"]) == 1
    assert atom_parsed["articles"][0]["content_kind"] == "podcast"
    assert atom_parsed["articles"][0]["audio_url"] == "https://writer.example/audio/book-talk.mp3"

    json_feed = json.dumps(
        {
            "version": "https://jsonfeed.org/version/1.1",
            "title": "Sven Beckert",
            "items": [
                {
                    "url": "https://writer.example/events/book-talk-capitalism",
                    "title": "Book Talk: Capitalism. A Global History",
                    "date_published": "2026-01-05T00:00:00Z",
                    "attachments": [
                        {
                            "url": "/audio/book-talk-capitalism.m4a",
                            "mime_type": "audio/mp4",
                        }
                    ],
                }
            ],
        }
    )
    json_parsed = parse_feed_payload(
        json_feed,
        feed_url="https://writer.example/feed.json",
        requested_author="Sven Beckert",
        is_author_scoped_feed=True,
    )
    assert len(json_parsed["articles"]) == 1
    assert json_parsed["articles"][0]["content_kind"] == "podcast"
    assert json_parsed["articles"][0]["audio_url"] == "https://writer.example/audio/book-talk-capitalism.m4a"


def test_summary_only_podcast_mentions_do_not_reclassify_essays():
    essay_url = "https://example-daily.org/2026/01/08/the-old-order-is-dead"
    assert (
        classify_firecrawl_content_kind(
            essay_url,
            title="The Old Order Is Dead. Do Not Resuscitate.",
            summary="The author also discusses this argument in a podcast episode released this week.",
        )
        == "article"
    )
    assert (
        classify_firecrawl_content_kind(
            "https://example-daily.org/interviews/capitalism-conversation",
            title="Episode 42: Capitalism and the Modern State",
        )
        == "podcast"
    )


def test_publisher_book_rule_keeps_academic_chapters_textual():
    assert (
        classify_firecrawl_content_kind(
            "https://academic.example.edu/book/4463/chapter/123456",
            title="Capitalism and the Countryside",
        )
        == "article"
    )
    assert (
        classify_firecrawl_content_kind(
            "https://academic.example.edu/book/4463/chapter-abstract/123456",
            title="Capitalism and the Countryside",
        )
        == "article"
    )
    assert (
        classify_firecrawl_content_kind(
            "https://publisher.example/books/10461/empire-of-cotton-by-sven-beckert/",
            title="Empire of Cotton",
        )
        == "book"
    )


def test_classify_firecrawl_content_kind_publisher_audio_and_podcast_titles():
    assert (
        classify_firecrawl_content_kind(
            "https://example-daily.org/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
            title="The other Post Office scandal – podcast",
        )
        == "podcast"
    )
    assert (
        classify_firecrawl_content_kind(
            "https://example-daily.org/audio/2026/sep/25/morning-briefing",
            title="Morning Briefing",
        )
        == "podcast"
    )
    assert (
        classify_firecrawl_content_kind(
            "https://example-daily.org/world/2026/sep/25/deep-dive-podcast/",
            title="Deep Dive Special",
        )
        == "podcast"
    )
    for sep in ("-", "–", "—", "|"):
        assert (
            classify_firecrawl_content_kind(
                "https://example-daily.org/world/2026/sep/25/special-investigation",
                title=f"Special Investigation {sep} podcast",
            )
            == "podcast"
        )
    # Non-podcast guardrails (zero false positives)
    assert classify_firecrawl_content_kind("https://example-daily.org/audio/", title="Audio Hub") == "article"
    assert (
        classify_firecrawl_content_kind(
            "https://example-daily.org/world/2026/sep/25/podcast-advertising-trends",
            title="Why Podcast Advertising Is Shifting",
        )
        == "article"
    )
    assert (
        classify_firecrawl_content_kind(
            "https://www.youtube.com/watch?v=abc123",
            title="Live Interview – podcast",
        )
        == "video"
    )


def test_wave5_rejects_live_nav_corporate_and_academic_department_junk_while_keeping_real_works():
    # Direct unit assertions on tightened slug/title/research-area helpers
    assert _has_dated_or_deep_article_slug("https://dept.univ.example/undergraduate-studies/change-major-procedures") is False
    assert _has_dated_or_deep_article_slug("https://book-store.example/landing-page/author-events") is False
    assert _has_dated_or_deep_article_slug("https://example-daily.org/us-news/us-midterms-2026") is False
    assert _has_dated_or_deep_article_slug("https://example-daily.org/investigations/how-dark-money-pipelines-work") is True
    assert _has_dated_or_deep_article_slug("https://example-daily.org/world/2026/nov/18/short") is True
    assert _has_dated_or_deep_article_slug("https://journals.example.org/doi/10.1177/00031224211000001") is True
    assert _has_dated_or_deep_article_slug("https://academic.example.edu/soc/article/551234") is True
    assert _has_dated_or_deep_article_slug("https://archive.example.org/stable/2095674") is True
    assert _has_dated_or_deep_article_slug("https://science.example.org/science/article/pii/S0304422X21000123") is True

    assert _is_chrome_or_boilerplate_title("Privacy Policy.") is True
    assert _is_chrome_or_boilerplate_title("Code of Ethics.") is True
    assert _is_chrome_or_boilerplate_title("About Hachette Book Group", url="https://book-store.example/company/about-hachette-book-group") is True
    assert (
        _is_chrome_or_boilerplate_title(
            "About Time for Reform",
            url="https://example-daily.org/commentisfree/2026/nov/12/about-time-for-reform",
        )
        is False
    )

    assert _is_undated_department_research_area_url("https://dept.univ.example/research/social-movements") is True
    assert _is_undated_department_research_area_url("https://dept.univ.example/research/global-studies") is True
    assert _is_undated_department_research_area_url("https://lab.example.org/research/2026-04-12-art-valuation-models") is False
    assert _is_undated_department_research_area_url("https://dept.univ.example/research/papers/creative-judgment-study") is False

    live_junk_items = [
        ("US politics", "https://example-daily.org/us-news/us-politics"),
        ("Midterms 2026", "https://example-daily.org/us-news/us-midterms-2026"),
        ("Climate crisis", "https://example-daily.org/environment/climate-crisis"),
        ("Middle East", "https://example-daily.org/world/middle-east"),
        ("US immigration", "https://example-daily.org/us-news/us-immigration"),
        ("The Filter", "https://example-daily.org/thefilter/the-filter"),
        ("View all Opinion", "https://example-daily.org/commentisfree/all"),
        ("Opinion videos", "https://example-daily.org/video/opinion-videos"),
        ("Author Events", "https://book-store.example/landing-page/author-events"),
        ("About Hachette Book Group", "https://book-store.example/company/about-hachette-book-group"),
        ("Privacy Policy.", "https://book-store.example/legal-notice/privacy-policy-notice"),
        ("Our Leadership", "https://book-store.example/leadership/our-leadership"),
        ("Code of Ethics", "https://book-store.example/code-of-ethics"),
        ("Undergraduate Studies Overview", "https://dept.univ.example/undergraduate-studies/overview"),
        ("Prospective Majors", "https://dept.univ.example/undergraduate-studies/prospective-majors"),
        ("Change Of Major Procedures", "https://dept.univ.example/undergraduate-studies/change-major-procedures"),
        ("Change Of Major Procedures", "https://dept.univ.example/info/change-major-procedures"),
        ("Undergraduate Research Opportunities", "https://dept.univ.example/info/undergraduate-research"),
        ("Graduate Studies", "https://dept.univ.example/graduate-studies/overview"),
        ("Honors Program", "https://dept.univ.example/honors-program"),
        ("Social Movements", "https://dept.univ.example/research/social-movements"),
        ("Global Studies", "https://dept.univ.example/research/global-studies"),
        ("Department Form Guide", "https://dept.univ.example/info/student-form-guide"),
    ]

    markdown_lines = [
        "# Hannah Wohl | Example Daily",
        "",
        "![Hannah Wohl](https://cdn.example-daily.org/portraits/hannah-wohl.jpg)",
        "",
        *[f"- [{title}]({url})" for title, url in live_junk_items],
        "",
        # Real articles, podcasts, and academic papers that MUST pass
        "## [How Offshore Shell Networks Evade Sanctions Enforcement](https://example-daily.org/world/2026/nov/18/sanctions-shell-networks)",
        "Nov 18, 2026 — Deep investigation into illicit finance.",
        "",
        "## [About Time for Reform](https://example-daily.org/commentisfree/2026/nov/12/about-time-for-reform)",
        "",
        "## [Dark Money](https://example-daily.org/investigations/how-dark-money-pipelines-work)",
        "",
        "## [The other Post Office scandal – podcast](https://example-daily.org/news/audio/2026/sep/25/the-other-post-office-scandal-podcast)",
        "",
        "- [Sociology of Art Markets Episode](https://podcasts.apple.com/us/podcast/art-markets/id777?i=12)",
        "- [Creative Consensus](https://journals.example.org/doi/10.1177/00031224211000001)",
        "- [Aesthetic Markets](https://academic.example.edu/soc/article/551234)",
        "- [Valuation Norms](https://archive.example.org/stable/2095674)",
        "- [Cultural Taste](https://science.example.org/science/article/pii/S0304422X21000123)",
        "- [How Algorithmic Pricing Shapes Contemporary Art Markets](https://lab.example.org/research/2026-04-12-art-valuation-models)",
        "- [Creative Judgment in Contemporary Visual Art Worlds](https://dept.univ.example/research/papers/creative-judgment-study)",
    ]

    parsed = parse_firecrawl_archive_markdown_and_links(
        page_url="https://example-daily.org/profile/hannah-wohl",
        markdown="\n".join(markdown_lines),
        links=[],
        metadata={"title": "Hannah Wohl | Example Daily"},
        author_name="Hannah Wohl",
        is_personal_site=False,
    )

    by_title = {a["title"]: a for a in parsed["articles"]}
    for junk_title, _ in live_junk_items:
        assert junk_title not in by_title, f"Wave 5 junk leaked from markdown: {junk_title!r}"

    expected_valid = {
        "How Offshore Shell Networks Evade Sanctions Enforcement",
        "About Time for Reform",
        "Dark Money",
        "The other Post Office scandal – podcast",
        "Sociology of Art Markets Episode",
        "Creative Consensus",
        "Aesthetic Markets",
        "Valuation Norms",
        "Cultural Taste",
        "How Algorithmic Pricing Shapes Contemporary Art Markets",
        "Creative Judgment in Contemporary Visual Art Worlds",
    }
    assert set(by_title) == expected_valid
    assert by_title["The other Post Office scandal – podcast"]["content_kind"] == "podcast"
    assert by_title["Sociology of Art Markets Episode"]["content_kind"] == "podcast"
    assert by_title["Creative Consensus"]["content_kind"] == "article"

    # Verify /v2/search also rejects undated department research-area, corporate, and nav junk even with descriptions
    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        if url_str == "https://api.firecrawl.dev/v2/search":
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "web": [
                            {
                                "url": "https://dept.univ.example/research/social-movements",
                                "title": "Social Movements",
                                "description": "Department research area in social movements.",
                            },
                            {
                                "url": "https://dept.univ.example/research/global-studies",
                                "title": "Global Studies",
                                "description": "Interdisciplinary research cluster.",
                            },
                            {
                                "url": "https://book-store.example/company/about-hachette-book-group",
                                "title": "About Hachette Book Group",
                                "description": "Corporate overview and mission statement.",
                            },
                            {
                                "url": "https://book-store.example/legal-notice/privacy-policy-notice",
                                "title": "Privacy Policy.",
                                "description": "Website privacy notice.",
                            },
                            {
                                "url": "https://book-store.example/landing-page/author-events",
                                "title": "Author Events",
                                "description": "Upcoming bookstore appearances.",
                            },
                            {
                                "url": "https://book-store.example/code-of-ethics",
                                "title": "Code of Ethics",
                                "description": "Corporate ethics standards.",
                            },
                            {
                                "url": "https://book-store.example/leadership/our-leadership",
                                "title": "Our Leadership",
                                "description": "Executive leadership directory.",
                            },
                            {
                                "url": "https://dept.univ.example/undergraduate-studies/change-major-procedures",
                                "title": "Change Of Major Procedures",
                                "description": "How students switch academic majors.",
                            },
                            {
                                "url": "https://dept.univ.example/undergraduate-studies/prospective-majors",
                                "title": "Prospective Majors",
                                "description": "Information for prospective undergraduate majors.",
                            },
                            {
                                "url": "https://dept.univ.example/honors-program",
                                "title": "Honors Program",
                                "description": "Senior thesis honors requirements.",
                            },
                            {
                                "url": "https://example-daily.org/commentisfree/all",
                                "title": "View all Opinion",
                                "description": "All opinion columns.",
                            },
                            {
                                "url": "https://example-daily.org/video/opinion-videos",
                                "title": "Opinion videos",
                                "description": "Video commentary hub.",
                            },
                            {
                                "url": "https://example-daily.org/us-news/us-politics",
                                "title": "US politics",
                                "description": "",
                            },
                            {
                                "url": "https://example-daily.org/us-news/us-midterms-2026",
                                "title": "Midterms 2026",
                                "description": "",
                            },
                            {
                                "url": "https://example-daily.org/environment/climate-crisis",
                                "title": "Climate crisis",
                                "description": "",
                            },
                            {
                                "url": "https://journals.example.org/doi/10.1177/00031224211000001",
                                "title": "Creative Consensus",
                                "description": "Peer-reviewed study of artistic evaluation.",
                            },
                            {
                                "url": "https://other-daily.example/news/audio/2026/sep/25/dirty-money-podcast",
                                "title": "Inside Dirty Money – podcast",
                                "description": "Audio episode.",
                            },
                        ],
                        "news": [],
                    },
                },
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc = FirecrawlCloudAuthorClient(
        api_key="fc-wave5-test",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )
    res = run_layer2_firecrawl(
        layer1=AuthorAcquisitionResult(
            display_name="Hannah Wohl",
            domain="example-daily.org",
            is_multi_author_signal=True,
        ),
        author_name="Hannah Wohl",
        domain="example-daily.org",
        firecrawl_client=fc,
    )
    search_by_title = {a["title"]: a for a in res.articles}
    assert set(search_by_title) == {
        "Creative Consensus",
        "Inside Dirty Money – podcast",
    }
    assert search_by_title["Inside Dirty Money – podcast"]["content_kind"] == "podcast"


def test_author_enrichment_static_d9_and_v2_guards():
    src = (Path(__file__).resolve().parent.parent / "author_enrichment.py").read_text(encoding="utf-8").lower()
    assert "api.firecrawl.dev/v1" not in src
    extraction_src = (
        Path(__file__).resolve().parents[2] / "extraction" / "service.py"
    ).read_text(encoding="utf-8").lower()
    assert "api.firecrawl.dev/v1" not in extraction_src
    pricing_src = (
        Path(__file__).resolve().parents[2] / "core" / "provider_pricing_registry.json"
    ).read_text(encoding="utf-8").lower()
    assert "firecrawl-v1-scrape" not in pricing_src
    for legacy_v1_field in ("jsonoptions", "changetrackingoptions", "screenshot@fullpage"):
        assert legacy_v1_field not in src
        assert legacy_v1_field not in extraction_src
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
        "bostonreview.net",
        "hachettebookgroup.com",
        "soc.ucsb.edu",
        "amazon.com",
    ):
        assert forbidden not in src
