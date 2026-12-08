"""Unit tests for the configurable Domain Blocklist (ADR 0004 / Issue #11 Phase A)."""

from __future__ import annotations

import pytest

from apps.extraction.security import (
    DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS,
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
        raise AssertionError(f"HTTP fetch must NOT be triggered for blocklisted URL: {url}")


class _FailIfCalledFirecrawl:
    """Stub paid provider that raises if any escalation request is attempted."""

    provider_name = "firecrawl"
    is_configured = True

    def __init__(self) -> None:
        self.calls: list[str] = []

    def fetch(self, url: str, *, timeout_seconds: float = 25.0) -> FetchedDocument:
        self.calls.append(url)
        raise AssertionError(f"Firecrawl must NOT be triggered for blocklisted URL: {url}")


def test_default_blocklist_contains_wsj_and_washingtonpost():
    assert DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS == frozenset({"washingtonpost.com", "wsj.com"})


@pytest.mark.parametrize(
    "target",
    [
        "wsj.com",
        "www.wsj.com",
        "blogs.wsj.com",
        "https://wsj.com/articles/example",
        "https://www.wsj.com/economy/global/test-123?utm_source=x",
        "https://blogs.wsj.com/briefly/2026/01/01/story",
        "washingtonpost.com",
        "www.washingtonpost.com",
        "https://washingtonpost.com/world/2026/story",
        "https://www.washingtonpost.com/technology/2026/05/01/ai-policy/",
        "HTTPS://WWW.WSJ.COM/markets/story",
    ],
)
def test_blocklisted_domains_match_apex_and_subdomains(monkeypatch, target):
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    assert is_blocklisted_extraction_domain(target) is True


@pytest.mark.parametrize(
    "target",
    [
        "notwsj.com",
        "https://notwsj.com/articles/example",
        "wsj.com.example.org",
        "notwashingtonpost.com",
        "aeon.co",
        "https://aeon.co/essays/the-meaning-of-attention",
        "oliverburkeman.com",
        "https://www.oliverburkeman.com/four-thousand-weeks",
        "",
        "   ",
    ],
)
def test_non_blocklisted_domains_are_not_matched(monkeypatch, target):
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    assert is_blocklisted_extraction_domain(target) is False


def test_extra_domains_param_extends_blocklist(monkeypatch):
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    assert is_blocklisted_extraction_domain("https://www.ft.com/content/123") is False
    assert is_blocklisted_extraction_domain("https://www.ft.com/content/123", extra_domains={"ft.com"}) is True
    assert is_blocklisted_extraction_domain("https://notft.com/content/123", extra_domains={"ft.com"}) is False


def test_env_var_extraction_blocklist_extra_dynamically_extends_blocklist(monkeypatch):
    monkeypatch.setenv("EXTRACTION_BLOCKLIST_EXTRA", "ft.com, https://www.economist.com/ ,  ")
    assert is_blocklisted_extraction_domain("ft.com") is True
    assert is_blocklisted_extraction_domain("https://markets.ft.com/data/equities") is True
    assert is_blocklisted_extraction_domain("https://www.economist.com/leaders/2026/01/01/test") is True
    assert is_blocklisted_extraction_domain("https://notft.com/article") is False
    assert is_blocklisted_extraction_domain("https://aeon.co/essays/test") is False


@pytest.mark.parametrize(
    "url,expected_domain",
    [
        ("https://wsj.com/articles/market-update?utm_medium=social", "wsj.com"),
        ("https://www.wsj.com/tech/ai-chips-123", "www.wsj.com"),
        ("https://blogs.wsj.com/digits/post", "blogs.wsj.com"),
        ("https://washingtonpost.com/politics/2026/report", "washingtonpost.com"),
        ("https://www.washingtonpost.com/world/2026/story/", "www.washingtonpost.com"),
    ],
)
def test_extraction_service_short_circuits_blocklisted_urls_with_zero_http_fetches(
    monkeypatch,
    url,
    expected_domain,
):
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
    assert result.fallback_reason == "domain_blocklisted"
    assert result.provider_used == "domain_blocklist"
    assert result.source_domain == expected_domain
    assert result.blocks == []
    assert result.word_count == 0
    assert result.cost_units == 0.0


def test_extraction_service_respects_env_var_extra_blocklist_without_http_fetch(monkeypatch):
    monkeypatch.setenv("EXTRACTION_BLOCKLIST_EXTRA", "ft.com")
    primary = _FailIfCalledFetcher()
    service = ContentExtractionService(primary_fetcher=primary)

    result = service.extract("https://www.ft.com/content/abcdef")

    assert primary.calls == []
    assert result.access_state == "paywall_preview"
    assert result.fallback_reason == "domain_blocklisted"
    assert result.source_domain == "www.ft.com"
