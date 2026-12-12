"""Unicode-aware author slug helpers."""

import re
import unicodedata

_AUTHOR_SLUG_SEPARATOR_RE = re.compile(r"[^\w]+", re.UNICODE)
_LEGACY_AUTHOR_SLUG_SEPARATOR_RE = re.compile(r"[^a-z0-9]+")


def author_slug(name: str) -> str:
    """Build a stable display slug without collapsing non-Latin names to ``unknown``."""
    normalized = unicodedata.normalize("NFKC", name or "").strip().casefold()
    return _AUTHOR_SLUG_SEPARATOR_RE.sub("-", normalized).strip("-_") or "unknown"


def legacy_author_slug(name: str) -> str:
    """Reproduce the pre-Unicode ASCII slug for backward-compatible dismissal matching."""
    cleaned = _LEGACY_AUTHOR_SLUG_SEPARATOR_RE.sub("-", (name or "").strip().lower()).strip("-")
    return cleaned or "unknown"


def author_slug_aliases(name: str) -> set[str]:
    """Comparable author keys, excluding the collision-prone legacy ``unknown`` fallback."""
    aliases = {author_slug(name)}
    legacy = legacy_author_slug(name)
    if legacy != "unknown":
        aliases.add(legacy)
    return aliases
