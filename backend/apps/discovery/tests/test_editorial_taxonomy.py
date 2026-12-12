import json
from collections import Counter
from pathlib import Path
from types import SimpleNamespace

from apps.discovery.editorial_taxonomy import build_facets
from apps.discovery.jev.questions import (
    ARTICLE_INTEL_QUESTION_SET_VERSION,
    TOPIC_CRITERIA,
    build_article_intel_questions,
)
from apps.discovery.service import _shared_subtopics


def test_shared_taxonomy_and_bilingual_terms():
    assert ARTICLE_INTEL_QUESTION_SET_VERSION == "article_intel_v3"
    assert len(TOPIC_CRITERIA) == 24
    assert build_article_intel_questions(include_multi_topic_nouls=True)["primary_topic"].criteria == TOPIC_CRITERIA
    rows = json.loads((Path(__file__).parents[1] / "editorial_subtopics.json").read_text())
    assert Counter(r["parent"] for r in rows) == {k: 7 for k in TOPIC_CRITERIA}
    assert len({r["id"] for r in rows}) == 168
    for row in rows:
        for term in (row["en"], row["zh"], *row["aliases"]):
            assert row["id"] in build_facets(term, "")["subtopics"], term


def test_existing_headlines_and_overlapping_entities():
    examples = {
        "Building a Homelab VM Server (2020 Edition)": "internet-infrastructure",
        "Hilariously Fast Volume Computation with the Divergence Theorem": "mathematics",
        "[journal] 80/20 Endurance Norwegian Marathon Plan Review": "marathon",
        "Floods Force Gaza to Choose Between Clean Water and Pumping Out Sewage": "water-resources",
        "中国贸易顺差与美国关税": "international-trade",
    }
    for title, expected in examples.items():
        assert expected in build_facets(title, "")["subtopics"]
    facets = build_facets("Federal Reserve", "Federal Reserve and PostgreSQL")
    assert facets["subtopics"] == ["monetary-policy", "databases"]
    assert facets["entities"] == ["org:federal-reserve", "product:postgresql"]
    assert build_facets("Indiana, Apple, US and Trumpet", "")["entities"] == []
    assert not build_facets("", "")["subtopics"]


def test_bounded_independent_facets_and_rank_bonus():
    facets = build_facets("Google Microsoft OpenAI Nvidia Anthropic ChatGPT", "tariffs mathematics physics marathon coffee PostgreSQL floods")
    assert len(facets["entities"]) == len(facets["subtopics"]) == 5
    item = SimpleNamespace(ranking_features={"editorial_facets": facets})
    assert _shared_subtopics(item, item) == 2
    assert _shared_subtopics(item, SimpleNamespace(ranking_features={})) == 0
