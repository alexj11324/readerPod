import hashlib
import re
from dataclasses import asdict, dataclass
from typing import Any

ALLOWED_BLOCK_TYPES = frozenset(
    {
        "heading",
        "paragraph",
        "blockquote",
        "list_item",
        "code",
        "table",
        "formula",
        "image",
        "cover",
        "video",
        "tweet",
        "divider",
    }
)
LOCATOR_BLOCK_RE = re.compile(r"^blk_v1_[0-9]{4,}_[a-f0-9]{8}$")
LOCATOR_TRANSCRIPT_RE = re.compile(r"^trn_v1_[0-9]{4,}_[a-f0-9]{8}$")
LOCATOR_EXTENDED_RE = re.compile(
    r"^(epub_v1_s[0-9]{3,}_[0-9]{4,}|pdf_v1_p[0-9]{4,}_[0-9]{4,})_[a-f0-9]{8}$"
)
LOCATOR_ANY_RE = re.compile(
    r"^(?:(?:blk|trn)_v1_[0-9]{4,}|(?:epub_v1_s[0-9]{3,}|pdf_v1_p[0-9]{4,})_[0-9]{4,})_[a-f0-9]{8}$"
)
LOCATOR_ANY_PATTERN = LOCATOR_ANY_RE.pattern


def resolve_locator_alias(locator_id: str, aliases: dict[str, str] | None = None) -> str:
    """Resolve a historical locator alias to its canonical locator_id (cycle-safe)."""
    if not aliases or locator_id not in aliases:
        return locator_id
    seen: set[str] = {locator_id}
    current = locator_id
    while current in aliases:
        nxt = str(aliases[current]).strip()
        if not nxt or nxt in seen:
            break
        seen.add(nxt)
        current = nxt
    return current


def _normalize_text(text: str) -> str:
    return re.sub(r"\s+", " ", text.strip())


def make_block_locator(position: int, plain_text: str) -> str:
    """Deterministic locator_id shared by reader, translation, audio, and Co-Reader."""
    normalized = _normalize_text(plain_text)
    digest = hashlib.sha256(normalized.encode("utf-8")).hexdigest()[:8]
    return f"blk_v1_{position:04d}_{digest}"


def make_transcript_locator(position: int, start_ms: int, text: str) -> str:
    """Deterministic transcript segment locator_id."""
    payload = f"{start_ms}:{_normalize_text(text)}"
    digest = hashlib.sha256(payload.encode("utf-8")).hexdigest()[:8]
    return f"trn_v1_{position:04d}_{digest}"


@dataclass(frozen=True)
class ContentBlock:
    locator_id: str
    position: int
    block_type: str
    plain_text: str
    level: int | None = None
    rich_spans: list[dict[str, Any]] | None = None
    media_ref: str | None = None

    def to_dict(self) -> dict[str, Any]:
        data = asdict(self)
        data["rich_spans"] = data["rich_spans"] or []
        return data


@dataclass(frozen=True)
class TranscriptSegment:
    locator_id: str
    start_ms: int
    end_ms: int
    text: str
    speaker: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def build_content_blocks(raw_blocks: list[dict[str, Any]]) -> list[ContentBlock]:
    blocks: list[ContentBlock] = []
    for idx, item in enumerate(raw_blocks):
        block_type = item.get("block_type", "paragraph")
        if block_type not in ALLOWED_BLOCK_TYPES:
            raise ValueError(f"Unsupported block_type: {block_type}")
        plain_text = item.get("plain_text", "")
        media_ref = item.get("media_ref")
        locator_seed = plain_text or (str(media_ref) if media_ref else block_type)
        blocks.append(
            ContentBlock(
                locator_id=make_block_locator(idx, locator_seed),
                position=idx,
                block_type=block_type,
                plain_text=plain_text,
                level=item.get("level"),
                rich_spans=item.get("rich_spans") or [],
                media_ref=media_ref,
            )
        )
    return blocks


def build_transcript_segments(raw_segments: list[dict[str, Any]]) -> list[TranscriptSegment]:
    segments: list[TranscriptSegment] = []
    for idx, item in enumerate(raw_segments):
        start_ms = int(item["start_ms"])
        end_ms = int(item["end_ms"])
        text = item.get("text", "")
        segments.append(
            TranscriptSegment(
                locator_id=make_transcript_locator(idx, start_ms, text),
                start_ms=start_ms,
                end_ms=end_ms,
                text=text,
                speaker=item.get("speaker"),
            )
        )
    return segments
