from datetime import timedelta

import pytest
from django.utils import timezone

import apps.discovery.service as service_module
from apps.discovery.models import CatalogItem, UserPreference
from apps.discovery.service import (
    BM25RecallHit,
    _bm25_candidate_recall,
    _build_tinql_query,
    _ordered_lexical_query_terms,
    build_discover_feed,
)
from apps.library.models import CanonicalArticle, UserProfile


def _make_item(
    *,
    slug: str,
    title: str,
    domain: str,
    topics: list[str],
    published_at,
    summary: str = "A substantive long-form analysis.",
    quality_score: float = 0.8,
) -> CatalogItem:
    url = f"https://{domain}/{slug}"
    url_hash = f"h_{slug}_{domain}"[:64]
    article = CanonicalArticle.objects.create(
        url_hash=url_hash,
        canonical_url=url,
        source_domain=domain,
        title=title,
        authors=["Test Author"],
        published_at=published_at,
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        word_count=1600,
    )
    return CatalogItem.objects.create(
        article=article,
        url_hash=url_hash,
        canonical_url=url,
        title=title,
        summary=summary,
        authors=[{"name": "Test Author", "slug": "test-author"}],
        source_name=domain,
        source_domain=domain,
        detected_language="en",
        topics=topics,
        reading_time_minutes=8,
        published_at=published_at,
        quality_score=quality_score,
    )


def test_tinql_query_terms_are_bounded_deduped_and_operator_safe() -> None:
    terms = _ordered_lexical_query_terms(
        [
            "artificial-intelligence AND OR NOT",
            "software engineering",
            "software engineering",
            "ai",
        ],
        max_terms=6,
    )

    assert terms == ["artificial", "intelligence", "software", "engineering", "ai"]
    assert all(term.islower() for term in terms)
    assert all(" " not in term and '"' not in term for term in terms)
    assert _build_tinql_query(terms[:3]) == "AT LEAST 2 OF [artificial^1.0 intelligence^1.0 software^1.0]"
    assert _build_tinql_query(terms[:2]) == "artificial^1.0 OR intelligence^1.0"


def test_tin_index_readiness_requires_valid_and_ready_rows() -> None:
    rows = [
        ("discovery_catalog_title_tin", True, True),
        ("discovery_catalog_summary_tin", True, True),
    ]
    assert service_module._tin_index_rows_ready(rows)
    assert not service_module._tin_index_rows_ready(rows[:-1])
    assert not service_module._tin_index_rows_ready(
        [rows[0], ("discovery_catalog_summary_tin", False, True)]
    )


@pytest.mark.django_db
def test_bm25_recall_degrades_cleanly_without_tin_index() -> None:
    hits = _bm25_candidate_recall(
        base_qs=service_module._active_discover_base_qs(),
        query_texts=["durable systems"],
        exclude_ids=set(),
        suppression=service_module._SuppressionFilter(set(), set(), set(), set()),
        limit=20,
    )

    assert hits == []


@pytest.mark.django_db
def test_bm25_channel_recalls_evergreen_catalog_item_beyond_recent_sql_window(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="bm25_user", email="bm25@example.com")
    UserPreference.objects.create(
        user=user,
        personalization_enabled=True,
        preferred_topics=["durable-systems"],
    )
    evergreen = _make_item(
        slug="evergreen-systems-classic",
        title="Durable Systems Classic",
        domain="classic.example.org",
        topics=["history"],
        published_at=now - timedelta(days=1500),
        summary="A durable systems evergreen essay with lasting relevance.",
    )
    for idx in range(160):
        _make_item(
            slug=f"recent-{idx}",
            title=f"Recent Product News {idx}",
            domain=f"recent{idx % 8}.example.org",
            topics=["product-news"],
            published_at=now - timedelta(hours=idx),
            quality_score=0.7,
        )

    real_recall = service_module._bm25_candidate_recall

    def fake_bm25_recall(**kwargs):
        if "durable-systems" not in kwargs["query_texts"]:
            return []
        return [BM25RecallHit(item=evergreen, relative_score=0.91, evidence="bm25_title_summary")]

    monkeypatch.setattr(service_module, "_bm25_candidate_recall", fake_bm25_recall)
    try:
        feed = build_discover_feed(user=user, limit_per_section=10, now=now)
    finally:
        monkeypatch.setattr(service_module, "_bm25_candidate_recall", real_recall)

    sections = {section["section_key"]: section for section in feed["sections"]}
    cards = sections["for_you"]["cards"]
    evergreen_cards = [card for card in cards if card["catalog_item_id"] == evergreen.id]
    assert evergreen_cards, (
        "BM25-only evergreen candidate must enter For You beyond the recent SQL window"
    )
    assert evergreen_cards[0]["reason"]["reason_type"] == "lexical_interest_match"


@pytest.mark.django_db
def test_explicit_query_topics_seed_cold_start_for_you_without_persisted_preferences(monkeypatch) -> None:
    now = timezone.now()
    evergreen = _make_item(
        slug="anonymous-evergreen-systems",
        title="Durable Systems Classic",
        domain="anonclassic.example.org",
        topics=["history"],
        published_at=now - timedelta(days=1500),
        summary="A durable systems evergreen essay with lasting relevance.",
    )

    def fake_bm25_recall(**kwargs):
        if "durable-systems" not in kwargs["query_texts"]:
            return []
        return [BM25RecallHit(item=evergreen, relative_score=0.91, evidence="bm25_title_summary")]

    monkeypatch.setattr(service_module, "_bm25_candidate_recall", fake_bm25_recall)
    feed = build_discover_feed(
        user=None,
        limit_per_section=10,
        now=now,
        query_topics=["durable-systems"],
    )

    assert feed["personalization_state"] == "personalized"
    sections = {section["section_key"]: section for section in feed["sections"]}
    cards = sections["for_you"]["cards"]
    assert any(card["catalog_item_id"] == evergreen.id for card in cards)


@pytest.mark.django_db
def test_bm25_channel_recalls_historical_related_item_for_because_you_read(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="bm25_related_user", email="bm25r@example.com")
    pref = UserPreference.objects.create(
        user=user, personalization_enabled=True, preferred_topics=[]
    )
    assert pref.personalization_enabled
    anchor = _make_item(
        slug="anchor-chip-act",
        title="CHIP Act Supply Chain Deep Dive",
        domain="anchor.example.org",
        topics=["policy"],
        published_at=now - timedelta(hours=2),
    )
    historical = _make_item(
        slug="historic-semiconductor-capex",
        title="Semiconductor Capital Cycles Revisited",
        domain="classic2.example.org",
        topics=["history"],
        published_at=now - timedelta(days=1200),
        summary="A historical semiconductor supply-chain essay.",
    )
    for idx in range(160):
        _make_item(
            slug=f"unrelated-recent-{idx}",
            title=f"Unrelated Product News {idx}",
            domain=f"noise{idx % 8}.example.org",
            topics=["product-news"],
            published_at=now - timedelta(hours=idx + 3),
            quality_score=0.7,
        )
    service_module.record_engagement_event(
        user=user,
        catalog_item_id=anchor.id,
        event_type=service_module.UserSignal.EventType.VALID_READ,
        dwell_seconds=90,
    )

    def fake_bm25_recall(**kwargs):
        assert historical.id not in kwargs["exclude_ids"]
        if anchor.title not in kwargs["query_texts"]:
            return []
        return [BM25RecallHit(item=historical, relative_score=0.86, evidence="bm25_title_summary")]

    monkeypatch.setattr(service_module, "_bm25_candidate_recall", fake_bm25_recall)
    feed = build_discover_feed(user=user, limit_per_section=10, now=now)

    sections = {section["section_key"]: section for section in feed["sections"]}
    cards = sections["because_you_read"]["cards"]
    related_cards = [card for card in cards if card["catalog_item_id"] == historical.id]
    assert related_cards, (
        "BM25-only historical candidate must enter Because You Read beyond the recent SQL window"
    )
    assert related_cards[0]["reason"]["anchor_article_id"] == anchor.article_id
