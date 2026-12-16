"""Reader for authorized, already-acquired RSS caption objects. Never fetch a URL."""

import re
from html.parser import HTMLParser

from apps.extraction.transcripts import (
    TranscriptQualityBar,
    TranscriptResolver,
    TranscriptTrack,
)

_TIME = re.compile(r"(?:(?P<h>\d{2,6}):)?(?P<m>[0-5]\d):(?P<s>[0-5]\d)[.,](?P<ms>\d{3})", re.ASCII)
_TIMING = re.compile(r"(\S+)[ \t]+-->[ \t]+(\S+)(?:[ \t].*)?")
_MAX_CHARS = 4 * 1024 * 1024


def _millis(raw: str, *, vtt: bool) -> int:
    m = _TIME.fullmatch(raw)
    if not m or (vtt and "," in raw):
        raise ValueError("Malformed timestamp")
    return (int(m["h"] or 0) * 3600 + int(m["m"]) * 60 + int(m["s"])) * 1000 + int(m["ms"])


class _Cue(HTMLParser):
    def __init__(self):
        super().__init__()
        self.parts = []
        self.speaker = None

    def handle_starttag(self, tag, attrs):
        if tag == "v" and self.speaker is None:
            self.speaker = self.get_starttag_text()[2:-1].strip() or None
        if tag == "br":
            self.parts.append(" ")

    def handle_data(self, data):
        self.parts.append(data)


def _parse_timed(raw, *, vtt):
    if not isinstance(raw, str) or not raw or len(raw) > _MAX_CHARS or "\0" in raw:
        raise ValueError("No usable track")
    source = raw.removeprefix("\ufeff").replace("\r\n", "\n").replace("\r", "\n").strip()
    blocks = re.split(r"\n(?:[ \t]*\n)+", source)
    if vtt:
        first = blocks.pop(0)
        if not re.fullmatch(r"WEBVTT(?:[ \t].*)?", first.partition("\n")[0]) or "-->" in first:
            raise ValueError("Missing WebVTT header")
    cues = []
    for block in blocks:
        lines = block.split("\n")
        if vtt and (
            lines[0] in {"STYLE", "REGION", "NOTE"} or lines[0].startswith(("NOTE ", "NOTE\t"))
        ):
            continue
        if "-->" not in lines[0]:
            lines.pop(0)  # Optional cue identifier
        timing = _TIMING.fullmatch(lines.pop(0)) if lines else None
        if not timing or not lines or any("-->" in line for line in lines):
            raise ValueError("Incomplete cue")
        start, end = (_millis(v, vtt=vtt) for v in timing.groups())
        if end <= start or (cues and start < cues[-1]["start_ms"]):
            raise ValueError("Invalid cue order")
        cue = _Cue()
        cue.feed(" ".join(lines))
        cue.close()
        text = "".join(cue.parts).strip()
        if text:
            cues.append({"text": text, "speaker": cue.speaker, "start_ms": start, "end_ms": end})
    return cues


def resolve_publisher_caption(doc, raw: str, *, canonical_url: str, work: str):
    """For one reference. Caller must try the next if it is broken, never fall through to STT."""
    if (
        doc.source_kind != "rss_transcript"
        or not work
        or doc.audio_version_hash != work
        or not doc.r2_transcript_key.endswith((".vtt", ".srt"))
    ):
        return None
    try:
        rows = _parse_timed(raw, vtt=doc.r2_transcript_key.endswith(".vtt"))
    except (ValueError, AssertionError):
        return None
    if not rows:
        return None
    track = TranscriptTrack(
        source_kind="rss_transcript",
        segments=rows,
        audio_language=doc.audio_language,
        transcript_language=doc.transcript_language or doc.audio_language,
        audio_version_hash=work,
        is_translated_track=doc.is_translated_track,
    )
    # Even a short, coherent transcript is usable; no network, cache, inference or rewriting.
    return TranscriptResolver(quality_bar=TranscriptQualityBar(min_total_chars=1)).resolve(
        canonical_url=canonical_url,
        audio_language_hint=doc.audio_language,
        audio_version_hash=work,
        inline_tracks=[track],
    )
