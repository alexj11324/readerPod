#!/usr/bin/env python3
"""ReaderPod iOS I18N String Catalog & Localization Guard.

Validates all Apple String Catalogs (`*.xcstrings`) under `ios/`:
1. Valid JSON, `sourceLanguage == "en"`, valid schema version (`1.0` or `1.1`),
   zero `"stale"` keys, and zero `"new"` / `"needs_review"` / missing / empty
   translations for required target locales (`zh-Hans`, `zh-Hant`, `fr`, `ja`, `es`, `ko`)
   unless `shouldTranslate == false`.
2. Format specifier parity (`%@`, `%lld`, `%d`, `%f`, `%1$@`, `%1$(name)lld`, etc.,
   preserving sorted multiset of canonical specifiers AND positional argument type
   compatibility) between source/English and every target locale, including inside
   `variations.plural`, `variations.device`, and `substitutions`.
3. CLDR plural categories present when `variations.plural` is used:
   - `en`, `fr`, `es`: must contain `one` and `other`
   - `zh-Hans`, `zh-Hant`, `ja`, `ko`: must contain `other`
   - If source/English uses plural variations, `fr` and `es` must also provide plural variations.
4. Optional `--strict-code` flag checking zero `NSLocalizedString(` and zero `isChineseUI`
   in `ios/Apps/**/*.swift`.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections import Counter
from pathlib import Path
from typing import Any

REQUIRED_TARGET_LOCALES: tuple[str, ...] = (
    "zh-Hans",
    "zh-Hant",
    "fr",
    "ja",
    "es",
    "ko",
)
ALL_LOCALES: tuple[str, ...] = ("en",) + REQUIRED_TARGET_LOCALES

PLURAL_REQUIRED_CATEGORIES: dict[str, set[str]] = {
    "en": {"one", "other"},
    "fr": {"one", "other"},
    "es": {"one", "other"},
    "zh-Hans": {"other"},
    "zh-Hant": {"other"},
    "ja": {"other"},
    "ko": {"other"},
}
VALID_PLURAL_CATEGORIES: set[str] = {"zero", "one", "two", "few", "many", "other"}
VALID_DEVICE_CATEGORIES: set[str] = {
    "appletv",
    "applevision",
    "applewatch",
    "ipad",
    "iphone",
    "ipod",
    "mac",
    "other",
}

SKIP_DIR_NAMES: set[str] = {
    ".build",
    ".git",
    "DerivedData",
    "PackageCache",
    "SourcePackages",
}

# Matches either escaped literal percent (`%%`), xcstrings substitution (`%#@name@` / `%2$#@name@`),
# substitution inner arg (`%arg`), or printf/Foundation format specifier (`%1$(count)lld`, `%@`, `%.2f`, etc.).
TOKEN_RE = re.compile(
    r"%%"
    r"|%(?:(?P<sub_pos>\d+)\$)?#@(?P<sub_name>[A-Za-z0-9_]+)@"
    r"|(?P<sub_arg>%arg\b)"
    r"|%(?:(?P<pos>\d+)\$)?(?:\((?P<var>[^)]+)\))?(?P<flags>[-+ #0]*)(?P<width>\d+|\*)?(?P<prec>\.(?:\d+|\*))?(?P<len>hh|h|ll|l|q|L|z|t|j)?(?P<conv>[@dDiIuUxXoOfFeEgGaAcCsSp])"
)


def parse_specifiers(text: str) -> tuple[list[str], dict[int, str], list[tuple[int | None, str]], int]:
    """Extracts format specifiers from a localized string.

    Returns:
      - multiset: list of canonical specifier strings (e.g. ['%@', '%lld'])
      - positional_types: dict mapping 1-based positional index -> canonical specifier
      - substitutions: list of (optional 1-based pos, substitution_name)
      - sub_arg_count: count of `%arg` occurrences (inside substitution plural values)
    """
    multiset: list[str] = []
    positional_types: dict[int, str] = {}
    substitutions: list[tuple[int | None, str]] = []
    sub_arg_count = 0
    implicit_pos = 1

    for match in TOKEN_RE.finditer(text):
        raw = match.group(0)
        if raw == "%%":
            continue
        if match.group("sub_name") is not None:
            pos_str = match.group("sub_pos")
            pos = int(pos_str) if pos_str else None
            substitutions.append((pos, match.group("sub_name")))
            if pos is None:
                implicit_pos += 1
            continue
        if match.group("sub_arg") is not None:
            sub_arg_count += 1
            continue

        conv = match.group("conv")
        length = match.group("len") or ""
        flags = match.group("flags") or ""
        width = match.group("width") or ""
        prec = match.group("prec") or ""
        canonical = f"%{flags}{width}{prec}{length}{conv}"
        multiset.append(canonical)

        pos_str = match.group("pos")
        if pos_str:
            pos = int(pos_str)
        else:
            pos = implicit_pos
            implicit_pos += 1
        positional_types[pos] = canonical

    return sorted(multiset), positional_types, substitutions, sub_arg_count


def normalize_sub_type(format_specifier: str) -> str:
    spec = format_specifier.strip()
    return spec if spec.startswith("%") else f"%{spec}"


class GuardContext:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.errors: list[tuple[str, str, int, str]] = []
        self.catalogs_checked = 0
        self.keys_checked = 0

    def fail(self, rule: str, path: Path, msg: str, line: int = 1) -> None:
        try:
            rel = str(path.relative_to(self.root))
        except ValueError:
            rel = str(path)
        self.errors.append((rule, rel, line, msg))


def discover_catalogs(root: Path, explicit_paths: list[str]) -> list[Path]:
    catalogs: list[Path] = []
    search_roots = [Path(p) if Path(p).is_absolute() else (root / p) for p in explicit_paths] if explicit_paths else [root / "ios"]

    for target in search_roots:
        if target.is_file():
            if target.suffix == ".xcstrings":
                catalogs.append(target)
            continue
        if not target.exists():
            continue
        for dirpath, dirnames, filenames in os.walk(target):
            dirnames[:] = [
                d for d in sorted(dirnames)
                if d not in SKIP_DIR_NAMES and not d.endswith(".xcodeproj") and not d.endswith(".xcworkspace")
            ]
            for fn in sorted(filenames):
                if fn.endswith(".xcstrings"):
                    catalogs.append(Path(dirpath) / fn)
    return sorted(set(catalogs))


def expected_source_specifiers(key: str, entry: dict[str, Any]) -> tuple[list[str], dict[int, str], bool]:
    """Determines canonical source format specifiers and whether source uses plural variations."""
    localizations = entry.get("localizations")
    en_loc = localizations.get("en") if isinstance(localizations, dict) else None

    if isinstance(en_loc, dict):
        if isinstance(en_loc.get("substitutions"), dict):
            # Build expected specifiers from en stringUnit + substitutions
            su = en_loc.get("stringUnit", {})
            en_val = su.get("value", key) if isinstance(su, dict) else key
            multiset, pos_types, subs, _ = parse_specifiers(en_val)
            combined = list(multiset)
            combined_pos = dict(pos_types)
            en_subs = en_loc["substitutions"]
            for pos, sub_name in subs:
                sub_obj = en_subs.get(sub_name)
                if isinstance(sub_obj, dict):
                    fmt = normalize_sub_type(str(sub_obj.get("formatSpecifier", "@")))
                    combined.append(fmt)
                    arg_num = sub_obj.get("argNum", pos)
                    if isinstance(arg_num, int):
                        combined_pos[arg_num] = fmt
            return sorted(combined), combined_pos, True

        variations = en_loc.get("variations")
        if isinstance(variations, dict) and isinstance(variations.get("plural"), dict):
            plural_map = variations["plural"]
            other = plural_map.get("other")
            if isinstance(other, dict) and isinstance(other.get("stringUnit"), dict):
                val = other["stringUnit"].get("value", "")
                if isinstance(val, str):
                    ms, pt, _, _ = parse_specifiers(val)
                    return ms, pt, True

        su = en_loc.get("stringUnit")
        if isinstance(su, dict) and isinstance(su.get("value"), str):
            ms, pt, _, _ = parse_specifiers(su["value"])
            return ms, pt, False

    ms, pt, _, _ = parse_specifiers(key)
    return ms, pt, False


def validate_string_unit(
    ctx: GuardContext,
    path: Path,
    key: str,
    locale: str,
    unit_obj: Any,
    source_non_empty: bool,
    context_label: str,
) -> str | None:
    if not isinstance(unit_obj, dict):
        ctx.fail("INVALID_STRING_UNIT", path, f"Key {key!r} [{locale}{context_label}]: stringUnit must be an object")
        return None
    state = unit_obj.get("state")
    value = unit_obj.get("value")
    if state in ("new", "stale", "needs_review") or state != "translated":
        ctx.fail(
            "UNTRANSLATED_ENTRY",
            path,
            f"Key {key!r} [{locale}{context_label}]: stringUnit.state must be 'translated' (got {state!r})",
        )
    if not isinstance(value, str):
        ctx.fail("INVALID_STRING_VALUE", path, f"Key {key!r} [{locale}{context_label}]: stringUnit.value must be a string")
        return None
    if source_non_empty and value == "":
        ctx.fail("EMPTY_TRANSLATION", path, f"Key {key!r} [{locale}{context_label}]: empty translation for non-empty source key")
    return value


def check_specifier_parity(
    ctx: GuardContext,
    path: Path,
    key: str,
    locale: str,
    target_multiset: list[str],
    target_pos: dict[int, str],
    source_multiset: list[str],
    source_pos: dict[int, str],
    context_label: str,
) -> None:
    if Counter(target_multiset) != Counter(source_multiset):
        ctx.fail(
            "FORMAT_SPECIFIER_MISMATCH",
            path,
            f"Key {key!r} [{locale}{context_label}]: format specifier multiset {target_multiset} != source {source_multiset}",
        )
        return
    for pos, spec in target_pos.items():
        if pos in source_pos and source_pos[pos] != spec:
            ctx.fail(
                "POSITIONAL_SPECIFIER_TYPE_MISMATCH",
                path,
                f"Key {key!r} [{locale}{context_label}]: positional argument %{pos}$ has type {spec}, expected {source_pos[pos]}",
            )


def validate_variations(
    ctx: GuardContext,
    path: Path,
    key: str,
    locale: str,
    variations: Any,
    source_multiset: list[str],
    source_pos: dict[int, str],
    source_non_empty: bool,
    inside_substitution: bool = False,
    context_prefix: str = "",
) -> bool:
    """Validates `variations` object. Returns True if it contains a `plural` variation."""
    if not isinstance(variations, dict) or not variations:
        ctx.fail("INVALID_VARIATIONS", path, f"Key {key!r} [{locale}{context_prefix}]: variations must be a non-empty object")
        return False

    has_plural = False
    for var_kind, var_map in variations.items():
        if var_kind == "plural":
            has_plural = True
            if not isinstance(var_map, dict) or not var_map:
                ctx.fail("INVALID_PLURAL", path, f"Key {key!r} [{locale}{context_prefix}]: variations.plural must be a non-empty object")
                continue
            present = set(var_map.keys())
            unknown = present - VALID_PLURAL_CATEGORIES
            if unknown:
                ctx.fail("INVALID_PLURAL_CATEGORY", path, f"Key {key!r} [{locale}{context_prefix}]: unknown CLDR plural categories {sorted(unknown)}")
            required = PLURAL_REQUIRED_CATEGORIES.get(locale, {"other"})
            missing = required - present
            if missing:
                ctx.fail(
                    "MISSING_CLDR_PLURAL_CATEGORY",
                    path,
                    f"Key {key!r} [{locale}{context_prefix}]: missing required CLDR plural categories {sorted(missing)} (present: {sorted(present)})",
                )
            for cat, branch in var_map.items():
                label = f"{context_prefix}.plural.{cat}"
                if not isinstance(branch, dict):
                    ctx.fail("INVALID_PLURAL_BRANCH", path, f"Key {key!r} [{locale}{label}]: branch must be an object")
                    continue
                if "stringUnit" in branch:
                    val = validate_string_unit(ctx, path, key, locale, branch["stringUnit"], source_non_empty, label)
                    if val is not None:
                        ms, pt, _, sub_args = parse_specifiers(val)
                        if inside_substitution:
                            if sub_args == 0 and not ms:
                                ctx.fail(
                                    "SUBSTITUTION_MISSING_ARG",
                                    path,
                                    f"Key {key!r} [{locale}{label}]: substitution plural branch must reference %arg",
                                )
                        else:
                            check_specifier_parity(ctx, path, key, locale, ms, pt, source_multiset, source_pos, label)
                elif "variations" in branch:
                    validate_variations(
                        ctx,
                        path,
                        key,
                        locale,
                        branch["variations"],
                        source_multiset,
                        source_pos,
                        source_non_empty,
                        inside_substitution=inside_substitution,
                        context_prefix=label,
                    )
                else:
                    ctx.fail("MISSING_STRING_UNIT", path, f"Key {key!r} [{locale}{label}]: branch missing stringUnit/variations")

        elif var_kind == "device":
            if not isinstance(var_map, dict) or not var_map:
                ctx.fail("INVALID_DEVICE_VARIATION", path, f"Key {key!r} [{locale}{context_prefix}]: variations.device must be a non-empty object")
                continue
            unknown = set(var_map.keys()) - VALID_DEVICE_CATEGORIES
            if unknown:
                ctx.fail("INVALID_DEVICE_CATEGORY", path, f"Key {key!r} [{locale}{context_prefix}]: unknown device categories {sorted(unknown)}")
            for dev, branch in var_map.items():
                label = f"{context_prefix}.device.{dev}"
                if not isinstance(branch, dict):
                    ctx.fail("INVALID_DEVICE_BRANCH", path, f"Key {key!r} [{locale}{label}]: branch must be an object")
                    continue
                if "stringUnit" in branch:
                    val = validate_string_unit(ctx, path, key, locale, branch["stringUnit"], source_non_empty, label)
                    if val is not None and not inside_substitution:
                        ms, pt, _, _ = parse_specifiers(val)
                        check_specifier_parity(ctx, path, key, locale, ms, pt, source_multiset, source_pos, label)
                elif "variations" in branch:
                    if validate_variations(
                        ctx,
                        path,
                        key,
                        locale,
                        branch["variations"],
                        source_multiset,
                        source_pos,
                        source_non_empty,
                        inside_substitution=inside_substitution,
                        context_prefix=label,
                    ):
                        has_plural = True
                else:
                    ctx.fail("MISSING_STRING_UNIT", path, f"Key {key!r} [{locale}{label}]: branch missing stringUnit/variations")
        else:
            ctx.fail("UNKNOWN_VARIATION_KIND", path, f"Key {key!r} [{locale}{context_prefix}]: unsupported variation kind {var_kind!r}")

    return has_plural


def validate_localization_entry(
    ctx: GuardContext,
    path: Path,
    key: str,
    locale: str,
    loc_obj: Any,
    source_multiset: list[str],
    source_pos: dict[int, str],
    source_non_empty: bool,
) -> bool:
    """Validates a single locale entry. Returns True if plural variations were used."""
    if not isinstance(loc_obj, dict):
        ctx.fail("INVALID_LOCALIZATION", path, f"Key {key!r} [{locale}]: localization must be an object")
        return False

    has_plural = False

    if "substitutions" in loc_obj:
        su = loc_obj.get("stringUnit")
        val = validate_string_unit(ctx, path, key, locale, su, source_non_empty, "")
        subs_obj = loc_obj.get("substitutions")
        if not isinstance(subs_obj, dict) or not subs_obj:
            ctx.fail("INVALID_SUBSTITUTIONS", path, f"Key {key!r} [{locale}]: substitutions must be a non-empty object")
            return False

        if val is not None:
            ms, pt, sub_refs, _ = parse_specifiers(val)
            combined = list(ms)
            combined_pos = dict(pt)
            referenced_names = {name for _, name in sub_refs}
            for pos, name in sub_refs:
                if name not in subs_obj:
                    ctx.fail("MISSING_SUBSTITUTION_DEF", path, f"Key {key!r} [{locale}]: references undefined substitution %#@{name}@")
                    continue
                sub_def = subs_obj[name]
                if not isinstance(sub_def, dict):
                    ctx.fail("INVALID_SUBSTITUTION_DEF", path, f"Key {key!r} [{locale}]: substitution {name!r} must be an object")
                    continue
                fmt = normalize_sub_type(str(sub_def.get("formatSpecifier", "@")))
                combined.append(fmt)
                arg_num = sub_def.get("argNum", pos)
                if isinstance(arg_num, int):
                    combined_pos[arg_num] = fmt
            for name, sub_def in subs_obj.items():
                if name not in referenced_names:
                    ctx.fail("UNUSED_SUBSTITUTION_DEF", path, f"Key {key!r} [{locale}]: substitution {name!r} is never referenced in stringUnit.value")
                if isinstance(sub_def, dict) and "variations" in sub_def:
                    if validate_variations(
                        ctx,
                        path,
                        key,
                        locale,
                        sub_def["variations"],
                        source_multiset,
                        source_pos,
                        source_non_empty,
                        inside_substitution=True,
                        context_prefix=f".substitutions.{name}",
                    ):
                        has_plural = True
                else:
                    ctx.fail("INVALID_SUBSTITUTION_DEF", path, f"Key {key!r} [{locale}]: substitution {name!r} missing variations")
            check_specifier_parity(ctx, path, key, locale, sorted(combined), combined_pos, source_multiset, source_pos, "")
        return has_plural

    if "variations" in loc_obj:
        has_plural = validate_variations(
            ctx,
            path,
            key,
            locale,
            loc_obj["variations"],
            source_multiset,
            source_pos,
            source_non_empty,
        )
        return has_plural

    if "stringUnit" in loc_obj:
        val = validate_string_unit(ctx, path, key, locale, loc_obj["stringUnit"], source_non_empty, "")
        if val is not None:
            ms, pt, _, _ = parse_specifiers(val)
            check_specifier_parity(ctx, path, key, locale, ms, pt, source_multiset, source_pos, "")
        return False

    ctx.fail("EMPTY_LOCALIZATION", path, f"Key {key!r} [{locale}]: must contain stringUnit, variations, or substitutions")
    return False


def validate_catalog(ctx: GuardContext, path: Path) -> None:
    ctx.catalogs_checked += 1
    try:
        raw = path.read_text(encoding="utf-8")
        doc = json.loads(raw)
    except Exception as exc:
        ctx.fail("INVALID_JSON", path, f"Failed to parse String Catalog JSON: {exc}")
        return

    if not isinstance(doc, dict):
        ctx.fail("INVALID_SCHEMA", path, "String Catalog root must be a JSON object")
        return

    source_lang = doc.get("sourceLanguage")
    if source_lang != "en":
        ctx.fail("INVALID_SOURCE_LANGUAGE", path, f"sourceLanguage must be 'en' (got {source_lang!r})")

    version = doc.get("version")
    if version not in ("1.0", "1.1"):
        ctx.fail("INVALID_VERSION", path, f"version must be '1.0' or '1.1' (got {version!r})")

    strings = doc.get("strings")
    if not isinstance(strings, dict):
        ctx.fail("INVALID_STRINGS", path, "Catalog must contain a 'strings' object")
        return

    for key, entry in strings.items():
        ctx.keys_checked += 1
        if not isinstance(entry, dict):
            ctx.fail("INVALID_ENTRY", path, f"Key {key!r}: entry must be an object")
            continue

        extraction_state = entry.get("extractionState")
        if extraction_state == "stale":
            ctx.fail("STALE_KEY", path, f"Key {key!r}: extractionState is 'stale' (remove orphaned catalog keys)")
            continue

        if entry.get("shouldTranslate") is False:
            continue

        localizations = entry.get("localizations")
        if not isinstance(localizations, dict):
            ctx.fail("MISSING_LOCALIZATIONS", path, f"Key {key!r}: missing 'localizations' object")
            continue

        source_multiset, source_pos, source_has_plural = expected_source_specifiers(key, entry)
        source_non_empty = len(key) > 0

        # Require explicit `en` localization so xcstringstool always emits `en.lproj`
        # (without `en.lproj`, bilingual [en, zh-Hans] devices fall through to `zh-Hans`).
        if "en" not in localizations:
            ctx.fail("MISSING_LOCALE", path, f"Key {key!r}: missing explicit 'en' localization (required for en.lproj compilation)")
        else:
            validate_localization_entry(
                ctx, path, key, "en", localizations["en"], source_multiset, source_pos, source_non_empty
            )

        # Validate all 6 required target locales
        for locale in REQUIRED_TARGET_LOCALES:
            if locale not in localizations:
                ctx.fail("MISSING_LOCALE", path, f"Key {key!r}: missing required locale '{locale}'")
                continue
            loc_has_plural = validate_localization_entry(
                ctx, path, key, locale, localizations[locale], source_multiset, source_pos, source_non_empty
            )
            if source_has_plural and locale in ("fr", "es") and not loc_has_plural:
                ctx.fail(
                    "MISSING_PLURAL_VARIATION",
                    path,
                    f"Key {key!r} [{locale}]: source uses CLDR pluralization, so '{locale}' must also define plural variations (one + other)",
                )


def validate_strict_code(ctx: GuardContext, apps_dir: Path) -> int:
    nslocalized_re = re.compile(r"\bNSLocalizedString\s*\(")
    chinese_ui_re = re.compile(r"\bisChineseUI\b")
    scanned = 0
    if not apps_dir.exists():
        return 0

    for dirpath, dirnames, filenames in os.walk(apps_dir):
        dirnames[:] = [d for d in sorted(dirnames) if d not in SKIP_DIR_NAMES]
        for fn in sorted(filenames):
            if not fn.endswith(".swift"):
                continue
            file_path = Path(dirpath) / fn
            scanned += 1
            for line_no, line in enumerate(file_path.read_text(encoding="utf-8").splitlines(), 1):
                stripped = line.strip()
                if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
                    continue
                code_part = line.split("//", 1)[0]
                if nslocalized_re.search(code_part):
                    ctx.fail(
                        "NO_NSLOCALIZEDSTRING",
                        file_path,
                        f"Use String(localized:) or LocalizedStringKey instead of legacy NSLocalizedString(: {stripped}",
                        line=line_no,
                    )
                if chinese_ui_re.search(code_part):
                    ctx.fail(
                        "NO_HARDCODED_ISCHINESEUI",
                        file_path,
                        f"Remove hardcoded isChineseUI branch and use standard String Catalog localization: {stripped}",
                        line=line_no,
                    )
    return scanned


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate ReaderPod iOS String Catalogs (.xcstrings) and localization hygiene.")
    parser.add_argument(
        "paths",
        nargs="*",
        help="Optional catalog files or directories to inspect (defaults to ios/).",
    )
    parser.add_argument(
        "--root",
        default=str(Path(__file__).resolve().parent.parent),
        help="Repository root directory.",
    )
    parser.add_argument(
        "--strict-code",
        action="store_true",
        help="Also verify zero NSLocalizedString( and zero isChineseUI in ios/Apps.",
    )
    args = parser.parse_args(argv)

    root = Path(args.root).resolve()
    ctx = GuardContext(root)

    catalogs = discover_catalogs(root, args.paths)
    if not catalogs:
        ctx.fail("NO_CATALOGS_FOUND", root / "ios", "No *.xcstrings String Catalog files found")
    else:
        for catalog in catalogs:
            validate_catalog(ctx, catalog)

    scanned_swift = 0
    if args.strict_code:
        scanned_swift = validate_strict_code(ctx, root / "ios" / "Apps")

    if ctx.errors:
        for rule, rel, line, msg in ctx.errors:
            print(f"::error file={rel},line={line}::[{rule}] {msg}")
        print(
            f"\n[i18n-guard] FAILED: {len(ctx.errors)} violation(s) across {ctx.catalogs_checked} catalog(s) ({ctx.keys_checked} key(s)).",
            file=sys.stderr,
        )
        return 1

    extra = f", {scanned_swift} Swift app file(s) checked (--strict-code)" if args.strict_code else ""
    print(
        f"[i18n-guard] PASS: {ctx.catalogs_checked} catalog(s), {ctx.keys_checked} key(s), 7 locales (en + {', '.join(REQUIRED_TARGET_LOCALES)}){extra}."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
