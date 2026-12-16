"""Compare reader-visible strings without converting stored content or edit receipts."""

from unicodedata import normalize


def search_key(text: str) -> str:
    return normalize("NFC", text).casefold()


def tag_key(text: str) -> str:
    # An exact tag filter follows lowercased tag labels, not full-text folding:
    # "Maße" and "Masse" are distinct tags even though "STRASSE" finds "Straße".
    return normalize("NFC", text.lower())


def matching_snippet(text: str | None, needle: str, radius: int = 60) -> str | None:
    """Match a search_key and slice the display string, not the folded offsets."""
    if not text or not needle:
        return None
    display = normalize("NFC", text)
    folded = display.casefold()
    first = folded.find(needle)
    if first < 0:
        return None
    last = first + len(needle)
    if len(folded) != len(display):
        # A single character can match multiple folded code points (ß → ss).
        # Locate just the two boundaries; avoid a full per-character index.
        boundary = left = 0
        for i, char in enumerate(display):
            boundary += len(char.casefold())
            if boundary <= first:
                left = i + 1
            if boundary >= last:
                first, last = left, i + 1
                break
    start, stop = max(0, first - radius), min(len(display), last + radius)
    return ("..." if start else "") + display[start:stop] + ("..." if stop < len(display) else "")
