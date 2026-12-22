"""Canonical Markdown-First Content Architecture (`markdown_v1`) parser, serializer, and verifier.

Built strictly on permissive MIT dependencies (`markdown-it-py`, `mdit-py-plugins`, `markdownify`)
with zero GPLv3 libraries. Conforms byte-for-byte to `evals/markdown-v1-conformance.json` across
Cloudflare Edge (`markdown-it`), Django (`markdown-it-py`), and iOS (`swift-markdown`).
"""

from __future__ import annotations

import hashlib
import re
from typing import Any
from urllib.parse import urljoin, urlsplit

from markdown_it import MarkdownIt
from markdown_it.token import Token
from mdit_py_plugins.dollarmath import dollarmath_plugin
from mdit_py_plugins.footnote import footnote_plugin

from apps.extraction.locators import (
    ALLOWED_BLOCK_TYPES,
    LOCATOR_ANY_RE,
    make_block_locator,
)

CONTENT_FORMAT_JSON_V1 = "json_v1"
CONTENT_FORMAT_MARKDOWN_V1 = "markdown_v1"
MARKDOWN_V1_DIALECT = "gfm+math+footnotes+controlled-html"
MARKDOWN_V1_OFFSET_ENCODING = "utf16"

SAFE_LINK_SCHEMES = frozenset({"http", "https", "mailto"})
SAFE_MEDIA_SCHEMES = frozenset({"http", "https"})
MATH_FENCE_LANGUAGES = frozenset({"math", "latex", "tex"})

_CONTROL_CHAR_RE = re.compile(r"[\x00-\x1f\x7f]")
_LEADING_LIST_MARKER_RE = re.compile(r"^(\s*)([-+*])(\s+)")
_LEADING_ORDERED_LIST_RE = re.compile(r"^(\s*)(\d+)([.)])(\s+)")
_LEADING_RULE_RE = re.compile(r"^(\s*)(-{2,}|={2,})(\s*)$")
_HTML_REMOVE_TAGS = (
    "head",
    "title",
    "script",
    "style",
    "noscript",
    "iframe",
    "svg",
    "canvas",
    "form",
    "button",
    "object",
    "embed",
)
_ZWSP_PLACEHOLDER = "\u200b"


def sha256_text(text: str) -> str:
    """Compute canonical lowercase hex SHA-256 over UTF-8 text."""
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def utf16_len(text: str) -> int:
    """Exact UTF-16 code-unit length matching Swift `String.utf16.count` and JS `String.length`."""
    return len(text.encode("utf-16-le")) // 2


def sanitize_href(href: str | None) -> str | None:
    """Allow ONLY `http:`, `https:`, and `mailto:` links; fail-closed on `javascript:`/`data:`."""
    if not href:
        return None
    cleaned = _CONTROL_CHAR_RE.sub("", str(href).strip())
    if not cleaned:
        return None
    parsed = urlsplit(cleaned)
    if parsed.scheme.lower() not in SAFE_LINK_SCHEMES:
        return None
    if parsed.scheme.lower() in {"http", "https"} and not parsed.netloc:
        return None
    return cleaned


def _sanitize_media_url(src: str | None) -> str | None:
    if not src:
        return None
    cleaned = _CONTROL_CHAR_RE.sub("", str(src).strip())
    if not cleaned:
        return None
    parsed = urlsplit(cleaned)
    if parsed.scheme.lower() not in SAFE_MEDIA_SCHEMES or not parsed.netloc:
        return None
    return cleaned


def validate_utf16_range(plain_text: str, start: int, end: int) -> bool:
    """Validate that `[start, end]` is a well-formed UTF-16 code-unit range on valid boundaries."""
    if isinstance(start, bool) or isinstance(end, bool):
        return False
    if not isinstance(start, int) or not isinstance(end, int):
        return False
    total = utf16_len(plain_text)
    if start < 0 or end < start or end > total:
        return False
    raw = plain_text.encode("utf-16-le")
    try:
        raw[: start * 2].decode("utf-16-le")
        raw[start * 2 : end * 2].decode("utf-16-le")
        raw[end * 2 :].decode("utf-16-le")
    except UnicodeDecodeError:
        return False
    return True


def verify_text_quote_selector(
    plain_text: str,
    quote: str,
    prefix: str = "",
    suffix: str = "",
) -> dict[str, Any]:
    """W3C Web Annotation TextQuoteSelector verifier — strictly fail-closed on ambiguity.

    Never silently re-anchors when multiple matches exist or prefix/suffix context disagrees.
    Returns UTF-16 `start`/`end` offsets only on a unique verified match.
    """
    if not quote:
        return {
            "status": "not_found",
            "matched": False,
            "match_count": 0,
            "start": None,
            "end": None,
            "reason": "empty_quote",
        }

    positions: list[int] = []
    search_from = 0
    while True:
        idx = plain_text.find(quote, search_from)
        if idx == -1:
            break
        positions.append(idx)
        search_from = idx + 1

    if not positions:
        return {
            "status": "not_found",
            "matched": False,
            "match_count": 0,
            "start": None,
            "end": None,
            "reason": "quote_not_found",
        }

    def _matches_context(idx: int) -> bool:
        if prefix and not plain_text[:idx].endswith(prefix):
            return False
        if suffix and not plain_text[idx + len(quote) :].startswith(suffix):
            return False
        return True

    filtered = [idx for idx in positions if _matches_context(idx)]

    if len(filtered) == 0:
        return {
            "status": "context_mismatch",
            "matched": False,
            "match_count": 0,
            "start": None,
            "end": None,
            "reason": "context_mismatch",
        }

    if len(filtered) > 1:
        return {
            "status": "ambiguous",
            "matched": False,
            "match_count": len(filtered),
            "start": None,
            "end": None,
            "reason": "ambiguous_multiple_matches",
        }

    match_idx = filtered[0]
    start_u16 = utf16_len(plain_text[:match_idx])
    end_u16 = start_u16 + utf16_len(quote)
    return {
        "status": "verified",
        "matched": True,
        "match_count": 1,
        "start": start_u16,
        "end": end_u16,
        "reason": None,
    }


def _create_markdown_parser() -> MarkdownIt:
    """Create a canonical CommonMark + GFM + display-math + footnote `MarkdownIt` parser."""
    md = (
        MarkdownIt("commonmark", {"html": False})
        .enable(["table", "strikethrough"])
        .use(dollarmath_plugin, double_inline=False, allow_labels=False)
        .use(footnote_plugin)
        .disable("math_inline")
    )
    # Allow tokenization of all link destinations so our own strict `sanitize_href`
    # keeps anchor text while stripping unsafe schemes (`javascript:`, `data:`) from `rich_spans`.
    md.validateLink = lambda _url: True  # type: ignore[method-assign]
    return md


_MD_PARSER = _create_markdown_parser()


def _build_line_utf16_offsets(normalized_md: str) -> list[int]:
    """Return UTF-16 starting offset of each 0-indexed line plus sentinel end offset."""
    offsets: list[int] = [0]
    cursor = 0
    for line in normalized_md.split("\n"):
        cursor += utf16_len(line) + 1  # +1 for '\n'
        offsets.append(cursor)
    total = utf16_len(normalized_md)
    offsets[-1] = total
    return offsets


def _map_to_utf16_bounds(
    token_map: list[int] | None, line_offsets: list[int], total_utf16: int
) -> tuple[int, int]:
    if not token_map or len(token_map) < 2:
        return 0, 0
    start_line, end_line = token_map[0], token_map[1]
    start_idx = max(0, min(start_line, len(line_offsets) - 1))
    end_idx = max(start_idx, min(end_line, len(line_offsets) - 1))
    md_start = line_offsets[start_idx]
    md_end = min(total_utf16, line_offsets[end_idx])
    return md_start, md_end


def _extract_inline(
    children: list[Token] | None,
    *,
    base_utf16: int = 0,
) -> tuple[str, list[dict[str, Any]]]:
    """Flatten `markdown-it` inline tokens into rendered `plain_text` and UTF-16 `rich_spans`."""
    if not children:
        return "", []

    parts: list[str] = []
    spans: list[dict[str, Any]] = []
    stack: list[tuple[str, int, str | None]] = []
    cursor = base_utf16

    def _append(fragment: str) -> None:
        nonlocal cursor
        if not fragment:
            return
        parts.append(fragment)
        cursor += utf16_len(fragment)

    for tok in children:
        ttype = tok.type
        if ttype == "text":
            _append(tok.content)
        elif ttype == "code_inline":
            start = cursor
            _append(tok.content)
            end = cursor
            if end > start:
                spans.append({"start": start, "end": end, "kind": "code", "href": None})
        elif ttype == "softbreak":
            _append(" ")
        elif ttype == "hardbreak":
            _append("\n")
        elif ttype == "strong_open":
            stack.append(("bold", cursor, None))
        elif ttype == "strong_close":
            for idx in range(len(stack) - 1, -1, -1):
                if stack[idx][0] == "bold":
                    kind, start, href = stack.pop(idx)
                    if cursor > start:
                        spans.append({"start": start, "end": cursor, "kind": kind, "href": href})
                    break
        elif ttype == "em_open":
            stack.append(("italic", cursor, None))
        elif ttype == "em_close":
            for idx in range(len(stack) - 1, -1, -1):
                if stack[idx][0] == "italic":
                    kind, start, href = stack.pop(idx)
                    if cursor > start:
                        spans.append({"start": start, "end": cursor, "kind": kind, "href": href})
                    break
        elif ttype == "s_open":
            stack.append(("strike", cursor, None))
        elif ttype == "s_close":
            for idx in range(len(stack) - 1, -1, -1):
                if stack[idx][0] == "strike":
                    kind, start, href = stack.pop(idx)
                    if cursor > start:
                        spans.append({"start": start, "end": cursor, "kind": kind, "href": href})
                    break
        elif ttype == "link_open":
            safe_href = sanitize_href(tok.attrGet("href"))
            stack.append(("link", cursor, safe_href))
        elif ttype == "link_close":
            for idx in range(len(stack) - 1, -1, -1):
                if stack[idx][0] == "link":
                    kind, start, href = stack.pop(idx)
                    if href is not None and cursor > start:
                        spans.append({"start": start, "end": cursor, "kind": kind, "href": href})
                    break
        elif ttype == "image":
            alt_text = _extract_image_alt(tok)
            _append(alt_text)
        elif ttype == "footnote_ref":
            label = str((tok.meta or {}).get("label") or (tok.meta or {}).get("id", "")).strip()
            if label:
                _append(f"[^{label}]")
        elif ttype == "math_inline":
            _append(tok.content)
        elif ttype == "html_inline":
            # html=False prevents untrusted HTML injection; never execute or emit raw markup.
            pass

    spans.sort(key=lambda s: (s["start"], s["end"], s["kind"]))
    return "".join(parts), spans


def _extract_image_alt(img_token: Token) -> str:
    if img_token.children:
        alt, _ = _extract_inline(img_token.children)
        if alt:
            return alt
    return str(img_token.content or img_token.attrGet("alt") or "")


def _detect_standalone_image(inline_token: Token) -> tuple[str, str] | None:
    """Return `(src, alt)` if an inline token contains solely a single safe image (or linked image)."""
    children = inline_token.children or []
    meaningful = [
        c for c in children if not (c.type == "text" and not c.content.strip())
    ]
    img_tok: Token | None = None
    if len(meaningful) == 1 and meaningful[0].type == "image":
        img_tok = meaningful[0]
    elif (
        len(meaningful) == 3
        and meaningful[0].type == "link_open"
        and meaningful[1].type == "image"
        and meaningful[2].type == "link_close"
    ):
        img_tok = meaningful[1]

    if img_tok is not None:
        src = _sanitize_media_url(img_tok.attrGet("src"))
        if src:
            return src, _extract_image_alt(img_tok).strip()
    return None


def _parse_alignment(style_attr: str | None) -> str:
    if not style_attr:
        return "left"
    lowered = style_attr.lower()
    if "center" in lowered:
        return "center"
    if "right" in lowered:
        return "right"
    return "left"


def _safe_table_cell_http_href(href: str | None) -> str | None:
    if not href:
        return None
    cleaned = _CONTROL_CHAR_RE.sub("", str(href).strip())
    if not cleaned or len(cleaned) > 2048:
        return None
    parsed = urlsplit(cleaned)
    scheme = parsed.scheme.lower()
    if scheme not in {"http", "https"} or not parsed.hostname or parsed.username or parsed.password:
        return None
    return cleaned


def _parse_table_tokens(
    tokens: list[Token], start_idx: int
) -> tuple[dict[str, Any], int]:
    headers: list[str] = []
    rows: list[list[str]] = []
    alignments: list[str] = []
    link_cells: list[dict[str, Any]] = []
    in_thead = False
    current_row: list[str] = []
    idx = start_idx + 1
    table_map = tokens[start_idx].map

    while idx < len(tokens):
        tok = tokens[idx]
        if tok.type == "table_close":
            idx += 1
            break
        if tok.type == "thead_open":
            in_thead = True
        elif tok.type == "thead_close":
            in_thead = False
        elif tok.type == "tr_open":
            current_row = []
        elif tok.type == "tr_close":
            if in_thead and not headers:
                headers = current_row
            else:
                rows.append(current_row)
            current_row = []
        elif tok.type in {"th_open", "td_open"}:
            if in_thead:
                alignments.append(_parse_alignment(tok.attrGet("style")))
        elif tok.type == "inline":
            cell_text, cell_spans = _extract_inline(tok.children)
            trimmed = cell_text.strip()
            leading_chars = len(cell_text) - len(cell_text.lstrip())
            start_trim_u16 = utf16_len(cell_text[:leading_chars])
            trimmed_u16_len = utf16_len(trimmed)
            trimmed_u16_bytes = trimmed.encode("utf-16-le")
            row_idx = 0 if (in_thead and not headers) else len(rows) + (1 if headers else 0)
            col_idx = len(current_row)
            cell_links: list[dict[str, Any]] = []
            for span in cell_spans:
                if span.get("kind") != "link":
                    continue
                href = _safe_table_cell_http_href(span.get("href"))
                s_start = max(0, int(span["start"]) - start_trim_u16)
                s_end = min(trimmed_u16_len, int(span["end"]) - start_trim_u16)
                if not href or s_end <= s_start:
                    continue
                if cell_links and s_start < cell_links[-1]["end"]:
                    continue
                try:
                    visible = trimmed_u16_bytes[s_start * 2 : s_end * 2].decode("utf-16-le")
                except UnicodeDecodeError:
                    continue
                if not visible.strip():
                    continue
                cell_links.append(
                    {
                        "id": f"r{row_idx}c{col_idx}a{len(cell_links)}",
                        "start": s_start,
                        "end": s_end,
                        "href": href,
                    }
                )
            if cell_links:
                link_cells.append({"row": row_idx, "column": col_idx, "links": cell_links})
            current_row.append(trimmed)
        idx += 1

    all_rows = ([headers] if headers else []) + rows
    plain_text = "\n".join(" | ".join(r) for r in all_rows)
    media_meta: dict[str, Any] = {
        "headers": headers,
        "rows": rows,
        "alignments": alignments or ["left"] * len(headers),
    }
    if link_cells:
        media_meta["cell_links_v1"] = link_cells
    return (
        {
            "block_type": "table",
            "level": None,
            "plain_text": plain_text,
            "media_ref": None,
            "rich_spans": [],
            "media_meta": media_meta,
            "_map": table_map,
        },
        idx,
    )


def _parse_blockquote_tokens(
    tokens: list[Token], start_idx: int
) -> tuple[dict[str, Any] | None, int]:
    bq_map = tokens[start_idx].map
    depth = 1
    idx = start_idx + 1
    para_texts: list[str] = []
    merged_spans: list[dict[str, Any]] = []
    cursor_u16 = 0

    while idx < len(tokens) and depth > 0:
        tok = tokens[idx]
        if tok.type == "blockquote_open":
            depth += 1
        elif tok.type == "blockquote_close":
            depth -= 1
        elif tok.type == "inline":
            if para_texts:
                cursor_u16 += 1  # '\n' separator
            text, spans = _extract_inline(tok.children, base_utf16=cursor_u16)
            para_texts.append(text)
            merged_spans.extend(spans)
            cursor_u16 += utf16_len(text)
        elif tok.type in {"fence", "code_block"}:
            code_text = tok.content[:-1] if tok.content.endswith("\n") else tok.content
            if para_texts:
                cursor_u16 += 1
            para_texts.append(code_text)
            cursor_u16 += utf16_len(code_text)
        idx += 1

    merged_spans.sort(key=lambda s: (s["start"], s["end"], s["kind"]))
    plain_text = "\n".join(para_texts)
    if not plain_text and not para_texts:
        return None, idx
    return (
        {
            "block_type": "blockquote",
            "level": None,
            "plain_text": plain_text,
            "media_ref": None,
            "rich_spans": merged_spans,
            "media_meta": None,
            "_map": bq_map,
        },
        idx,
    )


def _parse_list_tokens(
    tokens: list[Token], start_idx: int, list_depth: int, out_blocks: list[dict[str, Any]]
) -> int:
    """Walk `bullet_list_open` / `ordered_list_open` emitting nested `list_item` blocks in doc order."""
    open_type = tokens[start_idx].type
    close_type = "bullet_list_close" if open_type == "bullet_list_open" else "ordered_list_close"
    idx = start_idx + 1

    while idx < len(tokens):
        tok = tokens[idx]
        if tok.type == close_type:
            return idx + 1
        if tok.type == "list_item_open":
            item_map = tok.map
            idx += 1
            own_texts: list[str] = []
            own_spans: list[dict[str, Any]] = []
            cursor_u16 = 0
            flushed_own = False

            def _flush_own() -> None:
                nonlocal flushed_own
                if own_texts:
                    own_spans.sort(key=lambda s: (s["start"], s["end"], s["kind"]))
                    out_blocks.append(
                        {
                            "block_type": "list_item",
                            "level": list_depth,
                            "plain_text": "\n".join(own_texts),
                            "media_ref": None,
                            "rich_spans": list(own_spans),
                            "media_meta": None,
                            "_map": item_map,
                        }
                    )
                    own_texts.clear()
                    own_spans.clear()
                    flushed_own = True

            while idx < len(tokens):
                inner = tokens[idx]
                if inner.type == "list_item_close":
                    _flush_own()
                    idx += 1
                    break
                if inner.type in {"bullet_list_open", "ordered_list_open"}:
                    _flush_own()
                    idx = _parse_list_tokens(tokens, idx, list_depth + 1, out_blocks)
                    continue
                if inner.type == "inline":
                    if own_texts:
                        cursor_u16 += 1
                    text, spans = _extract_inline(inner.children, base_utf16=cursor_u16)
                    own_texts.append(text)
                    own_spans.extend(spans)
                    cursor_u16 += utf16_len(text)
                elif inner.type == "blockquote_open":
                    _flush_own()
                    bq_block, idx = _parse_blockquote_tokens(tokens, idx)
                    if bq_block is not None:
                        out_blocks.append(bq_block)
                    continue
                elif inner.type == "table_open":
                    _flush_own()
                    tbl_block, idx = _parse_table_tokens(tokens, idx)
                    out_blocks.append(tbl_block)
                    continue
                elif inner.type in {"fence", "code_block"}:
                    _flush_own()
                    out_blocks.append(_parse_code_or_math_token(inner))
                idx += 1
            if not flushed_own:
                _flush_own()
            continue
        idx += 1
    return idx


def _parse_code_or_math_token(tok: Token) -> dict[str, Any]:
    code_text = tok.content[:-1] if tok.content.endswith("\n") else tok.content
    info_str = (tok.info or "").strip()
    lang = info_str.split()[0].lower() if info_str else ""
    if tok.type == "fence" and lang in MATH_FENCE_LANGUAGES:
        return {
            "block_type": "formula",
            "level": None,
            "plain_text": code_text.strip(),
            "media_ref": None,
            "rich_spans": [],
            "media_meta": {"language": lang},
            "_map": tok.map,
        }
    return {
        "block_type": "code",
        "level": None,
        "plain_text": code_text,
        "media_ref": None,
        "rich_spans": [],
        "media_meta": {"language": lang} if lang else None,
        "_map": tok.map,
    }


def _walk_top_level_tokens(tokens: list[Token]) -> list[dict[str, Any]]:
    raw_blocks: list[dict[str, Any]] = []
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        ttype = tok.type

        if ttype == "heading_open":
            level = int(tok.tag[1]) if tok.tag.startswith("h") and tok.tag[1:].isdigit() else 1
            h_map = tok.map
            idx += 1
            plain_text = ""
            rich_spans: list[dict[str, Any]] = []
            while idx < len(tokens) and tokens[idx].type != "heading_close":
                if tokens[idx].type == "inline":
                    plain_text, rich_spans = _extract_inline(tokens[idx].children)
                idx += 1
            raw_blocks.append(
                {
                    "block_type": "heading",
                    "level": level,
                    "plain_text": plain_text,
                    "media_ref": None,
                    "rich_spans": rich_spans,
                    "media_meta": None,
                    "_map": h_map,
                }
            )
            idx += 1
            continue

        if ttype == "paragraph_open":
            p_map = tok.map
            idx += 1
            inline_tok: Token | None = None
            while idx < len(tokens) and tokens[idx].type != "paragraph_close":
                if tokens[idx].type == "inline":
                    inline_tok = tokens[idx]
                idx += 1
            idx += 1
            if inline_tok is None:
                continue

            img_info = _detect_standalone_image(inline_tok)
            if img_info is not None:
                src, alt_text = img_info
                raw_blocks.append(
                    {
                        "block_type": "image",
                        "level": None,
                        "plain_text": alt_text,
                        "media_ref": src,
                        "rich_spans": [],
                        "media_meta": None,
                        "_map": p_map,
                    }
                )
                continue

            raw_inline = (inline_tok.content or "").strip()
            if raw_inline.startswith("$$") and raw_inline.endswith("$$") and len(raw_inline) > 4:
                raw_blocks.append(
                    {
                        "block_type": "formula",
                        "level": None,
                        "plain_text": raw_inline[2:-2].strip(),
                        "media_ref": None,
                        "rich_spans": [],
                        "media_meta": None,
                        "_map": p_map,
                    }
                )
                continue

            plain_text, rich_spans = _extract_inline(inline_tok.children)
            raw_blocks.append(
                {
                    "block_type": "paragraph",
                    "level": None,
                    "plain_text": plain_text,
                    "media_ref": None,
                    "rich_spans": rich_spans,
                    "media_meta": None,
                    "_map": p_map,
                }
            )
            continue

        if ttype == "blockquote_open":
            bq_block, idx = _parse_blockquote_tokens(tokens, idx)
            if bq_block is not None:
                raw_blocks.append(bq_block)
            continue

        if ttype in {"bullet_list_open", "ordered_list_open"}:
            idx = _parse_list_tokens(tokens, idx, 1, raw_blocks)
            continue

        if ttype in {"fence", "code_block"}:
            raw_blocks.append(_parse_code_or_math_token(tok))
            idx += 1
            continue

        if ttype == "math_block":
            raw_blocks.append(
                {
                    "block_type": "formula",
                    "level": None,
                    "plain_text": (tok.content or "").strip(),
                    "media_ref": None,
                    "rich_spans": [],
                    "media_meta": None,
                    "_map": tok.map,
                }
            )
            idx += 1
            continue

        if ttype == "table_open":
            tbl_block, idx = _parse_table_tokens(tokens, idx)
            raw_blocks.append(tbl_block)
            continue

        if ttype == "hr":
            raw_blocks.append(
                {
                    "block_type": "divider",
                    "level": None,
                    "plain_text": "",
                    "media_ref": None,
                    "rich_spans": [],
                    "media_meta": None,
                    "_map": tok.map,
                }
            )
            idx += 1
            continue

        if ttype in {"footnote_block_open", "footnote_block_close", "footnote_open", "footnote_close", "footnote_anchor"}:
            idx += 1
            continue

        idx += 1

    return raw_blocks


def parse_markdown_to_canonical_document(
    markdown_body: str,
    sidecar: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Parse canonical `markdown_v1` (+ optional minimal sidecar) into deterministic blocks & sidecar.

    NEVER stores duplicate `plain_text` in `sidecar["blocks"]`.
    """
    normalized_md = (markdown_body or "").replace("\r\n", "\n").replace("\r", "\n")
    content_sha = sha256_text(normalized_md)
    line_offsets = _build_line_utf16_offsets(normalized_md)
    total_u16 = utf16_len(normalized_md)

    tokens = _MD_PARSER.parse(normalized_md)
    parsed_blocks = _walk_top_level_tokens(tokens)

    sidecar_by_pos: dict[int, dict[str, Any]] = {}
    locator_aliases: dict[str, str] = {}
    if isinstance(sidecar, dict):
        raw_aliases = sidecar.get("locator_aliases")
        if isinstance(raw_aliases, dict):
            for k, v in raw_aliases.items():
                if isinstance(k, str) and isinstance(v, str) and k and v:
                    locator_aliases[k] = v
        for sb in sidecar.get("blocks") or []:
            if isinstance(sb, dict) and sb.get("position") is not None:
                sidecar_by_pos[int(sb["position"])] = sb

    canonical_blocks: list[dict[str, Any]] = []
    sidecar_blocks: list[dict[str, Any]] = []

    for pos, raw in enumerate(parsed_blocks):
        block_type = str(raw["block_type"])
        level: int | None = raw.get("level")
        plain_text: str = str(raw.get("plain_text") or "")
        media_ref: str | None = raw.get("media_ref")
        rich_spans: list[dict[str, Any]] = list(raw.get("rich_spans") or [])
        media_meta: dict[str, Any] | None = (
            dict(raw["media_meta"]) if isinstance(raw.get("media_meta"), dict) else None
        )
        caption: str | None = None
        alt: str | None = None
        legacy_locator_id: str | None = None
        pinned_locator_id: str | None = None

        sb = sidecar_by_pos.get(pos)
        if sb is not None:
            raw_type = block_type
            sb_type = sb.get("block_type")
            if raw_type != "table" and isinstance(sb_type, str) and sb_type in ALLOWED_BLOCK_TYPES:
                block_type = sb_type

            if sb.get("level") is not None and block_type in {"heading", "list_item"}:
                level = int(sb["level"])

            if (
                sb.get("media_ref") is not None
                and block_type in {"image", "cover", "video", "tweet"}
            ):
                media_ref = str(sb["media_ref"])

            if sb.get("caption") is not None:
                caption = str(sb["caption"])
                if block_type in {"cover", "image", "video"} and (
                    not plain_text or block_type == "cover"
                ):
                    plain_text = caption

            if sb.get("alt") is not None:
                alt = str(sb["alt"])

            if isinstance(sb.get("media_meta"), dict):
                merged_meta = dict(media_meta or {})
                if block_type == "table":
                    for k, v in sb["media_meta"].items():
                        if k not in {"headers", "rows", "alignments", "cell_links_v1"}:
                            merged_meta[k] = v
                else:
                    merged_meta.update(sb["media_meta"])
                media_meta = merged_meta

            if media_meta and media_meta.get("empty_plain_text") is True:
                plain_text = ""
                rich_spans = []
            elif plain_text == _ZWSP_PLACEHOLDER:
                plain_text = ""
                rich_spans = []

            if sb.get("legacy_v1_locator_id"):
                legacy_locator_id = str(sb["legacy_v1_locator_id"]).strip()
            elif sb.get("locator_id"):
                cand_loc = str(sb["locator_id"]).strip()
                if cand_loc:
                    pinned_locator_id = cand_loc

            # Preserve explicit sidecar rich_spans only when parsed spans are empty and sidecar spans are valid
            if (
                block_type != "table"
                and not rich_spans
                and isinstance(sb.get("rich_spans"), list)
                and sb["rich_spans"]
            ):
                validated_spans: list[dict[str, Any]] = []
                for sp in sb["rich_spans"]:
                    if not isinstance(sp, dict):
                        continue
                    s_start = sp.get("start")
                    s_end = sp.get("end")
                    s_kind = sp.get("kind")
                    if (
                        isinstance(s_start, int)
                        and isinstance(s_end, int)
                        and isinstance(s_kind, str)
                        and validate_utf16_range(plain_text, s_start, s_end)
                    ):
                        s_href = sanitize_href(sp.get("href")) if s_kind == "link" else None
                        if s_kind == "link" and s_href is None:
                            continue
                        validated_spans.append(
                            {"start": s_start, "end": s_end, "kind": s_kind, "href": s_href}
                        )
                validated_spans.sort(key=lambda s: (s["start"], s["end"], s["kind"]))
                rich_spans = validated_spans

        if plain_text == _ZWSP_PLACEHOLDER:
            plain_text = ""

        locator_seed = plain_text or (str(media_ref) if media_ref else block_type)
        computed_locator = make_block_locator(pos, locator_seed)
        if legacy_locator_id:
            locator_id = legacy_locator_id
            if computed_locator != locator_id and computed_locator not in locator_aliases:
                locator_aliases[computed_locator] = locator_id
        elif pinned_locator_id:
            locator_id = pinned_locator_id
            if computed_locator != locator_id and computed_locator not in locator_aliases:
                locator_aliases[computed_locator] = locator_id
        else:
            locator_id = computed_locator

        md_start, md_end = _map_to_utf16_bounds(raw.get("_map"), line_offsets, total_u16)

        block_entry: dict[str, Any] = {
            "locator_id": locator_id,
            "position": pos,
            "block_type": block_type,
            "level": level,
            "plain_text": plain_text,
            "media_ref": media_ref,
            "rich_spans": rich_spans,
        }
        canonical_blocks.append(block_entry)

        sb_out: dict[str, Any] = {
            "locator_id": locator_id,
            "position": pos,
            "block_type": block_type,
            "level": level,
            "md_start": md_start,
            "md_end": md_end,
            "plain_text_sha256": sha256_text(plain_text),
        }
        if media_ref is not None:
            sb_out["media_ref"] = media_ref
        if caption is not None:
            sb_out["caption"] = caption
        if alt is not None:
            sb_out["alt"] = alt
        if media_meta:
            sb_out["media_meta"] = media_meta
        if legacy_locator_id is not None:
            sb_out["legacy_v1_locator_id"] = legacy_locator_id
        # Strictly NEVER store `plain_text` inside sidecar blocks!
        sidecar_blocks.append(sb_out)

    out_sidecar: dict[str, Any] = {
        "schema_version": 1,
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "dialect": MARKDOWN_V1_DIALECT,
        "offset_encoding": MARKDOWN_V1_OFFSET_ENCODING,
        "content_sha256": content_sha,
        "blocks": sidecar_blocks,
        "locator_aliases": locator_aliases,
    }

    return {
        "schema_version": 1,
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "dialect": MARKDOWN_V1_DIALECT,
        "offset_encoding": MARKDOWN_V1_OFFSET_ENCODING,
        "markdown_body": normalized_md,
        "content_sha256": content_sha,
        "sidecar": out_sidecar,
        "blocks": canonical_blocks,
    }


def html_to_canonical_markdown(cleaned_html: str, base_url: str = "") -> dict[str, Any]:
    """Django resilience fallback: convert HTML -> GFM Markdown (via `markdownify`) -> canonical AST."""
    from bs4 import BeautifulSoup
    from markdownify import markdownify as html_to_markdown

    soup = BeautifulSoup(cleaned_html or "", "html.parser")

    for tag_name in _HTML_REMOVE_TAGS:
        for node in soup.find_all(tag_name):
            node.decompose()

    # Preserve `<math>` blocks as explicit fenced `math` code blocks before markdownify runs
    for math_node in list(soup.find_all("math")):
        formula_text = re.sub(r"\s+", " ", math_node.get_text(" ", strip=True))
        if formula_text:
            pre = soup.new_tag("pre")
            code = soup.new_tag("code", **{"class": "language-math"})
            code.string = formula_text
            pre.append(code)
            math_node.replace_with(pre)
        else:
            math_node.decompose()

    # Normalize links & resolve relative URLs; neutralize unsafe schemes (`javascript:`, `data:`)
    for a_tag in soup.find_all("a", href=True):
        raw_href = str(a_tag.get("href") or "").strip()
        resolved = urljoin(base_url, raw_href) if base_url else raw_href
        safe = sanitize_href(resolved)
        if safe is not None:
            a_tag["href"] = safe
        else:
            # Strip unsafe href while preserving anchor text
            del a_tag["href"]

    # Normalize lazy images and attach `<figcaption>` to `<img>` alt when missing
    for img_tag in list(soup.find_all("img")):
        src = ""
        for attr in ("data-src", "data-original", "data-lazy-src", "src"):
            cand = str(img_tag.get(attr) or "").strip()
            if cand and not cand.startswith("data:"):
                src = cand
                break
        resolved_src = urljoin(base_url, src) if (base_url and src) else src
        safe_src = _sanitize_media_url(resolved_src)
        if not safe_src:
            img_tag.decompose()
            continue
        img_tag["src"] = safe_src
        alt = str(img_tag.get("alt") or "").strip()
        fig = img_tag.find_parent("figure")
        if fig is not None:
            figcap = fig.find("figcaption")
            if figcap is not None:
                cap_text = re.sub(r"\s+", " ", figcap.get_text(" ", strip=True))
                if cap_text and not alt:
                    img_tag["alt"] = cap_text
                figcap.decompose()

    # Unwrap `<figure>` so standalone images sit at block level cleanly
    for fig in list(soup.find_all("figure")):
        fig.unwrap()

    # Ensure `<pre><code>` language class maps cleanly for markdownify
    def _code_lang_callback(el: Any) -> str:
        classes = el.get("class") or []
        if isinstance(classes, str):
            classes = classes.split()
        for cls in classes:
            if isinstance(cls, str) and cls.startswith("language-"):
                return cls.removeprefix("language-")
        code_child = el.find("code") if hasattr(el, "find") else None
        if code_child is not None:
            c_classes = code_child.get("class") or []
            if isinstance(c_classes, str):
                c_classes = c_classes.split()
            for cls in c_classes:
                if isinstance(cls, str) and cls.startswith("language-"):
                    return cls.removeprefix("language-")
        return ""

    md_raw = html_to_markdown(
        str(soup),
        heading_style="ATX",
        bullets="-",
        code_language_callback=_code_lang_callback,
    )
    # Collapse excessive blank lines while preserving fenced code blocks intact
    md_normalized = re.sub(r"\n{3,}", "\n\n", (md_raw or "").replace("\r\n", "\n")).strip()
    return parse_markdown_to_canonical_document(md_normalized)


# ---------------------------------------------------------------------------
# Deterministic Zero-Network v1 JSON -> markdown_v1 Converters
# ---------------------------------------------------------------------------

_MD_INLINE_ESCAPE_RE = re.compile(r"([\\`*_\[\]~<>#!|$])")


def _escape_md_inline(text: str) -> str:
    """Escape CommonMark punctuation so re-parsing yields byte-identical plain text."""
    escaped = _MD_INLINE_ESCAPE_RE.sub(r"\\\1", text)
    escaped = _LEADING_LIST_MARKER_RE.sub(r"\1\\\2\3", escaped)
    escaped = _LEADING_ORDERED_LIST_RE.sub(r"\1\2\\\3\4", escaped)
    escaped = _LEADING_RULE_RE.sub(r"\1\\\2\3", escaped)
    return escaped


def _escape_md_multiline_prose(text: str) -> str:
    """Escape prose while preserving single newlines via CommonMark hardbreaks without splitting blocks."""
    raw_lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    non_empty = [line for line in raw_lines if line != ""]
    if not non_empty:
        return _ZWSP_PLACEHOLDER
    escaped_lines = [_escape_md_inline(line) for line in non_empty]
    return "\\\n".join(escaped_lines)


def _render_inline_with_rich_spans(
    plain_text: str, rich_spans: list[dict[str, Any]] | None
) -> str:
    """Serialize non-overlapping UTF-16 `rich_spans` back into canonical Markdown inline syntax."""
    if not plain_text:
        return _ZWSP_PLACEHOLDER
    if not rich_spans:
        return _escape_md_multiline_prose(plain_text)

    # Validate spans are canonical UTF-16 offset spans and non-overlapping
    valid_spans: list[dict[str, Any]] = []
    for sp in rich_spans:
        if not isinstance(sp, dict):
            continue
        start = sp.get("start")
        end = sp.get("end")
        kind = sp.get("kind")
        if (
            isinstance(start, int)
            and isinstance(end, int)
            and not isinstance(start, bool)
            and not isinstance(end, bool)
            and isinstance(kind, str)
            and kind in {"bold", "italic", "code", "strike", "link"}
            and end > start
            and validate_utf16_range(plain_text, start, end)
        ):
            if kind == "link" and sanitize_href(sp.get("href")) is None:
                continue
            valid_spans.append(sp)

    if not valid_spans or "\n" in plain_text:
        return _escape_md_multiline_prose(plain_text)

    valid_spans.sort(key=lambda s: (s["start"], s["end"], s["kind"]))
    # Fall back to escaped plain text if spans overlap (keep sidecar rich_spans for loss-free overlay)
    for idx in range(1, len(valid_spans)):
        if valid_spans[idx]["start"] < valid_spans[idx - 1]["end"]:
            return _escape_md_multiline_prose(plain_text)

    raw_u16 = plain_text.encode("utf-16-le")
    out: list[str] = []
    cursor = 0
    for sp in valid_spans:
        s_start = sp["start"]
        s_end = sp["end"]
        if s_start > cursor:
            seg = raw_u16[cursor * 2 : s_start * 2].decode("utf-16-le")
            out.append(_escape_md_inline(seg))
        inner = raw_u16[s_start * 2 : s_end * 2].decode("utf-16-le")
        kind = sp["kind"]
        if kind == "code":
            fence = "``" if "`" in inner else "`"
            pad = " " if inner.startswith("`") or inner.endswith("`") else ""
            out.append(f"{fence}{pad}{inner}{pad}{fence}")
        elif kind == "bold":
            out.append(f"**{_escape_md_inline(inner)}**")
        elif kind == "italic":
            out.append(f"*{_escape_md_inline(inner)}*")
        elif kind == "strike":
            out.append(f"~~{_escape_md_inline(inner)}~~")
        elif kind == "link":
            href = sanitize_href(sp.get("href"))
            out.append(f"[{_escape_md_inline(inner)}]({href})")
        cursor = s_end
    if cursor * 2 < len(raw_u16):
        tail = raw_u16[cursor * 2 :].decode("utf-16-le")
        out.append(_escape_md_inline(tail))

    rendered = "".join(out)
    # Guard against accidental block-level prefix interpretation on first line
    if rendered.startswith(("#", ">", "-", "+", "*", "1.")):
        return _escape_md_multiline_prose(plain_text)
    return rendered


def _make_code_fence(text: str, lang: str = "") -> str:
    """Build a fenced block whose backtick run is strictly longer than any run in `text`."""
    runs = re.findall(r"`+", text or "")
    fence_len = max(3, max((len(r) for r in runs), default=0) + 1)
    fence = "`" * fence_len
    body = text or ""
    if body and not body.endswith("\n"):
        body += "\n"
    elif not body:
        body = "\n"
    return f"{fence}{lang}\n{body}{fence}"


def extract_block_markdown_fragment(
    markdown_body: str | None,
    md_start: int | None,
    md_end: int | None,
) -> str | None:
    """Slice exact UTF-16 `[md_start, md_end]` Markdown fragment from `markdown_body`."""
    if not markdown_body or md_start is None or md_end is None:
        return None
    if md_start < 0 or md_end <= md_start:
        return None
    raw_u16 = markdown_body.encode("utf-16-le")
    total_units = len(raw_u16) // 2
    if md_end > total_units:
        return None
    try:
        return raw_u16[md_start * 2 : md_end * 2].decode("utf-16-le").strip()
    except UnicodeDecodeError:
        return None


def extract_translated_inline_markdown(
    markdown_text: str,
) -> tuple[str, list[dict[str, Any]]]:
    """Parse translated inline Markdown via `markdown-it-py` into clean plain_text + sanitized UTF-16 spans."""
    if not markdown_text:
        return "", []
    normalized = markdown_text.replace("\r\n", "\n").replace("\r", "\n")
    tokens = _MD_PARSER.parseInline(normalized, {})
    if not tokens:
        return normalized, []
    inline_tok = tokens[0]
    return _extract_inline(inline_tok.children)


def parse_gfm_table_markdown(
    markdown_text: str,
) -> tuple[str, dict[str, Any]] | None:
    """If `markdown_text` is a valid GFM Markdown table, return sanitized canonical Markdown + table meta."""
    stripped = (markdown_text or "").replace("\r\n", "\n").replace("\r", "\n").strip()
    if "|" not in stripped or "\n" not in stripped:
        return None
    tokens = _MD_PARSER.parse(stripped)
    if not tokens or tokens[0].type != "table_open":
        return None

    headers_plain: list[str] = []
    headers_md: list[str] = []
    rows_plain: list[list[str]] = []
    rows_md: list[list[str]] = []
    alignments: list[str] = []
    in_thead = False
    cur_plain: list[str] = []
    cur_md: list[str] = []
    idx = 1
    table_closed_at: int | None = None

    while idx < len(tokens):
        tok = tokens[idx]
        if tok.type == "table_close":
            table_closed_at = idx
            break
        if tok.type == "thead_open":
            in_thead = True
        elif tok.type == "thead_close":
            in_thead = False
        elif tok.type == "tr_open":
            cur_plain = []
            cur_md = []
        elif tok.type == "tr_close":
            if in_thead and not headers_plain:
                headers_plain = cur_plain
                headers_md = cur_md
            else:
                rows_plain.append(cur_plain)
                rows_md.append(cur_md)
            cur_plain = []
            cur_md = []
        elif tok.type in {"th_open", "td_open"}:
            if in_thead:
                alignments.append(_parse_alignment(tok.attrGet("style")))
        elif tok.type == "inline":
            cell_plain, cell_spans = _extract_inline(tok.children)
            cell_plain_clean = cell_plain.strip()
            if cell_spans:
                # Re-slice spans if leading whitespace was trimmed
                lead_trim = utf16_len(cell_plain) - utf16_len(cell_plain.lstrip())
                max_u16 = utf16_len(cell_plain_clean)
                shifted_spans = []
                for sp in cell_spans:
                    ns = max(0, sp["start"] - lead_trim)
                    ne = min(max_u16, sp["end"] - lead_trim)
                    if ne > ns:
                        shifted_spans.append({**sp, "start": ns, "end": ne})
                cell_rendered = _render_inline_with_rich_spans(cell_plain_clean, shifted_spans)
            else:
                cell_rendered = _escape_md_inline(cell_plain_clean) if cell_plain_clean else ""
            cur_plain.append(cell_plain_clean)
            cur_md.append(cell_rendered.replace("\n", " "))
        idx += 1

    if table_closed_at is None or table_closed_at != len(tokens) - 1 or not headers_plain:
        return None

    col_count = max(len(headers_plain), *(len(r) for r in rows_plain), 1)
    align_norm = (alignments + ["left"] * col_count)[:col_count]

    def _align_sep(align: str) -> str:
        if align == "center":
            return ":---:"
        if align == "right":
            return "---:"
        return "---"

    def _pad_row(cells: list[str]) -> list[str]:
        return (cells + [""] * col_count)[:col_count]

    md_lines = [
        "| " + " | ".join(_pad_row(headers_md)) + " |",
        "| " + " | ".join(_align_sep(a) for a in align_norm) + " |",
        *("| " + " | ".join(_pad_row(r)) + " |" for r in rows_md),
    ]
    return "\n".join(md_lines), {
        "headers": _pad_row(headers_plain),
        "rows": [_pad_row(r) for r in rows_plain],
        "alignments": align_norm,
    }


def _serialize_table_block(plain_text: str) -> tuple[str, dict[str, Any]]:
    gfm_parsed = parse_gfm_table_markdown(plain_text)
    if gfm_parsed is not None:
        return gfm_parsed
    raw_rows = [r for r in (plain_text or "").splitlines() if r.strip()]
    if not raw_rows:
        return "| |\n| --- |", {"headers": [""], "rows": [], "alignments": ["left"]}
    parsed_rows = [[c.strip() for c in row.split(" | ")] for row in raw_rows]
    col_count = max(1, max(len(r) for r in parsed_rows))
    normalized_rows = [r + [""] * (col_count - len(r)) for r in parsed_rows]
    headers = normalized_rows[0]
    body_rows = normalized_rows[1:]

    def _fmt_row(cells: list[str]) -> str:
        escaped = [_escape_md_inline(c).replace("\n", " ") for c in cells]
        return "| " + " | ".join(escaped) + " |"

    lines = [
        _fmt_row(headers),
        "| " + " | ".join("---" for _ in range(col_count)) + " |",
        *(_fmt_row(r) for r in body_rows),
    ]
    return "\n".join(lines), {
        "headers": headers,
        "rows": body_rows,
        "alignments": ["left"] * col_count,
    }


def _escape_alt_text(text: str) -> str:
    return _escape_md_inline((text or "").replace("\r\n", " ").replace("\n", " ").strip())


def convert_v1_blocks_to_markdown(blocks: list[dict[str, Any]]) -> dict[str, Any]:
    """Deterministically convert canonical v1 `blocks[]` -> `markdown_v1` + minimal sidecar.

    Zero network, zero AI, 100% historical `locator_id` and `media_ref` preservation.
    NEVER duplicates `plain_text` inside `sidecar.json`.
    """
    md_segments: list[str] = []
    seed_sidecar_blocks: list[dict[str, Any]] = []
    prev_was_list = False
    prev_list_level = 0

    for pos, blk in enumerate(blocks):
        block_type = str(blk.get("block_type") or "paragraph")
        if block_type not in ALLOWED_BLOCK_TYPES:
            block_type = "paragraph"
        plain_text = str(blk.get("plain_text") if blk.get("plain_text") is not None else "")
        level = blk.get("level")
        media_ref = blk.get("media_ref")
        incoming_locator = str(blk.get("locator_id") or "").strip()
        rich_spans = blk.get("rich_spans") if isinstance(blk.get("rich_spans"), list) else []
        extra_meta = blk.get("media_meta") if isinstance(blk.get("media_meta"), dict) else {}

        sb: dict[str, Any] = {
            "position": pos,
            "block_type": block_type,
            "level": level,
        }
        if incoming_locator:
            sb["locator_id"] = incoming_locator
            sb["legacy_v1_locator_id"] = incoming_locator
        if media_ref is not None:
            sb["media_ref"] = str(media_ref)

        media_meta: dict[str, Any] = dict(extra_meta)
        # Preserve optional video/embed metadata keys attached directly on block dicts
        for meta_key in ("video_url", "embed_url", "duration_seconds", "provider", "type", "language"):
            if blk.get(meta_key) is not None and meta_key not in media_meta:
                media_meta[meta_key] = blk[meta_key]

        if block_type == "heading":
            lvl = max(1, min(6, int(level or 1)))
            sb["level"] = lvl
            clean_heading = plain_text.replace("\r\n", "\n").replace("\n", " ").strip()
            if clean_heading:
                heading_inline = (
                    _render_inline_with_rich_spans(clean_heading, rich_spans)
                    if rich_spans
                    else _escape_md_inline(clean_heading)
                )
                md_seg = f"{'#' * lvl} {heading_inline}"
            else:
                md_seg = f"{'#' * lvl} {_ZWSP_PLACEHOLDER}"
                media_meta["empty_plain_text"] = True
            prev_was_list = False
        elif block_type == "divider":
            md_seg = "---"
            prev_was_list = False
        elif block_type == "code":
            lang = str(media_meta.get("language") or "").strip()
            md_seg = _make_code_fence(plain_text, lang=lang)
            prev_was_list = False
        elif block_type == "formula":
            md_seg = _make_code_fence(plain_text.strip(), lang="math")
            prev_was_list = False
        elif block_type == "table":
            md_seg, tbl_meta = _serialize_table_block(plain_text)
            media_meta.update(tbl_meta)
            prev_was_list = False
        elif block_type in {"image", "cover"}:
            safe_url = _sanitize_media_url(str(media_ref) if media_ref else None)
            if safe_url:
                alt = _escape_alt_text(plain_text)
                md_seg = f"![{alt}]({safe_url})"
                if block_type == "cover" and plain_text:
                    sb["caption"] = plain_text
            else:
                md_seg = _escape_md_multiline_prose(plain_text) if plain_text else _ZWSP_PLACEHOLDER
                if not plain_text:
                    media_meta["empty_plain_text"] = True
                if plain_text and block_type == "cover":
                    sb["caption"] = plain_text
            prev_was_list = False
        elif block_type == "video":
            safe_url = _sanitize_media_url(str(media_ref) if media_ref else None)
            if safe_url:
                alt = _escape_alt_text(plain_text)
                md_seg = f"![{alt}]({safe_url})"
            else:
                md_seg = (
                    f"> {_escape_md_multiline_prose(plain_text)}"
                    if plain_text
                    else f"> {_ZWSP_PLACEHOLDER}"
                )
                if not plain_text:
                    media_meta["empty_plain_text"] = True
            if plain_text:
                sb["caption"] = plain_text
            prev_was_list = False
        elif block_type == "tweet":
            if plain_text:
                quoted_lines = [
                    f"> {_escape_md_inline(line)}"
                    for line in plain_text.replace("\r\n", "\n").split("\n")
                    if line != ""
                ]
                md_seg = "\n".join(quoted_lines) if quoted_lines else f"> {_ZWSP_PLACEHOLDER}"
            else:
                md_seg = f"> {_ZWSP_PLACEHOLDER}"
                media_meta["empty_plain_text"] = True
            prev_was_list = False
        elif block_type == "blockquote":
            if plain_text:
                if rich_spans and "\n" not in plain_text:
                    md_seg = f"> {_render_inline_with_rich_spans(plain_text, rich_spans)}"
                else:
                    quoted_lines = [
                        f"> {_escape_md_inline(line)}"
                        for line in plain_text.replace("\r\n", "\n").split("\n")
                        if line != ""
                    ]
                    md_seg = "\n".join(quoted_lines) if quoted_lines else f"> {_ZWSP_PLACEHOLDER}"
            else:
                md_seg = f"> {_ZWSP_PLACEHOLDER}"
                media_meta["empty_plain_text"] = True
            prev_was_list = False
        elif block_type == "list_item":
            lvl = max(1, int(level or 1))
            sb["level"] = lvl
            # CommonMark only indents nested lists when preceded by a parent list item
            effective_indent_level = (
                min(lvl, prev_list_level + 1) if prev_was_list else 1
            )
            indent = "  " * (effective_indent_level - 1)
            item_body = (
                _render_inline_with_rich_spans(plain_text, rich_spans)
                if plain_text
                else _ZWSP_PLACEHOLDER
            )
            if not plain_text:
                media_meta["empty_plain_text"] = True
            md_seg = f"{indent}- {item_body}"
            # Join contiguous list items with single newline so CommonMark keeps nested list hierarchy
            if prev_was_list and md_segments:
                md_segments[-1] = f"{md_segments[-1]}\n{md_seg}"
                md_seg = ""
            prev_was_list = True
            prev_list_level = effective_indent_level
        else:
            # paragraph
            if plain_text:
                md_seg = _render_inline_with_rich_spans(plain_text, rich_spans)
            else:
                md_seg = _ZWSP_PLACEHOLDER
                media_meta["empty_plain_text"] = True
            prev_was_list = False

        if media_meta:
            sb["media_meta"] = media_meta
        seed_sidecar_blocks.append(sb)
        if md_seg:
            md_segments.append(md_seg)

    markdown_body = "\n\n".join(md_segments)
    seed_sidecar: dict[str, Any] = {
        "schema_version": 1,
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "dialect": MARKDOWN_V1_DIALECT,
        "offset_encoding": MARKDOWN_V1_OFFSET_ENCODING,
        "content_sha256": sha256_text(markdown_body),
        "blocks": seed_sidecar_blocks,
        "locator_aliases": {},
    }
    return parse_markdown_to_canonical_document(markdown_body, sidecar=seed_sidecar)


def _reconstruct_translated_blocks_from_parsed(
    parsed: dict[str, Any],
) -> list[dict[str, Any]]:
    sb_by_pos: dict[int, dict[str, Any]] = {}
    if isinstance(parsed.get("sidecar"), dict):
        for sb in parsed["sidecar"].get("blocks") or []:
            if isinstance(sb, dict) and sb.get("position") is not None:
                sb_by_pos[int(sb["position"])] = sb

    translated_blocks: list[dict[str, Any]] = []
    for blk in parsed["blocks"]:
        pos = int(blk["position"])
        sb = sb_by_pos.get(pos) or {}
        meta = sb.get("media_meta") if isinstance(sb.get("media_meta"), dict) else {}
        is_null = bool(meta.get("translation_text_is_null", False))
        translated_text: str | None = None if is_null else str(blk.get("plain_text") or "")
        tr_spans = meta.get("translated_rich_spans")
        if not isinstance(tr_spans, list):
            tr_spans = list(blk.get("rich_spans") or [])
        translated_blocks.append(
            {
                "locator_id": blk["locator_id"],
                "segment_index": int(meta.get("segment_index", 0)),
                "status": str(meta.get("translation_status") or "completed"),
                "is_passthrough": bool(meta.get("is_passthrough", False)),
                "translated_text": translated_text,
                "translated_rich_spans": tr_spans,
                "block_type": blk["block_type"],
            }
        )
    return translated_blocks


def convert_v1_translation_to_markdown(
    translated_blocks: list[dict[str, Any]],
    source_blocks: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Deterministically convert v1 `translated_blocks[]` -> `markdown_v1` + minimal sidecar.

    Zero network, zero AI, preserves 100% of `locator_id`, `segment_index`, `status`,
    `is_passthrough`, `translated_rich_spans`, clickable Markdown links, and GFM tables
    without duplicating prose in `sidecar.json`.
    """
    source_by_locator: dict[str, dict[str, Any]] = {}
    if source_blocks:
        for sb in source_blocks:
            loc = sb.get("locator_id")
            if loc:
                source_by_locator[str(loc)] = sb

    v1_like_blocks: list[dict[str, Any]] = []
    for idx, tb in enumerate(translated_blocks):
        loc_id = str(tb.get("locator_id") or "").strip()
        src = source_by_locator.get(loc_id, {})
        block_type = str(src.get("block_type") or "paragraph")
        if block_type not in ALLOWED_BLOCK_TYPES:
            block_type = "paragraph"

        raw_text = tb.get("translated_text")
        is_null_text = raw_text is None
        plain_text = "" if is_null_text else str(raw_text)

        meta: dict[str, Any] = {
            "segment_index": int(tb.get("segment_index", 0)),
            "translation_status": str(tb.get("status") or "completed"),
            "is_passthrough": bool(tb.get("is_passthrough", False)),
            "translation_text_is_null": is_null_text,
        }
        tr_spans = tb.get("translated_rich_spans")
        normalized_spans = list(tr_spans) if isinstance(tr_spans, list) and tr_spans else []
        if normalized_spans:
            meta["translated_rich_spans"] = normalized_spans

        v1_like_blocks.append(
            {
                "locator_id": loc_id or make_block_locator(idx, plain_text or block_type),
                "position": idx,
                "block_type": block_type,
                "level": src.get("level"),
                "plain_text": plain_text,
                "media_ref": src.get("media_ref"),
                "rich_spans": normalized_spans,
                "media_meta": meta,
            }
        )

    doc = convert_v1_blocks_to_markdown(v1_like_blocks)
    # Reconstruct translated blocks directly from the already-parsed document (no duplicate parse)
    doc["translated_blocks"] = _reconstruct_translated_blocks_from_parsed(doc)
    return doc


def parse_translated_markdown_document(
    markdown_body: str,
    sidecar: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Reconstruct v1-compatible `TranslatedBlock` list from translated Markdown + sidecar."""
    parsed = parse_markdown_to_canonical_document(markdown_body, sidecar=sidecar)
    translated_blocks = _reconstruct_translated_blocks_from_parsed(parsed)
    return {
        "schema_version": 1,
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "translated_markdown": parsed["markdown_body"],
        "content_sha256": parsed["content_sha256"],
        "sidecar": parsed["sidecar"],
        "blocks": translated_blocks,
    }


def verify_round_trip_parity(
    source_blocks: list[dict[str, Any]],
    converted_doc: dict[str, Any],
) -> dict[str, Any]:
    """Re-parse converted Markdown + sidecar and verify 100% locator, block, and media_ref parity."""
    reparsed = parse_markdown_to_canonical_document(
        converted_doc["markdown_body"], sidecar=converted_doc["sidecar"]
    )
    reparsed_blocks = reparsed["blocks"]

    # Verify sidecar NEVER duplicates plain_text
    sidecar_has_plain_text = any(
        "plain_text" in sb
        for sb in (converted_doc.get("sidecar") or {}).get("blocks") or []
        if isinstance(sb, dict)
    )

    mismatches: list[dict[str, Any]] = []
    if len(source_blocks) != len(reparsed_blocks):
        mismatches.append(
            {
                "kind": "block_count_mismatch",
                "before": len(source_blocks),
                "after": len(reparsed_blocks),
            }
        )
    else:
        for idx, (src, dst) in enumerate(zip(source_blocks, reparsed_blocks, strict=True)):
            src_loc = str(src.get("locator_id") or "")
            dst_loc = str(dst.get("locator_id") or "")
            if src_loc and src_loc != dst_loc:
                mismatches.append(
                    {
                        "kind": "locator_mismatch",
                        "position": idx,
                        "before": src_loc,
                        "after": dst_loc,
                    }
                )
            src_type = str(src.get("block_type") or "paragraph")
            if src_type in ALLOWED_BLOCK_TYPES and src_type != dst.get("block_type"):
                mismatches.append(
                    {
                        "kind": "block_type_mismatch",
                        "position": idx,
                        "before": src_type,
                        "after": dst.get("block_type"),
                    }
                )
            src_media = src.get("media_ref")
            dst_media = dst.get("media_ref")
            if (src_media or None) != (dst_media or None):
                mismatches.append(
                    {
                        "kind": "media_ref_mismatch",
                        "position": idx,
                        "before": src_media,
                        "after": dst_media,
                    }
                )

    if sidecar_has_plain_text:
        mismatches.append({"kind": "sidecar_contains_duplicate_plain_text"})

    ok = len(mismatches) == 0
    return {
        "ok": ok,
        "locator_count_before": len(source_blocks),
        "locator_count_after": len(reparsed_blocks),
        "content_sha256": reparsed["content_sha256"],
        "mismatches": mismatches,
    }


def is_valid_locator_id(locator_id: str) -> bool:
    return bool(locator_id and LOCATOR_ANY_RE.match(locator_id))
