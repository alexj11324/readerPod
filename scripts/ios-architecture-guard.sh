#!/usr/bin/env bash
set -euo pipefail

# ReaderPod iOS SwiftUI Layout-Stability & Architecture Guard
# Enforces non-negotiable 2026 SwiftUI performance & anti-reflow invariants in CI and locally.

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
  report_violation "NO_TERNARY_PADDING" "$file" "$line" "Do not toggle positive padding dynamically (causes text reflow). Use outward negative-padding .background or .overlay: $content"
done < <(grep -rnE "\.padding\([^)]*\?[^)]*\)" "$APP_DIR" || true)

# Rule 4: No GeometryReader writing directly to @State inside ScrollView preference/change handlers
# (Checks for common anti-pattern: self.blockMidYs / viewportHeight stored as @State)
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_STATE_SCROLL_METRICS" "$file" "$line" "Do not store 120Hz scroll geometry in @State; use a non-observed reference holder (e.g. ReaderScrollMetrics): $content"
done < <(grep -rnE "@State.*(scrollOffset|blockMidYs|viewportHeight|contentOffset)" "$APP_DIR" || true)

echo "ReaderPod iOS Architecture Guard checked $(find "$APP_DIR" -name "*.swift" | wc -l | tr -d ' ') Swift files."
if [[ "$violations" -gt 0 ]]; then
  echo "FAILED: $violations layout-stability / architecture violation(s) found."
  exit 1
fi

echo "PASS: 0 layout-stability / architecture violations."
