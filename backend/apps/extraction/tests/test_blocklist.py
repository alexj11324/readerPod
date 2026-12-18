"""Unit tests for the Owner Paywall Projection and independent safety blocks."""

from __future__ import annotations

import pytest

from apps.extraction.policy import (
    DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS,
    evaluate_extraction_policy,
    is_blocklisted_extraction_domain,
)
from apps.extraction.service import ContentExtractionService, FetchedDocument


class _FailIfCalledFetcher:
    """Stub fetcher that raises if any HTTP request is attempted."""

    provider_name = "defuddle"

    def __init__(self) -> None:
        self.calls: list[str] = []

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument:
        self.calls.append(url)
        raise AssertionError(f"HTTP fetch must NOT be triggered for non-scraped URL: {url}")


class _RecordingArticleFetcher:
    """Stub fetcher returning a clean public article for allowed/open URLs."""

    provider_name = "defuddle"

    def __init__(self) -> None:
        self.calls: list[str] = []

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument:
        self.calls.append(url)
        html = """<!doctype html>
        <html lang="en">
          <head><title>Sample Longform Essay</title></head>
          <body>
            <article>
              <h1>Sample Longform Essay</h1>
              <p>This is the opening paragraph of a real longform essay that discusses attention, craftsmanship, and software architecture in clear prose.</p>
              <p>A second substantive paragraph provides enough word count and structure for the semantic HTML parser to classify the page as public_full without any fallback escalation.</p>
              <p>A third concluding paragraph rounds out the essay with concrete examples and verifiable evidence for automated regression testing.</p>
            </article>
          </body>
        </html>"""
        from urllib.parse import urlsplit

        return FetchedDocument(
            url=url,
            canonical_url=url,
            source_domain=(urlsplit(url).hostname or "").lower(),
            status_code=200,
            content_type="text/html; charset=utf-8",
            html=html,
            provider_used=self.provider_name,
        )


class _FailIfCalledFirecrawl:
    """Stub paid provider that raises if any escalation request is attempted."""

    provider_name = "firecrawl"
    is_configured = True

    def __init__(self) -> None:
        self.calls: list[str] = []

    def fetch(self, url: str, *, timeout_seconds: float = 25.0) -> FetchedDocument:
        self.calls.append(url)
        raise AssertionError(f"Firecrawl must NOT be triggered for blocked/handoff URL: {url}")


def test_only_the_owner_projection_decides_publisher_handoff(monkeypatch):
    from apps.discovery import metadata_policy

    monkeypatch.setattr(metadata_policy, "current_owner_paywall_domains", lambda: frozenset({"held.example.org"}))
    monkeypatch.setenv("PAYWALL_ALLOWLIST_DOMAINS", "held.example.org")
    assert DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS == frozenset()
    for name in ("held.example.org", "www.held.example.org"):
        verdict = evaluate_extraction_policy(name)
        assert verdict.decision == "paywall_handoff"
        assert verdict.paywall_policy == "owner_paywall"
        assert verdict.should_scrape is False
    for name in ("notheld.example.org", "wsj.com", "scmp.com", "ft.com", "nytimes.com"):
        verdict = evaluate_extraction_policy(name)
        assert verdict.decision == "open"
        assert verdict.should_scrape is True


@pytest.mark.parametrize(
    "target",
    [
        "oliverburkeman.com",
        "https://www.oliverburkeman.com/four-thousand-weeks",
        "aeon.co",
        "https://aeon.co/essays/the-meaning-of-attention",
        "notwsj.com",
        "https://notwsj.com/articles/example",
        "wsj.com.example.org",
        "notwashingtonpost.com",
        "mynytimes.com",
        "https://www.theguardian.com/world/2026/story",
    ],
)
def test_open_sites_and_suffix_non_collisions_allow_normal_extraction(monkeypatch, target):
    monkeypatch.delenv("PAYWALL_ALLOWLIST_DOMAINS", raising=False)
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)

    decision = evaluate_extraction_policy(target)
    assert decision.decision == "open"
    assert decision.is_known_paywalled is False
    assert decision.is_paywall_allowlisted is False
    assert decision.is_blocklisted is False
    assert decision.paywall_policy == "open_web"
    assert decision.should_scrape is True


def test_explicit_admin_blocklist_env_override_takes_precedence(monkeypatch):
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "nytimes.com, example-blocked.org")

    assert is_blocklisted_extraction_domain("https://www.nytimes.com/2026/story.html") is True
    assert is_blocklisted_extraction_domain("https://sub.example-blocked.org/post") is True
    assert is_blocklisted_extraction_domain("https://notexample-blocked.org/post") is False

    # An independent admin safety block still denies extraction.
    decision = evaluate_extraction_policy("https://www.nytimes.com/2026/story.html")
    assert decision.decision == "blocklisted"
    assert decision.is_blocklisted is True
    assert decision.is_paywall_allowlisted is False
    assert decision.paywall_policy == "domain_blocklisted"
    assert decision.should_scrape is False


def test_legacy_extraction_blocklist_extra_remains_supported(monkeypatch):
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.setenv("EXTRACTION_BLOCKLIST_EXTRA", "ft.com, https://www.economist.com/ , ")
    assert is_blocklisted_extraction_domain("https://markets.ft.com/data/equities") is True
    assert is_blocklisted_extraction_domain("https://www.economist.com/leaders/test") is True
    assert is_blocklisted_extraction_domain("https://aeon.co/essays/test") is False


@pytest.mark.parametrize(
    "url,expected_domain",
    [
        ("https://www.ft.com/content/abcdef", "www.ft.com"),
        ("https://markets.ft.com/content/abcdef", "markets.ft.com"),
    ],
)
def test_extraction_service_short_circuits_owner_held_urls_with_zero_fetches(
    monkeypatch,
    url,
    expected_domain,
):
    from apps.discovery import metadata_policy

    monkeypatch.setattr(metadata_policy, "current_owner_paywall_domains", lambda: frozenset({"ft.com"}))
    monkeypatch.delenv("PAYWALL_ALLOWLIST_DOMAINS", raising=False)
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    primary = _FailIfCalledFetcher()
    firecrawl = _FailIfCalledFirecrawl()
    service = ContentExtractionService(
        primary_fetcher=primary,
        firecrawl_provider=firecrawl,
        allow_paid_fallback=True,
    )

    result = service.extract(url)

    assert primary.calls == []
    assert firecrawl.calls == []
    assert result.access_state == "paywall_preview"
    assert result.fallback_reason == "owner_paywall_policy"
    assert result.provider_used == "paywall_allowlist_policy"
    assert result.paywall_policy == "owner_paywall"
    assert result.is_paywall_allowlisted is False
    assert result.source_domain == expected_domain
    assert result.blocks == []
    assert result.word_count == 0
    assert result.cost_units == 0.0


def test_extraction_service_allows_nytimes_and_open_sites(monkeypatch):
    monkeypatch.delenv("PAYWALL_ALLOWLIST_DOMAINS", raising=False)
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    fetcher = _RecordingArticleFetcher()
    service = ContentExtractionService(primary_fetcher=fetcher)

    nyt_result = service.extract("https://www.nytimes.com/2026/05/01/technology/sample.html")
    assert nyt_result.is_paywall_allowlisted is False
    assert nyt_result.paywall_policy == "open_web"
    assert nyt_result.access_state == "public_full"
    assert nyt_result.word_count > 20

    open_result = service.extract("https://aeon.co/essays/the-meaning-of-attention")
    assert open_result.is_paywall_allowlisted is False
    assert open_result.paywall_policy == "open_web"
    assert open_result.access_state == "public_full"
    assert open_result.word_count > 20

    burkeman_result = service.extract("https://www.oliverburkeman.com/four-thousand-weeks")
    assert burkeman_result.is_paywall_allowlisted is False
    assert burkeman_result.paywall_policy == "open_web"
    assert burkeman_result.access_state == "public_full"
    assert len(fetcher.calls) == 3


def test_extraction_service_respects_explicit_admin_blocklist_without_http_fetch(monkeypatch):
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "ft.com")
    primary = _FailIfCalledFetcher()
    service = ContentExtractionService(primary_fetcher=primary)

    result = service.extract("https://www.ft.com/content/abcdef")

    assert primary.calls == []
    assert result.access_state == "fetch_failed"
    assert result.fallback_reason == "domain_blocklisted"
    assert result.provider_used == "domain_blocklist"
    assert result.paywall_policy == "domain_blocklisted"
    assert result.is_paywall_allowlisted is False
    assert result.source_domain == "www.ft.com"


@pytest.mark.parametrize("host", ["www.scmp.com", "www.wsj.com", "www.nytimes.com"])
@pytest.mark.parametrize("kind", ["open", "chrome_account", "closed_dialog", "open_dialog", "inline_login", "login_only", "paid", "http401", "http403", "foreign", "foreign_og", "other_article", "alias"])
def test_actual_publisher_restriction_is_not_a_readerpod_paywall(monkeypatch, host, kind):
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    fetcher = _RecordingArticleFetcher()
    original = fetcher.fetch

    def fetch(url, *, timeout_seconds=15.0):
        result = original(url, timeout_seconds=timeout_seconds)
        account = '<form><label>Account password <input type="password"></label></form>'
        if kind == "chrome_account":
            result.html = result.html.replace("<article>", f"<header>{account}</header><article>")
        elif kind in {"closed_dialog", "open_dialog"}:
            opening = "<dialog open>" if kind == "open_dialog" else "<dialog>"
            result.html = result.html.replace("<article>", f"{opening}{account}</dialog><article>")
        elif kind == "inline_login":
            result.html = result.html.replace("</article>", f"{account}</article>")
        elif kind == "login_only":
            result.html = f"<html><title>Account login</title><main>{account}</main></html>"
        elif kind == "paid":
            result.html = result.html.replace(
                "</head>",
                '<script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>'
                "</head>",
            )
        elif kind.startswith("http"):
            result.status_code = int(kind[4:])
        elif kind == "foreign_og":
            result.html = result.html.replace(
                "</head>", '<meta property="og:url" content="https://different.example/articles/other"></head>',
            )
        elif kind in {"foreign", "other_article", "alias"}:
            href = {
                "foreign": "https://different.example/articles/other",
                "other_article": "/article/different",
                "alias": f"https://{host.removeprefix('www.')}/article/example/?utm_source=test#part",
            }[kind]
            result.html = result.html.replace("</head>", f'<link rel="canonical" href="{href}"></head>')
        return result

    fetcher.fetch = fetch
    firecrawl = _FailIfCalledFirecrawl()
    service = ContentExtractionService(
        primary_fetcher=fetcher, firecrawl_provider=firecrawl, allow_paid_fallback=True,
    )
    result = service.extract(f"https://{host}/article/example")
    assert result.paywall_policy == "open_web"
    assert len(fetcher.calls) == 1 and firecrawl.calls == []
    if kind in {"open", "alias", "chrome_account", "closed_dialog"}:
        assert result.access_state == "public_full"
        assert result.blocks
    else:
        assert result.access_state == "fetch_failed"
        assert result.fallback_reason == (
            "article_identity_conflict" if kind in {"foreign", "foreign_og", "other_article"} else "publisher_restricted"
        )
        assert result.blocks == []


def test_fallback_cannot_substitute_a_different_article():
    target = "https://scmp.com/article/expected"
    primary = _RecordingArticleFetcher()
    primary_ok = primary.fetch

    def temporarily_unavailable(url, *, timeout_seconds=15.0):
        result = primary_ok(url, timeout_seconds=timeout_seconds)
        result.status_code = 503
        return result

    primary.fetch = temporarily_unavailable
    fallback = _RecordingArticleFetcher()
    fallback.provider_name = "firecrawl_local"
    fallback_ok = fallback.fetch

    def other_article(url, *, timeout_seconds=15.0):
        result = fallback_ok(url, timeout_seconds=timeout_seconds)
        result.canonical_url = "https://scmp.com/article/unrelated"
        return result

    fallback.fetch = other_article
    service = ContentExtractionService(primary_fetcher=primary, firecrawl_local_provider=fallback)
    result = service.extract(target)
    assert primary.calls == [target]
    assert fallback.calls == [target]
    assert result.access_state == "fetch_failed"
    assert result.canonical_url == target
    assert result.blocks == []
