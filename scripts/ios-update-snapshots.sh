#!/usr/bin/env bash
set -euo pipefail

# ReaderPod Explicit Golden Snapshot Update & Visual Diff Review Workflow
#
# Safely re-records targeted snapshot test(s) on a deterministic iPhone Simulator
# with RECORD_SNAPSHOTS=1, generates side-by-side BEFORE | AFTER | DIFF (or NEW | AFTER)
# visual review strips + pixel/perceptual metrics via Pillow or a zero-dependency
# pure-Python PNG codec, and emits a ready-to-paste PR Review Markdown summary.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT_REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"

MODE=""
FILTERS=()
OUT_DIR="/tmp/readerpod-snapshot-review"
BASE_REF="HEAD"
SNAPSHOT_DIR="ios/Tests/__Snapshots__"
SIM_UDID_ARG="${SIM_UDID:-}"
FORCE_PURE_PYTHON="${READERPOD_SNAPSHOT_FORCE_PURE_PYTHON:-0}"

usage() {
  cat <<'EOF'
Usage:
  scripts/ios-update-snapshots.sh --filter <TestClassOrMethod> [--filter ...] [options]
  scripts/ios-update-snapshots.sh --diff-only [options]

Modes (choose exactly one):
  --filter <Filter>       Re-record targeted snapshot test(s) with RECORD_SNAPSHOTS=1 via
                          scripts/readerpod-xcodebuild.sh (e.g. ReaderPodSnapshotTests or
                          ReaderPodSnapshotTests/testPaywallPreviewHandoffSectionSnapshot),
                          then generate visual diffs and snapshot-review.md. Repeatable.
  --diff-only             Skip xcodebuild and generate visual BEFORE | AFTER | DIFF strips
                          for modified/untracked/deleted PNGs under --snapshot-dir vs --base.

Options:
  --out-dir <dir>         Output directory for .review.png, snapshot-review.md, and
                          snapshot-review.json (default: /tmp/readerpod-snapshot-review).
  --base <git-ref>        Git ref used to extract baseline PNGs via `git show <ref>:<path>`
                          (default: HEAD).
  --snapshot-dir <dir>    Golden snapshot directory to scan (default: ios/Tests/__Snapshots__).
  --sim-udid <udid>       Explicit booted iPhone Simulator UDID for --filter mode
                          (defaults to $SIM_UDID or an already-booted iPhone Simulator).
  --pure-python           Force stdlib pure-Python PNG codec fallback (no Pillow).
  -h, --help              Show this help message.
EOF
}

require_arg_value() {
  local flag="$1"
  local remaining="$2"
  if (( remaining < 2 )); then
    echo "ERROR: Missing value for ${flag}" >&2
    usage >&2
    exit 2
  fi
}

while (( $# > 0 )); do
  case "$1" in
    --filter)
      require_arg_value "$1" "$#"
      if [[ "$MODE" == "diff-only" ]]; then
        echo "ERROR: --filter and --diff-only are mutually exclusive." >&2
        exit 2
      fi
      MODE="record"
      FILTERS+=("$2")
      shift 2
      ;;
    --filter=*)
      if [[ "$MODE" == "diff-only" ]]; then
        echo "ERROR: --filter and --diff-only are mutually exclusive." >&2
        exit 2
      fi
      MODE="record"
      FILTERS+=("${1#--filter=}")
      shift
      ;;
    --diff-only)
      if [[ "$MODE" == "record" ]]; then
        echo "ERROR: --filter and --diff-only are mutually exclusive." >&2
        exit 2
      fi
      MODE="diff-only"
      shift
      ;;
    --out-dir)
      require_arg_value "$1" "$#"
      OUT_DIR="$2"
      shift 2
      ;;
    --out-dir=*)
      OUT_DIR="${1#--out-dir=}"
      shift
      ;;
    --base)
      require_arg_value "$1" "$#"
      BASE_REF="$2"
      shift 2
      ;;
    --base=*)
      BASE_REF="${1#--base=}"
      shift
      ;;
    --snapshot-dir)
      require_arg_value "$1" "$#"
      SNAPSHOT_DIR="$2"
      shift 2
      ;;
    --snapshot-dir=*)
      SNAPSHOT_DIR="${1#--snapshot-dir=}"
      shift
      ;;
    --sim-udid)
      require_arg_value "$1" "$#"
      SIM_UDID_ARG="$2"
      shift 2
      ;;
    --sim-udid=*)
      SIM_UDID_ARG="${1#--sim-udid=}"
      shift
      ;;
    --pure-python)
      FORCE_PURE_PYTHON="1"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$MODE" ]]; then
  echo "ERROR: Specify either --filter <TestClassOrMethod> or --diff-only." >&2
  usage >&2
  exit 2
fi

if [[ -z "$OUT_DIR" || -z "$BASE_REF" || -z "$SNAPSHOT_DIR" ]]; then
  echo "ERROR: --out-dir, --base, and --snapshot-dir must be non-empty." >&2
  exit 2
fi

resolve_git_root() {
  local probe=""
  if [[ "$SNAPSHOT_DIR" == /* ]]; then
    probe="$SNAPSHOT_DIR"
    while [[ ! -d "$probe" && "$probe" != "/" ]]; do
      probe="$(dirname "$probe")"
    done
    if [[ -d "$probe" ]] && git -C "$probe" rev-parse --show-toplevel >/dev/null 2>&1; then
      git -C "$probe" rev-parse --show-toplevel
      return 0
    fi
  fi
  if git rev-parse --show-toplevel >/dev/null 2>&1; then
    git rev-parse --show-toplevel
    return 0
  fi
  if git -C "$SCRIPT_REPO_ROOT" rev-parse --show-toplevel >/dev/null 2>&1; then
    git -C "$SCRIPT_REPO_ROOT" rev-parse --show-toplevel
    return 0
  fi
  return 1
}

if ! GIT_ROOT="$(resolve_git_root)"; then
  echo "ERROR: Could not locate a git repository for snapshot comparison." >&2
  exit 2
fi
GIT_ROOT="$(cd -P "$GIT_ROOT" && pwd -P)"

if ! git -C "$GIT_ROOT" rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "ERROR: Invalid --base git ref '${BASE_REF}' in repository '${GIT_ROOT}'." >&2
  exit 2
fi

resolve_booted_iphone_udid() {
  if [[ -n "$SIM_UDID_ARG" ]]; then
    if [[ ! "$SIM_UDID_ARG" =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]]; then
      echo "ERROR: Invalid Simulator UDID '${SIM_UDID_ARG}' (expected standard UUID)." >&2
      exit 2
    fi
    printf '%s\n' "$SIM_UDID_ARG"
    return 0
  fi

  if ! command -v xcrun >/dev/null 2>&1; then
    echo "ERROR: xcrun not found; --filter mode requires macOS with Xcode Simulator." >&2
    exit 1
  fi

  local resolved
  resolved="$(xcrun simctl list devices booted -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
preferred = ["iPhone 16 Pro", "iPhone 17 Pro", "iPhone 16", "iPhone 17", "iPhone 15 Pro", "iPhone 15"]
booted = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devices:
        if d.get("isAvailable") and d.get("state") == "Booted" and "iPhone" in d.get("name", ""):
            booted.append((d.get("name", ""), d.get("udid", "")))
for pref in preferred:
    for name, udid in booted:
        if name == pref and udid:
            print(udid)
            sys.exit(0)
if booted and booted[0][1]:
    print(booted[0][1])
    sys.exit(0)
sys.exit(1)
' || true)"

  if [[ -z "$resolved" ]]; then
    echo "ERROR: No booted iPhone Simulator found." >&2
    echo "Hint: Boot a deterministic iPhone Simulator (e.g. 'xcrun simctl boot <UDID>') or pass --sim-udid <UDID>." >&2
    exit 1
  fi
  printf '%s\n' "$resolved"
}

RECORD_COMMAND_DISPLAY=""

if [[ "$MODE" == "record" ]]; then
  ONLY_TESTING_ARGS=()
  for f in "${FILTERS[@]}"; do
    if [[ -z "$f" || ! "$f" =~ ^[A-Za-z_][A-Za-z0-9_/]*$ ]]; then
      echo "ERROR: Invalid --filter value '${f}'." >&2
      exit 2
    fi
    if [[ "$f" == ReaderPodAppTests/* ]]; then
      ONLY_TESTING_ARGS+=("-only-testing:${f}")
    else
      ONLY_TESTING_ARGS+=("-only-testing:ReaderPodAppTests/${f}")
    fi
  done

  XCODEBUILD_WRAPPER="$GIT_ROOT/scripts/readerpod-xcodebuild.sh"
  if [[ ! -x "$XCODEBUILD_WRAPPER" ]]; then
    XCODEBUILD_WRAPPER="$SCRIPT_DIR/readerpod-xcodebuild.sh"
  fi
  if [[ ! -x "$XCODEBUILD_WRAPPER" ]]; then
    echo "ERROR: Managed wrapper not found or not executable: ${XCODEBUILD_WRAPPER}" >&2
    exit 1
  fi

  RESOLVED_SIM_UDID="$(resolve_booted_iphone_udid)"
  RECORD_COMMAND_DISPLAY="scripts/ios-update-snapshots.sh $(printf -- '--filter %s ' "${FILTERS[@]}")--base ${BASE_REF}"

  echo "=== Recording golden snapshots on Simulator ${RESOLVED_SIM_UDID} ==="
  echo "Filters: ${ONLY_TESTING_ARGS[*]}"

  # Pass BOTH RECORD_SNAPSHOTS=1 and TEST_RUNNER_RECORD_SNAPSHOTS=1 (xcodebuild strips
  # TEST_RUNNER_ when launching the Simulator XCTest host), and disable Swift/Clang prefix
  # mapping so ReaderPodSnapshotTests' #filePath resolves to the real worktree snapshot dir.
  set +e
  RECORD_SNAPSHOTS=1 \
  TEST_RUNNER_RECORD_SNAPSHOTS=1 \
  READERPOD_PREFIX_MAPPING=NO \
  "$XCODEBUILD_WRAPPER" \
    -scheme ReaderPodApp \
    -configuration Debug \
    -destination "platform=iOS Simulator,id=${RESOLVED_SIM_UDID}" \
    -parallel-testing-enabled NO \
    "${ONLY_TESTING_ARGS[@]}" \
    CODE_SIGNING_ALLOWED=NO \
    test
  xcode_status=$?
  set -e

  if (( xcode_status != 0 )); then
    echo "ERROR: Snapshot recording failed (readerpod-xcodebuild.sh exited ${xcode_status}). Refusing to emit diff review." >&2
    exit "$xcode_status"
  fi
fi

mkdir -p "$OUT_DIR"

python3 - "$GIT_ROOT" "$BASE_REF" "$SNAPSHOT_DIR" "$OUT_DIR" "$FORCE_PURE_PYTHON" "$RECORD_COMMAND_DISPLAY" <<'PYEOF'
import json
import os
import struct
import subprocess
import sys
import zlib
from pathlib import Path

GIT_ROOT = os.path.realpath(sys.argv[1])
BASE_REF = sys.argv[2]
SNAPSHOT_DIR_ARG = sys.argv[3]
OUT_DIR = os.path.abspath(sys.argv[4])
FORCE_PURE_PYTHON = sys.argv[5] == "1"
RECORD_COMMAND = sys.argv[6]

# Matches ReaderPodSnapshotTests.swift `channelThreshold = 8` and `maxAllowedPixelDiffRatio = 0.01`.
PERCEPTUAL_CHANNEL_THRESHOLD = 8
DIVIDER_W = 4
HEADER_H = 28

BG_HEADER = (24, 26, 32, 255)
BG_HEADER_BORDER = (48, 52, 64, 255)
BG_DIVIDER = (24, 26, 32, 255)
BG_CANVAS_PAD = (32, 35, 44, 255)
TEXT_COLOR = (240, 242, 248, 255)
TEXT_ACCENT_DIFF = (255, 112, 208, 255)
TEXT_ACCENT_NEW = (110, 231, 183, 255)
TEXT_ACCENT_DEL = (252, 165, 165, 255)

MAGENTA_STRONG = (255, 0, 170, 255)
MAGENTA_SUBTLE = (235, 90, 195, 255)
MAGENTA_OOB = (255, 36, 128, 255)

# Crisp 5x7 uppercase bitmap font (zero external font dependencies across macOS & Linux).
FONT_5X7 = {
    "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
    "B": ["11110", "10001", "10001", "11110", "10001", "10001", "11110"],
    "C": ["01110", "10001", "10000", "10000", "10000", "10001", "01110"],
    "D": ["11100", "10010", "10001", "10001", "10001", "10010", "11100"],
    "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
    "F": ["11111", "10000", "10000", "11110", "10000", "10000", "10000"],
    "G": ["01110", "10001", "10000", "10111", "10001", "10001", "01110"],
    "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
    "I": ["01110", "00100", "00100", "00100", "00100", "00100", "01110"],
    "J": ["00111", "00010", "00010", "00010", "10010", "10010", "01100"],
    "K": ["10001", "10010", "10100", "11000", "10100", "10010", "10001"],
    "L": ["10000", "10000", "10000", "10000", "10000", "10000", "11111"],
    "M": ["10001", "11011", "10101", "10101", "10001", "10001", "10001"],
    "N": ["10001", "11001", "10101", "10011", "10001", "10001", "10001"],
    "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
    "P": ["11110", "10001", "10001", "11110", "10000", "10000", "10000"],
    "Q": ["01110", "10001", "10001", "10001", "10101", "10010", "01101"],
    "R": ["11110", "10001", "10001", "11110", "10100", "10010", "10001"],
    "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
    "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
    "U": ["10001", "10001", "10001", "10001", "10001", "10001", "01110"],
    "V": ["10001", "10001", "10001", "10001", "10001", "01010", "00100"],
    "W": ["10001", "10001", "10001", "10101", "10101", "11011", "10001"],
    "X": ["10001", "10001", "01010", "00100", "01010", "10001", "10001"],
    "Y": ["10001", "10001", "01010", "00100", "00100", "00100", "00100"],
    "Z": ["11111", "00001", "00010", "00100", "01000", "10000", "11111"],
    "0": ["01110", "10011", "10101", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00110", "01000", "10000", "11111"],
    "3": ["11110", "00001", "00001", "01110", "00001", "00001", "11110"],
    "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
    "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
    "6": ["01110", "10000", "11110", "10001", "10001", "10001", "01110"],
    "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
    "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
    "9": ["01110", "10001", "10001", "01111", "00001", "00001", "01110"],
    ".": ["00000", "00000", "00000", "00000", "00000", "01100", "01100"],
    "%": ["11001", "11010", "00010", "00100", "01000", "01011", "10011"],
    ":": ["00000", "01100", "01100", "00000", "01100", "01100", "00000"],
    "-": ["00000", "00000", "00000", "11111", "00000", "00000", "00000"],
    "|": ["00100", "00100", "00100", "00100", "00100", "00100", "00100"],
    "/": ["00001", "00010", "00010", "00100", "01000", "01000", "10000"],
    " ": ["00000", "00000", "00000", "00000", "00000", "00000", "00000"],
}

PIL_IMAGE = None
if not FORCE_PURE_PYTHON:
    try:
        from PIL import Image as _PILImage  # type: ignore
        PIL_IMAGE = _PILImage
    except Exception:
        PIL_IMAGE = None

CODEC_NAME = "pillow" if PIL_IMAGE is not None else "pure-python"


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _unfilter_scanlines(raw: bytes, width: int, height: int, channels: int, bit_depth: int) -> bytearray:
    bits_per_pixel = channels * bit_depth
    stride = (width * bits_per_pixel + 7) // 8
    bpp = max(1, (bits_per_pixel + 7) // 8)
    expected = height * (stride + 1)
    if len(raw) < expected:
        raise ValueError(f"Truncated PNG IDAT stream: got {len(raw)} bytes, expected >= {expected}")

    out = bytearray(height * stride)
    prev = bytearray(stride)
    pos = 0
    for y in range(height):
        flt = raw[pos]
        pos += 1
        row_in = raw[pos : pos + stride]
        pos += stride
        recon = bytearray(stride)
        if flt == 0:
            recon[:] = row_in
        elif flt == 1:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                recon[i] = (row_in[i] + a) & 0xFF
        elif flt == 2:
            for i in range(stride):
                recon[i] = (row_in[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                b = prev[i]
                recon[i] = (row_in[i] + ((a + b) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                recon[i] = (row_in[i] + _paeth(a, b, c)) & 0xFF
        else:
            raise ValueError(f"Unsupported PNG filter type: {flt}")
        out[y * stride : (y + 1) * stride] = recon
        prev = recon
    return out


def _scanlines_to_rgba(
    scanlines: bytearray,
    width: int,
    height: int,
    bit_depth: int,
    color_type: int,
    palette: bytes,
    trns: bytes,
) -> bytearray:
    channels_map = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
    channels = channels_map[color_type]
    stride = (width * channels * bit_depth + 7) // 8
    rgba = bytearray(width * height * 4)

    if color_type == 6 and bit_depth == 8:
        rgba[:] = scanlines[: width * height * 4]
        return rgba

    if color_type == 2 and bit_depth == 8:
        trns_rgb = struct.unpack(">HHH", trns[:6]) if len(trns) >= 6 else None
        dst = 0
        for y in range(height):
            row_start = y * stride
            for x in range(width):
                s = row_start + x * 3
                r, g, b = scanlines[s], scanlines[s + 1], scanlines[s + 2]
                a = 0 if (trns_rgb is not None and (r, g, b) == trns_rgb) else 255
                rgba[dst] = r
                rgba[dst + 1] = g
                rgba[dst + 2] = b
                rgba[dst + 3] = a
                dst += 4
        return rgba

    if color_type == 0 and bit_depth == 8:
        trns_gray = struct.unpack(">H", trns[:2])[0] if len(trns) >= 2 else None
        dst = 0
        for y in range(height):
            row_start = y * stride
            for x in range(width):
                v = scanlines[row_start + x]
                a = 0 if (trns_gray is not None and v == trns_gray) else 255
                rgba[dst] = v
                rgba[dst + 1] = v
                rgba[dst + 2] = v
                rgba[dst + 3] = a
                dst += 4
        return rgba

    if color_type == 4 and bit_depth == 8:
        dst = 0
        for y in range(height):
            row_start = y * stride
            for x in range(width):
                s = row_start + x * 2
                v, a = scanlines[s], scanlines[s + 1]
                rgba[dst] = v
                rgba[dst + 1] = v
                rgba[dst + 2] = v
                rgba[dst + 3] = a
                dst += 4
        return rgba

    if color_type == 3:
        if not palette:
            raise ValueError("Indexed PNG missing PLTE chunk")
        mask = (1 << bit_depth) - 1
        dst = 0
        for y in range(height):
            row_start = y * stride
            for x in range(width):
                bit_offset = x * bit_depth
                byte_val = scanlines[row_start + (bit_offset // 8)]
                shift = 8 - bit_depth - (bit_offset % 8)
                idx = (byte_val >> shift) & mask
                p = idx * 3
                r = palette[p] if p + 2 < len(palette) else 0
                g = palette[p + 1] if p + 2 < len(palette) else 0
                b = palette[p + 2] if p + 2 < len(palette) else 0
                a = trns[idx] if idx < len(trns) else 255
                rgba[dst] = r
                rgba[dst + 1] = g
                rgba[dst + 2] = b
                rgba[dst + 3] = a
                dst += 4
        return rgba

    if bit_depth == 16:
        dst = 0
        for y in range(height):
            row_start = y * stride
            for x in range(width):
                s = row_start + x * channels * 2
                if color_type == 6:
                    r, g, b, a = scanlines[s], scanlines[s + 2], scanlines[s + 4], scanlines[s + 6]
                elif color_type == 2:
                    r, g, b, a = scanlines[s], scanlines[s + 2], scanlines[s + 4], 255
                elif color_type == 4:
                    v, a = scanlines[s], scanlines[s + 2]
                    r = g = b = v
                elif color_type == 0:
                    v = scanlines[s]
                    r = g = b = v
                    a = 255
                else:
                    raise ValueError(f"Unsupported 16-bit color type {color_type}")
                rgba[dst] = r
                rgba[dst + 1] = g
                rgba[dst + 2] = b
                rgba[dst + 3] = a
                dst += 4
        return rgba

    if color_type == 0 and bit_depth in (1, 2, 4):
        mask = (1 << bit_depth) - 1
        scale = 255 // mask
        dst = 0
        for y in range(height):
            row_start = y * stride
            for x in range(width):
                bit_offset = x * bit_depth
                byte_val = scanlines[row_start + (bit_offset // 8)]
                shift = 8 - bit_depth - (bit_offset % 8)
                v = ((byte_val >> shift) & mask) * scale
                rgba[dst] = v
                rgba[dst + 1] = v
                rgba[dst + 2] = v
                rgba[dst + 3] = 255
                dst += 4
        return rgba

    raise ValueError(f"Unsupported PNG format: color_type={color_type}, bit_depth={bit_depth}")


def decode_png_pure(data: bytes):
    if len(data) < 8 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Invalid PNG signature")

    pos = 8
    ihdr = None
    palette = b""
    trns = b""
    idat_parts = []

    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        pos += 8
        chunk_data = data[pos : pos + length]
        pos += length + 4  # skip CRC
        if ctype == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", chunk_data)
        elif ctype == b"PLTE":
            palette = chunk_data
        elif ctype == b"tRNS":
            trns = chunk_data
        elif ctype == b"IDAT":
            idat_parts.append(chunk_data)
        elif ctype == b"IEND":
            break

    if ihdr is None:
        raise ValueError("PNG missing IHDR chunk")

    width, height, bit_depth, color_type, compression, filter_method, interlace = ihdr
    if compression != 0 or filter_method != 0:
        raise ValueError(f"Unsupported PNG compression/filter: {compression}/{filter_method}")
    if color_type not in (0, 2, 3, 4, 6):
        raise ValueError(f"Unsupported PNG color type: {color_type}")

    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color_type]
    raw = zlib.decompress(b"".join(idat_parts))

    if interlace == 0:
        scanlines = _unfilter_scanlines(raw, width, height, channels, bit_depth)
        rgba = _scanlines_to_rgba(scanlines, width, height, bit_depth, color_type, palette, trns)
        return width, height, rgba

    if interlace == 1:
        # Adam7 interlaced decoding
        rgba = bytearray(width * height * 4)
        passes = [
            (0, 0, 8, 8),
            (4, 0, 8, 8),
            (0, 4, 4, 8),
            (2, 0, 4, 4),
            (0, 2, 2, 4),
            (1, 0, 2, 2),
            (0, 1, 1, 2),
        ]
        offset = 0
        bits_per_pixel = channels * bit_depth
        for x0, y0, dx, dy in passes:
            pw = (width - x0 + dx - 1) // dx if width > x0 else 0
            ph = (height - y0 + dy - 1) // dy if height > y0 else 0
            if pw == 0 or ph == 0:
                continue
            pstride = (pw * bits_per_pixel + 7) // 8
            psize = ph * (pstride + 1)
            pscan = _unfilter_scanlines(raw[offset : offset + psize], pw, ph, channels, bit_depth)
            offset += psize
            prgba = _scanlines_to_rgba(pscan, pw, ph, bit_depth, color_type, palette, trns)
            for py in range(ph):
                ty = y0 + py * dy
                for px in range(pw):
                    tx = x0 + px * dx
                    src_i = (py * pw + px) * 4
                    dst_i = (ty * width + tx) * 4
                    rgba[dst_i : dst_i + 4] = prgba[src_i : src_i + 4]
        return width, height, rgba

    raise ValueError(f"Unsupported PNG interlace method: {interlace}")


def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type)
    crc = zlib.crc32(data, crc) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def encode_png_pure(width: int, height: int, rgba: bytearray) -> bytes:
    row_bytes = width * 4
    raw = bytearray(height * (row_bytes + 1))
    mv = memoryview(rgba)
    for y in range(height):
        dst = y * (row_bytes + 1)
        raw[dst] = 0  # Filter None
        src = y * row_bytes
        raw[dst + 1 : dst + 1 + row_bytes] = mv[src : src + row_bytes]
    compressed = zlib.compress(bytes(raw), level=6)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", compressed)
        + _png_chunk(b"IEND", b"")
    )


def decode_png(data: bytes):
    if PIL_IMAGE is not None:
        import io
        with PIL_IMAGE.open(io.BytesIO(data)) as img:
            rgba_img = img.convert("RGBA")
            return rgba_img.width, rgba_img.height, bytearray(rgba_img.tobytes())
    return decode_png_pure(data)


def save_png(path: str, width: int, height: int, rgba: bytearray) -> None:
    if PIL_IMAGE is not None:
        img = PIL_IMAGE.frombytes("RGBA", (width, height), bytes(rgba))
        img.save(path, format="PNG")
    else:
        Path(path).write_bytes(encode_png_pure(width, height, rgba))


def fill_rect(buf: bytearray, buf_w: int, buf_h: int, x: int, y: int, w: int, h: int, color):
    x0 = max(0, x)
    y0 = max(0, y)
    x1 = min(buf_w, x + w)
    y1 = min(buf_h, y + h)
    if x0 >= x1 or y0 >= y1:
        return
    row = bytes(color) * (x1 - x0)
    span = (x1 - x0) * 4
    for row_y in range(y0, y1):
        start = (row_y * buf_w + x0) * 4
        buf[start : start + span] = row


def blit_rgba(dst: bytearray, dst_w: int, dst_h: int, src: bytearray, src_w: int, src_h: int, ox: int, oy: int):
    copy_w = min(src_w, dst_w - ox)
    copy_h = min(src_h, dst_h - oy)
    if copy_w <= 0 or copy_h <= 0:
        return
    src_mv = memoryview(src)
    row_span = copy_w * 4
    for y in range(copy_h):
        s_off = y * src_w * 4
        d_off = ((oy + y) * dst_w + ox) * 4
        dst[d_off : d_off + row_span] = src_mv[s_off : s_off + row_span]


def draw_text(
    buf: bytearray,
    buf_w: int,
    buf_h: int,
    text: str,
    x: int,
    y: int,
    color,
    scale: int = 2,
    clip_x0: int = 0,
    clip_x1: int | None = None,
):
    if clip_x1 is None:
        clip_x1 = buf_w
    cx = x
    c_bytes = bytes(color)
    for ch in text.upper():
        glyph = FONT_5X7.get(ch, FONT_5X7[" "])
        for gy, row_bits in enumerate(glyph):
            for gx, bit in enumerate(row_bits):
                if bit == "1":
                    px0 = cx + gx * scale
                    py0 = y + gy * scale
                    for sy in range(scale):
                        py = py0 + sy
                        if py < 0 or py >= buf_h:
                            continue
                        for sx in range(scale):
                            px = px0 + sx
                            if clip_x0 <= px < clip_x1 and 0 <= px < buf_w:
                                off = (py * buf_w + px) * 4
                                buf[off : off + 4] = c_bytes
        cx += 6 * scale


def draw_header_label(buf: bytearray, buf_w: int, buf_h: int, panel_x: int, panel_w: int, label: str, accent=TEXT_COLOR):
    fill_rect(buf, buf_w, buf_h, panel_x, 0, panel_w, HEADER_H - 1, BG_HEADER)
    fill_rect(buf, buf_w, buf_h, panel_x, HEADER_H - 1, panel_w, 1, BG_HEADER_BORDER)
    scale = 2 if panel_w >= 110 else 1
    text_w = max(0, len(label) * 6 * scale - scale)
    text_h = 7 * scale
    tx = panel_x + max(4, (panel_w - text_w) // 2) if text_w + 8 <= panel_w else panel_x + 4
    ty = max(1, (HEADER_H - 1 - text_h) // 2)
    draw_text(buf, buf_w, buf_h, label, tx, ty, accent, scale=scale, clip_x0=panel_x + 2, clip_x1=panel_x + panel_w - 2)


def make_placeholder_panel(w: int, h: int, label: str, accent) -> bytearray:
    buf = bytearray(w * h * 4)
    tile = 16
    c1 = (28, 31, 40, 255)
    c2 = (36, 40, 52, 255)
    for ty in range(0, h, tile):
        th = min(tile, h - ty)
        for tx in range(0, w, tile):
            tw = min(tile, w - tx)
            col = c1 if ((tx // tile) + (ty // tile)) % 2 == 0 else c2
            fill_rect(buf, w, h, tx, ty, tw, th, col)
    if w >= 40 and h >= 20:
        scale = 2 if w >= 120 else 1
        text_w = max(0, len(label) * 6 * scale - scale)
        text_h = 7 * scale
        tx = max(4, (w - text_w) // 2)
        ty = max(4, (h - text_h) // 2)
        draw_text(buf, w, h, label, tx, ty, accent, scale=scale, clip_x0=2, clip_x1=w - 2)
    return buf


def dim_row_rgba(row_bytes: bytes) -> bytes:
    n = len(row_bytes)
    out = bytearray(n)
    for i in range(0, n, 4):
        r = row_bytes[i]
        g = row_bytes[i + 1]
        b = row_bytes[i + 2]
        v = ((77 * r + 150 * g + 29 * b) >> 8)
        v = (v * 35) // 100 + 20
        out[i] = v
        out[i + 1] = v
        out[i + 2] = v
        out[i + 3] = 255
    return bytes(out)


def compute_diff_and_panel(before_img, after_img):
    w1, h1, rgba1 = before_img
    w2, h2, rgba2 = after_img
    w = max(w1, w2)
    h = max(h1, h2)
    total_pixels = w * h

    diff_rgba = bytearray(w * h * 4)
    changed_pixels = 0
    perceptual_changed_pixels = 0
    max_channel_delta = 0

    mv1 = memoryview(rgba1)
    mv2 = memoryview(rgba2)
    same_dims = (w1 == w2) and (h1 == h2)
    row_bytes_full = w * 4

    for y in range(h):
        d_row_start = y * row_bytes_full
        if same_dims:
            s_off = y * row_bytes_full
            r1_slice = mv1[s_off : s_off + row_bytes_full]
            r2_slice = mv2[s_off : s_off + row_bytes_full]
            if r1_slice == r2_slice:
                diff_rgba[d_row_start : d_row_start + row_bytes_full] = dim_row_rgba(r2_slice.tobytes())
                continue
            b1 = r1_slice.tobytes()
            b2 = r2_slice.tobytes()
            for x in range(w):
                p = x * 4
                dr = abs(b2[p] - b1[p])
                dg = abs(b2[p + 1] - b1[p + 1])
                db = abs(b2[p + 2] - b1[p + 2])
                da = abs(b2[p + 3] - b1[p + 3])
                delta = max(dr, dg, db, da)
                dp = d_row_start + p
                if delta > 0:
                    changed_pixels += 1
                    if delta > max_channel_delta:
                        max_channel_delta = delta
                    if delta > PERCEPTUAL_CHANNEL_THRESHOLD:
                        perceptual_changed_pixels += 1
                        diff_rgba[dp : dp + 4] = bytes(MAGENTA_STRONG)
                    else:
                        diff_rgba[dp : dp + 4] = bytes(MAGENTA_SUBTLE)
                else:
                    v = ((77 * b2[p] + 150 * b2[p + 1] + 29 * b2[p + 2]) >> 8)
                    v = (v * 35) // 100 + 20
                    diff_rgba[dp] = v
                    diff_rgba[dp + 1] = v
                    diff_rgba[dp + 2] = v
                    diff_rgba[dp + 3] = 255
        else:
            in_h1 = y < h1
            in_h2 = y < h2
            for x in range(w):
                dp = d_row_start + x * 4
                in1 = in_h1 and x < w1
                in2 = in_h2 and x < w2
                if in1 and in2:
                    p1 = (y * w1 + x) * 4
                    p2 = (y * w2 + x) * 4
                    dr = abs(rgba2[p2] - rgba1[p1])
                    dg = abs(rgba2[p2 + 1] - rgba1[p1 + 1])
                    db = abs(rgba2[p2 + 2] - rgba1[p1 + 2])
                    da = abs(rgba2[p2 + 3] - rgba1[p1 + 3])
                    delta = max(dr, dg, db, da)
                    if delta > 0:
                        changed_pixels += 1
                        if delta > max_channel_delta:
                            max_channel_delta = delta
                        if delta > PERCEPTUAL_CHANNEL_THRESHOLD:
                            perceptual_changed_pixels += 1
                            diff_rgba[dp : dp + 4] = bytes(MAGENTA_STRONG)
                        else:
                            diff_rgba[dp : dp + 4] = bytes(MAGENTA_SUBTLE)
                    else:
                        v = ((77 * rgba2[p2] + 150 * rgba2[p2 + 1] + 29 * rgba2[p2 + 2]) >> 8)
                        v = (v * 35) // 100 + 20
                        diff_rgba[dp] = v
                        diff_rgba[dp + 1] = v
                        diff_rgba[dp + 2] = v
                        diff_rgba[dp + 3] = 255
                else:
                    changed_pixels += 1
                    perceptual_changed_pixels += 1
                    max_channel_delta = 255
                    diff_rgba[dp : dp + 4] = bytes(MAGENTA_OOB)

    diff_percent = round((changed_pixels / total_pixels) * 100.0, 4) if total_pixels > 0 else 0.0
    perceptual_diff_percent = round((perceptual_changed_pixels / total_pixels) * 100.0, 4) if total_pixels > 0 else 0.0
    return {
        "canvas_w": w,
        "canvas_h": h,
        "diff_rgba": diff_rgba,
        "changed_pixels": changed_pixels,
        "perceptual_changed_pixels": perceptual_changed_pixels,
        "total_pixels": total_pixels,
        "diff_percent": diff_percent,
        "perceptual_diff_percent": perceptual_diff_percent,
        "max_channel_delta": max_channel_delta,
        "dimensions_before": f"{w1}x{h1}",
        "dimensions_after": f"{w2}x{h2}",
    }


def build_modified_composite(before_img, after_img, diff_info) -> tuple[int, int, bytearray]:
    w1, h1, rgba1 = before_img
    w2, h2, rgba2 = after_img
    pw = diff_info["canvas_w"]
    ph = diff_info["canvas_h"]
    total_w = pw * 3 + DIVIDER_W * 2
    total_h = HEADER_H + ph
    canvas = bytearray(total_w * total_h * 4)

    fill_rect(canvas, total_w, total_h, 0, 0, total_w, total_h, BG_CANVAS_PAD)

    x_before = 0
    x_after = pw + DIVIDER_W
    x_diff = (pw + DIVIDER_W) * 2

    diff_label = f"DIFF {diff_info['diff_percent']:.2f}%" if pw >= 150 else "DIFF"
    draw_header_label(canvas, total_w, total_h, x_before, pw, "BEFORE", TEXT_COLOR)
    draw_header_label(canvas, total_w, total_h, x_after, pw, "AFTER", TEXT_COLOR)
    draw_header_label(canvas, total_w, total_h, x_diff, pw, diff_label, TEXT_ACCENT_DIFF)

    fill_rect(canvas, total_w, total_h, pw, 0, DIVIDER_W, total_h, BG_DIVIDER)
    fill_rect(canvas, total_w, total_h, pw * 2 + DIVIDER_W, 0, DIVIDER_W, total_h, BG_DIVIDER)

    blit_rgba(canvas, total_w, total_h, rgba1, w1, h1, x_before, HEADER_H)
    blit_rgba(canvas, total_w, total_h, rgba2, w2, h2, x_after, HEADER_H)
    blit_rgba(canvas, total_w, total_h, diff_info["diff_rgba"], pw, ph, x_diff, HEADER_H)
    return total_w, total_h, canvas


def build_new_composite(after_img) -> tuple[int, int, bytearray]:
    w, h, rgba = after_img
    total_w = w * 2 + DIVIDER_W
    total_h = HEADER_H + h
    canvas = bytearray(total_w * total_h * 4)

    fill_rect(canvas, total_w, total_h, 0, 0, total_w, total_h, BG_CANVAS_PAD)
    draw_header_label(canvas, total_w, total_h, 0, w, "NEW", TEXT_ACCENT_NEW)
    draw_header_label(canvas, total_w, total_h, w + DIVIDER_W, w, "AFTER", TEXT_COLOR)
    fill_rect(canvas, total_w, total_h, w, 0, DIVIDER_W, total_h, BG_DIVIDER)

    placeholder = make_placeholder_panel(w, h, "NEW", TEXT_ACCENT_NEW)
    blit_rgba(canvas, total_w, total_h, placeholder, w, h, 0, HEADER_H)
    blit_rgba(canvas, total_w, total_h, rgba, w, h, w + DIVIDER_W, HEADER_H)
    return total_w, total_h, canvas


def build_deleted_composite(before_img) -> tuple[int, int, bytearray]:
    w, h, rgba = before_img
    total_w = w * 2 + DIVIDER_W
    total_h = HEADER_H + h
    canvas = bytearray(total_w * total_h * 4)

    fill_rect(canvas, total_w, total_h, 0, 0, total_w, total_h, BG_CANVAS_PAD)
    draw_header_label(canvas, total_w, total_h, 0, w, "BEFORE", TEXT_COLOR)
    draw_header_label(canvas, total_w, total_h, w + DIVIDER_W, w, "DELETED", TEXT_ACCENT_DEL)
    fill_rect(canvas, total_w, total_h, w, 0, DIVIDER_W, total_h, BG_DIVIDER)

    placeholder = make_placeholder_panel(w, h, "DELETED", TEXT_ACCENT_DEL)
    blit_rgba(canvas, total_w, total_h, rgba, w, h, 0, HEADER_H)
    blit_rgba(canvas, total_w, total_h, placeholder, w, h, w + DIVIDER_W, HEADER_H)
    return total_w, total_h, canvas


def run_git(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", GIT_ROOT, *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=check,
    )


def resolve_rel_snapshot_dir() -> str:
    if os.path.isabs(SNAPSHOT_DIR_ARG):
        abs_snap = os.path.realpath(SNAPSHOT_DIR_ARG)
    else:
        cwd_candidate = os.path.realpath(os.path.join(os.getcwd(), SNAPSHOT_DIR_ARG))
        if os.path.exists(cwd_candidate):
            abs_snap = cwd_candidate
        else:
            abs_snap = os.path.realpath(os.path.join(GIT_ROOT, SNAPSHOT_DIR_ARG))

    rel = os.path.relpath(abs_snap, GIT_ROOT)
    if rel.startswith(".."):
        raise SystemExit(
            f"ERROR: --snapshot-dir '{SNAPSHOT_DIR_ARG}' resolves outside git repository '{GIT_ROOT}'."
        )
    rel_posix = Path(rel).as_posix()
    return "." if rel_posix == "" else rel_posix


def git_show_bytes(ref: str, rel_path: str) -> bytes | None:
    res = run_git("cat-file", "-e", f"{ref}:{rel_path}", check=False)
    if res.returncode != 0:
        return None
    show = run_git("show", f"{ref}:{rel_path}", check=True)
    return show.stdout


def discover_changed_pngs(rel_snap_dir: str) -> list[str]:
    candidates: set[str] = set()

    # Tracked modifications, staged additions, and deletions against BASE_REF
    diff_res = run_git("diff", "--name-only", "--no-renames", "-z", BASE_REF, "--", rel_snap_dir, check=True)
    for item in diff_res.stdout.split(b"\x00"):
        if item:
            p = item.decode("utf-8", errors="surrogateescape")
            if p.lower().endswith(".png"):
                candidates.add(p)

    # Untracked new PNGs in working tree
    untracked_res = run_git("ls-files", "--others", "--exclude-standard", "-z", "--", rel_snap_dir, check=True)
    for item in untracked_res.stdout.split(b"\x00"):
        if item:
            p = item.decode("utf-8", errors="surrogateescape")
            if p.lower().endswith(".png"):
                candidates.add(p)

    return sorted(candidates)


def review_stem_for_path(rel_path: str, rel_snap_dir: str) -> str:
    prefix = "" if rel_snap_dir == "." else rel_snap_dir.rstrip("/") + "/"
    inner = rel_path[len(prefix) :] if prefix and rel_path.startswith(prefix) else rel_path
    stem, _ = os.path.splitext(inner)
    return stem.replace("/", "__")


def main():
    rel_snap_dir = resolve_rel_snapshot_dir()
    changed_paths = discover_changed_pngs(rel_snap_dir)
    os.makedirs(OUT_DIR, exist_ok=True)

    records = []
    counts = {"modified": 0, "added": 0, "deleted": 0}

    for rel_path in changed_paths:
        before_bytes = git_show_bytes(BASE_REF, rel_path)
        abs_working = os.path.join(GIT_ROOT, rel_path)
        after_bytes = Path(abs_working).read_bytes() if os.path.isfile(abs_working) else None

        stem = review_stem_for_path(rel_path, rel_snap_dir)
        review_path = os.path.join(OUT_DIR, f"{stem}.review.png")

        if before_bytes is not None and after_bytes is not None:
            before_img = decode_png(before_bytes)
            after_img = decode_png(after_bytes)
            diff_info = compute_diff_and_panel(before_img, after_img)
            cw, ch, composite = build_modified_composite(before_img, after_img, diff_info)
            save_png(review_path, cw, ch, composite)
            counts["modified"] += 1
            records.append(
                {
                    "name": os.path.basename(rel_path),
                    "relative_path": rel_path,
                    "status": "modified",
                    "dimensions_before": diff_info["dimensions_before"],
                    "dimensions_after": diff_info["dimensions_after"],
                    "changed_pixels": diff_info["changed_pixels"],
                    "perceptual_changed_pixels": diff_info["perceptual_changed_pixels"],
                    "total_pixels": diff_info["total_pixels"],
                    "diff_percent": diff_info["diff_percent"],
                    "perceptual_diff_percent": diff_info["perceptual_diff_percent"],
                    "max_channel_delta": diff_info["max_channel_delta"],
                    "review_image_path": review_path,
                    "review_image_dimensions": f"{cw}x{ch}",
                }
            )
        elif before_bytes is None and after_bytes is not None:
            after_img = decode_png(after_bytes)
            w, h, _ = after_img
            cw, ch, composite = build_new_composite(after_img)
            save_png(review_path, cw, ch, composite)
            counts["added"] += 1
            total_pixels = w * h
            records.append(
                {
                    "name": os.path.basename(rel_path),
                    "relative_path": rel_path,
                    "status": "added",
                    "dimensions_before": None,
                    "dimensions_after": f"{w}x{h}",
                    "changed_pixels": total_pixels,
                    "perceptual_changed_pixels": total_pixels,
                    "total_pixels": total_pixels,
                    "diff_percent": 100.0,
                    "perceptual_diff_percent": 100.0,
                    "max_channel_delta": 255,
                    "review_image_path": review_path,
                    "review_image_dimensions": f"{cw}x{ch}",
                }
            )
        elif before_bytes is not None and after_bytes is None:
            before_img = decode_png(before_bytes)
            w, h, _ = before_img
            cw, ch, composite = build_deleted_composite(before_img)
            save_png(review_path, cw, ch, composite)
            counts["deleted"] += 1
            total_pixels = w * h
            records.append(
                {
                    "name": os.path.basename(rel_path),
                    "relative_path": rel_path,
                    "status": "deleted",
                    "dimensions_before": f"{w}x{h}",
                    "dimensions_after": None,
                    "changed_pixels": total_pixels,
                    "perceptual_changed_pixels": total_pixels,
                    "total_pixels": total_pixels,
                    "diff_percent": 100.0,
                    "perceptual_diff_percent": 100.0,
                    "max_channel_delta": 255,
                    "review_image_path": review_path,
                    "review_image_dimensions": f"{cw}x{ch}",
                }
            )

    md_lines = [
        "## Golden Snapshot Visual Diff Review",
        "",
        f"- **Base ref**: `{BASE_REF}`",
        f"- **Snapshot directory**: `{rel_snap_dir}`",
        f"- **PNG codec**: `{CODEC_NAME}`",
        f"- **Summary**: `{counts['modified']}` modified, `{counts['added']}` added, `{counts['deleted']}` deleted",
    ]
    if RECORD_COMMAND:
        md_lines.append(f"- **Command**: `{RECORD_COMMAND}`")
    md_lines.append("")

    if not records:
        md_lines.append(f"No golden snapshot changes detected under `{rel_snap_dir}` compared to `{BASE_REF}`.")
    else:
        md_lines.extend(
            [
                "| Snapshot | Status | Dimensions (Before → After) | Changed Pixels | Diff % | Perceptual Diff % (Δ>8) | Max Channel Δ | Review Strip |",
                "|---|---|---|---:|---:|---:|---:|---|",
            ]
        )
        for rec in records:
            dim_before = rec["dimensions_before"] or "—"
            dim_after = rec["dimensions_after"] or "—"
            md_lines.append(
                f"| `{rec['relative_path']}` "
                f"| `{rec['status']}` "
                f"| `{dim_before} → {dim_after}` "
                f"| `{rec['changed_pixels']:,} / {rec['total_pixels']:,}` "
                f"| `{rec['diff_percent']:.2f}%` "
                f"| `{rec['perceptual_diff_percent']:.2f}%` "
                f"| `{rec['max_channel_delta']}` "
                f"| `{rec['review_image_path']}` |"
            )
        md_lines.extend(
            [
                "",
                "### Visual Review Checklist",
                "- [ ] Confirmed every magenta diff region in `BEFORE | AFTER | DIFF` (or `NEW | AFTER`) reflects an intentional UI/typography change.",
                "- [ ] Verified zero accidental clipping, collapsed frames, or unexpected blank regions.",
                "- [ ] Checked Dark Mode, Dynamic Type `AX3`, and iPad layouts where applicable.",
            ]
        )

    md_path = os.path.join(OUT_DIR, "snapshot-review.md")
    json_path = os.path.join(OUT_DIR, "snapshot-review.json")
    Path(md_path).write_text("\n".join(md_lines) + "\n", encoding="utf-8")
    Path(json_path).write_text(
        json.dumps(
            {
                "base_ref": BASE_REF,
                "snapshot_dir": rel_snap_dir,
                "codec": CODEC_NAME,
                "summary": counts,
                "snapshots": records,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )

    print(f"=== Golden Snapshot Review Complete ({CODEC_NAME}) ===")
    print(f"Modified: {counts['modified']}, Added: {counts['added']}, Deleted: {counts['deleted']}")
    print(f"Markdown report: {md_path}")
    print(f"JSON metrics:    {json_path}")
    for rec in records:
        print(
            f"  [{rec['status']}] {rec['relative_path']} "
            f"({rec['dimensions_before'] or 'none'} -> {rec['dimensions_after'] or 'none'}, "
            f"diff={rec['diff_percent']:.2f}%, perceptual={rec['perceptual_diff_percent']:.2f}%, "
            f"max_delta={rec['max_channel_delta']}) -> {rec['review_image_path']}"
        )


if __name__ == "__main__":
    main()
PYEOF
