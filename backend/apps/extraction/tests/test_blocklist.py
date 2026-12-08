"""Unit tests for the Paywall Allowlist Policy and Admin Domain Blocklist (ADR 0004)."""

from __future__ import annotations

import pytest

from apps.extraction.policy import (
    DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS,
    DEFAULT_PAYWALL_ALLOWLIST_DOMAINS,
    KNOWN_PAYWALLED_DOMAINS,
    evaluate_extraction_policy,
    get_paywall_allowlist_domains,
    is_blocklisted_extraction_domain,
    is_known_paywalled_domain,
    is_paywall_allowlisted_domain,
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


def test_default_policy_constants():
    assert DEFAULT_PAYWALL_ALLOWLIST_DOMAINS == frozenset({"nytimes.com"})
    assert DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS == frozenset()
    for required_publisher in (
        "wsj.com",
        "washingtonpost.com",
        "ft.com",
        "economist.com",
        "bloomberg.com",
        "barrons.com",
        "theathletic.com",
        "theinformation.com",
        "newyorker.com",
        "theatlantic.com",
        "wired.com",
        "hbr.org",
        "stratechery.com",
        "nytimes.com",
        "scmp.com",
        "nikkei.com",
        "caixin.com",
    ):
        assert required_publisher in KNOWN_PAYWALLED_DOMAINS


@pytest.mark.parametrize(
    "target",
    [
        "nytimes.com",
        "www.nytimes.com",
        "https://www.nytimes.com/2026/05/01/technology/ai-reading.html",
        "https://cooking.nytimes.com/recipes/12345",
        "HTTPS://NYTIMES.COM/section/world",
    ],
)
def test_nytimes_is_paywall_allowlisted_by_default(monkeypatch, target):
    monkeypatch.delenv("PAYWALL_ALLOWLIST_DOMAINS", raising=False)
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)

    decision = evaluate_extraction_policy(target)
    assert decision.decision == "allowlisted_paywall"
    assert decision.is_known_paywalled is True
    assert decision.is_paywall_allowlisted is True
    assert decision.paywall_policy == "allowlisted"
    assert decision.should_scrape is True
    assert is_known_paywalled_domain(target) is True
    assert is_paywall_allowlisted_domain(target) is True


@pytest.mark.parametrize(
    "target",
    [
        "wsj.com",
        "www.wsj.com",
        "blogs.wsj.com",
        "https://www.wsj.com/economy/global/test-123?utm_source=x",
        "washingtonpost.com",
        "www.washingtonpost.com",
        "https://www.washingtonpost.com/technology/2026/05/01/ai-policy/",
        "ft.com",
        "https://www.ft.com/content/abcdef",
        "https://markets.ft.com/data/equities",
        "economist.com",
        "https://www.economist.com/leaders/2026/01/01/test",
        "https://www.bloomberg.com/news/articles/2026-01-01/test",
        "https://www.newyorker.com/magazine/2026/01/01/story",
        "https://stratechery.com/2026/analysis/",
    ],
)
def test_non_allowlisted_known_paywalled_domains_return_paywall_handoff(monkeypatch, target):
    monkeypatch.delenv("PAYWALL_ALLOWLIST_DOMAINS", raising=False)
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)

    decision = evaluate_extraction_policy(target)
    assert decision.decision == "paywall_handoff"
    assert decision.is_known_paywalled is True
    assert decision.is_paywall_allowlisted is False
    assert decision.is_blocklisted is False
    assert decision.paywall_policy == "allowlist_handoff"
    assert decision.should_scrape is False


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


def test_paywall_allowlist_env_var_overrides_default(monkeypatch):
    monkeypatch.setenv("PAYWALL_ALLOWLIST_DOMAINS", "nytimes.com, https://www.ft.com/ ")
    assert get_paywall_allowlist_domains() == frozenset({"nytimes.com", "ft.com"})
    assert evaluate_extraction_policy("https://www.ft.com/content/123").decision == "allowlisted_paywall"
    assert evaluate_extraction_policy("https://www.wsj.com/articles/123").decision == "paywall_handoff"

    # Explicit empty string disables all allowlisted paywalled publishers
    monkeypatch.setenv("PAYWALL_ALLOWLIST_DOMAINS", "")
    assert get_paywall_allowlist_domains() == frozenset()
    assert evaluate_extraction_policy("https://www.nytimes.com/2026/story.html").decision == "paywall_handoff"


def test_explicit_admin_blocklist_env_override_takes_precedence(monkeypatch):
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "nytimes.com, example-blocked.org")

    assert is_blocklisted_extraction_domain("https://www.nytimes.com/2026/story.html") is True
    assert is_blocklisted_extraction_domain("https://sub.example-blocked.org/post") is True
    assert is_blocklisted_extraction_domain("https://notexample-blocked.org/post") is False

    # Admin blocklist overrides even PAYWALL_ALLOWLIST_DOMAINS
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
        ("https://wsj.com/articles/market-update?utm_medium=social", "wsj.com"),
        ("https://www.wsj.com/tech/ai-chips-123", "www.wsj.com"),
        ("https://www.washingtonpost.com/world/2026/story/", "www.washingtonpost.com"),
        ("https://www.ft.com/content/abcdef", "www.ft.com"),
        ("https://www.economist.com/leaders/2026/01/01/test", "www.economist.com"),
    ],
)
def test_extraction_service_short_circuits_non_allowlisted_paywalled_urls_with_zero_fetches(
    monkeypatch,
    url,
    expected_domain,
):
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
    assert result.fallback_reason == "paywall_allowlist_handoff"
    assert result.provider_used == "paywall_allowlist_policy"
    assert result.paywall_policy == "allowlist_handoff"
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
    assert nyt_result.is_paywall_allowlisted is True
    assert nyt_result.paywall_policy == "allowlisted"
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
    assert result.access_state == "paywall_preview"
    assert result.fallback_reason == "domain_blocklisted"
    assert result.provider_used == "domain_blocklist"
    assert result.paywall_policy == "domain_blocklisted"
    assert result.is_paywall_allowlisted is False
    assert result.source_domain == "www.ft.com"
