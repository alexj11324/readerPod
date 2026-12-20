#!/usr/bin/env bash
set -euo pipefail

# Local Affected Tests Auto-Discovery & Runner for ReaderPod iOS/Swift.
#
# Analyzes git diff (or explicit --files) under ios/ to extract modified/declared
# Swift domain symbols, reverse-scans ReaderPodCoreTests and ReaderPodAppTests
# (supporting XCTestCase, Swift Testing @Suite/struct, and top-level @Test funcs),
# and lists or executes only the affected test suites with clear trigger reasons.
#
# Dependencies: bash (3.2+ compatible), python3, git (plus swift / xcrun /
# scripts/readerpod-xcodebuild.sh only when --run executes tests).

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"

usage() {
  cat <<'EOF'
Usage: scripts/ios-affected-tests.sh [options]

Options:
  --base <ref>             Git ref to diff against (default: origin/main if present, else HEAD~1)
  --files <f1,f2,...>      Comma-separated changed file paths (skips git diff; repeatable)
  --list                   Print human-readable affected symbols, tests, and flags (default)
  --json                   Print machine-readable JSON:
                           {changed_files, symbols, core_tests, app_tests, xcodebuild_args}
  --run                    Execute affected ReaderPodCore (swift test) and ReaderPodAppTests
                           (scripts/readerpod-xcodebuild.sh) tests; fail closed on failure
  --sim-udid <udid>        iOS Simulator UDID for --run (auto-resolves iPhone Simulator if omitted)
  --repo-root <dir>        Override repository root (default: git top-level of current directory)
  -h, --help               Show this help text

Examples:
  bash scripts/ios-affected-tests.sh --list
  bash scripts/ios-affected-tests.sh --base origin/main --json
  bash scripts/ios-affected-tests.sh --files ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift --list
  bash scripts/ios-affected-tests.sh --run
EOF
}

BASE_REF=""
FILES_CSV=""
MODE="list"
MODE_EXPLICIT=0
SIM_UDID=""
REPO_ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base)
      [[ $# -ge 2 ]] || { echo "Error: --base requires an argument." >&2; exit 2; }
      BASE_REF="$2"
      shift 2
      ;;
    --base=*)
      BASE_REF="${1#*=}"
      shift
      ;;
    --files)
      [[ $# -ge 2 ]] || { echo "Error: --files requires an argument." >&2; exit 2; }
      if [[ -n "$FILES_CSV" ]]; then
        FILES_CSV="${FILES_CSV},$2"
      else
        FILES_CSV="$2"
      fi
      shift 2
      ;;
    --files=*)
      val="${1#*=}"
      if [[ -n "$FILES_CSV" ]]; then
        FILES_CSV="${FILES_CSV},${val}"
      else
        FILES_CSV="$val"
      fi
      shift
      ;;
    --list)
      if [[ "$MODE_EXPLICIT" == 1 && "$MODE" == "json" ]]; then
        echo "Error: --list and --json cannot be combined." >&2
        exit 2
      fi
      if [[ "$MODE" != "run" ]]; then
        MODE="list"
      fi
      MODE_EXPLICIT=1
      shift
      ;;
    --json)
      if [[ "$MODE_EXPLICIT" == 1 && "$MODE" != "json" ]]; then
        echo "Error: --json cannot be combined with --list or --run." >&2
        exit 2
      fi
      MODE="json"
      MODE_EXPLICIT=1
      shift
      ;;
    --run)
      if [[ "$MODE_EXPLICIT" == 1 && "$MODE" == "json" ]]; then
        echo "Error: --run cannot be combined with --json." >&2
        exit 2
      fi
      MODE="run"
      MODE_EXPLICIT=1
      shift
      ;;
    --sim-udid)
      [[ $# -ge 2 ]] || { echo "Error: --sim-udid requires an argument." >&2; exit 2; }
      SIM_UDID="$2"
      shift 2
      ;;
    --sim-udid=*)
      SIM_UDID="${1#*=}"
      shift
      ;;
    --repo-root)
      [[ $# -ge 2 ]] || { echo "Error: --repo-root requires an argument." >&2; exit 2; }
      REPO_ROOT="$2"
      shift 2
      ;;
    --repo-root=*)
      REPO_ROOT="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required." >&2
  exit 2
fi

if [[ -z "$REPO_ROOT" ]]; then
  if git_top="$(git rev-parse --show-toplevel 2>/dev/null)" && [[ -n "$git_top" ]]; then
    REPO_ROOT="$(cd -P "$git_top" && pwd -P)"
  else
    REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"
  fi
else
  [[ -d "$REPO_ROOT" ]] || { echo "Error: --repo-root does not exist: $REPO_ROOT" >&2; exit 2; }
  REPO_ROOT="$(cd -P "$REPO_ROOT" && pwd -P)"
fi

ANALYZER_JSON="$(
  python3 - "$REPO_ROOT" "$BASE_REF" "$FILES_CSV" <<'PY'
import glob
import json
import os
import re
import subprocess
import sys
from collections import defaultdict

repo_root = sys.argv[1]
base_ref_arg = sys.argv[2]
files_csv = sys.argv[3]

EMPTY_TREE_SHA = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
MAX_SYMBOLS = 200
MAX_ONE_HOP_CALLERS = 4
MAX_ONE_HOP_TEST_FANOUT = 4

# Standard library, Apple SDK, SwiftUI, UIKit, XCTest, and generic tokens
# that must never trigger broad cross-suite false positives.
STDLIB_AND_SDK_TYPES = {
    "Any", "AnyHashable", "AnyObject", "AnyView", "Alignment", "Array",
    "AsyncImage", "AsyncSequence", "AsyncStream", "AsyncThrowingStream",
    "AttributedString", "Binding", "Bool", "Bundle", "Button", "ButtonStyle",
    "CGColor", "CGContext", "CGFloat", "CGImage", "CGPoint", "CGRect", "CGSize",
    "Calendar", "CancellationError", "CaseIterable", "Character", "Codable",
    "CodingKey", "CodingKeys", "Collection", "Color", "ColorScheme", "Comparable",
    "ContentMode", "CustomStringConvertible", "Data", "Date", "DateFormatter",
    "Decodable", "Decimal", "Dictionary", "DispatchQueue", "Divider", "Double",
    "DynamicTypeSize", "EdgeInsets", "EmptyView", "Encodable", "Environment",
    "EnvironmentObject", "EnvironmentValues", "Equatable", "Error", "FileManager",
    "Float", "FocusState", "Font", "ForEach", "GeometryReader", "Group",
    "HStack", "HTTPURLResponse", "Hashable", "Identifiable", "Image", "IndexPath",
    "IndexSet", "Int", "Int32", "Int64", "JSONDecoder", "JSONEncoder", "Label",
    "LazyHGrid", "LazyHStack", "LazyVGrid", "LazyVStack", "List", "Locale",
    "LocalizedError", "LocalizedStringKey", "MainActor", "NSAttributedString",
    "NSCache", "NSCoder", "NSError", "NSLayoutManager", "NSMutableAttributedString",
    "NSMutableParagraphStyle", "NSNotification", "NSObject", "NSParagraphStyle",
    "NSRange", "NSRegularExpression", "NSString", "NSTextAttachment",
    "NSTextContainer", "NSTextStorage", "Name", "NavigationLink",
    "NavigationStack", "Notification", "NotificationCenter", "Numeric",
    "OSAllocatedUnfairLock", "Observable", "ObservableObject", "ObservedObject",
    "Optional", "Picker", "ProgressView", "Published", "RandomNumberGenerator",
    "Range", "RawRepresentable", "Result", "Scene", "ScenePhase", "SceneStorage",
    "ScrollView", "Section", "Sendable", "Sequence", "Set", "Shape", "ShapeStyle",
    "Spacer", "State", "StateObject", "String", "Substring", "Swift", "SwiftUI",
    "Task", "TaskGroup", "Text", "TextAlignment", "TextEditor", "TextField",
    "TimeInterval", "Timer", "Toggle", "UIAction", "UIApplication", "UIColor",
    "UIContentSizeCategory", "UIDevice", "UIEdgeInsets", "UIFindInteraction",
    "UIFindSession", "UIFont", "UIFontDescriptor", "UIFontMetrics",
    "UIGraphicsImageRenderer", "UIHostingController", "UIImage", "UIMenu",
    "UIPasteboard", "UIReferenceLibraryViewController", "UIScreen", "UIScrollView",
    "UITextRange", "UITextSelection", "UITextView", "UITraitCollection",
    "UIUserInterfaceSizeClass", "UIView", "UIViewController",
    "UIViewRepresentable", "UIWindow", "UInt", "UInt32", "UInt64", "UInt8",
    "URL", "URLComponents", "URLProtocol", "URLQueryItem", "URLRequest",
    "URLResponse", "URLSession", "URLSessionConfiguration", "UUID", "UnitPoint",
    "UserDefaults", "UserInterfaceSizeClass", "VStack", "View", "ViewModifier",
    "ZStack", "Foundation", "UIKit", "Combine", "CoreGraphics", "Observation",
    "StoreKit", "SwiftSoup", "MarkdownUI", "ZIPFoundation", "Testing", "XCTest",
    "XCTestCase", "XCTestExpectation", "ReaderPod", "ReaderPodCore",
    "ReaderPodApp", "ReaderPodAppTests", "ReaderPodCoreTests",
}

NOISE_TOKENS = {
    # Swift keywords & modifiers
    "actor", "any", "as", "associatedtype", "async", "await", "borrowing", "break",
    "case", "catch", "class", "consuming", "continue", "default", "defer", "deinit",
    "didSet", "do", "else", "enum", "extension", "fallthrough", "false",
    "fileprivate", "final", "for", "func", "get", "guard", "if", "import", "in",
    "indirect", "infix", "init", "inout", "internal", "is", "isolated", "lazy",
    "let", "mutating", "nil", "nonisolated", "nonmutating", "open", "operator",
    "optional", "override", "postfix", "prefix", "private", "protocol", "public",
    "repeat", "required", "rethrows", "return", "self", "Self", "set", "some",
    "static", "struct", "subscript", "super", "switch", "throw", "throws", "true",
    "try", "typealias", "unowned", "var", "weak", "where", "while", "willSet",
    # Generic identifiers & UI boilerplate explicitly filtered
    "body", "view", "data", "text", "name", "size", "type", "value", "values",
    "state", "error", "errors", "result", "results", "index", "indices", "count",
    "items", "item", "width", "height", "color", "colors", "style", "styles",
    "title", "titles", "label", "labels", "frame", "frames", "id", "ids", "url",
    "urls", "path", "paths", "key", "keys", "mode", "modes", "kind", "kinds",
    "code", "line", "lines", "row", "rows", "list", "node", "nodes", "left",
    "right", "top", "bottom", "start", "end", "min", "max", "zero", "none",
    "first", "last", "next", "prev", "current", "default", "shared", "main",
    "root", "base", "core", "info", "meta", "flag", "flags", "args", "opts",
    "options", "config", "configuration", "context", "content", "contents",
    "source", "sources", "target", "targets", "input", "output", "buffer",
    "bytes", "cache", "store", "entry", "entries", "record", "records", "block",
    "blocks", "range", "ranges", "offset", "offsets", "length", "limit", "scale",
    "alpha", "point", "rect", "bounds", "origin", "center", "padding", "spacing",
    "margin", "radius", "border", "shadow", "font", "fonts", "icon", "icons",
    "image", "images", "button", "action", "actions", "handler", "handlers",
    "callback", "completion", "delegate", "observer", "request", "response",
    "header", "headers", "status", "message", "messages", "detail", "details",
    "summary", "description", "debugDescription", "rawValue", "allCases", "hash",
    "encode", "decode", "from", "with", "into", "make", "build", "create",
    "update", "delete", "remove", "clear", "reset", "load", "save", "read",
    "write", "fetch", "send", "post", "sync", "run", "stop", "open", "close",
    "show", "hide", "check", "valid", "isValid", "isEmpty", "isEnabled",
    "isSelected", "isLoading", "isHidden", "isActive", "isPlaying", "isFinite",
    "enabled", "selected", "loading", "active", "visible", "hidden", "empty",
    "dirty", "ready", "done", "failed", "pending", "format", "formatted",
    "normalized", "resolved", "cached", "matched", "filtered", "sorted", "mapped",
    "parsed", "encoded", "decoded", "rendered", "layout", "metrics", "theme",
    "dark", "light", "accent", "primary", "secondary", "muted", "background",
    "foreground", "surface", "tint", "opacity", "duration", "delay", "timeout",
    "interval", "timestamp", "date", "time", "createdAt", "updatedAt", "host",
    "domain", "scheme", "query", "fragment", "token", "payload", "json", "html",
    "markdown", "string", "number", "bool", "array", "object", "swift", "uikit",
    "swiftui", "foundation", "xctest", "testing", "expect", "assert", "mock",
    "stub", "fake", "fixture", "sample", "helper", "util", "utils", "append",
    "contains", "prefix", "suffix", "split", "joined", "trimmed", "lowercased",
    "uppercased", "components", "separatedBy", "replacingOccurrences", "rounded",
    "clamped", "compactMap", "flatMap", "filter", "reduce", "enumerated",
    "reversed", "dropFirst", "dropLast", "removeAll", "removeFirst", "removeLast",
    "insert", "keepingCapacity", "withLock", "withCheckedContinuation",
    # SwiftUI / UIKit representable & modifier boilerplate
    "Coordinator", "makeUIView", "updateUIView", "makeCoordinator", "sizeThatFits",
    "dismantleUIView", "makeBody", "onAppear", "onDisappear", "onChange", "task",
    "sheet", "alert", "toolbar", "navigationTitle", "foregroundStyle",
    "foregroundColor", "backgroundColor", "fontWeight", "lineLimit", "lineSpacing",
    "multilineTextAlignment", "fixedSize", "cornerRadius", "clipShape", "overlay",
    "accessibilityIdentifier", "accessibilityLabel", "accessibilityHint",
    "accessibilityValue", "accessibilityHidden", "preferredContentSizeCategory",
    "contentSizeCategory", "colorScheme", "dynamicTypeSize", "horizontalSizeClass",
    "verticalSizeClass", "setNeedsLayout", "layoutIfNeeded", "sizeToFit",
    "attributedText", "isSelectable", "isEditable", "isScrollEnabled",
    "textContainer", "textContainerInset", "lineFragmentPadding", "fontSize",
    "lineHeightMultiple", "paragraphSpacing", "paragraphStyle", "attributes",
    "attributed", "textView", "scrollView", "window", "viewController",
    # XCTest / Swift Testing assertion helpers
    "XCTAssert", "XCTAssertTrue", "XCTAssertFalse", "XCTAssertEqual",
    "XCTAssertNotEqual", "XCTAssertNil", "XCTAssertNotNil", "XCTAssertGreaterThan",
    "XCTAssertGreaterThanOrEqual", "XCTAssertLessThan", "XCTAssertLessThanOrEqual",
    "XCTUnwrap", "XCTFail", "Suite", "Test", "Issue", "Tag", "Comment",
} | STDLIB_AND_SDK_TYPES

NOISE_LOWER = {tok.lower() for tok in NOISE_TOKENS}


def is_meaningful_symbol(sym: str, *, require_compound: bool = False) -> bool:
    """Return True if `sym` is a meaningful domain Swift symbol worth scanning for."""
    if not sym or len(sym) < 4:
        return False
    if sym.startswith("_"):
        return False
    if sym in NOISE_TOKENS or sym.lower() in NOISE_LOWER:
        return False
    # Ignore pure ALL_CAPS short macros/constants unless sufficiently long/specific
    if sym.isupper() and len(sym) < 6:
        return False
    has_upper = any(c.isupper() for c in sym)
    has_lower = any(c.islower() for c in sym)
    has_underscore = "_" in sym.strip("_")
    if require_compound:
        # For arbitrary diff-hunk referenced identifiers, require camelCase /
        # PascalCase / snake_case so generic English words never cause noise.
        if not ((has_upper and has_lower) or (has_underscore and len(sym) >= 6)):
            return False
    else:
        # Even for declarations, single lowercase words < 8 chars are almost always noisy.
        if sym.islower() and not has_underscore and len(sym) < 8:
            return False
    return True


def strip_swift(src: str):
    """Return (code_only, code_and_strings) preserving exact line numbers."""
    out_code = []
    out_cs = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        # Line comment
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            while i < n and src[i] != "\n":
                out_code.append(" ")
                out_cs.append(" ")
                i += 1
            continue
        # Block comment (Swift supports nesting)
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            depth = 1
            out_code.extend([" ", " "])
            out_cs.extend([" ", " "])
            i += 2
            while i < n and depth > 0:
                if src[i] == "/" and i + 1 < n and src[i + 1] == "*":
                    depth += 1
                    out_code.extend([" ", " "])
                    out_cs.extend([" ", " "])
                    i += 2
                elif src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    depth -= 1
                    out_code.extend([" ", " "])
                    out_cs.extend([" ", " "])
                    i += 2
                else:
                    ch = "\n" if src[i] == "\n" else " "
                    out_code.append(ch)
                    out_cs.append(ch)
                    i += 1
            continue
        # String literal (regular, raw #"..."#, or multiline """...""")
        if c == "#" or c == '"':
            hashes = 0
            j = i
            while j < n and src[j] == "#":
                hashes += 1
                j += 1
            if j < n and src[j] == '"':
                triple = src[j : j + 3] == '"""'
                delim_len = 3 if triple else 1
                for k in range(i, j + delim_len):
                    out_code.append(" ")
                    out_cs.append(src[k])
                i = j + delim_len
                closing = '"""' if triple else '"'
                hash_tail = "#" * hashes
                while i < n:
                    if not triple and hashes == 0 and src[i] == "\\" and i + 1 < n:
                        out_code.extend([" ", "\n" if src[i + 1] == "\n" else " "])
                        out_cs.extend([src[i], src[i + 1]])
                        i += 2
                        continue
                    if src[i : i + delim_len] == closing and src[i + delim_len : i + delim_len + hashes] == hash_tail:
                        for k in range(i, i + delim_len + hashes):
                            out_code.append(" ")
                            out_cs.append(src[k])
                        i += delim_len + hashes
                        break
                    out_code.append("\n" if src[i] == "\n" else " ")
                    out_cs.append(src[i])
                    i += 1
                continue
        out_code.append(c)
        out_cs.append(c)
        i += 1
    return "".join(out_code), "".join(out_cs)


def strip_single_diff_line(line: str) -> str:
    """Best-effort comment & string stripper for a standalone removed diff line."""
    s = line.lstrip()
    if s.startswith("//") or s.startswith("/*") or s.startswith("*"):
        return ""
    # Strip trailing // comments outside strings and strip "..." literals
    out = []
    i, n = 0, len(line)
    in_str = False
    while i < n:
        c = line[i]
        if in_str:
            if c == "\\" and i + 1 < n:
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if c == '"':
            in_str = True
            out.append(" ")
            i += 1
            continue
        if c == "/" and i + 1 < n and line[i + 1] == "/":
            break
        out.append(c)
        i += 1
    return "".join(out)


def run_git(args, *, check=True):
    proc = subprocess.run(
        ["git", "-C", repo_root] + args,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if check and proc.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {proc.stderr.strip()}")
    return proc


def resolve_base_ref(explicit_ref: str) -> str:
    if explicit_ref:
        probe = run_git(["rev-parse", "--verify", "--quiet", f"{explicit_ref}^{{commit}}"], check=False)
        if probe.returncode != 0:
            sys.stderr.write(f"Error: Git base ref not found: {explicit_ref}\n")
            sys.exit(2)
        return explicit_ref

    for candidate in ("origin/main", "HEAD~1", "HEAD"):
        probe = run_git(["rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}"], check=False)
        if probe.returncode == 0:
            return candidate
    return EMPTY_TREE_SHA


def normalize_rel_path(raw: str) -> str:
    cleaned = raw.strip()
    if not cleaned:
        return ""
    if os.path.isabs(cleaned):
        rel = os.path.relpath(os.path.realpath(cleaned), os.path.realpath(repo_root))
    else:
        rel = os.path.normpath(cleaned)
    rel = rel.replace("\\", "/")
    if rel.startswith("./"):
        rel = rel[2:]
    return rel


def collect_git_changes(base_ref: str):
    """Return (changed_files, diff_hunks_by_file) using git diff from merge-base + untracked files."""
    if base_ref == EMPTY_TREE_SHA:
        diff_base = EMPTY_TREE_SHA
    else:
        head_probe = run_git(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], check=False)
        if head_probe.returncode == 0:
            mb = run_git(["merge-base", base_ref, "HEAD"], check=False)
            diff_base = mb.stdout.strip() if mb.returncode == 0 and mb.stdout.strip() else base_ref
        else:
            diff_base = base_ref

    diff_proc = run_git(["diff", "--unified=3", "--no-color", diff_base], check=True)
    diff_text = diff_proc.stdout

    changed_files = []
    seen_files = set()
    hunks_by_file = defaultdict(list)

    current_file = None
    old_file = None
    new_line = 0
    in_hunk = False

    for line in diff_text.splitlines():
        if line.startswith("diff --git "):
            in_hunk = False
            current_file = None
            old_file = None
            m = re.match(r"^diff --git a/(.+) b/(.+)$", line)
            if m:
                old_file = normalize_rel_path(m.group(1))
                current_file = normalize_rel_path(m.group(2))
            continue
        if line.startswith("--- "):
            raw_old = line[4:].strip()
            if raw_old.startswith("a/"):
                old_file = normalize_rel_path(raw_old[2:])
            continue
        if line.startswith("+++ "):
            raw_new = line[4:].strip()
            if raw_new == "/dev/null":
                # File deleted; associate removed lines with old_file
                current_file = old_file
            elif raw_new.startswith("b/"):
                current_file = normalize_rel_path(raw_new[2:])
            if current_file and current_file not in seen_files:
                seen_files.add(current_file)
                changed_files.append(current_file)
            continue
        if line.startswith("@@ "):
            m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@", line)
            if m and current_file:
                new_line = int(m.group(1))
                in_hunk = True
                if current_file not in seen_files:
                    seen_files.add(current_file)
                    changed_files.append(current_file)
            continue
        if not in_hunk or not current_file:
            continue
        if line.startswith("+") and not line.startswith("+++"):
            hunks_by_file[current_file].append(("+", new_line, line[1:]))
            new_line += 1
        elif line.startswith("-") and not line.startswith("---"):
            hunks_by_file[current_file].append(("-", new_line, line[1:]))
        elif line.startswith(" "):
            new_line += 1

    # Also capture untracked files under repo (e.g. newly added Swift files not yet staged)
    untracked = run_git(["ls-files", "--others", "--exclude-standard"], check=False)
    if untracked.returncode == 0:
        for raw in untracked.stdout.splitlines():
            rel = normalize_rel_path(raw)
            if rel and rel not in seen_files:
                seen_files.add(rel)
                changed_files.append(rel)

    changed_files.sort()
    return changed_files, hunks_by_file


DECL_TYPE_RE = re.compile(
    r"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|open|final|indirect|nonisolated|static)\s+)*"
    r"(struct|class|enum|actor|protocol|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)\b"
)
DECL_EXT_RE = re.compile(
    r"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|open|nonisolated)\s+)*"
    r"extension\s+([A-Za-z_][A-Za-z0-9_.]*)\b"
)
DECL_VAL_RE = re.compile(
    r"^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|open|nonisolated|static|class|override|mutating|nonmutating|lazy)\s+)*"
    r"(func|var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\b"
)
ANY_DECL_IN_LINE_RE = re.compile(
    r"\b(?:struct|class|enum|actor|protocol|typealias|func|var|let|case)\s+([A-Za-z_][A-Za-z0-9_]*)\b"
)
IDENT_RE = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\b")


def analyze_swift_source_structure(code_only: str):
    """
    Parse top-level types/extensions/values and per-line enclosing top-level & member
    declarations using brace depth on comment/string-stripped Swift source.
    """
    lines = code_only.splitlines()
    top_declared_types = []   # Types directly declared (struct/class/enum/actor/protocol)
    top_level_symbols = []    # All top-level non-private symbols + extension targets/members
    seen_top = set()
    seen_declared_types = set()

    enclosing_top = {}        # 1-based line -> top-level symbol name
    enclosing_member = {}     # 1-based line -> depth-1 member symbol name

    depth = 0
    current_top_name = None
    current_top_is_ext = False
    current_top_is_priv = False
    pending_top = None        # (name, is_ext, is_priv) awaiting opening '{'

    current_member_name = None
    current_member_is_priv = False
    pending_member = None     # (name, is_priv) awaiting opening '{'

    def add_top(sym: str):
        if sym not in seen_top and is_meaningful_symbol(sym):
            seen_top.add(sym)
            top_level_symbols.append(sym)

    for lineno, line in enumerate(lines, 1):
        s = line.strip()
        is_priv = bool(re.search(r"\b(?:private|fileprivate)\b", s))

        if depth == 0:
            current_top_name = None
            current_top_is_ext = False
            current_top_is_priv = False
            current_member_name = None
            pending_member = None

            if pending_top is not None and "{" in line:
                current_top_name, current_top_is_ext, current_top_is_priv = pending_top
                pending_top = None
            elif s:
                m_type = DECL_TYPE_RE.match(s)
                m_ext = DECL_EXT_RE.match(s) if not m_type else None
                m_val = DECL_VAL_RE.match(s) if (not m_type and not m_ext) else None

                if m_type:
                    kind, name = m_type.group(1), m_type.group(2)
                    if not is_priv:
                        add_top(name)
                        if kind in ("struct", "class", "enum", "actor", "protocol") and name not in seen_declared_types and is_meaningful_symbol(name):
                            seen_declared_types.add(name)
                            top_declared_types.append(name)
                    if "{" in line:
                        current_top_name, current_top_is_ext, current_top_is_priv = name, False, is_priv
                    elif kind != "typealias":
                        pending_top = (name, False, is_priv)
                elif m_ext:
                    target = m_ext.group(1).split(".")[-1]
                    if not is_priv:
                        add_top(target)
                    if "{" in line:
                        current_top_name, current_top_is_ext, current_top_is_priv = target, True, is_priv
                    else:
                        pending_top = (target, True, is_priv)
                elif m_val:
                    name = m_val.group(2)
                    if not is_priv:
                        add_top(name)
                    if "{" in line:
                        current_top_name, current_top_is_ext, current_top_is_priv = name, False, is_priv
                    else:
                        pending_top = (name, False, is_priv)

        elif depth == 1:
            current_member_name = None
            current_member_is_priv = False
            if pending_member is not None and "{" in line:
                current_member_name, current_member_is_priv = pending_member
                pending_member = None
            elif s:
                m_val = DECL_VAL_RE.match(s)
                m_nested = DECL_TYPE_RE.match(s) if not m_val else None
                if m_val:
                    name = m_val.group(2)
                    if current_top_is_ext and not is_priv and not current_top_is_priv:
                        add_top(name)
                    if "{" in line:
                        current_member_name, current_member_is_priv = name, is_priv
                    else:
                        # Stored properties (`let foo = ...`) have no `{` block, still mark this line
                        enclosing_member[lineno] = name if not is_priv else None
                        if "(" in line or m_val.group(1) in ("func", "var"):
                            pending_member = (name, is_priv)
                elif m_nested:
                    name = m_nested.group(2)
                    if "{" in line:
                        current_member_name, current_member_is_priv = name, is_priv
                    else:
                        pending_member = (name, is_priv)

        # Record enclosing context for this line
        active_top = current_top_name or (pending_top[0] if pending_top else None)
        if active_top and not current_top_is_priv:
            enclosing_top[lineno] = active_top

        active_member = current_member_name or (pending_member[0] if pending_member else None)
        if active_member and not current_member_is_priv and lineno not in enclosing_member:
            enclosing_member[lineno] = active_member

        delta = line.count("{") - line.count("}")
        new_depth = max(0, depth + delta)
        if new_depth == 0:
            current_top_name = None
            current_top_is_ext = False
            current_top_is_priv = False
            current_member_name = None
            pending_member = None
        elif new_depth == 1 and depth > 1:
            current_member_name = None
            current_member_is_priv = False
            pending_member = None
        depth = new_depth

    return {
        "lines": lines,
        "top_declared_types": top_declared_types,
        "top_level_symbols": top_level_symbols,
        "enclosing_top": enclosing_top,
        "enclosing_member": enclosing_member,
    }


def parse_test_file(path: str):
    """
    Parse a Swift test file to extract runnable test entries (XCTestCase subclasses,
    Swift Testing @Suite / @Test-bearing structs/classes/actors, and top-level @Test funcs)
    along with their line ranges and comment-stripped text for symbol scanning.
    """
    with open(path, encoding="utf-8", errors="replace") as f:
        raw = f.read()
    code_only, code_and_strings = strip_swift(raw)
    lines = code_only.splitlines()
    scan_lines = code_and_strings.splitlines()

    blocks = []
    depth = 0
    pending_attrs = []
    attr_paren_depth = 0
    current = None
    awaiting_brace = None

    def flush_block(end_line: int):
        nonlocal current
        if current is not None:
            current["end"] = end_line
            current["body"] = "\n".join(lines[current["start"] - 1 : end_line])
            blocks.append(current)
            current = None

    for idx, line in enumerate(lines, 1):
        s = line.strip()
        if depth == 0:
            if awaiting_brace is not None:
                awaiting_brace["header"] += " " + s
                if "{" in line:
                    if awaiting_brace["kind"] in ("struct", "class", "actor"):
                        if re.search(r":\s*[^{]*\bXCTestCase\b", awaiting_brace["header"]):
                            awaiting_brace["is_xctest"] = True
                    current = awaiting_brace
                    awaiting_brace = None
                elif s.startswith("@") and not awaiting_brace["header"].strip():
                    awaiting_brace = None

            if current is None and awaiting_brace is None:
                if attr_paren_depth > 0:
                    pending_attrs.append(s)
                    attr_paren_depth = max(0, attr_paren_depth + s.count("(") - s.count(")"))
                    s_no_attr = ""
                elif s.startswith("@"):
                    # Consume leading @Attr(...) prefixes on the same line
                    rest = s
                    while rest.startswith("@"):
                        m_at = re.match(r"^@[A-Za-z_][A-Za-z0-9_]*", rest)
                        if not m_at:
                            break
                        pos = m_at.end()
                        if pos < len(rest) and rest[pos] == "(":
                            pdepth = 1
                            pos += 1
                            while pos < len(rest) and pdepth > 0:
                                if rest[pos] == "(":
                                    pdepth += 1
                                elif rest[pos] == ")":
                                    pdepth -= 1
                                pos += 1
                            pending_attrs.append(rest[:pos])
                            if pdepth > 0:
                                attr_paren_depth = pdepth
                                rest = ""
                                break
                            rest = rest[pos:].lstrip()
                        else:
                            pending_attrs.append(rest[:pos])
                            rest = rest[pos:].lstrip()
                    s_no_attr = rest
                else:
                    s_no_attr = s

                if s_no_attr:
                    is_priv = bool(re.search(r"\b(?:private|fileprivate)\b", s_no_attr))
                    attrs_joined = " ".join(pending_attrs)
                    has_suite = bool(re.search(r"@Suite\b", attrs_joined))
                    has_test = bool(re.search(r"@Test\b", attrs_joined))

                    m_type = re.match(
                        r"^(?:(?:public|internal|private|fileprivate|open|final|indirect|nonisolated)\s+)*"
                        r"(struct|class|actor)\s+([A-Za-z_][A-Za-z0-9_]*)\b(.*)",
                        s_no_attr,
                    )
                    m_ext = re.match(
                        r"^(?:(?:public|internal|private|fileprivate|open|nonisolated)\s+)*"
                        r"extension\s+([A-Za-z_][A-Za-z0-9_.]*)\b",
                        s_no_attr,
                    )
                    m_func = re.match(
                        r"^(?:(?:public|internal|private|fileprivate|open|nonisolated)\s+)*"
                        r"func\s+([A-Za-z_][A-Za-z0-9_]*)\b",
                        s_no_attr,
                    )

                    decl = None
                    if m_type:
                        kind, name, rest_hdr = m_type.group(1), m_type.group(2), m_type.group(3)
                        is_xctest = bool(re.search(r":\s*[^{]*\bXCTestCase\b", rest_hdr))
                        decl = {
                            "kind": kind,
                            "name": name,
                            "start": idx,
                            "header": rest_hdr,
                            "has_suite": has_suite,
                            "has_test": False,
                            "is_xctest": is_xctest,
                            "is_private": is_priv,
                        }
                    elif m_ext:
                        name = m_ext.group(1).split(".")[-1]
                        decl = {
                            "kind": "extension",
                            "name": name,
                            "start": idx,
                            "header": s_no_attr,
                            "has_suite": has_suite,
                            "has_test": False,
                            "is_xctest": False,
                            "is_private": is_priv,
                        }
                    elif m_func and has_test:
                        name = m_func.group(1)
                        decl = {
                            "kind": "func",
                            "name": name,
                            "start": idx,
                            "header": s_no_attr,
                            "has_suite": False,
                            "has_test": True,
                            "is_xctest": False,
                            "is_private": is_priv,
                        }

                    if decl is not None:
                        pending_attrs = []
                        attr_paren_depth = 0
                        if "{" in line:
                            current = decl
                        else:
                            awaiting_brace = decl
                    elif not s.startswith("#") and not s.startswith("import "):
                        pending_attrs = []
                        attr_paren_depth = 0

        delta = line.count("{") - line.count("}")
        new_depth = max(0, depth + delta)
        if current is not None and new_depth == 0:
            flush_block(idx)
        depth = new_depth

    if current is not None:
        flush_block(len(lines))

    # Group extensions by type name so @Test methods defined in extensions are counted
    ext_blocks_by_type = defaultdict(list)
    for b in blocks:
        if b["kind"] == "extension":
            ext_blocks_by_type[b["name"]].append(b)

    entries = []
    entry_spans = defaultdict(list)

    for b in blocks:
        if b["kind"] in ("struct", "class", "actor") and not b["is_private"]:
            combined_body = b["body"] + "\n" + "\n".join(eb["body"] for eb in ext_blocks_by_type.get(b["name"], []))
            has_swift_test = bool(re.search(r"@Test\b", combined_body))
            if b["is_xctest"] or b["has_suite"] or has_swift_test:
                if b["name"] not in entries:
                    entries.append(b["name"])
                entry_spans[b["name"]].append((b["start"], b["end"]))
                for eb in ext_blocks_by_type.get(b["name"], []):
                    entry_spans[b["name"]].append((eb["start"], eb["end"]))
        elif b["kind"] == "func" and b["has_test"] and not b["is_private"]:
            if b["name"] not in entries:
                entries.append(b["name"])
            entry_spans[b["name"]].append((b["start"], b["end"]))

    # Map each 1-based line number to its owning test entry (or None for shared file scope)
    line_to_entry = {}
    for entry_name, spans in entry_spans.items():
        for start, end in spans:
            for ln in range(start, end + 1):
                line_to_entry[ln] = entry_name

    return {
        "entries": entries,
        "scan_text": code_and_strings,
        "scan_lines": scan_lines,
        "line_to_entry": line_to_entry,
    }


def is_app_test_file(rel_path: str) -> bool:
    return rel_path.startswith("ios/Tests/") and rel_path.endswith(".swift")


def is_core_test_file(rel_path: str) -> bool:
    return rel_path.startswith("ios/Packages/ReaderPodCore/Tests/") and rel_path.endswith(".swift")


# 1. Collect changed files (and diff hunks when in git mode)
if files_csv:
    raw_items = [x.strip() for x in files_csv.split(",") if x.strip()]
    changed_files = []
    seen = set()
    for item in raw_items:
        rel = normalize_rel_path(item)
        if rel and rel not in seen:
            seen.add(rel)
            changed_files.append(rel)
    hunks_by_file = {}
    mode_source = "files"
    resolved_base = None
else:
    resolved_base = resolve_base_ref(base_ref_arg)
    changed_files, hunks_by_file = collect_git_changes(resolved_base)
    mode_source = "git"

swift_changed_files = [
    p for p in changed_files if p.startswith("ios/") and p.endswith(".swift")
]

# 2. Index all test files in ReaderPodCoreTests and ReaderPodAppTests
core_test_paths = sorted(
    glob.glob(os.path.join(repo_root, "ios/Packages/ReaderPodCore/Tests/**/*.swift"), recursive=True)
)
app_test_paths = sorted(
    glob.glob(os.path.join(repo_root, "ios/Tests/**/*.swift"), recursive=True)
)

parsed_core_tests = {}
for abs_p in core_test_paths:
    rel_p = normalize_rel_path(abs_p)
    parsed_core_tests[rel_p] = parse_test_file(abs_p)

parsed_app_tests = {}
for abs_p in app_test_paths:
    rel_p = normalize_rel_path(abs_p)
    parsed_app_tests[rel_p] = parse_test_file(abs_p)

# 3. Extract tiered symbols + direct test-file inclusions
# Tier 0: direct diff-hunk declarations & enclosing members/types (highest priority)
# Tier 1: diff-hunk referenced compound identifiers
# Tier 2: top-level declarations, domain extension targets & extension members, and file stems
# Tier 3: bounded 1-hop direct source callers (<= 4 caller files in code_only)
tier_symbols = [[], [], [], []]
seen_symbols = set()
one_hop_provenance = {}  # derived_symbol -> "OriginalType -> CallerType"

primary_declared_types = []  # Candidate symbols for bounded 1-hop propagation
seen_primary_types = set()

core_reasons = defaultdict(list)  # test_name -> ordered unique reasons
app_reasons = defaultdict(list)


def add_reason(reason_map, test_name: str, reason: str):
    lst = reason_map[test_name]
    if reason not in lst:
        lst.append(reason)


def add_symbol(tier: int, sym: str):
    if not sym or sym in seen_symbols:
        return
    seen_symbols.add(sym)
    tier_symbols[tier].append(sym)


for rel_p in swift_changed_files:
    abs_p = os.path.join(repo_root, rel_p)
    stem = os.path.splitext(os.path.basename(rel_p))[0]

    # Always directly include any modified test file's classes/suites/funcs.
    # Avoid scanning other test files for production symbols referenced inside a test file diff;
    # only extract symbols from a file under Tests/ when it is a shared test-helper file with
    # no runnable test entries of its own.
    is_test_path = is_app_test_file(rel_p) or is_core_test_file(rel_p)
    if is_app_test_file(rel_p) and rel_p in parsed_app_tests and parsed_app_tests[rel_p]["entries"]:
        for entry in parsed_app_tests[rel_p]["entries"]:
            add_reason(app_reasons, entry, f"modified test file ({os.path.basename(rel_p)})")
        continue
    if is_core_test_file(rel_p) and rel_p in parsed_core_tests and parsed_core_tests[rel_p]["entries"]:
        for entry in parsed_core_tests[rel_p]["entries"]:
            add_reason(core_reasons, entry, f"modified test file ({os.path.basename(rel_p)})")
        continue

    struct_info = None
    if os.path.isfile(abs_p):
        with open(abs_p, encoding="utf-8", errors="replace") as f:
            raw_src = f.read()
        code_only, _ = strip_swift(raw_src)
        struct_info = analyze_swift_source_structure(code_only)

    # Extract diff-hunk symbols (git mode)
    file_hunks = hunks_by_file.get(rel_p, [])
    if file_hunks:
        code_lines = struct_info["lines"] if struct_info else []
        enclosing_top = struct_info["enclosing_top"] if struct_info else {}
        enclosing_member = struct_info["enclosing_member"] if struct_info else {}

        for op, lineno, raw_line in file_hunks:
            # Enclosing member & top-level type for this modified line
            if lineno in enclosing_member and enclosing_member[lineno]:
                mem = enclosing_member[lineno]
                if is_meaningful_symbol(mem):
                    add_symbol(0, mem)
            if lineno in enclosing_top and enclosing_top[lineno]:
                top = enclosing_top[lineno]
                if is_meaningful_symbol(top):
                    add_symbol(0, top)

            # Use full comment/string-stripped line for '+', fallback line-stripper for '-'
            if op == "+" and 1 <= lineno <= len(code_lines):
                clean_line = code_lines[lineno - 1]
            else:
                clean_line = strip_single_diff_line(raw_line)

            if not clean_line.strip():
                continue

            for m_decl in ANY_DECL_IN_LINE_RE.finditer(clean_line):
                cand = m_decl.group(1)
                if is_meaningful_symbol(cand):
                    add_symbol(0, cand)

            for m_id in IDENT_RE.finditer(clean_line):
                cand = m_id.group(1)
                if is_meaningful_symbol(cand, require_compound=True):
                    add_symbol(1, cand)

    # Extract top-level declarations from the touched file
    if struct_info:
        for sym in struct_info["top_level_symbols"]:
            add_symbol(2, sym)

    # Add changed file basename (e.g., ReaderModels, TextKit2ParagraphView, FeedURLValidator)
    if is_meaningful_symbol(stem):
        add_symbol(2, stem)

    # Select narrow primary type candidates for bounded 1-hop caller propagation:
    # - In git diff mode: only top-level types actually touched in diff hunks.
    # - In --files mode: the file stem (when it matches a declared type) or all declared types
    #   for focused files declaring <= 3 types.
    if not (is_app_test_file(rel_p) or is_core_test_file(rel_p)):
        declared_set = set(struct_info["top_declared_types"]) if struct_info else set()
        one_hop_seeds = []
        if file_hunks and struct_info:
            enclosing_top = struct_info["enclosing_top"]
            for _, lineno, _ in file_hunks:
                top = enclosing_top.get(lineno)
                if top and top in declared_set and is_meaningful_symbol(top):
                    one_hop_seeds.append(top)
        elif struct_info:
            if stem in declared_set and is_meaningful_symbol(stem):
                one_hop_seeds.append(stem)
            elif len(struct_info["top_declared_types"]) <= 3:
                one_hop_seeds.extend(struct_info["top_declared_types"])
        for seed in one_hop_seeds:
            if seed not in seen_primary_types:
                seen_primary_types.add(seed)
                primary_declared_types.append((rel_p, seed))

# 4. Bounded 1-hop source caller propagation for narrow leaf types (e.g., leaf SwiftUI view
# referenced by 1..4 container views whose tests render the container view).
# Never propagates through global hub/store types (signal-driven fan-out bound <= MAX_ONE_HOP_TEST_FANOUT).
if primary_declared_types:
    source_paths = sorted(
        glob.glob(os.path.join(repo_root, "ios/Apps/**/*.swift"), recursive=True)
        + glob.glob(os.path.join(repo_root, "ios/Packages/ReaderPodCore/Sources/**/*.swift"), recursive=True)
    )
    all_test_texts = [info["scan_text"] for info in parsed_core_tests.values()] + [
        info["scan_text"] for info in parsed_app_tests.values()
    ]
    changed_swift_set = set(swift_changed_files)
    # Only strip source files on demand when a fast raw substring pre-check matches
    raw_source_cache = {}
    code_source_cache = {}
    struct_source_cache = {}

    def get_source_code(abs_path: str) -> str:
        if abs_path not in code_source_cache:
            if abs_path not in raw_source_cache:
                with open(abs_path, encoding="utf-8", errors="replace") as f:
                    raw_source_cache[abs_path] = f.read()
            c_only, _ = strip_swift(raw_source_cache[abs_path])
            code_source_cache[abs_path] = c_only
        return code_source_cache[abs_path]

    def get_source_raw(abs_path: str) -> str:
        if abs_path not in raw_source_cache:
            with open(abs_path, encoding="utf-8", errors="replace") as f:
                raw_source_cache[abs_path] = f.read()
        return raw_source_cache[abs_path]

    def count_test_file_hits(candidate: str) -> int:
        cpat = re.compile(rf"\b{re.escape(candidate)}\b")
        hits = 0
        for txt in all_test_texts:
            if candidate in txt and cpat.search(txt):
                hits += 1
                if hits > MAX_ONE_HOP_TEST_FANOUT:
                    return hits
        return hits

    for origin_rel, sym in primary_declared_types:
        pat = re.compile(rf"\b{re.escape(sym)}\b")
        caller_files = []
        for abs_sp in source_paths:
            rel_sp = normalize_rel_path(abs_sp)
            if rel_sp == origin_rel or rel_sp in changed_swift_set:
                continue
            # Fast substring check before lexing
            if sym not in get_source_raw(abs_sp):
                continue
            if pat.search(get_source_code(abs_sp)):
                caller_files.append((abs_sp, rel_sp))
                if len(caller_files) > MAX_ONE_HOP_CALLERS:
                    break
        if 1 <= len(caller_files) <= MAX_ONE_HOP_CALLERS:
            for abs_sp, rel_sp in caller_files:
                if abs_sp not in struct_source_cache:
                    struct_source_cache[abs_sp] = analyze_swift_source_structure(get_source_code(abs_sp))
                caller_types = struct_source_cache[abs_sp]["top_declared_types"]
                caller_stem = os.path.splitext(os.path.basename(rel_sp))[0]
                # Only propagate the caller file's primary symbol (never unrelated secondary types)
                candidates = []
                if caller_stem in caller_types and is_meaningful_symbol(caller_stem):
                    candidates.append(caller_stem)
                elif len(caller_types) <= 2:
                    candidates.extend(caller_types)
                for csym in candidates:
                    if csym not in seen_symbols and 1 <= count_test_file_hits(csym) <= MAX_ONE_HOP_TEST_FANOUT:
                        one_hop_provenance[csym] = f"{sym} -> {csym}"
                        add_symbol(3, csym)

# Flatten tiered symbols (priority order preserved, capped cleanly)
ordered_symbols = []
for tier in tier_symbols:
    for sym in tier:
        if len(ordered_symbols) >= MAX_SYMBOLS:
            break
        ordered_symbols.append(sym)
    if len(ordered_symbols) >= MAX_SYMBOLS:
        break

# Compile word-boundary patterns once
symbol_patterns = [(sym, re.compile(rf"\b{re.escape(sym)}\b")) for sym in ordered_symbols]


def scan_test_collection(parsed_map, reason_map):
    for rel_p, info in parsed_map.items():
        entries = info["entries"]
        if not entries:
            continue
        full_text = info["scan_text"]
        scan_lines = info["scan_lines"]
        line_to_entry = info["line_to_entry"]
        single_entry = entries[0] if len(entries) == 1 else None

        for sym, pat in symbol_patterns:
            # Fast substring check before regex
            if sym not in full_text:
                continue
            if not pat.search(full_text):
                continue
            reason_label = one_hop_provenance.get(sym, sym)
            if single_entry is not None:
                add_reason(reason_map, single_entry, reason_label)
                continue

            # Scope-aware attribution for multi-suite test files (e.g., ReaderPodSnapshotTests.swift)
            matched_entries = set()
            matched_shared = False
            for idx, ln_text in enumerate(scan_lines, 1):
                if sym in ln_text and pat.search(ln_text):
                    owner = line_to_entry.get(idx)
                    if owner is not None:
                        matched_entries.add(owner)
                    else:
                        matched_shared = True
            if matched_shared or not matched_entries:
                for entry in entries:
                    add_reason(reason_map, entry, reason_label)
            else:
                for entry in entries:
                    if entry in matched_entries:
                        add_reason(reason_map, entry, reason_label)


if ordered_symbols:
    scan_test_collection(parsed_core_tests, core_reasons)
    scan_test_collection(parsed_app_tests, app_reasons)

core_tests = sorted(core_reasons.keys())
app_tests = sorted(app_reasons.keys())
xcodebuild_args = [f"-only-testing:ReaderPodAppTests/{name}" for name in app_tests]

if core_tests:
    escaped = "|".join(re.escape(t) for t in core_tests)
    core_filter = rf"^(ReaderPodCoreTests\.)?({escaped})(/|\(|$)"
else:
    core_filter = ""

# Report direct/extracted symbols (excluding internal 1-hop derived-only entries from primary symbols list,
# while still surfacing 1-hop provenance in reasons)
reported_symbols = [s for s in ordered_symbols if s not in one_hop_provenance]

payload = {
    "changed_files": changed_files,
    "symbols": reported_symbols,
    "core_tests": core_tests,
    "app_tests": app_tests,
    "xcodebuild_args": xcodebuild_args,
    "core_filter": core_filter,
    "reasons": {
        "core": {k: core_reasons[k] for k in core_tests},
        "app": {k: app_reasons[k] for k in app_tests},
    },
    "mode_source": mode_source,
    "base_ref": resolved_base,
}

print(json.dumps(payload, indent=2))
PY
)"

if [[ "$MODE" == "json" ]]; then
  printf '%s\n' "$ANALYZER_JSON"
  exit 0
fi

# Print clear human-readable summary for --list and --run
python3 - "$ANALYZER_JSON" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
changed = data["changed_files"]
symbols = data["symbols"]
core_tests = data["core_tests"]
app_tests = data["app_tests"]
xcodebuild_args = data["xcodebuild_args"]
core_filter = data["core_filter"]
core_reasons = data["reasons"]["core"]
app_reasons = data["reasons"]["app"]

print("=== ReaderPod Affected iOS Tests ===")
if data.get("mode_source") == "files":
    print(f"Input: explicit --files ({len(changed)} file(s))")
else:
    print(f"Input: git diff vs {data.get('base_ref')} ({len(changed)} changed file(s))")

if changed:
    shown_files = changed[:15]
    print("Changed files:")
    for f in shown_files:
        print(f"  - {f}")
    if len(changed) > len(shown_files):
        print(f"  ... (+{len(changed) - len(shown_files)} more)")
else:
    print("Changed files: (none)")

if symbols:
    shown_syms = symbols[:25]
    suffix = f" (+{len(symbols) - len(shown_syms)} more)" if len(symbols) > len(shown_syms) else ""
    print(f"Affected symbols ({len(symbols)}): {', '.join(shown_syms)}{suffix}")
else:
    print("Affected symbols (0): (none)")

def fmt_reasons(items):
    shown = items[:5]
    extra = f" (+{len(items) - len(shown)} more)" if len(items) > len(shown) else ""
    return ", ".join(shown) + extra

print("")
print(f"ReaderPodCore tests ({len(core_tests)}):")
if core_tests:
    for t in core_tests:
        print(f"  - {t}  [triggers: {fmt_reasons(core_reasons[t])}]")
    print(f"  swift test filter: --filter '{core_filter}'")
else:
    print("  (none)")

print("")
print(f"ReaderPodAppTests ({len(app_tests)}):")
if app_tests:
    for t in app_tests:
        print(f"  - {t}  [triggers: {fmt_reasons(app_reasons[t])}]")
    print("  xcodebuild flags:")
    for flag in xcodebuild_args:
        print(f"    {flag}")
else:
    print("  (none)")
PY

if [[ "$MODE" == "list" ]]; then
  exit 0
fi

# --run mode: execute affected ReaderPodCore and ReaderPodAppTests, failing closed
CORE_FILTER="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["core_filter"])' "$ANALYZER_JSON")"
CORE_COUNT="$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["core_tests"]))' "$ANALYZER_JSON")"
APP_COUNT="$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["app_tests"]))' "$ANALYZER_JSON")"

if [[ "$CORE_COUNT" == "0" && "$APP_COUNT" == "0" ]]; then
  echo ""
  echo "No affected iOS tests found; nothing to run."
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT

if [[ "$CORE_COUNT" != "0" ]]; then
  echo ""
  echo "==> Running ${CORE_COUNT} affected ReaderPodCore test suite(s)..."
  CORE_LOG="$TMP_DIR/core-tests.log"
  set +e
  swift test --package-path "$REPO_ROOT/ios/Packages/ReaderPodCore" --filter "$CORE_FILTER" 2>&1 | tee "$CORE_LOG"
  CORE_STATUS="${PIPESTATUS[0]}"
  set -e
  if [[ "$CORE_STATUS" -ne 0 ]]; then
    echo "FAIL: Affected ReaderPodCore tests failed (exit ${CORE_STATUS})." >&2
    exit "$CORE_STATUS"
  fi
  if grep -Eq '(No matching test cases were run|Test run with 0 tests)' "$CORE_LOG"; then
    echo "FAIL: ReaderPodCore filter matched 0 executed tests (fail-closed)." >&2
    exit 1
  fi
  echo "PASS: Affected ReaderPodCore tests succeeded."
fi

resolve_sim_udid() {
  if [[ -n "$SIM_UDID" ]]; then
    printf '%s\n' "$SIM_UDID"
    return 0
  fi
  if ! command -v xcrun >/dev/null 2>&1; then
    echo "Error: xcrun is required to resolve an iOS Simulator for ReaderPodAppTests." >&2
    return 1
  fi
  xcrun simctl list devices available -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
preferred = ["iPhone 17 Pro", "iPhone 17", "iPhone 16 Pro", "iPhone 16", "iPhone 15 Pro", "iPhone 15"]
booted = []
available = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devices:
        if not d.get("isAvailable"):
            continue
        name = d.get("name", "")
        if "iPhone" not in name:
            continue
        entry = (name, d["udid"])
        if d.get("state") == "Booted":
            booted.append(entry)
        available.append(entry)
if booted:
    print(booted[0][1])
    sys.exit(0)
for pref in preferred:
    for name, udid in available:
        if name == pref:
            print(udid)
            sys.exit(0)
if available:
    print(available[0][1])
    sys.exit(0)
sys.stderr.write("Error: No available iPhone Simulator found. Pass --sim-udid <udid> or install an iOS Simulator runtime.\n")
sys.exit(1)
'
}

if [[ "$APP_COUNT" != "0" ]]; then
  XCODEBUILD_WRAPPER="$REPO_ROOT/scripts/readerpod-xcodebuild.sh"
  if [[ ! -x "$XCODEBUILD_WRAPPER" ]]; then
    echo "Error: Required Xcode wrapper not executable: $XCODEBUILD_WRAPPER" >&2
    exit 1
  fi

  RESOLVED_UDID="$(resolve_sim_udid)"
  XCODE_ARGS=()
  while IFS= read -r arg; do
    [[ -n "$arg" ]] && XCODE_ARGS+=("$arg")
  done < <(python3 -c 'import json,sys
for a in json.loads(sys.argv[1])["xcodebuild_args"]:
    print(a)
' "$ANALYZER_JSON")

  echo ""
  echo "==> Running ${APP_COUNT} affected ReaderPodAppTests suite(s) on Simulator ${RESOLVED_UDID}..."
  APP_LOG="$TMP_DIR/app-tests.log"
  set +e
  "$XCODEBUILD_WRAPPER" \
    -scheme ReaderPodApp \
    -destination "platform=iOS Simulator,id=${RESOLVED_UDID}" \
    "${XCODE_ARGS[@]}" \
    test 2>&1 | tee "$APP_LOG"
  APP_STATUS="${PIPESTATUS[0]}"
  set -e
  if [[ "$APP_STATUS" -ne 0 ]]; then
    echo "FAIL: Affected ReaderPodAppTests failed (exit ${APP_STATUS})." >&2
    exit "$APP_STATUS"
  fi
  echo "PASS: Affected ReaderPodAppTests succeeded."
fi

echo ""
echo "PASS: All affected iOS tests succeeded."
