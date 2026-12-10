"""Unicode-aware author slug helpers."""

import re
import unicodedata

_AUTHOR_SLUG_SEPARATOR_RE = re.compile(r"[^\w]+", re.UNICODE)


def author_slug(name: str) -> str:
    """Build a stable display slug without collapsing non-Latin names to ``unknown``."""
    normalized = unicodedata.normalize("NFKC", name or "").strip().casefold()
    return _AUTHOR_SLUG_SEPARATOR_RE.sub("-", normalized).strip("-_") or "unknown"
