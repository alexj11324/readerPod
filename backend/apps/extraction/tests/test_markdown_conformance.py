import json
from pathlib import Path

import pytest

from apps.extraction.locators import (
    LOCATOR_ANY_RE,
    LOCATOR_BLOCK_RE,
    LOCATOR_EXTENDED_RE,
    LOCATOR_TRANSCRIPT_RE,
    resolve_locator_alias,
)
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_MARKDOWN_V1,
    convert_v1_blocks_to_markdown,
    convert_v1_translation_to_markdown,
    html_to_canonical_markdown,
    parse_markdown_to_canonical_document,
    parse_translated_markdown_document,
    sha256_text,
    utf16_len,
    validate_utf16_range,
    verify_round_trip_parity,
    verify_text_quote_selector,
)
from apps.extraction.service import parse_markdown_to_blocks

CONFORMANCE_PATH = (
    Path(__file__).resolve().parents[4] / "evals" / "markdown-v1-conformance.json"
)


def _load_conformance_suite() -> dict:
    assert CONFORMANCE_PATH.exists(), f"Missing shared conformance suite at {CONFORMANCE_PATH}"
    return json.loads(CONFORMANCE_PATH.read_text(encoding="utf-8"))


def test_shared_markdown_v1_conformance_suite_byte_for_byte():
    suite = _load_conformance_suite()
    assert suite["content_format"] == CONTENT_FORMAT_MARKDOWN_V1
    assert suite["offset_encoding"] == "utf16"
    assert len(suite["cases"]) >= 6

    for case in suite["cases"]:
        doc = parse_markdown_to_canonical_document(
            case["markdown_body"],
            sidecar=case.get("sidecar"),
        )
        assert doc["content_format"] == CONTENT_FORMAT_MARKDOWN_V1
        assert doc["offset_encoding"] == "utf16"
        assert doc["content_sha256"] == sha256_text(case["markdown_body"])

        expected_blocks = case["expected_blocks"]
        actual_blocks = doc["blocks"]
        assert len(actual_blocks) == len(expected_blocks), f"Case {case['id']} block count mismatch"

        for exp, act in zip(expected_blocks, actual_blocks, strict=True):
            assert act["position"] == exp["position"], f"{case['id']} position mismatch"
            assert act["block_type"] == exp["block_type"], f"{case['id']} block_type mismatch"
            assert act["level"] == exp["level"], f"{case['id']} level mismatch"
            assert act["plain_text"] == exp["plain_text"], f"{case['id']} plain_text mismatch"
            assert act["locator_id"] == exp["locator_id"], f"{case['id']} locator_id mismatch"
            assert act["rich_spans"] == exp["rich_spans"], f"{case['id']} rich_spans mismatch"
            assert act.get("media_ref") == exp.get("media_ref"), f"{case['id']} media_ref mismatch"

            # Verify every emitted rich_span has valid UTF-16 bounds on rendered plain_text
            for sp in act["rich_spans"]:
                assert validate_utf16_range(act["plain_text"], sp["start"], sp["end"])

        # Sidecar MUST NEVER store duplicated plain_text
        for sb in doc["sidecar"]["blocks"]:
            assert "plain_text" not in sb, f"{case['id']} leaked plain_text into sidecar"

        # Case 5: verify locator_aliases preserved cleanly
        if case["id"] == "conf-05-sidecar-media-and-legacy-locator":
            aliases = doc["sidecar"]["locator_aliases"]
            assert aliases["blk_v1_0001_oldalias"] == "blk_v1_0001_legacy02"
            assert (
                resolve_locator_alias("blk_v1_0001_oldalias", aliases)
                == "blk_v1_0001_legacy02"
            )


def test_utf16_offset_helpers_and_surrogate_boundary_validation():
    text = "中文 🚀 cafe\u0301"
    # 中(1) 文(1) ' '(1) 🚀(2) ' '(1) c(1) a(1) f(1) e(1) combining_acute(1) = 11 UTF-16 units
    assert utf16_len(text) == 11
    assert validate_utf16_range(text, 0, 11) is True
    assert validate_utf16_range(text, 3, 5) is True  # Exact surrogate pair for 🚀
    # Splitting surrogate pair at UTF-16 index 4 MUST fail validation
    assert validate_utf16_range(text, 3, 4) is False
    assert validate_utf16_range(text, 4, 5) is False
    # Out-of-bounds, inverted, and bool inputs MUST fail validation
    assert validate_utf16_range(text, -1, 2) is False
    assert validate_utf16_range(text, 5, 3) is False
    assert validate_utf16_range(text, 0, 12) is False
    assert validate_utf16_range(text, True, 2) is False  # type: ignore[arg-type]


def test_w3c_text_quote_selector_fail_closed_on_ambiguity():
    text = "中文 🚀 alpha beta alpha gamma."

    # Unique match returns exact UTF-16 offsets
    unique = verify_text_quote_selector(text, "beta")
    assert unique["status"] == "verified"
    assert unique["matched"] is True
    assert unique["match_count"] == 1
    assert unique["start"] == utf16_len("中文 🚀 alpha ")
    assert unique["end"] == unique["start"] + utf16_len("beta")

    # Ambiguous multiple occurrences without disambiguating context MUST fail closed
    ambig = verify_text_quote_selector(text, "alpha")
    assert ambig["status"] == "ambiguous"
    assert ambig["matched"] is False
    assert ambig["match_count"] == 2
    assert ambig["start"] is None
    assert ambig["end"] is None

    # Disambiguating with prefix/suffix resolves uniquely
    disambig = verify_text_quote_selector(text, "alpha", prefix="beta ", suffix=" gamma")
    assert disambig["status"] == "verified"
    assert disambig["matched"] is True
    assert disambig["start"] == utf16_len("中文 🚀 alpha beta ")
    assert disambig["end"] == disambig["start"] + utf16_len("alpha")

    # Wrong context fails closed (never silently re-anchors!)
    wrong_ctx = verify_text_quote_selector(text, "beta", prefix="nonexistent ")
    assert wrong_ctx["status"] == "context_mismatch"
    assert wrong_ctx["matched"] is False
    assert wrong_ctx["start"] is None

    # Missing or empty quote fails closed
    assert verify_text_quote_selector(text, "missing")["status"] == "not_found"
    assert verify_text_quote_selector(text, "")["status"] == "not_found"


def test_html_to_canonical_markdown_xss_table_formula_nested_list_and_cjk():
    html = """
    <article>
      <script>window.pwned = true;</script>
      <h1>深度阅读架构</h1>
      <p>Read <a href="javascript:alert(1)">evil click</a>, <a href="data:text/html,xss">data click</a>, and <a href="/spec">相对链接</a>.</p>
      <figure>
        <img data-src="/assets/diagram.png" />
        <figcaption>架构图说明</figcaption>
      </figure>
      <img src="data:image/svg+xml,<svg/>" alt="inline-xss" />
      <ul>
        <li>一级条目
          <ul>
            <li>二级嵌套条目</li>
          </ul>
        </li>
      </ul>
      <table>
        <thead><tr><th>Engine</th><th>License</th></tr></thead>
        <tbody><tr><td>markdown-it-py</td><td>MIT</td></tr></tbody>
      </table>
      <math>a^2 + b^2 = c^2</math>
      <pre><code class="language-python">x = 1 + 2</code></pre>
    </article>
    """
    doc = html_to_canonical_markdown(html, base_url="https://docs.example.org/post/")
    blocks = doc["blocks"]
    block_types = [b["block_type"] for b in blocks]

    assert "heading" in block_types
    assert "paragraph" in block_types
    assert "image" in block_types
    assert "list_item" in block_types
    assert "table" in block_types
    assert "formula" in block_types
    assert "code" in block_types

    # Zero script content leaked
    full_text = " ".join(b["plain_text"] for b in blocks)
    assert "window.pwned" not in full_text

    # XSS javascript:/data: links stripped while relative safe link resolved
    para = next(b for b in blocks if b["block_type"] == "paragraph")
    assert "evil click" in para["plain_text"]
    assert "data click" in para["plain_text"]
    assert "相对链接" in para["plain_text"]
    assert len(para["rich_spans"]) == 1
    assert para["rich_spans"][0]["kind"] == "link"
    assert para["rich_spans"][0]["href"] == "https://docs.example.org/spec"

    # Figure caption preserved on image, data: image dropped
    images = [b for b in blocks if b["block_type"] == "image"]
    assert len(images) == 1
    assert images[0]["media_ref"] == "https://docs.example.org/assets/diagram.png"
    assert images[0]["plain_text"] == "架构图说明"

    # Nested list levels preserved
    list_items = [b for b in blocks if b["block_type"] == "list_item"]
    assert [li["level"] for li in list_items] == [1, 2]

    # Table & formula preserved
    tbl = next(b for b in blocks if b["block_type"] == "table")
    assert "Engine | License" in tbl["plain_text"]
    assert "markdown-it-py | MIT" in tbl["plain_text"]

    formula = next(b for b in blocks if b["block_type"] == "formula")
    assert formula["plain_text"] == "a^2 + b^2 = c^2"


def test_unified_locator_regexes_and_cycle_safe_aliases():
    assert LOCATOR_BLOCK_RE.match("blk_v1_0000_db9daa25")
    assert LOCATOR_BLOCK_RE.match("blk_v1_12345_abcdef01")  # 5+ digit articles
    assert LOCATOR_TRANSCRIPT_RE.match("trn_v1_0042_1234abcd")
    assert LOCATOR_TRANSCRIPT_RE.match("trn_v1_10000_1234abcd")
    assert LOCATOR_EXTENDED_RE.match("epub_v1_s001_0000_aabbccdd")
    assert LOCATOR_EXTENDED_RE.match("pdf_v1_p0012_0003_deadbeef")

    for valid in (
        "blk_v1_0000_db9daa25",
        "blk_v1_99999_db9daa25",
        "trn_v1_0001_abcdef12",
        "epub_v1_s002_0010_11223344",
        "pdf_v1_p0100_0005_55667788",
    ):
        assert LOCATOR_ANY_RE.match(valid), f"Expected LOCATOR_ANY_RE to match {valid}"

    assert not LOCATOR_ANY_RE.match("invalid_locator")
    assert not LOCATOR_ANY_RE.match("blk_v1_00_deadbeef")

    # Cycle-safe alias resolution
    aliases = {"a": "b", "b": "c"}
    assert resolve_locator_alias("a", aliases) == "c"
    cyclic = {"x": "y", "y": "x"}
    assert resolve_locator_alias("x", cyclic) in {"x", "y"}


def test_v1_blocks_and_translation_converters_lossless_round_trip():
    v1_blocks = [
        {
            "locator_id": "blk_v1_0000_1111aaaa",
            "position": 0,
            "block_type": "cover",
            "plain_text": "Lead cover caption",
            "media_ref": "https://cdn.example.org/cover.jpg",
        },
        {
            "locator_id": "blk_v1_0001_2222bbbb",
            "position": 1,
            "block_type": "paragraph",
            "plain_text": "Price is $100 and $200. Literal *stars* and --- stay literal.",
        },
        {
            "locator_id": "blk_v1_0002_3333cccc",
            "position": 2,
            "block_type": "paragraph",
            "plain_text": "---",
        },
        {
            "locator_id": "blk_v1_0003_4444dddd",
            "position": 3,
            "block_type": "code",
            "plain_text": "let fence = '```python'\nprint(fence)",
            "media_meta": {"language": "swift"},
        },
        {
            "locator_id": "blk_v1_0004_5555eeee",
            "position": 4,
            "block_type": "table",
            "plain_text": "Key | Value\nA | 1",
        },
        {
            "locator_id": "blk_v1_0005_6666ffff",
            "position": 5,
            "block_type": "video",
            "plain_text": '{"provider":"vimeo","duration_seconds":120}',
            "media_ref": "https://cdn.example.org/poster.jpg",
        },
        {
            "locator_id": "blk_v1_0006_7777aaaa",
            "position": 6,
            "block_type": "tweet",
            "plain_text": "Embedded thread quote",
            "media_ref": '{"tweetID":"987654321"}',
        },
        {
            "locator_id": "blk_v1_0007_8888bbbb",
            "position": 7,
            "block_type": "divider",
            "plain_text": "---",
        },
        {
            "locator_id": "epub_v1_s001_0008_9999cccc",
            "position": 8,
            "block_type": "formula",
            "plain_text": "E = mc^2",
        },
    ]

    doc = convert_v1_blocks_to_markdown(v1_blocks)
    parity = verify_round_trip_parity(v1_blocks, doc)
    assert parity["ok"], parity
    assert parity["locator_count_before"] == len(v1_blocks)
    assert parity["locator_count_after"] == len(v1_blocks)
    assert doc["blocks"][2]["block_type"] == "paragraph"
    assert doc["blocks"][2]["plain_text"] == "---"
    assert doc["blocks"][7]["block_type"] == "divider"
    assert doc["blocks"][7]["locator_id"] == "blk_v1_0007_8888bbbb"

    # Translation conversion + round-trip reconstruction
    tr_blocks = [
        {
            "locator_id": "blk_v1_0001_2222bbbb",
            "segment_index": 0,
            "status": "completed",
            "is_passthrough": False,
            "translated_text": "价格是 $100 和 $200。",
            "translated_rich_spans": [],
        },
        {
            "locator_id": "blk_v1_0003_4444dddd",
            "segment_index": 0,
            "status": "skipped_passthrough",
            "is_passthrough": True,
            "translated_text": "let fence = '```python'\nprint(fence)",
            "translated_rich_spans": [],
        },
        {
            "locator_id": "blk_v1_0004_5555eeee",
            "segment_index": 1,
            "status": "failed",
            "is_passthrough": False,
            "translated_text": None,
            "translated_rich_spans": [],
        },
    ]
    tr_doc = convert_v1_translation_to_markdown(tr_blocks, source_blocks=v1_blocks)
    for sb in tr_doc["sidecar"]["blocks"]:
        assert "plain_text" not in sb
    reconstructed = parse_translated_markdown_document(tr_doc["markdown_body"], tr_doc["sidecar"])
    assert len(reconstructed["blocks"]) == 3
    assert reconstructed["blocks"][0]["translated_text"] == "价格是 $100 和 $200。"
    assert reconstructed["blocks"][1]["is_passthrough"] is True
    assert reconstructed["blocks"][2]["translated_text"] is None
    assert reconstructed["blocks"][2]["status"] == "failed"


def test_retired_parse_markdown_to_blocks_uses_markdown_it_ast():
    md = "| Col | Val |\n| --- | --- |\n| A | 1 |\n\n$$\nx + y = z\n$$\n\n- Outer\n  - Inner"
    blocks = parse_markdown_to_blocks(md)
    assert [b.block_type for b in blocks] == ["table", "formula", "list_item", "list_item"]
    assert blocks[2].level == 1
    assert blocks[3].level == 2
    assert blocks[1].plain_text == "x + y = z"


@pytest.mark.parametrize(
    "bad_href",
    [
        "javascript:alert(1)",
        "JAVASCRIPT:void(0)",
        "data:text/html,<script>alert(1)</script>",
        "vbscript:msgbox(1)",
    ],
)
def test_unsafe_link_schemes_never_enter_rich_spans(bad_href: str):
    doc = parse_markdown_to_canonical_document(f"Click [safe label]({bad_href}) now.")
    blk = doc["blocks"][0]
    assert blk["plain_text"] == "Click safe label now."
    assert blk["rich_spans"] == []


def test_linked_standalone_image_projects_as_image_block():
    md = "[![Architecture diagram](https://cdn.example.org/arch.png)](https://example.org/full)"
    doc = parse_markdown_to_canonical_document(md)
    assert len(doc["blocks"]) == 1
    blk = doc["blocks"][0]
    assert blk["block_type"] == "image"
    assert blk["media_ref"] == "https://cdn.example.org/arch.png"
    assert blk["plain_text"] == "Architecture diagram"

    # Unsafe image source inside a linked image MUST NOT become an image block with unsafe media_ref
    unsafe_doc = parse_markdown_to_canonical_document(
        "[![Bad](javascript:alert(1))](https://example.org/ok)"
    )
    assert unsafe_doc["blocks"][0]["block_type"] == "paragraph"
    assert unsafe_doc["blocks"][0]["media_ref"] is None


def test_sidecar_locator_id_pinned_without_legacy_v1_locator_id():
    md = "中文 排版 间距 规范 段落。"
    sidecar = {
        "schema_version": 1,
        "content_format": CONTENT_FORMAT_MARKDOWN_V1,
        "dialect": "gfm+math+footnotes+controlled-html",
        "offset_encoding": "utf16",
        "content_sha256": sha256_text(md),
        "blocks": [
            {
                "locator_id": "blk_v1_0000_cjkedge1",
                "position": 0,
                "block_type": "paragraph",
                "level": None,
            }
        ],
        "locator_aliases": {},
    }
    doc = parse_markdown_to_canonical_document(md, sidecar=sidecar)
    assert doc["blocks"][0]["locator_id"] == "blk_v1_0000_cjkedge1"
    assert "legacy_v1_locator_id" not in doc["sidecar"]["blocks"][0]
    # Recomputed locator is mapped to the Edge-pinned locator in locator_aliases
    aliases = doc["sidecar"]["locator_aliases"]
    assert "blk_v1_0000_cjkedge1" in aliases.values()


def test_django_table_cell_links_v1_utf16_parity_and_sidecar_integrity():
    href = "https://destination.example/full?edition=2"
    md = (
        "| 名称🙂 | 引用 | 描述 |\n"
        "| :--- | ---: | :---: |\n"
        f"| 甲\\|乙 | 见🙂[资料🙂…]({href}) | [危险](javascript:void(0)) [账户](https://u:p@destination.example) |\n"
    )
    doc = parse_markdown_to_canonical_document(md)
    table_blk = doc["blocks"][0]
    table_sb = doc["sidecar"]["blocks"][0]
    assert table_blk["block_type"] == "table"
    assert table_blk["rich_spans"] == []

    meta = table_sb["media_meta"]
    assert meta["headers"] == ["名称🙂", "引用", "描述"]
    assert meta["rows"] == [["甲|乙", "见🙂资料🙂…", "危险 账户"]]
    assert meta["alignments"] == ["left", "right", "center"]
    assert meta["cell_links_v1"] == [
        {
            "row": 1,
            "column": 1,
            "links": [{"id": "r1c1a0", "start": 3, "end": 8, "href": href}],
        }
    ]
    cell_u16 = meta["rows"][0][1].encode("utf-16-le")
    assert cell_u16[3 * 2 : 8 * 2].decode("utf-16-le") == "资料🙂…"

    # Stale sidecar cannot overwrite parsed table geometry or inject links, while preserving locator & aux metadata
    stale_sidecar = {
        **doc["sidecar"],
        "blocks": [
            {
                "locator_id": "blk_v1_0000_pinned01",
                "position": 0,
                "block_type": "cover",
                "media_ref": "https://wrong.example/img.png",
                "media_meta": {
                    "headers": ["Spoofed"],
                    "rows": [["replaced"]],
                    "cell_links_v1": [
                        {"row": 1, "column": 1, "links": [{"id": "r1c1a0", "start": 0, "end": 3, "href": "https://wrong.example/"}]}
                    ],
                    "status": "completed",
                },
                "rich_spans": [{"start": 0, "end": 3, "kind": "link", "href": "https://wrong.example/"}],
            }
        ],
    }
    replayed = parse_markdown_to_canonical_document(md, sidecar=stale_sidecar)
    assert replayed["blocks"][0]["block_type"] == "table"
    assert replayed["blocks"][0]["locator_id"] == "blk_v1_0000_pinned01"
    assert replayed["blocks"][0]["media_ref"] is None
    assert replayed["blocks"][0]["rich_spans"] == []
    assert replayed["sidecar"]["blocks"][0]["media_meta"]["headers"] == ["名称🙂", "引用", "描述"]
    assert replayed["sidecar"]["blocks"][0]["media_meta"]["cell_links_v1"] == meta["cell_links_v1"]
    assert replayed["sidecar"]["blocks"][0]["media_meta"]["status"] == "completed"
