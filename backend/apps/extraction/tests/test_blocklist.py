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
    assert KNOWN_PAYWALLED_DOMAINS == frozenset()
    assert DEFAULT_PAYWALL_ALLOWLIST_DOMAINS == frozenset()
    assert DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS == frozenset()


@pytest.mark.parametrize(
    "target",
    [
        "nytimes.com",
        "www.nytimes.com",
        "https://www.nytimes.com/2026/05/01/technology/ai-reading.html",
        "https://cooking.nytimes.com/recipes/12345",
        "HTTPS://NYTIMES.COM/section/world",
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
def test_retired_shadow_domains_evaluate_open_for_per_article_verification(monkeypatch, target):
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
    assert is_known_paywalled_domain(target) is False
    assert is_paywall_allowlisted_domain(target) is False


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


def test_paywall_allowlist_env_var_parses_compatibly(monkeypatch):
    monkeypatch.setenv("PAYWALL_ALLOWLIST_DOMAINS", "nytimes.com, https://www.ft.com/ ")
    assert get_paywall_allowlist_domains() == frozenset({"nytimes.com", "ft.com"})
    assert evaluate_extraction_policy("https://www.ft.com/content/123").decision == "open"
    assert evaluate_extraction_policy("https://www.wsj.com/articles/123").decision == "open"

    monkeypatch.setenv("PAYWALL_ALLOWLIST_DOMAINS", "")
    assert get_paywall_allowlist_domains() == frozenset()
    assert evaluate_extraction_policy("https://www.nytimes.com/2026/story.html").decision == "open"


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


class _FixedResponseFetcher:
    """Stub fetcher returning a fixed HTTP status and HTML body."""

    provider_name = "defuddle"

    def __init__(self, *, status_code: int = 200, html: str = "") -> None:
        self.status_code = status_code
        self.html = html
        self.calls: list[str] = []

    def fetch(self, url: str, *, timeout_seconds: float = 15.0) -> FetchedDocument:
        from urllib.parse import urlsplit

        self.calls.append(url)
        return FetchedDocument(
            url=url,
            canonical_url=url,
            source_domain=(urlsplit(url).hostname or "").lower(),
            status_code=self.status_code,
            content_type="text/html; charset=utf-8",
            html=self.html,
            provider_used=self.provider_name,
        )


@pytest.mark.parametrize("status_code,expected_reason", [(401, "paywall_401_403"), (402, "paywall_402"), (403, "paywall_401_403")])
def test_extraction_service_enforces_factual_http_401_402_403_without_firecrawl_escalation(
    monkeypatch,
    status_code,
    expected_reason,
):
    monkeypatch.delenv("PAYWALL_ALLOWLIST_DOMAINS", raising=False)
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    primary = _FixedResponseFetcher(status_code=status_code, html="<html><body>Payment or sign-in required</body></html>")
    firecrawl = _FailIfCalledFirecrawl()
    service = ContentExtractionService(
        primary_fetcher=primary,
        firecrawl_provider=firecrawl,
        allow_paid_fallback=True,
    )

    result = service.extract("https://www.economist.com/leaders/2026/01/01/test")

    assert len(primary.calls) == 1
    assert firecrawl.calls == []
    assert result.access_state == "paywall_preview"
    assert result.fallback_reason == expected_reason
    assert result.paywall_policy == "open_web"
    assert result.is_paywall_allowlisted is False
    assert result.blocks == []


def test_extraction_service_enforces_unconditional_jsonld_paid_flag_and_ignores_haspart_emailwall(monkeypatch):
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    long_paragraphs = "".join(
        f"<p>Paragraph {i} presents substantial reporting on energy grids, semiconductor policy, and industrial supply chains across Europe and North America.</p>"
        for i in range(15)
    )
    paid_html = (
        '<!doctype html><html lang="en"><head><title>Subscriber Essay</title>'
        '<script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"@type":"WebPage","isAccessibleForFree":true},{"@type":"NewsArticle","isAccessibleForFree":false}]}</script>'
        f"</head><body><article><h1>Subscriber Essay</h1>{long_paragraphs}</article></body></html>"
    )
    firecrawl = _FailIfCalledFirecrawl()
    service = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=paid_html),
        firecrawl_provider=firecrawl,
        allow_paid_fallback=True,
    )

    # Unauthorized capture with article-level isAccessibleForFree=false MUST fail closed even with >300 words
    unauth = service.extract("https://www.economist.com/leaders/2026/01/01/long-paid")
    assert unauth.access_state == "paywall_preview"
    assert unauth.fallback_reason == "paywall_jsonld_declared"
    assert firecrawl.calls == []

    # Lawful user-authorized capture (Zone C) still succeeds
    auth = service.extract("https://www.economist.com/leaders/2026/01/01/long-paid", authorized_html=paid_html)
    assert auth.access_state == "authorized_full"
    assert auth.fallback_reason is None

    # Free article whose JSON-LD only marks nested hasPart / WebPageElement (.emailwall) false stays public_full
    haspart_html = (
        '<!doctype html><html lang="en"><head><title>Free Investigation</title>'
        '<script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"@type":"NewsArticle","headline":"Free Investigation","hasPart":[{"@type":"WebPageElement","isAccessibleForFree":false,"cssSelector":".emailwall"}]},{"@type":"WebPageElement","isAccessibleForFree":false,"cssSelector":".newsletter-popup"}]}</script>'
        f"</head><body><article><h1>Free Investigation</h1>{long_paragraphs}</article></body></html>"
    )
    free_service = ContentExtractionService(primary_fetcher=_FixedResponseFetcher(status_code=200, html=haspart_html))
    free_res = free_service.extract("https://theintercept.com/2026/12/23/free-investigation/")
    assert free_res.access_state == "public_full"
    assert free_res.word_count > 150

    # Finding 2 (#41): WebPage, CreativeWork, @graph WebPage+NewsArticle, and WebPage->mainEntity paid flags fail closed
    for label, jsonld_payload in (
        ("WebPage", '{"@context":"https://schema.org","@type":"WebPage","isAccessibleForFree":false}'),
        ("CreativeWork", '{"@context":"https://schema.org","@type":"CreativeWork","isAccessibleForFree":false}'),
        (
            "@graph WebPage+NewsArticle",
            '{"@context":"https://schema.org","@graph":[{"@type":"WebPage","isAccessibleForFree":false},{"@type":"NewsArticle","headline":"Subscriber Story"}]}',
        ),
        (
            "WebPage->mainEntity",
            '{"@context":"https://schema.org","@type":"WebPage","mainEntity":{"@type":"NewsArticle","isAccessibleForFree":false}}',
        ),
    ):
        variant_html = (
            '<!doctype html><html lang="en"><head><title>Subscriber Story</title>'
            f'<script type="application/ld+json">{jsonld_payload}</script>'
            f"</head><body><article><h1>Subscriber Story</h1>{long_paragraphs}</article></body></html>"
        )
        variant_fc = _FailIfCalledFirecrawl()
        variant_service = ContentExtractionService(
            primary_fetcher=_FixedResponseFetcher(status_code=200, html=variant_html),
            firecrawl_provider=variant_fc,
            allow_paid_fallback=True,
        )
        variant_res = variant_service.extract("https://www.theatlantic.com/ideas/archive/2026/12/paid-feature/123456/")
        assert variant_res.access_state == "paywall_preview", label
        assert variant_res.fallback_reason == "paywall_jsonld_declared", label
        assert variant_fc.calls == [], label


def test_extraction_service_rejects_long_metered_paywall_previews_with_and_without_banner(monkeypatch):
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    long_paragraphs = "".join(
        f"<p>Paragraph {i} analyzes macroeconomic policy, sovereign debt markets, central bank liquidity, and global manufacturing investment across North America and Europe.</p>"
        for i in range(16)
    )
    phrases = (
        "Subscribe to The New York Times to continue reading.",
        "Subscribe to The Globe and Mail to continue reading.",
        "Subscribe to South China Morning Post to continue reading.",
        "Subscribe to The Atlantic to read the full article.",
        "Unlock this full article.",
        "Subscribers only.",
        "Sign in to continue.",
        "Log in to read.",
        "Register to read.",
    )
    for container_class in ("paywall-banner", "meter-gate-xyz"):
        for phrase in phrases:
            html = (
                '<!doctype html><html lang="en"><head><title>Metered Preview</title></head>'
                f'<body><article><h1>Metered Preview</h1>{long_paragraphs}</article>'
                f'<div class="{container_class}"><p>{phrase}</p></div></body></html>'
            )
            fc = _FailIfCalledFirecrawl()
            svc = ContentExtractionService(
                primary_fetcher=_FixedResponseFetcher(status_code=200, html=html),
                firecrawl_provider=fc,
                allow_paid_fallback=True,
            )
            res = svc.extract("https://www.nytimes.com/2026/12/23/business/metered-preview.html")
            assert res.access_state == "paywall_preview", f"{container_class}: {phrase}"
            assert res.fallback_reason == "paywall_teaser_detected", f"{container_class}: {phrase}"
            assert fc.calls == [], f"{container_class}: {phrase}"

            # Zone C authorized capture preserves authorized_full even if paywall DOM text lingers
            auth_res = svc.extract(
                "https://www.nytimes.com/2026/12/23/business/metered-preview.html",
                authorized_html=html,
            )
            assert auth_res.access_state == "authorized_full", f"authorized {container_class}: {phrase}"

    # Benign newsletter footer and hidden script JSON stay public_full
    free_html = (
        '<!doctype html><html lang="en"><head><title>Free Essay</title></head>'
        f'<body><script id="__NEXT_DATA__" type="application/json">{{"auth":"Subscribe to The New York Times to continue reading."}}</script>'
        f"<article><h1>Free Essay</h1>{long_paragraphs}</article>"
        "<footer><p>Subscribe to our free weekly newsletter for curated reading recommendations.</p></footer>"
        "</body></html>"
    )
    free_res = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=free_html)
    ).extract("https://www.nytimes.com/2026/12/23/business/free-essay.html")
    assert free_res.access_state == "public_full"
    assert free_res.fallback_reason is None

    # Finding 2 & parity (#55): Microdata itemprop="isAccessibleForFree" content="false", paid meta tags,
    # and visible .paywall-banner without "reading" fail closed on >220w; hidden template/noscript stays public_full.
    microdata_html = (
        '<!doctype html><html lang="en"><head><title>Microdata Paid</title>'
        '<meta itemprop="isAccessibleForFree" content="false">'
        f"</head><body><article><h1>Microdata Paid</h1>{long_paragraphs}</article></body></html>"
    )
    md_fc = _FailIfCalledFirecrawl()
    md_svc = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=microdata_html),
        firecrawl_provider=md_fc,
        allow_paid_fallback=True,
    )
    md_res = md_svc.extract("https://www.nytimes.com/2026/12/23/business/microdata-paid.html")
    assert md_res.access_state == "paywall_preview"
    assert md_res.fallback_reason == "paywall_jsonld_declared"
    assert md_fc.calls == []
    assert md_svc.extract("https://www.nytimes.com/2026/12/23/business/microdata-paid.html", authorized_html=microdata_html).access_state == "authorized_full"

    for label, meta_tag in (
        ("article:access=subscriber", '<meta name="article:access" content="subscriber">'),
        ("article:access=paid", '<meta name="article:access" content="paid">'),
        ("article:content_tier=locked", '<meta property="article:content_tier" content="locked">'),
    ):
        meta_html = (
            f'<!doctype html><html lang="en"><head><title>Meta Paid</title>{meta_tag}</head>'
            f"<body><article><h1>Meta Paid</h1>{long_paragraphs}</article></body></html>"
        )
        meta_svc = ContentExtractionService(primary_fetcher=_FixedResponseFetcher(status_code=200, html=meta_html))
        meta_res = meta_svc.extract("https://www.nytimes.com/2026/12/23/business/meta-paid.html")
        assert meta_res.access_state == "paywall_preview", label
        assert meta_res.fallback_reason == "publisher_paid_metadata", label
        assert meta_svc.extract("https://www.nytimes.com/2026/12/23/business/meta-paid.html", authorized_html=meta_html).access_state == "authorized_full", label

    banner_only_html = (
        '<!doctype html><html lang="en"><head><title>Banner Only</title></head>'
        f"<body><article><h1>Banner Only</h1>{long_paragraphs}</article>"
        '<div class="paywall-banner"><p>Subscribe to continue.</p></div></body></html>'
    )
    banner_res = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=banner_only_html)
    ).extract("https://www.nytimes.com/2026/12/23/business/banner-only.html")
    assert banner_res.access_state == "paywall_preview"
    assert banner_res.fallback_reason == "paywall_teaser_detected"

    hidden_template_html = (
        '<!doctype html><html lang="en"><head><title>Hidden Template</title></head>'
        f"<body><article><h1>Hidden Template</h1>{long_paragraphs}</article>"
        '<template><div class="paywall-banner"><p>Subscribe to continue reading.</p></div></template>'
        '<div hidden><p>Already a subscriber</p></div></body></html>'
    )
    hidden_res = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=hidden_template_html)
    ).extract("https://www.nytimes.com/2026/12/23/business/hidden-template.html")
    assert hidden_res.access_state == "public_full"

    # Finding 2 (#59): Inert <template>/<noscript> microdata & paid meta tags and self-element
    # .emailwall / itemprop="hasPart" microdata widgets must NOT false-positive as paywall_preview.
    inert_meta_html = (
        '<!doctype html><html lang="en"><head><title>Inert Template Microdata</title></head>'
        f"<body><article><h1>Inert Template Microdata</h1>{long_paragraphs}</article>"
        '<template><meta itemprop="isAccessibleForFree" content="false">'
        '<meta name="article:access" content="paid"></template>'
        '<noscript><meta itemprop="isAccessibleForFree" content="false">'
        '<meta property="article:content_tier" content="locked"></noscript>'
        "</body></html>"
    )
    inert_res = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=inert_meta_html)
    ).extract("https://www.nytimes.com/2026/12/23/business/inert-template-meta.html")
    assert inert_res.access_state == "public_full"

    self_emailwall_html = (
        '<!doctype html><html lang="en"><head><title>Emailwall Self Element</title></head>'
        f"<body><article><h1>Emailwall Self Element</h1>{long_paragraphs}</article>"
        '<div class="emailwall" itemprop="isAccessibleForFree" content="false"><p>Free newsletter signup</p></div>'
        '<div itemprop="hasPart"><meta itemprop="isAccessibleForFree" content="false"></div>'
        "</body></html>"
    )
    emailwall_res = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=self_emailwall_html)
    ).extract("https://www.nytimes.com/2026/12/23/business/self-emailwall.html")
    assert emailwall_res.access_state == "public_full"

    # Inert <template> inside <article> must never leak paywall banner prose into extracted blocks
    article_template_html = (
        '<!doctype html><html lang="en"><head><title>Article Template</title></head>'
        f"<body><article><h1>Article Template</h1>{long_paragraphs}"
        '<template><div class="paywall-banner"><p>Subscribe to continue reading.</p></div></template>'
        "</article></body></html>"
    )
    article_template_res = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=article_template_html)
    ).extract("https://www.nytimes.com/2026/12/23/business/article-template.html")
    assert article_template_res.access_state == "public_full"


def test_extraction_service_halts_escalation_on_factual_paywall_and_scans_fallback_markdown(monkeypatch):
    monkeypatch.delenv("EXTRACTION_DOMAIN_BLOCKLIST", raising=False)
    monkeypatch.delenv("EXTRACTION_BLOCKLIST_EXTRA", raising=False)
    url = "https://www.economist.com/finance-and-economics/2026/12/23/markets-paywall"
    js_shell_25w = (
        '<!doctype html><html lang="en"><head><title>Markets Paywall</title></head>'
        "<body><article><h1>Markets Paywall</h1>"
        "<p>Please enable JavaScript in your browser to view this interactive financial briefing and read the full global markets report from our London bureau today.</p>"
        "</article></body></html>"
    )
    clean_cloud_markdown = "\n\n".join(
        f"Paragraph {i} analyzes global trade balances, sovereign yields, industrial output, and monetary policy decisions across Europe, Asia, and North America."
        for i in range(16)
    )

    class _CountingProvider:
        def __init__(self, provider_name: str, doc: FetchedDocument) -> None:
            self.provider_name = provider_name
            self.is_configured = True
            self._doc = doc
            self.calls: list[str] = []

        def fetch(self, target_url: str, *, timeout_seconds: float = 20.0) -> FetchedDocument:
            self.calls.append(target_url)
            return self._doc

    # (a) Stage 1 25w JS shell -> Stage 2a firecrawl_local returns JSON-LD isAccessibleForFree:false HTML
    # (tested for BOTH 60w and 15w, i.e. > and <= Stage 1 word count) -> Stage 3 paid firecrawl MUST NOT run.
    for label, teaser_words in (("60w_gt_stage1", 60), ("15w_lte_stage1", 15)):
        teaser_body = " ".join(f"word{i}" for i in range(teaser_words))
        paid_local_html = (
            '<!doctype html><html lang="en"><head><title>Markets Paywall</title>'
            '<script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>'
            f"</head><body><article><h1>Markets Paywall</h1><p>{teaser_body}</p></article></body></html>"
        )
        local_provider = _CountingProvider(
            "firecrawl_local",
            FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="www.economist.com",
                status_code=200,
                html=paid_local_html,
                provider_used="firecrawl_local",
            ),
        )
        cloud_provider = _CountingProvider(
            "firecrawl",
            FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="www.economist.com",
                status_code=200,
                html="",
                markdown=clean_cloud_markdown,
                provider_used="firecrawl",
            ),
        )
        svc = ContentExtractionService(
            primary_fetcher=_FixedResponseFetcher(status_code=200, html=js_shell_25w),
            firecrawl_local_provider=local_provider,
            firecrawl_provider=cloud_provider,
            allow_paid_fallback=True,
        )
        res = svc.extract(url)
        assert res.access_state == "paywall_preview", label
        assert res.provider_used == "firecrawl_local", label
        assert len(local_provider.calls) == 1, label
        assert cloud_provider.calls == [], f"{label}: Stage 3 cloud firecrawl must not run after factual paywall"

    # (b) Stage 1 HTTP 503 fetch_failed -> Stage 2a origin HTTP 401/402/403 locks paywall_preview & halts Stage 3
    for status_code, expected_reason in ((401, "paywall_401_403"), (402, "paywall_402"), (403, "paywall_401_403")):
        local_denied = _CountingProvider(
            "firecrawl_local",
            FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="www.economist.com",
                status_code=status_code,
                html="",
                provider_used="firecrawl_local",
            ),
        )
        cloud_provider = _CountingProvider(
            "firecrawl",
            FetchedDocument(
                url=url,
                canonical_url=url,
                source_domain="www.economist.com",
                status_code=200,
                html="",
                markdown=clean_cloud_markdown,
                provider_used="firecrawl",
            ),
        )
        svc = ContentExtractionService(
            primary_fetcher=_FixedResponseFetcher(status_code=503, html="Service Unavailable"),
            firecrawl_local_provider=local_denied,
            firecrawl_provider=cloud_provider,
            allow_paid_fallback=True,
        )
        res = svc.extract(url)
        assert res.access_state == "paywall_preview", status_code
        assert res.fallback_reason == expected_reason, status_code
        assert cloud_provider.calls == [], status_code

    # (c) Finding 2 (#63): Thin HTML with <title> + 248w fallback markdown containing paywall CTA fails closed
    paywall_markdown = (
        f"{clean_cloud_markdown}\n\nSubscribe to continue reading this article."
    )
    local_md_paywall = _CountingProvider(
        "firecrawl_local",
        FetchedDocument(
            url=url,
            canonical_url=url,
            source_domain="www.economist.com",
            status_code=200,
            html="<html><head><title>Paid Story</title></head><body><div></div></body></html>",
            markdown=paywall_markdown,
            provider_used="firecrawl_local",
        ),
    )
    cloud_never = _CountingProvider(
        "firecrawl",
        FetchedDocument(
            url=url,
            canonical_url=url,
            source_domain="www.economist.com",
            status_code=200,
            html="",
            markdown=clean_cloud_markdown,
            provider_used="firecrawl",
        ),
    )
    md_svc = ContentExtractionService(
        primary_fetcher=_FixedResponseFetcher(status_code=200, html=js_shell_25w),
        firecrawl_local_provider=local_md_paywall,
        firecrawl_provider=cloud_never,
        allow_paid_fallback=True,
    )
    md_res = md_svc.extract(url)
    assert md_res.access_state == "paywall_preview"
    assert md_res.fallback_reason == "paywall_teaser_detected"
    assert md_res.provider_used == "firecrawl_local"
    assert cloud_never.calls == []


def test_extraction_service_allows_major_media_and_open_sites(monkeypatch):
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

    bloomberg_result = service.extract("https://www.bloomberg.com/news/articles/2026-05-01/public-report")
    assert bloomberg_result.is_paywall_allowlisted is False
    assert bloomberg_result.paywall_policy == "open_web"
    assert bloomberg_result.access_state == "public_full"
    assert bloomberg_result.word_count > 20

    open_result = service.extract("https://aeon.co/essays/the-meaning-of-attention")
    assert open_result.is_paywall_allowlisted is False
    assert open_result.paywall_policy == "open_web"
    assert open_result.access_state == "public_full"
    assert open_result.word_count > 20

    burkeman_result = service.extract("https://www.oliverburkeman.com/four-thousand-weeks")
    assert burkeman_result.is_paywall_allowlisted is False
    assert burkeman_result.paywall_policy == "open_web"
    assert burkeman_result.access_state == "public_full"
    assert len(fetcher.calls) == 4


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
