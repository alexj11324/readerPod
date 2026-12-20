#!/usr/bin/env bash
set -euo pipefail

# Deterministic self-test for scripts/ios-update-snapshots.sh
# Verifies:
# 1. Modified, dimension-changed, newly added, deleted, and unchanged synthetic PNGs.
# 2. Exact pixel diff math, perceptual diff math, max channel delta, and composite strip layout
#    (BEFORE | AFTER | DIFF with 4px dark dividers + magenta highlights, and NEW | AFTER).
# 3. Markdown review table (snapshot-review.md) and JSON metrics (snapshot-review.json).
# 4. Pure-Python stdlib PNG codec fallback (both forced flag and genuine ImportError when Pillow
#    is unavailable, including RGB color-type-2 + Paeth-filtered PNG decoding).
# 5. --filter xcodebuild invocation wiring & fail-closed behavior when tests fail.
# 6. No-changes clean exit & CLI validation errors.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/../.." && pwd -P)"
TARGET_SCRIPT="$REPO_ROOT/scripts/ios-update-snapshots.sh"

if [[ ! -x "$TARGET_SCRIPT" ]]; then
  echo "FAIL: Target script missing or not executable: $TARGET_SCRIPT" >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d)"
TMP_ROOT="$(cd -P "$TMP_ROOT" && pwd -P)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT

FIXTURE_REPO="$TMP_ROOT/repo"
SNAP_REL="ios/Tests/__Snapshots__"
SNAP_DIR="$FIXTURE_REPO/$SNAP_REL"
mkdir -p "$SNAP_DIR"

git init -q "$FIXTURE_REPO"
git -C "$FIXTURE_REPO" config user.name "Snapshot Test"
git -C "$FIXTURE_REPO" config user.email "snapshot-test@example.test"

# Generate synthetic baseline PNGs using pure Python stdlib (no Pillow required).
python3 - "$SNAP_DIR" <<'PYEOF'
import os, struct, sys, zlib
from pathlib import Path

snap_dir = Path(sys.argv[1])

def png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(data, zlib.crc32(ctype)) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

def write_rgba_png(path: Path, w: int, h: int, pixels: bytearray):
    row_bytes = w * 4
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        raw.extend(pixels[y * row_bytes : (y + 1) * row_bytes])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    data = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + png_chunk(b"IEND", b"")
    )
    path.write_bytes(data)

def write_rgb_paeth_png(path: Path, w: int, h: int, rgb: bytearray):
    """Writes a color-type-2 (RGB) PNG using PNG filter 4 (Paeth) to exercise pure-Python decoding."""
    def paeth(a, b, c):
        p = a + b - c
        pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
        if pa <= pb and pa <= pc:
            return a
        return b if pb <= pc else c

    stride = w * 3
    raw = bytearray()
    prev = bytearray(stride)
    for y in range(h):
        row = rgb[y * stride : (y + 1) * stride]
        raw.append(4)  # Paeth filter
        for i in range(stride):
            a = row[i - 3] if i >= 3 else 0
            b = prev[i]
            c = prev[i - 3] if i >= 3 else 0
            raw.append((row[i] - paeth(a, b, c)) & 0xFF)
        prev = row
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    data = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + png_chunk(b"IEND", b"")
    )
    path.write_bytes(data)

def solid_rgba(w: int, h: int, color):
    return bytearray(bytes(color) * (w * h))

# 1. Modified snapshot baseline: 100x50 solid (30, 40, 60, 255)
write_rgba_png(snap_dir / "03G01_PaywallPreviewHandoffSection.png", 100, 50, solid_rgba(100, 50, (30, 40, 60, 255)))

# 2. Unchanged snapshot baseline: 60x40 solid white (must NOT appear in diff report)
write_rgba_png(snap_dir / "03A_ArticleHeroBannerCached.png", 60, 40, solid_rgba(60, 40, (255, 255, 255, 255)))

# 3. Dimension-changed snapshot baseline: 40x30 RGB Paeth-filtered PNG
rgb_before = bytearray(bytes((80, 120, 160)) * (40 * 30))
write_rgb_paeth_png(snap_dir / "03D_DimensionChange.png", 40, 30, rgb_before)

# 4. Deleted snapshot baseline: 40x20
write_rgba_png(snap_dir / "03Z_RemovedCard.png", 40, 20, solid_rgba(40, 20, (120, 90, 90, 255)))
PYEOF

git -C "$FIXTURE_REPO" add "$SNAP_REL"
git -C "$FIXTURE_REPO" commit -qm "baseline snapshots"

# --- Test 0: Clean repo with zero snapshot changes ---
OUT_CLEAN="$TMP_ROOT/out-clean"
bash "$TARGET_SCRIPT" \
  --diff-only \
  --snapshot-dir "$SNAP_DIR" \
  --out-dir "$OUT_CLEAN" >"$TMP_ROOT/clean.log"

test -f "$OUT_CLEAN/snapshot-review.md"
grep -Fq "No golden snapshot changes detected" "$OUT_CLEAN/snapshot-review.md"
python3 - "$OUT_CLEAN/snapshot-review.json" <<'PYEOF'
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert doc["summary"] == {"modified": 0, "added": 0, "deleted": 0}, doc
assert doc["snapshots"] == [], doc
PYEOF
echo "PASS [1/6]: Clean repo emits empty snapshot-review.md/json and exits 0"

# --- Mutate snapshots in working tree ---
python3 - "$SNAP_DIR" <<'PYEOF'
import struct, sys, zlib
from pathlib import Path

snap_dir = Path(sys.argv[1])

def png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(data, zlib.crc32(ctype)) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

def write_rgba_png(path: Path, w: int, h: int, pixels: bytearray):
    row_bytes = w * 4
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        raw.extend(pixels[y * row_bytes : (y + 1) * row_bytes])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    data = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + png_chunk(b"IEND", b"")
    )
    path.write_bytes(data)

# 1. Modify exactly 500 of 5,000 pixels (10.00% exact):
#    - 400 pixels (40x10 at x=10..49, y=10..19) changed by delta=200 (>8 perceptual) -> 8.00% perceptual
#    - 100 pixels (10x10 at x=50..59, y=10..19) changed by delta=4 (<=8 subtle) -> exact diff only
px = bytearray(bytes((30, 40, 60, 255)) * (100 * 50))
for y in range(10, 20):
    for x in range(10, 50):
        off = (y * 100 + x) * 4
        px[off : off + 4] = bytes((230, 40, 60, 255))  # delta = 200
    for x in range(50, 60):
        off = (y * 100 + x) * 4
        px[off : off + 4] = bytes((34, 40, 60, 255))   # delta = 4
write_rgba_png(snap_dir / "03G01_PaywallPreviewHandoffSection.png", 100, 50, px)

# 2. Resize 03D_DimensionChange.png from 40x30 -> 50x30 (same top-left 40x30, +300 new pixels -> 300/1500 = 20.00%)
resized = bytearray(bytes((80, 120, 160, 255)) * (50 * 30))
write_rgba_png(snap_dir / "03D_DimensionChange.png", 50, 30, resized)

# 3. Add brand-new untracked snapshot: 80x40
new_px = bytearray(bytes((18, 92, 164, 255)) * (80 * 40))
write_rgba_png(snap_dir / "03F_NewTypographyCard.png", 80, 40, new_px)

# 4. Delete 03Z_RemovedCard.png
(snap_dir / "03Z_RemovedCard.png").unlink()
PYEOF

# --- Test 2: Default mode (--diff-only) ---
OUT_DEFAULT="$TMP_ROOT/out-default"
bash "$TARGET_SCRIPT" \
  --diff-only \
  --snapshot-dir "$SNAP_DIR" \
  --out-dir "$OUT_DEFAULT" >"$TMP_ROOT/default.log"

verify_outputs() {
  local out_dir="$1"
  local expected_codec="$2"

  test -f "$out_dir/snapshot-review.md"
  test -f "$out_dir/snapshot-review.json"
  test -f "$out_dir/03G01_PaywallPreviewHandoffSection.review.png"
  test -f "$out_dir/03D_DimensionChange.review.png"
  test -f "$out_dir/03F_NewTypographyCard.review.png"
  test -f "$out_dir/03Z_RemovedCard.review.png"
  test ! -e "$out_dir/03A_ArticleHeroBannerCached.review.png"

  python3 - "$out_dir" "$expected_codec" <<'PYEOF'
import json, struct, sys, zlib
from pathlib import Path

out_dir = Path(sys.argv[1])
expected_codec = sys.argv[2]

md = (out_dir / "snapshot-review.md").read_text(encoding="utf-8")
assert "## Golden Snapshot Visual Diff Review" in md
assert "| Snapshot | Status | Dimensions (Before → After) | Changed Pixels | Diff % | Perceptual Diff % (Δ>8) | Max Channel Δ | Review Strip |" in md
assert "03G01_PaywallPreviewHandoffSection.png" in md
assert "10.00%" in md
assert "8.00%" in md
assert "20.00%" in md
assert "03F_NewTypographyCard.png" in md
assert "03Z_RemovedCard.png" in md
assert "03A_ArticleHeroBannerCached.png" not in md

doc = json.loads((out_dir / "snapshot-review.json").read_text(encoding="utf-8"))
if expected_codec:
    assert doc["codec"] == expected_codec, f"Expected codec {expected_codec}, got {doc['codec']}"
assert doc["summary"] == {"modified": 2, "added": 1, "deleted": 1}, doc["summary"]

by_name = {item["name"]: item for item in doc["snapshots"]}

mod = by_name["03G01_PaywallPreviewHandoffSection.png"]
assert mod["status"] == "modified"
assert mod["dimensions_before"] == "100x50"
assert mod["dimensions_after"] == "100x50"
assert mod["total_pixels"] == 5000
assert mod["changed_pixels"] == 500
assert abs(mod["diff_percent"] - 10.0) < 1e-6, mod
assert mod["perceptual_changed_pixels"] == 400
assert abs(mod["perceptual_diff_percent"] - 8.0) < 1e-6, mod
assert mod["max_channel_delta"] == 200
assert mod["review_image_dimensions"] == "308x78"  # 3*100 + 2*4 by 28 + 50

dim = by_name["03D_DimensionChange.png"]
assert dim["status"] == "modified"
assert dim["dimensions_before"] == "40x30"
assert dim["dimensions_after"] == "50x30"
assert dim["total_pixels"] == 1500
assert dim["changed_pixels"] == 300
assert abs(dim["diff_percent"] - 20.0) < 1e-6, dim
assert dim["max_channel_delta"] == 255
assert dim["review_image_dimensions"] == "158x58"  # 3*50 + 2*4 by 28 + 30

added = by_name["03F_NewTypographyCard.png"]
assert added["status"] == "added"
assert added["dimensions_before"] is None
assert added["dimensions_after"] == "80x40"
assert added["diff_percent"] == 100.0
assert added["review_image_dimensions"] == "164x68"  # 2*80 + 4 by 28 + 40

deleted = by_name["03Z_RemovedCard.png"]
assert deleted["status"] == "deleted"
assert deleted["dimensions_before"] == "40x20"
assert deleted["dimensions_after"] is None
assert deleted["review_image_dimensions"] == "84x48"  # 2*40 + 4 by 28 + 20

# Decode composite PNGs using pure stdlib to prove valid PNG structure, dividers, and magenta diff pixels.
def decode_rgba_png_stdlib(path: Path):
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"Invalid PNG header: {path}"
    pos = 8
    ihdr = None
    idat = bytearray()
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        pos += 8
        chunk = data[pos : pos + length]
        crc_actual = struct.unpack(">I", data[pos + length : pos + length + 4])[0]
        crc_expect = zlib.crc32(chunk, zlib.crc32(ctype)) & 0xFFFFFFFF
        assert crc_actual == crc_expect, f"CRC mismatch in {path} chunk {ctype}"
        pos += length + 4
        if ctype == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", chunk)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    w, h, depth, ctype, comp, flt, interlace = ihdr
    assert (depth, ctype, comp, flt, interlace) == (8, 6, 0, 0, 0), ihdr
    raw = zlib.decompress(bytes(idat))
    stride = w * 4
    bpp = 4
    out = bytearray(h * stride)
    prev = bytearray(stride)

    def paeth(a, b, c):
        p = a + b - c
        pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
        if pa <= pb and pa <= pc:
            return a
        return b if pb <= pc else c

    for y in range(h):
        row_flt = raw[y * (stride + 1)]
        row_in = raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)]
        recon = bytearray(stride)
        if row_flt == 0:
            recon[:] = row_in
        elif row_flt == 1:
            for i in range(stride):
                recon[i] = (row_in[i] + (recon[i - bpp] if i >= bpp else 0)) & 0xFF
        elif row_flt == 2:
            for i in range(stride):
                recon[i] = (row_in[i] + prev[i]) & 0xFF
        elif row_flt == 3:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                recon[i] = (row_in[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif row_flt == 4:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                recon[i] = (row_in[i] + paeth(a, b, c)) & 0xFF
        else:
            raise AssertionError(f"Unsupported PNG filter {row_flt}")
        out[y * stride : (y + 1) * stride] = recon
        prev = recon
    return w, h, out

w, h, rgba = decode_rgba_png_stdlib(out_dir / "03G01_PaywallPreviewHandoffSection.review.png")
assert (w, h) == (308, 78)

def pixel(buf, width, x, y):
    o = (y * width + x) * 4
    return tuple(buf[o : o + 4])

# Divider bars at x=100..103 and x=204..207 must be dark (24, 26, 32, 255)
assert pixel(rgba, w, 101, 40) == (24, 26, 32, 255)
assert pixel(rgba, w, 205, 40) == (24, 26, 32, 255)
# BEFORE panel at (15, 28+15) = (30, 40, 60, 255)
assert pixel(rgba, w, 15, 43) == (30, 40, 60, 255)
# AFTER panel at (104+15, 28+15) = (230, 40, 60, 255)
assert pixel(rgba, w, 119, 43) == (230, 40, 60, 255)
# DIFF panel strong magenta at (208+15, 28+15) = (255, 0, 170, 255)
assert pixel(rgba, w, 223, 43) == (255, 0, 170, 255)
# DIFF panel subtle magenta at (208+55, 28+15) = (235, 90, 195, 255)
assert pixel(rgba, w, 263, 43) == (235, 90, 195, 255)
# DIFF panel unchanged pixel at (208+5, 28+5) is dimmed neutral grayscale (r==g==b)
ur, ug, ub, ua = pixel(rgba, w, 213, 33)
assert ur == ug == ub and ua == 255 and ur < 120, (ur, ug, ub, ua)

# Verify NEW | AFTER composite PNG validity and AFTER panel color
nw, nh, nrgba = decode_rgba_png_stdlib(out_dir / "03F_NewTypographyCard.review.png")
assert (nw, nh) == (164, 68)
assert pixel(nrgba, nw, 81, 40) == (24, 26, 32, 255)        # 4px dark divider
assert pixel(nrgba, nw, 84 + 10, 28 + 10) == (18, 92, 164, 255)  # AFTER panel

# Verify BEFORE | DELETED composite PNG validity
dw, dh, drgba = decode_rgba_png_stdlib(out_dir / "03Z_RemovedCard.review.png")
assert (dw, dh) == (84, 48)
assert pixel(drgba, dw, 10, 28 + 10) == (120, 90, 90, 255)  # BEFORE panel
PYEOF
}

verify_outputs "$OUT_DEFAULT" ""
echo "PASS [2/6]: Default --diff-only verified exact diff math, 3-panel BEFORE|AFTER|DIFF, NEW|AFTER, BEFORE|DELETED, and Markdown table"

# --- Test 3: Pure-Python stdlib codec forced via --pure-python ---
OUT_PURE="$TMP_ROOT/out-pure"
bash "$TARGET_SCRIPT" \
  --diff-only \
  --pure-python \
  --snapshot-dir "$SNAP_DIR" \
  --out-dir "$OUT_PURE" >"$TMP_ROOT/pure.log"

verify_outputs "$OUT_PURE" "pure-python"

# Verify pixel-for-pixel parity between default (Pillow when present) and pure-Python review strips
python3 - "$OUT_DEFAULT" "$OUT_PURE" <<'PYEOF'
import struct, sys, zlib
from pathlib import Path

def decode_rgba(path: Path):
    data = path.read_bytes()
    pos, ihdr, idat = 8, None, bytearray()
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        pos += 8
        chunk = data[pos : pos + length]
        pos += length + 4
        if ctype == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", chunk)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    w, h = ihdr[0], ihdr[1]
    raw = zlib.decompress(bytes(idat))
    stride, out, prev = w * 4, bytearray(h * w * 4), bytearray(w * 4)
    def paeth(a, b, c):
        p = a + b - c
        pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
        return a if pa <= pb and pa <= pc else (b if pb <= pc else c)
    for y in range(h):
        flt = raw[y * (stride + 1)]
        row_in = raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)]
        recon = bytearray(stride)
        if flt == 0:
            recon[:] = row_in
        elif flt == 1:
            for i in range(stride):
                recon[i] = (row_in[i] + (recon[i - 4] if i >= 4 else 0)) & 0xFF
        elif flt == 2:
            for i in range(stride):
                recon[i] = (row_in[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                recon[i] = (row_in[i] + (((recon[i - 4] if i >= 4 else 0) + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                recon[i] = (row_in[i] + paeth(recon[i - 4] if i >= 4 else 0, prev[i], prev[i - 4] if i >= 4 else 0)) & 0xFF
        out[y * stride : (y + 1) * stride] = recon
        prev = recon
    return w, h, out

d1, d2 = Path(sys.argv[1]), Path(sys.argv[2])
for png in sorted(d1.glob("*.review.png")):
    assert decode_rgba(png) == decode_rgba(d2 / png.name), f"Pixel mismatch between default and pure-python for {png.name}"
PYEOF
echo "PASS [3/6]: Forced --pure-python stdlib PNG codec matches exact pixel metrics and pixel-for-pixel composites (including RGB Paeth PNGs)"

# --- Test 4: Genuine Pillow-absent fallback via shadowed PIL package on PYTHONPATH ---
FAKE_SITE="$TMP_ROOT/no-pil-site"
mkdir -p "$FAKE_SITE/PIL"
cat > "$FAKE_SITE/PIL/__init__.py" <<'PYEOF'
raise ImportError("Simulated missing Pillow")
PYEOF

OUT_NOPIL="$TMP_ROOT/out-nopil"
PYTHONPATH="$FAKE_SITE${PYTHONPATH:+:$PYTHONPATH}" bash "$TARGET_SCRIPT" \
  --diff-only \
  --snapshot-dir "$SNAP_DIR" \
  --out-dir "$OUT_NOPIL" >"$TMP_ROOT/nopil.log"

verify_outputs "$OUT_NOPIL" "pure-python"
echo "PASS [4/6]: Automatic fallback to pure-Python stdlib PNG codec succeeds when Pillow raises ImportError"

# --- Test 5: --filter mode wiring & fail-closed behavior with mock readerpod-xcodebuild.sh ---
MOCK_REPO="$TMP_ROOT/mock-repo"
mkdir -p "$MOCK_REPO/scripts" "$MOCK_REPO/$SNAP_REL"
git init -q "$MOCK_REPO"
git -C "$MOCK_REPO" config user.name "Snapshot Test"
git -C "$MOCK_REPO" config user.email "snapshot-test@example.test"
cp "$SNAP_DIR/03A_ArticleHeroBannerCached.png" "$MOCK_REPO/$SNAP_REL/03G01_PaywallPreviewHandoffSection.png"
git -C "$MOCK_REPO" add "$SNAP_REL"
git -C "$MOCK_REPO" commit -qm "baseline"

MOCK_ARGS="$TMP_ROOT/mock-xcodebuild.args"
MOCK_ENV="$TMP_ROOT/mock-xcodebuild.env"
cat > "$MOCK_REPO/scripts/readerpod-xcodebuild.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'RECORD_SNAPSHOTS=%s\nTEST_RUNNER_RECORD_SNAPSHOTS=%s\nREADERPOD_PREFIX_MAPPING=%s\n' \
  "${RECORD_SNAPSHOTS:-}" "${TEST_RUNNER_RECORD_SNAPSHOTS:-}" "${READERPOD_PREFIX_MAPPING:-}" > "$MOCK_ENV_OUT"
printf '%s\n' "$@" > "$MOCK_ARGS_OUT"
if [[ "${MOCK_FAIL_CODE:-0}" != "0" ]]; then
  exit "$MOCK_FAIL_CODE"
fi
cp "$MOCK_AFTER_PNG" "$MOCK_SNAP_TARGET"
EOF
chmod +x "$MOCK_REPO/scripts/readerpod-xcodebuild.sh"

FAKE_UDID="11111111-2222-3333-4444-555555555555"

# 5a. Fail-closed when xcodebuild fails
OUT_FAIL="$TMP_ROOT/out-filter-fail"
status=0
(
  cd "$MOCK_REPO"
  MOCK_ENV_OUT="$MOCK_ENV" \
  MOCK_ARGS_OUT="$MOCK_ARGS" \
  MOCK_FAIL_CODE=65 \
  MOCK_AFTER_PNG="$SNAP_DIR/03G01_PaywallPreviewHandoffSection.png" \
  MOCK_SNAP_TARGET="$MOCK_REPO/$SNAP_REL/03G01_PaywallPreviewHandoffSection.png" \
  bash "$TARGET_SCRIPT" \
    --filter ReaderPodSnapshotTests/testPaywallPreviewHandoffSectionSnapshot \
    --sim-udid "$FAKE_UDID" \
    --out-dir "$OUT_FAIL"
) >"$TMP_ROOT/filter-fail.log" 2>&1 || status=$?

if [[ "$status" -ne 65 ]]; then
  echo "FAIL: Expected fail-closed exit code 65 from --filter mode, got $status" >&2
  cat "$TMP_ROOT/filter-fail.log" >&2
  exit 1
fi
test ! -e "$OUT_FAIL/snapshot-review.md"
grep -Fq "RECORD_SNAPSHOTS=1" "$MOCK_ENV"
grep -Fq "TEST_RUNNER_RECORD_SNAPSHOTS=1" "$MOCK_ENV"
grep -Fq "READERPOD_PREFIX_MAPPING=NO" "$MOCK_ENV"
grep -Fqx -- "-scheme" "$MOCK_ARGS"
grep -Fqx -- "ReaderPodApp" "$MOCK_ARGS"
grep -Fqx -- "platform=iOS Simulator,id=${FAKE_UDID}" "$MOCK_ARGS"
grep -Fqx -- "-only-testing:ReaderPodAppTests/ReaderPodSnapshotTests/testPaywallPreviewHandoffSectionSnapshot" "$MOCK_ARGS"
grep -Fqx -- "test" "$MOCK_ARGS"

# 5b. Success path records snapshot and emits review strip + Markdown
OUT_OK="$TMP_ROOT/out-filter-ok"
(
  cd "$MOCK_REPO"
  MOCK_ENV_OUT="$MOCK_ENV" \
  MOCK_ARGS_OUT="$MOCK_ARGS" \
  MOCK_FAIL_CODE=0 \
  MOCK_AFTER_PNG="$SNAP_DIR/03G01_PaywallPreviewHandoffSection.png" \
  MOCK_SNAP_TARGET="$MOCK_REPO/$SNAP_REL/03G01_PaywallPreviewHandoffSection.png" \
  bash "$TARGET_SCRIPT" \
    --filter ReaderPodSnapshotTests/testPaywallPreviewHandoffSectionSnapshot \
    --sim-udid "$FAKE_UDID" \
    --out-dir "$OUT_OK"
) >"$TMP_ROOT/filter-ok.log"

test -f "$OUT_OK/snapshot-review.md"
test -f "$OUT_OK/03G01_PaywallPreviewHandoffSection.review.png"
grep -Fq -- "--filter ReaderPodSnapshotTests/testPaywallPreviewHandoffSectionSnapshot" "$OUT_OK/snapshot-review.md"
echo "PASS [5/6]: --filter mode wires RECORD_SNAPSHOTS=1 + TEST_RUNNER_RECORD_SNAPSHOTS=1 + READERPOD_PREFIX_MAPPING=NO and fails closed on xcodebuild error"

# --- Test 6: CLI argument validation ---
for bad_cmd in \
  "bash $TARGET_SCRIPT" \
  "bash $TARGET_SCRIPT --diff-only --filter ReaderPodSnapshotTests" \
  "bash $TARGET_SCRIPT --diff-only --base nonexistent-git-ref-xyz" \
  "bash $TARGET_SCRIPT --filter ReaderPodSnapshotTests --sim-udid not-a-uuid"; do
  status=0
  (cd "$FIXTURE_REPO" && $bad_cmd) >/dev/null 2>&1 || status=$?
  if [[ "$status" -ne 2 ]]; then
    echo "FAIL: Expected exit 2 for invalid invocation '$bad_cmd', got $status" >&2
    exit 1
  fi
done
echo "PASS [6/6]: Invalid CLI combinations fail closed with exit 2"

echo "ALL PASS: scripts/__tests__/test-ios-update-snapshots.sh verified 6/6 suites"
