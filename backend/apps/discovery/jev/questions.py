"""Centralized TypeSafe Jev Question Sets & State Builders (Issue #11 §4B–4D).

Follows official TypeSafe `typesafe-ai` skill craft:
- One atomic judgment per question (no compound "or"/"and" rules).
- Concrete `false` criteria on every `Noul` (never "not X").
- Companion `Noul` (`fits_canonical_topic`) alongside `Choice` to detect null/out-of-scope cases.
- Evidence-level gating: body-dependent questions (`headline_body_mismatch`, `has_parse_navigation_noise`)
  are omitted when `evidence_level == "metadata_only"` so missing full text never penalizes an article.
- Explicit non-slop boundaries: short news, beginner tutorials, clear opinions, and substantive sponsored
  pieces are NOT classified as promotional slop solely by length, style, or sponsorship disclosure.
"""

from __future__ import annotations

import hashlib
import json
from typing import Any

from typesafe_sdk import Choice, Noul, NoulCriteria, Score

ARTICLE_INTEL_QUESTION_SET_VERSION = "article_intel_v2"
PAIR_DEDUP_QUESTION_SET_VERSION = "pair_dedup_v1"
RELATED_VALUE_QUESTION_SET_VERSION = "related_v1"
PERSONALIZED_RERANK_QUESTION_SET_VERSION = "rerank_v1"

CANONICAL_TOPICS: tuple[str, ...] = (
    "ai",
    "tech",
    "software-engineering",
    "business",
    "startups",
    "economics",
    "science",
    "philosophy",
    "psychology",
    "history",
    "culture",
    "art-design",
    "health-life",
    "classic-longform",
)

TOPIC_CRITERIA: dict[str, str] = {
    "ai": "Artificial intelligence, machine learning, LLMs, robotics, alignment, or AI policy.",
    "tech": "Consumer technology, hardware, platforms, semiconductors, cybersecurity, or internet infrastructure.",
    "software-engineering": "Programming, distributed systems, databases, developer tools, architecture, or DevOps.",
    "business": "Corporate strategy, finance, markets, industry analysis, leadership, or supply chains.",
    "startups": "Founders, venture capital, product building, fundraising, or early-stage company growth.",
    "economics": "Macroeconomics, monetary/fiscal policy, trade, labor markets, inflation, or economic research.",
    "science": "Physics, biology, medicine, neuroscience, climate, space, mathematics, or empirical research.",
    "philosophy": "Ethics, epistemology, logic, political philosophy, meaning, or history of ideas.",
    "psychology": "Cognitive science, behavioral psychology, decision-making, habits, or human behavior.",
    "history": "Historical narratives, archival research, biographies, or long-arc societal developments.",
    "culture": "Literature, film, music, media, society, journalism, or cultural criticism.",
    "art-design": "Visual arts, industrial or interface design, typography, architecture, or creative craft.",
    "health-life": "Evidence-based health, medicine for lay readers, longevity, nutrition, or thoughtful living.",
    "classic-longform": "Enduring literary essays, investigative features, or timeless memoirs.",
}

CONTENT_FORMAT_CRITERIA: dict[str, str] = {
    "standalone_essay_or_report": "A self-contained essay, news report, investigative feature, technical guide, interview, or opinion piece whose value is in the text itself.",
    "podcast_episode": "An audio podcast episode or recorded show entry.",
    "community_open_thread_or_ama": "An open thread, hidden open thread, AMA, subscriber chat, or reader discussion prompt whose main value lives in a comments section.",
    "classifieds_or_job_board": "A classifieds post, job board, hiring advertisement, or open-roles listing.",
    "housekeeping_or_announcement": "Newsletter housekeeping, meetup schedule, contest voting prompt, reader survey, or site meta-update without a standalone essay.",
    "link_roundup_or_stub": "A short list of assorted external links, bare software version tag release note, or teaser stub missing the main content.",
    "promotional_or_ad": "Advertising copy, product sales pitch, affiliate listicle, or sponsored landing page.",
}

NON_STANDALONE_CONTENT_FORMATS: frozenset[str] = frozenset(
    {
        "community_open_thread_or_ama",
        "classifieds_or_job_board",
        "housekeeping_or_announcement",
        "link_roundup_or_stub",
        "promotional_or_ad",
    }
)

CONTENT_TYPE_CRITERIA: dict[str, str] = {
    "essay_analysis": "Original essay, deep analysis, or long-form investigative report.",
    "news_report": "Concise factual reporting on a recent event, release, or development.",
    "tutorial_guide": "How-to guide, technical explainer, or educational tutorial (beginner or advanced).",
    "interview_podcast": "Interview, conversation, Q&A, or podcast episode discussion.",
    "opinion_commentary": "Signed argument, column, critique, or personal perspective piece.",
    "research_paper": "Academic paper, benchmark report, or empirical study summary.",
    "announcement_release": "Product launch, software changelog, or organizational announcement.",
    "other": "Does not fit any of the above content types.",
}

AUDIENCE_DEPTH_CRITERIA: dict[str, str] = {
    "general_intro": "Accessible to curious general readers or beginners without domain prerequisites.",
    "practitioner": "Aimed at working professionals or knowledgeable readers using domain concepts.",
    "expert_specialist": "Deeply technical, academic, or specialist analysis requiring advanced background.",
}

TIMELINESS_CRITERIA: dict[str, str] = {
    "breaking_news": "Time-sensitive news item whose relevance decays within 24-48 hours.",
    "timely_discussion": "Tied to current industry/cultural developments relevant for days to weeks.",
    "evergreen_deep": "Enduring concepts, history, science, tutorials, or essays valuable months or years later.",
}

SUBSTANTIVE_DEPTH_RUBRIC: list[str] = [
    "Promotional shell, empty link-bait, or repetitive filler containing almost no concrete facts or reasoning.",
    "Brief update or surface-level overview with limited supporting detail or original perspective.",
    "Solid reporting, clear tutorial, or structured argument backed by concrete facts, examples, or reasoning.",
    "Deep original investigation, technical synthesis, or enduring essay with rich evidence and nuanced insight.",
]

PAIR_RELATIONSHIP_CRITERIA: dict[str, str] = {
    "duplicate": (
        "article_a and article_b are substantially the same piece, syndicated reprint, or near-identical rewrite "
        "covering the exact same facts with no meaningful new reporting or perspective."
    ),
    "same_event": (
        "article_a and article_b report on the same specific news event, paper, or announcement, "
        "but are written by different authors/outlets with distinct framing or details."
    ),
    "complementary": (
        "article_a and article_b explore related ideas or events where reading the second adds meaningful new "
        "evidence, counter-argument, technical depth, or broader historical context."
    ),
    "same_topic": (
        "article_a and article_b belong to the same broad subject area (e.g., AI or economics) "
        "but address different specific events, questions, or theses."
    ),
    "unrelated": "article_a and article_b cover unrelated subjects with no meaningful topical connection.",
    "insufficient_evidence": (
        "The provided titles/descriptions lack enough concrete information to reliably determine their relationship."
    ),
}


def compute_evidence_hash(state: dict[str, Any]) -> str:
    serialized = json.dumps(state, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(serialized.encode("utf-8")).hexdigest()


def build_article_state(
    *,
    title: str,
    source_name: str,
    source_domain: str,
    authors: list[str],
    detected_language: str,
    summary: str = "",
    body_excerpt: str = "",
    content_kind: str = "article",
    evidence_level: str = "excerpt",
    max_body_chars: int = 2400,
) -> dict[str, Any]:
    """Construct a clean, privacy-safe, structured state for Jev Article Intelligence."""
    state: dict[str, Any] = {
        "title": title.strip()[:300],
        "source": source_name.strip()[:120],
        "domain": source_domain.strip().lower()[:120],
        "language": detected_language.strip()[:16] or "en",
        "content_kind": content_kind,
        "evidence_level": evidence_level,
    }
    clean_authors = [a.strip() for a in authors if a and a.strip()][:5]
    if clean_authors:
        state["authors"] = clean_authors
    clean_summary = summary.strip()[:600]
    if clean_summary:
        state["description"] = clean_summary
    clean_excerpt = body_excerpt.strip()[:max_body_chars]
    if clean_excerpt and evidence_level in {"excerpt", "full_text"}:
        state["body_excerpt"] = clean_excerpt
    return state


def build_article_intel_questions(
    *,
    evidence_level: str = "excerpt",
    include_multi_topic_nouls: bool = False,
) -> dict[str, Noul | Choice | Score]:
    """Build the bundled single-state Article Intelligence question set (Issue #11 §4B)."""
    questions: dict[str, Noul | Choice | Score] = {
        "content_format": Choice(
            instructions="Which content format best describes this item?",
            criteria=CONTENT_FORMAT_CRITERIA,
        ),
        "is_standalone_reading": Noul(
            instructions="Is this item a self-contained article, essay, report, guide, or podcast episode that delivers reading value without needing a comments section?",
            criteria=NoulCriteria(
                true="Self-contained essay, journalism, technical guide, interview, opinion column, or podcast episode whose substance is in the piece itself — even if brief or mentioning external links.",
                false="Comment-dependent open thread, AMA, community discussion prompt, classifieds or job board, newsletter housekeeping/meetup/voting notice, bare link roundup, or teaser stub whose content is missing or lives in comments.",
            ),
        ),
        "is_promotional_dominant": Noul(
            instructions="Is the primary purpose of this item advertising, sales copy, or affiliate promotion rather than informing the reader?",
            criteria=NoulCriteria(
                true="Primarily a product pitch, affiliate listicle, SEO landing page, or ad disguised as an article.",
                false="Primarily informative reporting, essay, tutorial, opinion, or podcast — even if it contains a sponsor mention or links to the author's own work.",
            ),
        ),
        "is_seo_filler_or_repetitive": Noul(
            instructions="Does this item read like hollow SEO filler, keyword stuffing, or repetitive clickbait with negligible substance?",
            criteria=NoulCriteria(
                true="Padded with generic truisms, clickbait framing, or repetitive keyword filler lacking real facts or arguments.",
                false="Communicates concrete news, a clear beginner or advanced tutorial, an authentic opinion, or structured analysis, regardless of length.",
            ),
        ),
        "has_substantive_information": Noul(
            instructions="Does this item provide concrete facts, original reporting, reasoned argument, technical explanation, or distinct perspective?",
            criteria=NoulCriteria(
                true="Contains verifiable facts, specific data, clear explanation, reasoned thesis, or meaningful commentary.",
                false="Contains only vague teasing, promotional claims, or boilerplate with no substantive takeaway.",
            ),
        ),
        "content_type": Choice(
            instructions="Which content type best describes this item?",
            criteria=CONTENT_TYPE_CRITERIA,
        ),
        "fits_canonical_topic": Noul(
            instructions="Does this item clearly belong to at least one of ReaderPod's canonical reading topics (AI, tech, software engineering, business, startups, economics, science, philosophy, psychology, history, culture, art/design, health/life, or classic longform)?",
            criteria=NoulCriteria(
                true="Clearly fits one or more of those editorial topics.",
                false="Outside those topics or lacks enough information to categorize.",
            ),
        ),
        "primary_topic": Choice(
            instructions="Which single canonical topic is the closest primary subject of this item?",
            criteria=TOPIC_CRITERIA,
        ),
        "audience_depth": Choice(
            instructions="What level of reader background is this item best suited for?",
            criteria=AUDIENCE_DEPTH_CRITERIA,
        ),
        "timeliness_type": Choice(
            instructions="How quickly does the value of this item decay over time?",
            criteria=TIMELINESS_CRITERIA,
        ),
        "substantive_depth_score": Score(
            instructions="Rate the substantive information and analytical depth evidenced in the provided state.",
            criteria=SUBSTANTIVE_DEPTH_RUBRIC,
        ),
    }

    # Evidence-gated questions: ONLY ask when excerpt or full text is present in state
    if evidence_level in {"excerpt", "full_text"}:
        questions["headline_body_mismatch"] = Noul(
            instructions="Does `title` materially mislead or contradict what `body_excerpt` / `description` actually covers?",
            criteria=NoulCriteria(
                true="Sensational or fabricated claim in the title that is unsupported or contradicted by the actual text.",
                false="Title accurately reflects the topic, thesis, or framing of the provided text.",
            ),
        )
        questions["has_parse_navigation_noise"] = Noul(
            instructions="Is `body_excerpt` heavily polluted by scraped site navigation menus, cookie banners, subscribe walls, or footer boilerplate?",
            criteria=NoulCriteria(
                true="Substantial portion of `body_excerpt` is UI chrome, login/cookie prompts, or broken navigation boilerplate.",
                false="Text reads as clean article prose, list items, or transcript content.",
            ),
        )

    if include_multi_topic_nouls:
        for topic in ("ai", "software-engineering", "economics", "science", "philosophy", "culture"):
            questions[f"topic_{topic}"] = Noul(
                instructions=f"Does this item substantially cover {topic} ({TOPIC_CRITERIA[topic]})?",
                criteria=NoulCriteria(
                    true=f"A reader interested in {topic} would expect this item under that tag.",
                    false=f"Only mentions {topic} in passing or covers a different subject.",
                ),
            )

    return questions


def build_pair_state(
    *,
    article_a: dict[str, Any],
    article_b: dict[str, Any],
) -> dict[str, Any]:
    """Build explicitly labeled A/B state for entity-alignment dedup or related-article judgement."""
    return {
        "article_a": {
            "title": str(article_a.get("title") or "")[:260],
            "source": str(article_a.get("source_name") or article_a.get("source") or "")[:120],
            "domain": str(article_a.get("source_domain") or article_a.get("domain") or "")[:120],
            "language": str(article_a.get("detected_language") or "en")[:16],
            "published_at": article_a.get("published_at"),
            "topics": list(article_a.get("topics") or [])[:5],
            "summary": str(article_a.get("summary") or "")[:500],
        },
        "article_b": {
            "title": str(article_b.get("title") or "")[:260],
            "source": str(article_b.get("source_name") or article_b.get("source") or "")[:120],
            "domain": str(article_b.get("source_domain") or article_b.get("domain") or "")[:120],
            "language": str(article_b.get("detected_language") or "en")[:16],
            "published_at": article_b.get("published_at"),
            "topics": list(article_b.get("topics") or [])[:5],
            "summary": str(article_b.get("summary") or "")[:500],
        },
    }


def build_pair_dedup_questions() -> dict[str, Noul | Choice]:
    """Entity Alignment + Companion Nouls for semantic dedup vs same-event grouping (Issue #11 §4D)."""
    return {
        "pair_relationship": Choice(
            instructions="What is the editorial relationship between `article_a` and `article_b`?",
            criteria=PAIR_RELATIONSHIP_CRITERIA,
        ),
        "is_same_event": Noul(
            instructions="Do `article_a` and `article_b` report on the exact same specific event, paper, or announcement?",
            criteria=NoulCriteria(
                true="Both items are primarily about the same concrete event, release, study, or announcement.",
                false="They discuss different events, broader themes, or unrelated topics.",
            ),
        ),
        "b_adds_new_substantive_info": Noul(
            instructions="Compared to `article_a`, does `article_b` appear to add meaningful new facts, technical depth, original reporting, or a distinct analytical perspective?",
            criteria=NoulCriteria(
                true="Adds distinct facts, deeper analysis, different source perspective, or complementary context beyond `article_a`.",
                false="Merely repeats or summarizes the exact same facts already present in `article_a`.",
            ),
        ),
        "insufficient_evidence": Noul(
            instructions="Is the provided information for `article_a` and `article_b` too sparse to judge whether they are duplicates?",
            criteria=NoulCriteria(
                true="Missing or overly vague titles/descriptions make duplicate judgment unreliable.",
                false="Titles and descriptions give clear evidence to classify the relationship.",
            ),
        ),
    }


def build_related_value_questions() -> dict[str, Noul | Score]:
    """Directed related-article evaluation (`article_a` = anchor read, `article_b` = candidate next read)."""
    return {
        "topical_relevance": Score(
            instructions="How strongly relevant is `article_b` as a follow-up read for someone who just read `article_a`?",
            criteria=[
                "Unrelated topic or mismatched context.",
                "Loosely adjacent topic with weak connection.",
                "Clearly related subject matter or shared themes.",
                "Directly deepens, extends, or complements the core ideas of `article_a`.",
            ],
        ),
        "adds_new_perspective_or_depth": Noul(
            instructions="Does `article_b` provide new facts, deeper explanation, or a complementary perspective beyond repeating `article_a`?",
            criteria=NoulCriteria(
                true="Offers new angles, deeper technical/historical context, or distinct reporting.",
                false="Repeats the same story or offers no meaningful incremental insight.",
            ),
        ),
        "is_substantive_duplicate": Noul(
            instructions="Is `article_b` essentially a duplicate or syndication of `article_a`?",
            criteria=NoulCriteria(
                true="Substantially the same article or near-identical rewrite of `article_a`.",
                false="A distinct piece worth reading separately from `article_a`.",
            ),
        ),
    }


def build_personalized_rerank_questions() -> dict[str, Noul | Score]:
    """Selective personalized reranking on anonymized topic/depth profile (ZERO PII or user_id)."""
    return {
        "matches_reader_interests": Score(
            instructions="How well does `candidate` match the anonymized `reader_profile` topics and preferred reading depth?",
            criteria=[
                "Unrelated to reader interests or low-value filler.",
                "Weak or tangential match to reader interests.",
                "Good match to reader interests with solid editorial quality.",
                "Strong match to reader interests, preferred depth, and high reading value.",
            ],
        ),
        "appropriate_depth": Noul(
            instructions="Does `candidate` match the analytical depth preferred in `reader_profile`?",
            criteria=NoulCriteria(
                true="Matches the reader's preferred depth (introductory, practitioner, or deep analysis).",
                false="Too shallow or misaligned with the reader's preferred depth.",
            ),
        ),
    }
