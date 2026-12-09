import re
from dataclasses import dataclass
from typing import Any

from apps.extraction.locators import LOCATOR_ANY_RE as LOCATOR_ID_RE
from apps.extraction.locators import resolve_locator_alias

INLINE_CITATION_RE = re.compile(r"\[(\d+)\]")

ALLOWED_EVIDENCE_KINDS = frozenset({"in_article", "external_retrieval", "general_context"})
EXTERNAL_EVIDENCE_KINDS = frozenset({"external_retrieval", "general_context"})

DEFAULT_EXTERNAL_DISCLAIMER = "External context outside this article"
ARTICLE_ONLY_DECLINE_EN = (
    "This article does not contain information to answer this question. "
    "Enable external context if you would like broader background outside the article."
)
ARTICLE_ONLY_DECLINE_ZH = (
    "本文未包含回答该问题所需的信息。如需获取文章之外的背景知识，请开启外部上下文。"
)


@dataclass(frozen=True)
class GroundedAnswer:
    content_markdown: str
    answer_sections: list[dict[str, Any]]
    citations: list[dict[str, Any]]
    external_sources: list[dict[str, Any]]
    verification_status: str
    stripped_citation_count: int


def _normalize_for_match(text: str) -> str:
    lowered = text.lower().strip()
    lowered = re.sub(r"[^\w\u4e00-\u9fff]+", " ", lowered)
    return re.sub(r"\s+", " ", lowered).strip()


def _snippet_matches_block(snippet: str, block_text: str) -> bool:
    """Verify quoted_snippet actually appears in (or strongly overlaps) the target block text."""
    norm_snippet = _normalize_for_match(snippet)
    norm_block = _normalize_for_match(block_text)
    if not norm_snippet:
        return True
    if not norm_block:
        return False
    if norm_snippet in norm_block:
        return True

    # Token overlap fallback for minor punctuation/truncation differences
    snippet_tokens = [tok for tok in norm_snippet.split(" ") if len(tok) >= 2]
    if not snippet_tokens:
        return norm_snippet in norm_block
    block_token_set = set(norm_block.split(" "))
    matched = sum(1 for tok in snippet_tokens if tok in block_token_set)
    return (matched / len(snippet_tokens)) >= 0.6


def _rewrite_inline_markers(
    markdown: str,
    old_to_new: dict[int, int],
    *,
    allow_citations: bool,
) -> tuple[str, list[int], int]:
    """Rewrite [k] markers to re-indexed valid citations or strip invalid ones."""
    used_new_indices: list[int] = []
    stripped_in_text = 0

    def _replace(match: re.Match[str]) -> str:
        nonlocal stripped_in_text
        old_idx = int(match.group(1))
        if not allow_citations:
            stripped_in_text += 1
            return ""
        new_idx = old_to_new.get(old_idx)
        if new_idx is None:
            stripped_in_text += 1
            return ""
        if new_idx not in used_new_indices:
            used_new_indices.append(new_idx)
        return f"[{new_idx}]"

    rewritten = INLINE_CITATION_RE.sub(_replace, markdown)
    rewritten = re.sub(r"[ \t]{2,}", " ", rewritten)
    rewritten = re.sub(r" ([.,;:!?])", r"\1", rewritten).strip()
    return rewritten, used_new_indices, stripped_in_text


def run_citation_grounding_gate(
    *,
    valid_blocks: dict[str, str],
    raw_sections: list[dict[str, Any]],
    raw_citations: list[dict[str, Any]],
    raw_external_sources: list[dict[str, Any]],
    allow_external_context: bool = True,
    response_language: str = "en",
    locator_aliases: dict[str, str] | None = None,
) -> GroundedAnswer:
    """Authoritative server-side Citation Grounding Gate (FR-003, FR-005).

    Guarantees:
    1. 100% of returned CitationClaim items resolve to a real locator_id in valid_blocks
       (including sidecar `locator_aliases`) and pass quote/passage alignment checks (`verified: True`).
    2. Hallucinated, malformed, cross-article, or misquoted citations are stripped from
       both `citations[]` and inline `[k]` markers, counted in `stripped_citation_count`,
       and flagged via `unverified_flag` and `verification_status = "stripped_invalid"`.
    3. Strict separation between `in_article` evidence and `external_retrieval` /
       `general_context` evidence; external sections are completely removed when
       `allow_external_context=False`.
    """
    verified_citations: list[dict[str, Any]] = []
    old_to_new: dict[int, int] = {}
    stripped_citations_count = 0
    seen_old_indices: set[int] = set()

    for raw_cit in raw_citations:
        raw_idx = raw_cit.get("citation_index")
        if not isinstance(raw_idx, int) or raw_idx < 1:
            stripped_citations_count += 1
            continue
        if raw_idx in seen_old_indices:
            stripped_citations_count += 1
            continue
        seen_old_indices.add(raw_idx)

        raw_locator_id = str(raw_cit.get("locator_id") or "").strip()
        locator_id = resolve_locator_alias(raw_locator_id, locator_aliases)
        if not LOCATOR_ID_RE.match(locator_id) or locator_id not in valid_blocks:
            stripped_citations_count += 1
            continue

        block_text = valid_blocks[locator_id]
        snippet = str(raw_cit.get("quoted_snippet") or "").strip()
        if snippet and not _snippet_matches_block(snippet, block_text):
            stripped_citations_count += 1
            continue

        if not snippet:
            snippet = block_text[:240].strip()

        new_idx = len(verified_citations) + 1
        old_to_new[raw_idx] = new_idx
        verified_citations.append(
            {
                "citation_index": new_idx,
                "locator_id": locator_id,
                "evidence_kind": "in_article",
                "quoted_snippet": snippet[:1000],
                "verified": True,
            }
        )

    sanitized_external_sources: list[dict[str, Any]] = []
    ext_old_to_new: dict[int, int] = {}
    if allow_external_context:
        for raw_ext in raw_external_sources:
            ext_kind = str(raw_ext.get("evidence_kind") or "general_context")
            if ext_kind not in EXTERNAL_EVIDENCE_KINDS:
                ext_kind = "general_context"
            raw_ref_idx = raw_ext.get("ref_index")
            new_ref_idx = len(sanitized_external_sources) + 1
            if isinstance(raw_ref_idx, int) and raw_ref_idx >= 1:
                ext_old_to_new[raw_ref_idx] = new_ref_idx
            sanitized_external_sources.append(
                {
                    "ref_index": new_ref_idx,
                    "evidence_kind": ext_kind,
                    "title": str(raw_ext.get("title") or "External Background Context").strip(),
                    "url": raw_ext.get("url") or None,
                    "domain": raw_ext.get("domain") or None,
                    "disclaimer": str(
                        raw_ext.get("disclaimer") or DEFAULT_EXTERNAL_DISCLAIMER
                    ).strip(),
                }
            )

    grounded_sections: list[dict[str, Any]] = []
    markdown_parts: list[str] = []
    extra_dangling_markers = 0

    for sec in raw_sections:
        kind = str(sec.get("evidence_kind") or "in_article").strip()
        if kind not in ALLOWED_EVIDENCE_KINDS:
            kind = "general_context"

        if kind in EXTERNAL_EVIDENCE_KINDS and not allow_external_context:
            # Strict Article-Only mode: drop external knowledge sections completely.
            continue

        raw_body = str(sec.get("body_markdown") or "").strip()
        if not raw_body:
            continue

        raw_cit_indices = [
            idx for idx in (sec.get("citation_indices") or []) if isinstance(idx, int)
        ]
        raw_ext_indices = [
            idx for idx in (sec.get("external_ref_indices") or []) if isinstance(idx, int)
        ]

        if kind == "in_article":
            rewritten_body, inline_new_indices, stripped_markers = _rewrite_inline_markers(
                raw_body, old_to_new, allow_citations=True
            )
            # Track markers that weren't even declared in raw_citations
            declared_invalid = sum(1 for i in raw_cit_indices if i not in old_to_new)
            unregistered_markers = sum(
                1
                for m in INLINE_CITATION_RE.finditer(raw_body)
                if int(m.group(1)) not in seen_old_indices
            )
            extra_dangling_markers += unregistered_markers

            mapped_indices: list[int] = []
            for idx in raw_cit_indices:
                mapped = old_to_new.get(idx)
                if mapped is not None and mapped not in mapped_indices:
                    mapped_indices.append(mapped)
            for idx in inline_new_indices:
                if idx not in mapped_indices:
                    mapped_indices.append(idx)

            section_unverified = (stripped_markers > 0) or (declared_invalid > 0)
            grounded_sections.append(
                {
                    "evidence_kind": "in_article",
                    "body_markdown": rewritten_body,
                    "citation_indices": mapped_indices,
                    "external_ref_indices": [],
                    "unverified_flag": section_unverified,
                }
            )
            if rewritten_body:
                markdown_parts.append(rewritten_body)
        else:
            # External knowledge / retrieval section MUST NEVER carry in-article citations
            rewritten_body, _, stripped_markers = _rewrite_inline_markers(
                raw_body, {}, allow_citations=False
            )
            if stripped_markers > 0:
                extra_dangling_markers += stripped_markers

            mapped_ext: list[int] = []
            for idx in raw_ext_indices:
                mapped = ext_old_to_new.get(idx)
                if mapped is not None and mapped not in mapped_ext:
                    mapped_ext.append(mapped)

            grounded_sections.append(
                {
                    "evidence_kind": kind,
                    "body_markdown": rewritten_body,
                    "citation_indices": [],
                    "external_ref_indices": mapped_ext,
                    "unverified_flag": False,
                }
            )
            if rewritten_body:
                markdown_parts.append(rewritten_body)

    total_stripped = stripped_citations_count + extra_dangling_markers

    if not grounded_sections and not allow_external_context:
        decline_text = (
            ARTICLE_ONLY_DECLINE_ZH
            if response_language.lower().startswith("zh")
            else ARTICLE_ONLY_DECLINE_EN
        )
        grounded_sections.append(
            {
                "evidence_kind": "in_article",
                "body_markdown": decline_text,
                "citation_indices": [],
                "external_ref_indices": [],
                "unverified_flag": False,
            }
        )
        markdown_parts.append(decline_text)

    if total_stripped > 0:
        verification_status = "stripped_invalid"
    elif verified_citations:
        verification_status = "all_verified"
    else:
        verification_status = "no_citations"

    return GroundedAnswer(
        content_markdown="\n\n".join(markdown_parts),
        answer_sections=grounded_sections,
        citations=verified_citations,
        external_sources=sanitized_external_sources,
        verification_status=verification_status,
        stripped_citation_count=total_stripped,
    )
