from datetime import timedelta

import pytest
from django.utils import timezone
from ninja import NinjaAPI
from ninja.testing import TestClient

import apps.discovery.service as service_module
from apps.accounts.auth import ClerkBearerAuth
from apps.discovery.api import router as discovery_router
from apps.discovery.models import CatalogItem, UserDiscoveryFeedback, UserPreference, UserSignal
from apps.discovery.service import (
    BM25RecallHit,
    _bm25_candidate_recall,
    _build_tinql_query,
    _ordered_lexical_query_terms,
    build_discover_feed,
    get_dismissed_article_urls,
    get_related_catalog_items,
    record_discover_url_signal,
)
from apps.extraction.security import canonicalize_url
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


def _align_item_url_hash(item: CatalogItem) -> CatalogItem:
    canonical_url, url_hash = canonicalize_url(item.canonical_url)
    item.article.canonical_url = canonical_url
    item.article.url_hash = url_hash
    item.article.save(update_fields=["canonical_url", "url_hash"])
    item.canonical_url = canonical_url
    item.url_hash = url_hash
    item.save(update_fields=["canonical_url", "url_hash"])
    return item


@pytest.mark.django_db
def test_edge_url_open_is_acknowledged_but_not_a_read_for_metadata_only_catalog_item() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="signal_user", email="signal@example.com")
    item = _align_item_url_hash(
        _make_item(
            slug="metadata-only-classic",
            title="Metadata Only Classic",
            domain="signals.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=400),
        )
    )
    item.article.access_state = CanonicalArticle.AccessState.METADATA_ONLY
    item.article.save(update_fields=["access_state"])

    accepted = record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="open",
        now=now,
    )

    assert accepted is True
    assert not UserSignal.objects.filter(user=user, catalog_item=item).exists()


@pytest.mark.django_db
def test_edge_url_negative_signal_suppresses_resolved_catalog_item() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="signal_user_negative", email="negative@example.com")
    item = _align_item_url_hash(
        _make_item(
            slug="negative-classic",
            title="Negative Classic",
            domain="negative.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=400),
        )
    )

    accepted = record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="dismiss",
        now=now,
    )

    assert accepted is True
    feedback = UserDiscoveryFeedback.objects.get(user=user)
    assert feedback.target_type == UserDiscoveryFeedback.TargetType.ARTICLE
    assert feedback.target_value == str(item.id)


@pytest.mark.django_db
def test_dismissed_article_urls_resolve_catalog_and_article_uuid_targets() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="dismissed_urls_user", email="dismissed-urls@example.com")
    item = _make_item(
        slug="hidden-classic",
        title="Hidden Classic",
        domain="hidden.example.org",
        topics=["ai"],
        published_at=now - timedelta(days=400),
    )
    UserDiscoveryFeedback.objects.create(
        user=user,
        target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
        target_value=str(item.id),
        feedback_kind="not_interested",
    )

    assert get_dismissed_article_urls(user) == [item.canonical_url]


@pytest.mark.django_db
def test_edge_url_undo_signal_restores_suppressed_catalog_item() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="signal_user_undo", email="undo@example.com")
    item = _align_item_url_hash(
        _make_item(
            slug="undo-classic",
            title="Undo Classic",
            domain="undo.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=400),
        )
    )

    assert record_discover_url_signal(user=user, item_url=item.canonical_url, signal="dismiss", now=now)
    assert UserDiscoveryFeedback.objects.filter(user=user, feedback_kind="not_interested").exists()
    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="undo_not_interested",
        now=now + timedelta(seconds=1),
    )
    feedback = UserDiscoveryFeedback.objects.get(user=user)
    assert feedback.feedback_kind == "undo_not_interested"


@pytest.mark.django_db
def test_edge_url_stale_dismiss_retry_does_not_overwrite_newer_undo() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="signal_user_order", email="ordering@example.com")
    item = _align_item_url_hash(
        _make_item(
            slug="ordered-classic",
            title="Ordered Classic",
            domain="ordered.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=400),
        )
    )

    dismiss_at = now
    undo_at = now + timedelta(seconds=5)
    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="dismiss",
        occurred_at=dismiss_at,
    )
    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="undo_not_interested",
        occurred_at=undo_at,
    )

    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="dismiss",
        occurred_at=dismiss_at,
    )
    feedback = UserDiscoveryFeedback.objects.get(user=user)
    assert feedback.feedback_kind == "undo_not_interested"
    assert feedback.event_at == undo_at

    redismiss_at = now + timedelta(seconds=10)
    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="dismiss",
        occurred_at=redismiss_at,
    )
    feedback.refresh_from_db()
    assert feedback.feedback_kind == "not_interested"
    assert feedback.event_at == redismiss_at


@pytest.mark.django_db
def test_edge_url_same_second_dismiss_retry_does_not_overwrite_undo() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="signal_user_tie", email="tie@example.com")
    item = _align_item_url_hash(
        _make_item(
            slug="tie-classic",
            title="Tie Classic",
            domain="tie.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=400),
        )
    )

    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="undo_not_interested",
        occurred_at=now,
    )
    assert record_discover_url_signal(
        user=user,
        item_url=item.canonical_url,
        signal="dismiss",
        occurred_at=now,
    )
    feedback = UserDiscoveryFeedback.objects.get(user=user)
    assert feedback.feedback_kind == "undo_not_interested"


@pytest.mark.django_db
def test_url_signal_endpoint_accepts_authenticated_edge_replication(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="endpoint_signal_user", email="endpoint@example.com")
    item = _align_item_url_hash(
        _make_item(
            slug="endpoint-classic",
            title="Endpoint Classic",
            domain="endpoint.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=400),
        )
    )

    monkeypatch.setattr(
        ClerkBearerAuth,
        "authenticate",
        lambda self, request, token: user if token == "tok-endpoint" else None,
    )
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_bm25_url_signal_api")
    test_api.add_router("/discover", discovery_router)
    client = TestClient(test_api)

    response = client.post(
        "/discover/signals",
        json={"item_url": item.canonical_url, "signal": "open", "section": "for_you"},
        headers={"Authorization": "Bearer tok-endpoint"},
    )

    assert response.status_code == 202
    assert response.json()["accepted"] is True
    assert not UserSignal.objects.filter(user=user, catalog_item=item).exists()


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

@pytest.mark.django_db
def test_related_endpoint_recall_uses_canonical_url_anchor_and_bm25_history(monkeypatch) -> None:
    now = timezone.now()
    anchor = _align_item_url_hash(
        _make_item(
            slug="related-anchor-chip-act",
            title="CHIP Act Supply Chain Deep Dive",
            domain="related-anchor.example.org",
            topics=["policy"],
            published_at=now - timedelta(hours=2),
        )
    )
    historical = _make_item(
        slug="related-historical-semiconductor-cycles",
        title="Semiconductor Capital Cycles Revisited",
        domain="related-classic.example.org",
        topics=["history"],
        published_at=now - timedelta(days=1200),
        summary="A historical semiconductor supply-chain essay.",
    )
    for idx in range(160):
        noise = _make_item(
            slug=f"related-noise-{idx}",
            title=f"Related Noise Product News {idx}",
            domain=f"relatednoise{idx % 8}.example.org",
            topics=["product-news"],
            published_at=now - timedelta(hours=idx + 3),
            summary=f"Product launch noise {idx}.",
        )
        noise.authors = [{"name": f"Noise Author {idx}", "slug": f"noise-author-{idx}"}]
        noise.save(update_fields=["authors"])

    def fake_bm25_recall(**kwargs):
        assert anchor.title in kwargs["query_texts"]
        return [BM25RecallHit(item=historical, relative_score=0.86, evidence="bm25_title_summary")]

    monkeypatch.setattr(service_module, "_bm25_candidate_recall", fake_bm25_recall)
    cards = get_related_catalog_items(anchor_url=anchor.canonical_url, limit=6, now=now)

    assert any(card["catalog_item_id"] == historical.id for card in cards), (
        "More Like This must use PostgreSQL BM25 recall across the long-term catalog, not only recent R2 items"
    )


@pytest.mark.django_db
def test_unicode_author_feedback_matches_canonical_and_legacy_catalog_slugs() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="unicode_feedback_user", email="unicode-feedback@example.com")
    item = _make_item(
        slug="unicode-feedback-target",
        title="Unicode Author Essay",
        domain="unicode-feedback.example.org",
        topics=["essays"],
        published_at=now - timedelta(days=3),
    )
    item.authors = [{"name": "王芳", "slug": "unknown"}]
    item.save(update_fields=["authors"])

    applied = service_module.submit_feedback(
        user=user,
        action="not_interested",
        target_type=UserDiscoveryFeedback.TargetType.AUTHOR,
        target_value="王芳",
        event_at=now,
    )

    assert applied is True
    feedback = UserDiscoveryFeedback.objects.get(user=user, target_type=UserDiscoveryFeedback.TargetType.AUTHOR)
    assert feedback.target_value == "王芳"
    assert service_module._load_suppression_filter(user).is_suppressed(item) is True

    legacy_user = UserProfile.objects.create(
        clerk_user_id="legacy_feedback_user",
        email="legacy-feedback@example.com",
    )
    legacy_item = _make_item(
        slug="legacy-ascii-slug-target",
        title="Accented Author Essay",
        domain="legacy-feedback.example.org",
        topics=["essays"],
        published_at=now - timedelta(days=4),
    )
    legacy_item.authors = [{"name": "José Álvarez", "slug": "jos-lvarez"}]
    legacy_item.save(update_fields=["authors"])
    service_module.submit_feedback(
        user=legacy_user,
        action="not_interested",
        target_type=UserDiscoveryFeedback.TargetType.AUTHOR,
        target_value="jos-lvarez",
        event_at=now,
    )

    assert service_module._load_suppression_filter(legacy_user).is_suppressed(legacy_item) is True


@pytest.mark.django_db
def test_favorite_authors_integrates_structured_long_term_json_recall(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="author_recall_user", email="author-recall@example.com")
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=[])
    read_item = _make_item(
        slug="read-author-piece",
        title="Already Read Piece",
        domain="read-author.example.org",
        topics=["history"],
        published_at=now - timedelta(days=2),
    )
    historical = _make_item(
        slug="old-author-evergreen",
        title="Obscure Historical Title",
        domain="old-author.example.org",
        topics=["archival"],
        published_at=now - timedelta(days=1400),
        summary="An evergreen archive piece with no recent-SQL visibility.",
    )
    read_item.authors = [{"name": "王芳", "slug": "unknown"}]
    read_item.save(update_fields=["authors"])
    historical.authors = [{"name": "王芳", "slug": "王芳"}]
    historical.save(update_fields=["authors"])
    UserSignal.objects.create(
        user=user,
        catalog_item=read_item,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=30,
        created_at=now - timedelta(days=1),
    )

    def fake_json_recall(**kwargs):
        if kwargs.get("author_slugs"):
            assert "王芳" in kwargs["author_slugs"]
            return [historical]
        return []

    monkeypatch.setattr(service_module, "_json_metadata_candidate_recall", fake_json_recall)
    feed = build_discover_feed(user=user, limit_per_section=10, now=now)

    sections = {section["section_key"]: section for section in feed["sections"]}
    cards = sections["favorite_authors"]["cards"]
    assert any(card["catalog_item_id"] == historical.id for card in cards), (
        "Favorite Authors must use bounded long-term author recall rather than only the recent SQL window"
    )


@pytest.mark.django_db
def test_for_you_structured_recall_prioritizes_strongest_interest_keys(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="interest_weight_user", email="interest-weight@example.com")
    preferred = [f"topic-{idx}" for idx in range(12)]
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=preferred)
    read_item = _make_item(
        slug="strongest-interest-anchor",
        title="Strongest Interest Anchor",
        domain="strongest.example.org",
        topics=["strongest-interest"],
        published_at=now - timedelta(hours=4),
    )
    UserSignal.objects.create(
        user=user,
        catalog_item=read_item,
        event_type=UserSignal.EventType.COMPLETION,
        created_at=now - timedelta(hours=1),
    )
    captured: dict[str, list[str]] = {}

    def fake_json_recall(**kwargs):
        if kwargs.get("topic_slugs"):
            captured["topic_slugs"] = list(kwargs["topic_slugs"])
        if kwargs.get("author_slugs"):
            captured["author_slugs"] = list(kwargs["author_slugs"])
        return []

    monkeypatch.setattr(service_module, "_json_metadata_candidate_recall", fake_json_recall)
    build_discover_feed(user=user, limit_per_section=10, now=now)

    assert captured["topic_slugs"][0] == "strongest-interest", (
        "the highest-weighted interest must not be truncated away when more than twelve interests exist"
    )


@pytest.mark.django_db
def test_sql_bounded_recall_uses_discovery_recency_for_undated_items() -> None:
    now = timezone.now()
    undated_new = _make_item(
        slug="undated-newly-discovered",
        title="Undated Newly Discovered Essay",
        domain="undated.example.org",
        topics=["ai"],
        published_at=None,
    )
    undated_new.discovered_at = now - timedelta(hours=1)
    undated_new.save(update_fields=["discovered_at"])
    dated_newer = _make_item(
        slug="dated-newer",
        title="Dated Newer Essay",
        domain="datednew.example.org",
        topics=["ai"],
        published_at=now - timedelta(hours=2),
    )
    _make_item(
        slug="dated-older",
        title="Dated Older Essay",
        domain="datedold.example.org",
        topics=["ai"],
        published_at=now - timedelta(hours=3),
    )

    rows = service_module._sql_bounded_candidate_recall(
        base_qs=service_module._active_discover_base_qs(),
        exclude_ids=set(),
        suppression=service_module._SuppressionFilter(set(), set(), set(), set()),
        limit=2,
    )

    assert [item.id for item in rows] == [undated_new.id, dated_newer.id], (
        "undated articles must compete by discovery recency instead of being dropped after all dated rows"
    )


@pytest.mark.django_db
def test_discover_affinity_is_not_a_hard_filter_or_a_false_reason(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="s01", email="selection@example.org")
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=["ai"])
    monkeypatch.setattr(service_module, "_bm25_candidate_recall", lambda **kwargs: [])
    for i in range(6):
        item = _make_item(
            slug=f"test-{i}", title=f"Substantive story about a complex subject {i}",
            domain=f"journal-{i}.example.org", topics=["ai"] if i < 5 else ["history"],
            published_at=now - timedelta(hours=1), quality_score=0.91,
        )
        item.authors = [{"name": f"Author {i}", "slug": f"author-{i}"}]
        item.save(update_fields=["authors"])
    payload = build_discover_feed(
        user=user, now=now, personalized_only=True, limit_per_section=6,
    )
    stories = next(s["cards"] for s in payload["sections"] if s["section_key"] == "for_you")
    assert len(stories) == 6
    assert stories[0]["topics"] == ["ai"]
    assert all(card["reason"]["reason_type"] == "topic_match" for card in stories if "ai" in card["topics"])
    other = next(card for card in stories if "history" in card["topics"])
    assert other in stories[:4]
    assert other["reason"]["reason_type"] == "editorial_pick"
    assert "match" not in other["reason"]["label"].lower()
    assert "ai" not in other["reason"]["label"].lower()


@pytest.mark.django_db
def test_discover_detail_pages_defer_same_source_and_reject_a_changed_selection(monkeypatch) -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="s04", email="pages@example.org")
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=["ai"])
    monkeypatch.setattr(service_module, "_bm25_candidate_recall", lambda **kwargs: [])
    articles = [
        _make_item(
            slug=f"window-{i}", title=f"Historical work on applied computing {i}",
            domain="weekly.example.org", topics=["ai"],
            published_at=now - timedelta(hours=i+1), quality_score=0.91,
        ) for i in range(5)
    ]

    def page(cursor=None):
        return service_module.get_discover_section_page(
            section_key="for_you", user=user, now=now, cursor=cursor, limit=5
        )

    feed = build_discover_feed(user=user, now=now, personalized_only=True, limit_per_section=5)
    shelf = next(s for s in feed["sections"] if s["section_key"] == "for_you")
    assert len(shelf["cards"]) == 2 and shelf["has_more"]
    first = page()
    assert first == page()
    second = page(first["next_cursor"])
    final = page(second["next_cursor"])
    assert [len(p["cards"]) for p in (first, second, final)] == [2, 2, 1]
    assert final["next_cursor"] is None
    assert [c["catalog_item_id"] for p in (first, second, final) for c in p["cards"]] == [
        item.id for item in articles
    ]
    articles[0].is_suppressed = True
    articles[0].save(update_fields=["is_suppressed"])
    with pytest.raises(ValueError, match="cursor"):
        page(first["next_cursor"])


def test_tin_indexes_available_caches_catalog_lookup_within_ttl(monkeypatch) -> None:
    from django.db import DatabaseError

    service_module._clear_discover_perf_caches()
    clock = [1000.0]
    monkeypatch.setattr(service_module.time, "monotonic", lambda: clock[0])

    calls = [0]
    should_fail = [False]

    class _FakeCursor:
        def __enter__(self):
            return self

        def __exit__(self, exc_type, exc, tb):
            return False

        def execute(self, sql):
            calls[0] += 1
            if should_fail[0]:
                raise DatabaseError("transient catalog error")

        def fetchall(self):
            return [
                ("discovery_catalog_title_tin", True, True),
                ("discovery_catalog_summary_tin", True, True),
            ]

    class _FakeConnection:
        vendor = "postgresql"
        alias = "tin_cache_test"

        def cursor(self):
            return _FakeCursor()

    monkeypatch.setattr(service_module, "connection", _FakeConnection())

    # Transient DB error returns False and does not poison the cache.
    should_fail[0] = True
    assert service_module._tin_indexes_available() is False
    assert calls[0] == 1

    # Successful check is cached for 5 minutes (300s).
    should_fail[0] = False
    assert service_module._tin_indexes_available() is True
    assert calls[0] == 2

    clock[0] = 1250.0
    assert service_module._tin_indexes_available() is True
    assert calls[0] == 2

    # Expired cache refreshes against pg_class/pg_index.
    clock[0] = 1301.0
    assert service_module._tin_indexes_available() is True
    assert calls[0] == 3


@pytest.mark.django_db
def test_build_discover_feed_reuses_suppression_feedback_and_skips_redundant_snapshot_writes() -> None:
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.discovery.models import DiscoverRecommendationSnapshot, ExternalTrendSignal

    service_module._clear_discover_perf_caches()
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="perf_discover_user", email="perf@example.org")
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=["ai"])

    items = [
        _make_item(
            slug=f"perf-story-{idx}",
            title=f"Systems Performance Deep Dive {idx}",
            domain=f"perf{idx}.example.org",
            topics=["ai"],
            published_at=now - timedelta(hours=idx + 1),
            quality_score=0.9,
        )
        for idx in range(4)
    ]
    ExternalTrendSignal.objects.create(
        catalog_item=items[0],
        provider="hacker_news",
        external_item_id="hn-perf-1",
        external_rank=1,
        external_score=420,
        captured_at=now - timedelta(minutes=30),
    )
    service_module.submit_feedback(
        user=user,
        action="not_interested",
        target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
        target_value=str(items[3].id),
    )

    # First call: single UserDiscoveryFeedback lookup, single snapshot write, zero content_json fetches.
    with CaptureQueriesContext(connection) as first_ctx:
        first_feed = build_discover_feed(user=user, limit_per_section=5, now=now)

    first_sql = [q["sql"].lower() for q in first_ctx.captured_queries]
    assert first_feed["dismissed_article_urls"] == [items[3].canonical_url]
    assert sum(1 for sql in first_sql if "discovery_user_feedback" in sql) == 1
    assert sum(1 for sql in first_sql if "discovery_recommendation_snapshot" in sql) == 1
    assert not any("content_json" in sql for sql in first_sql)
    snap = DiscoverRecommendationSnapshot.objects.get(user=user)
    assert snap.is_invalidated is False

    # Second identical call within TTL: zero redundant snapshot writes, still single feedback lookup.
    with CaptureQueriesContext(connection) as second_ctx:
        second_feed = build_discover_feed(user=user, limit_per_section=5, now=now)

    second_sql = [q["sql"].lower() for q in second_ctx.captured_queries]
    assert second_feed["dismissed_article_urls"] == [items[3].canonical_url]
    assert sum(1 for sql in second_sql if "discovery_user_feedback" in sql) == 1
    assert sum(1 for sql in second_sql if "discovery_recommendation_snapshot" in sql) == 0

    # Feedback invalidation clears the in-process cache so the next GET persists a fresh snapshot.
    service_module.submit_feedback(
        user=user,
        action="not_interested",
        target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
        target_value=str(items[2].id),
    )
    snap.refresh_from_db()
    assert snap.is_invalidated is True

    with CaptureQueriesContext(connection) as third_ctx:
        third_feed = build_discover_feed(user=user, limit_per_section=5, now=now)

    third_sql = [q["sql"].lower() for q in third_ctx.captured_queries]
    assert set(third_feed["dismissed_article_urls"]) == {
        items[2].canonical_url,
        items[3].canonical_url,
    }
    assert sum(1 for sql in third_sql if "discovery_recommendation_snapshot" in sql) == 1
    snap.refresh_from_db()
    assert snap.is_invalidated is False


def test_recall_requires_both_index_flags_and_preserves_dense_distinct_terms():
    from itertools import product

    names = ["discovery_catalog_title_tin", "discovery_catalog_summary_tin"]
    for flags in product([False, True], repeat=4):
        rows = [(names[i], flags[2 * i], flags[2 * i + 1]) for i in range(2)]
        for order in [rows, rows[::-1]]:
            assert service_module._tin_index_rows_ready(order) == all(flags)
            assert not service_module._tin_index_rows_ready(order[:1])
            assert service_module._tin_index_rows_ready([("unrelated", False, False), *order]) == all(flags)

    for count in [1, 2, 3, 8, 9, 61]:
        words = ["海洋", "history", *[f"publication{i}" for i in range(count)]][:count]
        for limit in [1, 2, 3, 8, 16]:
            for separator in [" ", ", ", "\n", " — "]:
                text = separator.join([*words, *reversed(words)])
                terms = _ordered_lexical_query_terms([text, text.upper()], max_terms=limit)
                assert terms == words[:limit]
                parts = [word + "^1.0" for word in terms]
                expected = " OR ".join(parts) if len(parts) < 3 else "AT LEAST 2 OF [" + " ".join(parts) + "]"
                assert _build_tinql_query(terms) == expected


@pytest.mark.django_db
def test_mixed_publication_dates_follow_effective_recency_across_prefixes():
    now = timezone.now().replace(microsecond=0)
    items = []
    for i in range(12):
        published = now - timedelta(hours=2 * i + 1) if i % 3 else None
        item = _make_item(
            slug=f"new-fieldwork-{i}",
            title=f"New observations of coastal seabirds in year {1990 + i}",
            domain=f"publication-{i}.example.org",
            topics=["history"],
            published_at=published,
        )
        item.discovered_at = now - timedelta(hours=24 - 2 * i)
        item.save(update_fields=["discovered_at"])
        items.append(item)
    for cutoff in [None, 1, 2]:
        for removed in [set(), {items[0].id}, {item.id for item in items[::2]}]:
            expected = [
                item
                for item in items
                if item.id not in removed and (
                    cutoff is None or (item.published_at or item.discovered_at) >= now - timedelta(days=cutoff)
                )
            ]
            expected.sort(key=lambda item: item.published_at or item.discovered_at, reverse=True)
            for limit in [1, 3, 10, 13]:
                rows = service_module._sql_bounded_candidate_recall(
                    base_qs=service_module._active_discover_base_qs(),
                    exclude_ids=removed,
                    suppression=service_module._SuppressionFilter(set(), set(), set(), set()),
                    limit=limit,
                    max_age_days=cutoff,
                    now=now,
                )
                assert [row.id for row in rows] == [item.id for item in expected[:limit]]


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("workers", [2, 3, 5])
@pytest.mark.parametrize("undo_tie", [False, True])
def test_concurrent_feedback_and_retries_converge_on_the_latest_user_action(workers, undo_tie):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connection, connections

    if connection.vendor != "postgresql":
        pytest.skip("Concurrent feedback ordering uses PostgreSQL row locking")

    now = timezone.now().replace(microsecond=0)
    reader = UserProfile.objects.create(clerk_user_id="feedback-reader", email="reader@example.org")
    other = UserProfile.objects.create(clerk_user_id="feedback-other", email="other@example.org")
    item = _align_item_url_hash(_make_item(
        slug="ordered-feedback",
        title="How the wetlands have changed in the last twenty years",
        domain="nature.example.org",
        topics=["history"],
        published_at=now,
    ))
    barrier = Barrier(workers, timeout=15)
    events = [("dismiss", now), ("undo_not_interested", now if undo_tie else now - timedelta(seconds=1))]
    events.extend(("thumbs_down", now - timedelta(seconds=i)) for i in range(2, workers))

    def deliver(event):
        try:
            barrier.wait()
            return record_discover_url_signal(
                user=reader, item_url=item.canonical_url, signal=event[0], occurred_at=event[1],
            )
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=workers) as pool:
        for wave in [events, events[::-1]]:
            assert all(list(pool.map(deliver, wave)))
            feedback = UserDiscoveryFeedback.objects.get(user=reader)
            assert feedback.target_value == str(item.id)
            assert feedback.event_at == now
            assert feedback.feedback_kind == ("undo_not_interested" if undo_tie else "not_interested")
            assert get_dismissed_article_urls(reader) == ([] if undo_tie else [item.canonical_url])
            assert get_dismissed_article_urls(other) == []
            assert not UserSignal.objects.filter(user=reader).exists()

    for key in [item.id, item.article_id]:
        assert get_dismissed_article_urls(reader, dismissed_article_ids=[str(key), "bad", str(key)]) == [item.canonical_url]
    assert not record_discover_url_signal(
        user=reader, item_url=item.canonical_url + "/not-yet-replicated", signal="dismiss", occurred_at=now,
    )
    assert UserDiscoveryFeedback.objects.filter(user=reader).count() == 1
