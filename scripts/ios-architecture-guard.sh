#!/usr/bin/env bash
set -euo pipefail

# ReaderPod 2026 iOS SwiftUI & TextKit 2 Architecture Guard
# Enforces non-negotiable modern Apple stack, layout-stability, and anti-monolith invariants in CI.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/ios/Apps/ReaderPodApp"

violations=0

report_violation() {
  local rule="$1"
  local file="$2"
  local line="$3"
  local detail="$4"
  echo "::error file=${file#$ROOT_DIR/},line=${line}::[$rule] $detail"
  violations=$((violations + 1))
}

# Rule 1: No raw AsyncImage outside DesignSystem/FixedAspectImage.swift or SourceFaviconView.swift
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  base="$(basename "$file")"
  if [[ "$base" != "FixedAspectImage.swift" && "$base" != "SourceFaviconView.swift" ]]; then
    report_violation "NO_RAW_ASYNC_IMAGE" "$file" "$line" "Use FixedAspectImage (or SourceFaviconView for favicons) to guarantee fixed geometry and prevent layout shift: $content"
  fi
done < <(grep -rn "AsyncImage(" "$APP_DIR" || true)

# Rule 2: No ternary font-weight toggles (causes horizontal text reflow/jitter on state change)
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_TERNARY_FONT_WEIGHT" "$file" "$line" "Do not toggle font weight dynamically (causes line-wrap/width jitter). Keep constant weight and vary color/opacity: $content"
done < <(grep -rnE "weight:\s*[^,\)]+\?|\.fontWeight\([^)]+\?" "$APP_DIR" || true)

# Rule 3: No ternary positive padding toggles inside views (causes text width/height reflow)
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_TERNARY_PADDING" "$file" "$line" "Do not toggle padding dynamically (causes text reflow). Use outward negative-padding .background or .overlay: $content"
done < <(grep -rnE "\.padding\([^)]*\?[^)]*\)" "$APP_DIR" || true)

# Rule 4: No GeometryReader/Scroll metrics stored directly in @State
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_STATE_SCROLL_METRICS" "$file" "$line" "Do not store 120Hz scroll geometry in @State; use a non-observed reference holder (e.g. ReaderScrollMetrics): $content"
done < <(grep -rnE "@State.*(scrollOffset|blockMidYs|viewportHeight|contentOffset)" "$APP_DIR" || true)

# Rule 5: 2026 Swift 6 Observation only — forbid legacy ObservableObject / @StateObject / @ObservedObject
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_LEGACY_OBSERVABLE_OBJECT" "$file" "$line" "Use modern Swift @Observable instead of legacy ObservableObject/@StateObject/@ObservedObject: $content"
done < <(grep -rnE "\b(ObservableObject|@StateObject|@ObservedObject)\b" "$APP_DIR" || true)

# Rule 6: 2026 NavigationStack / NavigationSplitView only — forbid legacy NavigationView
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_LEGACY_NAVIGATION_VIEW" "$file" "$line" "Use NavigationStack/NavigationSplitView instead of deprecated NavigationView: $content"
done < <(grep -rnE "\bNavigationView\b" "$APP_DIR" || true)

# Rule 7: Strict TextKit 2 — forbid direct .layoutManager access (triggers silent TextKit 1 fallback)
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  # Ignore comments
  trimmed="$(echo "$content" | sed 's/^[[:space:]]*//')"
  [[ "$trimmed" == //* ]] && continue
  report_violation "NO_TEXTKIT1_FALLBACK" "$file" "$line" "Accessing .layoutManager forces irreversible TextKit 1 fallback; use .textLayoutManager (TextKit 2): $content"
done < <(grep -rnE "\.layoutManager\b" "$APP_DIR" || true)

# Rule 8: Anti-God-View file size cap (SwiftUI View files must stay <= 1200 lines)
while IFS= read -r file; do
  [[ -z "$file" ]] && continue
  if grep -q "var body: some View" "$file"; then
    line_count="$(wc -l < "$file" | tr -d ' ')"
    if [[ "$line_count" -gt 1200 ]]; then
      report_violation "NO_GOD_VIEW_FILE" "$file" "1" "SwiftUI View file has $line_count lines (max 1200). Decompose into feature subviews."
    fi
  fi
done < <(find "$APP_DIR" -name "*.swift")

# Rule 9: App Store Guideline 3.1.2 — forbid hardcoded Paywall prices & fake default trial days
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  trimmed="$(echo "$content" | sed 's/^[[:space:]]*//')"
  [[ "$trimmed" == //* ]] && continue
  report_violation "NO_HARDCODED_PAYWALL_PRICE" "$file" "$line" "Prices must come dynamically from StoreKit 2 / RevenueCat offerings, never hardcoded literals: $content"
done < <(grep -rnE '"\$[0-9]+(\.[0-9]+)?|"¥[0-9]+' "$APP_DIR/SharedUI/ProPaywallView.swift" 2>/dev/null || true)

while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_HARDCODED_TRIAL_DAYS" "$file" "$line" "trialDaysRemaining must default to 0 and come from real RevenueCat/backend entitlement state: $content"
done < <(grep -rnE 'trialDaysRemaining\s*:\s*Int\s*=\s*[1-9]' "$APP_DIR" || true)

# Rule 10: No inline .foregroundStyle(.red) error text in Auth / Paywall / ShareExtension flows (use native .alert)
for target_file in \
  "$APP_DIR/Features/Onboarding/OnboardingView.swift" \
  "$APP_DIR/Features/Onboarding/OnboardingPostCarouselFlow.swift" \
  "$APP_DIR/Features/Queue/QueueSheetsView.swift" \
  "$APP_DIR/Features/Profile/ProfileConnectionsView.swift" \
  "$APP_DIR/SharedUI/ProPaywallView.swift" \
  "$ROOT_DIR/ios/Apps/ShareExtension/ShareViewController.swift"; do
  [[ -f "$target_file" ]] || continue
  while IFS=: read -r line content; do
    [[ -z "$line" ]] && continue
    report_violation "NO_INLINE_RED_ERROR" "$target_file" "$line" "Use native .alert(...) instead of inline .foregroundStyle(.red) error text: $content"
  done < <(grep -nE '\.foregroundStyle\(\.red\)' "$target_file" || true)
done

# Rule 11: No fake brand icon / monogram placeholders (must use real bundled Assets.xcassets Brand* assets)
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  trimmed="$(echo "$content" | sed 's/^[[:space:]]*//')"
  [[ "$trimmed" == //* ]] && continue
  report_violation "NO_FAKE_BRAND_PLACEHOLDER" "$file" "$line" "Use real bundled Brand* assets from Assets.xcassets instead of fake monogram/glyph placeholders: $content"
done < <(grep -rnE '\b(newsletterBadge|GmailMarkGlyph|fallbackMonogram|emblemMark)\b' "$APP_DIR" "$ROOT_DIR/ios/Apps/ShareExtension" || true)

# Rule 12: No swallowed empty catch {} blocks in iOS app or ShareExtension
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_SWALLOWED_EMPTY_CATCH" "$file" "$line" "Do not swallow errors in empty catch {} blocks; surface failures via .alert(...) or structured logging: $content"
done < <(grep -rnE 'catch\s*\{\s*\}' "$APP_DIR" "$ROOT_DIR/ios/Apps/ShareExtension" || true)

# Rule 13: SwiftUI Button Hit-Target Integrity — never attach .frame(maxWidth:/width:) or .background() outside Button("...") { ... }
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  file="${hit%%:*}"
  rest="${hit#*:}"
  line="${rest%%:*}"
  content="${rest#*:}"
  report_violation "NO_OUTER_FRAME_ON_STRING_BUTTON" "$file" "$line" "Place .frame/.background/.contentShape INSIDE Button { ... } label: { ... } so the full visual pill is tappable: $content"
done < <(python3 -c '
import glob, re, sys
root = sys.argv[1]
for path in sorted(glob.glob(f"{root}/**/*.swift", recursive=True)):
    lines = open(path).readlines()
    for i, line in enumerate(lines):
        if re.search(r"\bButton\s*\(\s*\"", line):
            depth = 0
            end = i
            for j in range(i, min(i + 15, len(lines))):
                depth += lines[j].count("{") - lines[j].count("}")
                if depth == 0 and "}" in lines[j]:
                    end = j
                    break
            direct = []
            for m in lines[end + 1:min(end + 10, len(lines))]:
                s = m.strip()
                if s.startswith("."):
                    direct.append(s)
                else:
                    break
            dstr = " ".join(direct)
            if (".background(" in dstr or ".frame(maxWidth:" in dstr or ".frame(width:" in dstr) and ".buttonStyle(.bordered" not in dstr and ".buttonStyle(.glass" not in dstr:
                print(f"{path}:{i + 1}:{line.strip()}")
' "$APP_DIR")

echo "ReaderPod 2026 iOS Architecture Guard checked $(find "$APP_DIR" -name "*.swift" | wc -l | tr -d ' ') Swift files (13 rules)."
if [[ "$violations" -gt 0 ]]; then
  echo "FAILED: $violations layout-stability / architecture / App Store compliance violation(s) found."
  exit 1
fi

echo "PASS: 0 layout-stability / modern-stack / architecture / App Store compliance violations."
