#!/usr/bin/env bash
set -euo pipefail

# ReaderPod 2026 iOS Architecture, UX Craft, Billing, Security & App Store Guard (30 Rules)
# Runs locally and in GitHub Actions CI (.github/workflows/ios-ci.yml) on ubuntu-latest & macOS.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/ios/Apps/ReaderPodApp"
EXT_DIR="$ROOT_DIR/ios/Apps/ShareExtension"
ALL_IOS_DIRS=("$APP_DIR" "$EXT_DIR")

violations=0

report_violation() {
  local rule="$1"
  local file="$2"
  local line="$3"
  local message="$4"
  echo "::error file=${file#$ROOT_DIR/},line=${line}::[${rule}] ${message}"
  violations=$((violations + 1))
}

# Rule 1: No raw AsyncImage outside DesignSystem/FixedAspectImage.swift & SharedUI/SourceFaviconView.swift
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  [[ "$file" == *"/DesignSystem/FixedAspectImage.swift" ]] && continue
  [[ "$file" == *"/SharedUI/SourceFaviconView.swift" ]] && continue
  report_violation "NO_RAW_ASYNC_IMAGE" "$file" "$line" "Use FixedAspectImage instead of raw AsyncImage: $content"
done < <(grep -rn --include="*.swift" "AsyncImage(" "${ALL_IOS_DIRS[@]}" || true)

# Rule 2: No .aspectRatio(.fill) without .clipped() within 4 lines
while IFS= read -r file; do
  [[ "$file" == *"/DesignSystem/FixedAspectImage.swift" ]] && continue
  [[ "$file" == *"/SharedUI/SourceFaviconView.swift" ]] && continue
  while IFS=: read -r line_num content; do
    [[ -z "$line_num" ]] && continue
    window="$(sed -n "${line_num},$((line_num + 4))p" "$file")"
    if ! grep -qE "\.clipped\(|\.clipShape\(" <<< "$window"; then
      report_violation "UNCLIPPED_FILL_IMAGE" "$file" "$line_num" ".aspectRatio(.fill) must be followed by .clipped() or .clipShape(...)"
    fi
  done < <(grep -nE "\.aspectRatio\(.*contentMode:\s*\.fill\)|\.scaledToFill\(\)" "$file" || true)
done < <(find "${ALL_IOS_DIRS[@]}" -name "*.swift")

# Rule 3: No .resizable() Image without explicit frame/aspectRatio/FixedAspectImage
while IFS= read -r file; do
  [[ "$file" == *"/DesignSystem/FixedAspectImage.swift" ]] && continue
  [[ "$file" == *"/SharedUI/SourceFaviconView.swift" ]] && continue
  while IFS=: read -r line_num content; do
    [[ -z "$line_num" ]] && continue
    window="$(sed -n "${line_num},$((line_num + 8))p" "$file")"
    if ! grep -qE "\.frame\(|\.aspectRatio\(|\.scaledToFit\(|\.scaledToFill\(" <<< "$window"; then
      report_violation "UNBOUNDED_RESIZABLE_IMAGE" "$file" "$line_num" ".resizable() image must declare explicit .frame(...) or .aspectRatio(...)"
    fi
  done < <(grep -n "\.resizable()" "$file" || true)
done < <(find "${ALL_IOS_DIRS[@]}" -name "*.swift")

# Rule 4: No UIViewRepresentable without sizeThatFits(_:uiView:context:) (excluding system AVRoutePickerView)
while IFS= read -r file; do
  [[ "$file" == *"/SharedUI/AudioPlayerViews.swift" ]] && continue
  if grep -q "UIViewRepresentable" "$file"; then
    if ! grep -q "func sizeThatFits(" "$file"; then
      report_violation "REPRESENTABLE_MISSING_SIZETHATFITS" "$file" "1" "UIViewRepresentable must implement sizeThatFits(_:uiView:context:) for intrinsic sizing"
    fi
  fi
done < <(find "${ALL_IOS_DIRS[@]}" -name "*.swift")

# Rule 5: No legacy NavigationView or ObservableObject in modern SwiftUI targets
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_LEGACY_SWIFTUI_PATTERNS" "$file" "$line" "Use NavigationStack and @Observable instead of legacy NavigationView / ObservableObject: $content"
done < <(grep -rnE --include="*.swift" "\b(NavigationView|ObservableObject|@StateObject|@ObservedObject)\b" "${ALL_IOS_DIRS[@]}" || true)

# Rule 6: No oversized God View files (> 1200 lines) in ReaderPodApp
while IFS= read -r file; do
  lines="$(wc -l < "$file" | tr -d ' ')"
  if [[ "$lines" -gt 1200 ]]; then
    report_violation "NO_GOD_VIEW_FILE" "$file" "1" "SwiftUI View file has ${lines} lines (max 1200). Decompose into feature subviews."
  fi
done < <(find "$APP_DIR" -name "*View*.swift")

# Rule 7: No fake Gmail/sync progress simulation in InboxGmailAndNewslettersView
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_FAKE_TASK_SLEEP_IN_UI" "$file" "$line" "Do not simulate auth/sync progress with fake progress loops: $content"
done < <(grep -rnE --include="*.swift" "syncProgress\s*[+=]" "$APP_DIR/Features/Inbox/InboxGmailAndNewslettersView.swift" || true)

# Rule 8: No hardcoded dead-end "Email Me Instructions" copy
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_DEAD_END_EMAIL_INSTRUCTIONS" "$file" "$line" "Remove fake 'Email Me Instructions' dead-end button: $content"
done < <(grep -rn --include="*.swift" "Email Me Instructions" "${ALL_IOS_DIRS[@]}" || true)

# Rule 9: No hardcoded currency price literals in SwiftUI views or hardcoded trialDaysRemaining > 0
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  trimmed="$(echo "$content" | sed 's/^[[:space:]]*//')"
  [[ "$trimmed" == //* ]] && continue
  report_violation "NO_HARDCODED_PAYWALL_PRICE" "$file" "$line" "Subscription prices must come dynamically from RevenueCat/StoreKit: $content"
done < <(grep -rnE --include="*.swift" '"\$[0-9]+(\.[0-9]+)?|"¥[0-9]+|"€[0-9]+|"£[0-9]+' "${ALL_IOS_DIRS[@]}" || true)

while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_HARDCODED_TRIAL_DAYS" "$file" "$line" "trialDaysRemaining must default to 0 and come from real RevenueCat/backend entitlement state: $content"
done < <(grep -rnE --include="*.swift" 'trialDaysRemaining\s*:\s*Int\s*=\s*[1-9]' "${ALL_IOS_DIRS[@]}" || true)

# Rule 10: No inline .foregroundStyle(.red) error text in Auth / Paywall / ShareExtension flows (use native .alert)
for target_file in \
  "$APP_DIR/Features/Onboarding/OnboardingView.swift" \
  "$APP_DIR/Features/Onboarding/OnboardingPostCarouselFlow.swift" \
  "$APP_DIR/Features/Queue/QueueSheetsView.swift" \
  "$APP_DIR/Features/Profile/ProfileConnectionsView.swift" \
  "$APP_DIR/SharedUI/ProPaywallView.swift" \
  "$EXT_DIR/ShareViewController.swift"; do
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
done < <(grep -rnE '\b(newsletterBadge|GmailMarkGlyph|fallbackMonogram|emblemMark)\b' "${ALL_IOS_DIRS[@]}" || true)

# Rule 12: No swallowed empty catch {} blocks in iOS app or ShareExtension
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  report_violation "NO_SWALLOWED_EMPTY_CATCH" "$file" "$line" "Do not swallow errors in empty catch {} blocks; surface failures via .alert(...) or structured logging: $content"
done < <(grep -rnE 'catch\s*\{\s*\}' "${ALL_IOS_DIRS[@]}" || true)

# Rules 13-30: High-precision Python AST/line static guard suite across ReaderPodApp + ShareExtension
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  rule="${hit%%|*}"
  rest="${hit#*|}"
  file="${rest%%|*}"
  rest="${rest#*|}"
  line="${rest%%|*}"
  msg="${rest#*|}"
  report_violation "$rule" "$file" "$line" "$msg"
done < <(python3 - "$ROOT_DIR" "$APP_DIR" "$EXT_DIR" <<'PYEOF'
import glob, os, re, sys

root_dir, app_dir, ext_dir = sys.argv[1], sys.argv[2], sys.argv[3]
swift_files = sorted(
    glob.glob(f"{app_dir}/**/*.swift", recursive=True)
    + glob.glob(f"{ext_dir}/**/*.swift", recursive=True)
)

def emit(rule, path, line_no, msg):
    print(f"{rule}|{path}|{line_no}|{msg}")

# Rule 13 & 14: SwiftUI Button Hit-Target Integrity — never attach .frame(maxWidth:/width:) or .background() outside ANY Button
for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue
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
                emit("NO_OUTER_FRAME_ON_BUTTON", path, i + 1, f"Place .frame/.background/.contentShape INSIDE Button label closure: {stripped}")

# Rule 15: .onTapGesture without .contentShape(...) nearby
for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        if line.strip().startswith("//"):
            continue
        if re.search(r"\.onTapGesture\b", line):
            window = "".join(lines[max(0, i - 6):min(len(lines), i + 4)])
            if ".contentShape(" not in window:
                emit("NO_TAP_GESTURE_WITHOUT_CONTENT_SHAPE", path, i + 1, "Add .contentShape(...) before .onTapGesture so transparent regions are tappable")

# Rule 16: Sub-44pt icon-only Button check
for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        if line.strip().startswith("//"):
            continue
        if re.search(r"\bButton\s*(\(|\{)", line):
            window = "".join(lines[i:min(len(lines), i + 16)])
            if "Image(systemName:" in window and "Text(" not in window and "Label(" not in window:
                if "minWidth: 44" not in window and "minHeight: 44" not in window:
                    for m in re.finditer(r"\.frame\([^)]*(?:width|height):\s*(\d+)", window):
                        if int(m.group(1)) < 44:
                            emit("NO_SUB_44PT_ICON_BUTTON", path, i + 1, f"Icon-only Button has {m.group(1)}pt frame without minWidth/minHeight: 44pt tap target")
                            break

# Rule 17-25 & 28-30: Per-line static checks
deprecated_re = re.compile(r"\.(foregroundColor|cornerRadius|accentColor|tabItem|navigationBarHidden|autocapitalization|disableAutocorrection)\(|\.(navigationBarLeading|navigationBarTrailing)\b|\bPreviewProvider\b|@(EnvironmentObject|Published)\b")
legacy_onchange_re = re.compile(r"\.onChange\s*\(\s*of:[^)]+\)\s*\{\s*[A-Za-z_][A-Za-z0-9_]*\s+in\b")
legacy_storekit_re = re.compile(r"\b(SKProductsRequest|SKPaymentQueue|SKProduct|SKPaymentTransaction)\b")
secrets_ud_re = re.compile(r"(UserDefaults|@AppStorage).*(token|password|secret|credential|api.?key|jwt|bearer|refreshToken)", re.I)
hardcoded_key_re = re.compile(r'"(sk_live_|pk_live_|AIza[A-Za-z0-9]{20,}|AKIA[A-Z0-9]{16}|ghp_[A-Za-z0-9]{20,}|xoxb-|eyJ[A-Za-z0-9_-]{20,})')
fatal_re = re.compile(r"\b(fatalError|preconditionFailure)\(|\btry!")
insecure_crypto_re = re.compile(r"\b(Insecure\.(MD5|SHA1)|CC_MD5|CC_SHA1|kSecAttrAccessibleAlways)\b")
force_url_re = re.compile(r"URL\s*\(\s*string:[^)]+\)!")
allowed_http_hosts = ("localhost", "127.0.0.1", "::1", "www.w3.org", "schemas.", "purl.org", "www.apple.com/DTDs", "example.com")

for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    debug_depth = 0
    is_glass_file = path.endswith("DesignSystem/LiquidGlassModifiers.swift")
    for i, line in enumerate(lines):
        s = line.strip()
        if s.startswith("#if DEBUG"):
            debug_depth += 1
            continue
        if s.startswith("#endif") and debug_depth > 0:
            debug_depth -= 1
            continue
        if s.startswith("//"):
            continue
        # R17: Deprecated SwiftUI APIs
        if deprecated_re.search(line):
            emit("NO_DEPRECATED_SWIFTUI_API", path, i + 1, f"Deprecated SwiftUI API: {s}")
        # R18: Unscoped .animation(_:) without value:
        if s.startswith(".animation(") and "value:" not in (s + (lines[i + 1] if i + 1 < len(lines) else "")):
            emit("NO_UNSCOPED_ANIMATION", path, i + 1, f"Use .animation(..., value:) instead of unscoped .animation: {s}")
        # R19: Legacy 1-param .onChange
        if legacy_onchange_re.search(line):
            emit("NO_LEGACY_ONE_PARAM_ONCHANGE", path, i + 1, f"Use 0-param or 2-param .onChange: {s}")
        # R20: UIScreen.main
        if re.search(r"\bUIScreen\.main\b", line):
            emit("NO_UISCREEN_MAIN", path, i + 1, f"UIScreen.main is deprecated and breaks iPad/Duo layouts: {s}")
        # R21: Raw .glassEffect outside LiquidGlassModifiers.swift
        if not is_glass_file and ".glassEffect(" in line:
            emit("NO_RAW_GLASS_EFFECT", path, i + 1, "Use DesignSystem/LiquidGlassModifiers.swift wrappers instead of raw .glassEffect(")
        # R22: AnyView
        if re.search(r"\bAnyView\(", line):
            emit("NO_ANYVIEW", path, i + 1, f"Avoid AnyView type erasure: {s}")
        # R23: Legacy StoreKit 1 & unverified payload
        if legacy_storekit_re.search(line):
            emit("NO_LEGACY_STOREKIT1_API", path, i + 1, f"Use StoreKit 2 / RevenueCat instead of StoreKit 1: {s}")
        if ".unsafePayloadValue" in line:
            emit("NO_UNVERIFIED_STOREKIT_TX", path, i + 1, "Never use .unsafePayloadValue; verify StoreKit 2 JWS")
        # R24: Cleartext http:// URLs
        for m in re.finditer(r"http://([^\s\"'\\)]+)", line):
            host = m.group(1).lower()
            if not any(host.startswith(h) for h in allowed_http_hosts) and 'hasPrefix("http://")' not in line:
                emit("NO_CLEARTEXT_HTTP_URL", path, i + 1, f"Cleartext HTTP URL forbidden in production: http://{host}")
        # R25: Secrets in UserDefaults & hardcoded API keys & fatalError & insecure crypto
        if secrets_ud_re.search(line):
            emit("NO_SECRETS_IN_USERDEFAULTS", path, i + 1, f"Never store tokens/secrets in UserDefaults: {s}")
        if hardcoded_key_re.search(line):
            emit("NO_HARDCODED_API_KEYS", path, i + 1, "Hardcoded live API secret detected")
        if fatal_re.search(line):
            emit("NO_FATAL_ERROR_IN_PROD", path, i + 1, f"Avoid fatalError/preconditionFailure/try! in production: {s}")
        if insecure_crypto_re.search(line):
            emit("NO_INSECURE_CRYPTO", path, i + 1, f"Insecure crypto/keychain API: {s}")
        # R26: Unguarded print/NSLog outside #if DEBUG
        if debug_depth == 0 and re.search(r"(?<![A-Za-z0-9_])(print|NSLog)\s*\(", line):
            emit("NO_UNGUARDED_PRINT_OR_NSLOG", path, i + 1, f"Use os.Logger instead of print/NSLog in production: {s}")
        # R27: Concurrency hygiene — no DispatchQueue.main/global, no URL(string:)!, no Task.sleep(nanoseconds:), no ForEach(.indices)
        if re.search(r"\bDispatchQueue\.(main|global)\b", line):
            emit("NO_GCD_IN_SWIFTUI", path, i + 1, f"Use structured Swift Concurrency (Task/.task) instead of DispatchQueue: {s}")
        if force_url_re.search(line):
            emit("NO_FORCE_UNWRAP_URL", path, i + 1, f"Avoid force-unwrapped URL(string:)!: {s}")
        if re.search(r"Task\.sleep\s*\(\s*nanoseconds:", line):
            emit("NO_TASK_SLEEP_NANOSECONDS", path, i + 1, f"Use Task.sleep(for:) instead of nanoseconds: {s}")
        if re.search(r"ForEach\([^)]*\.indices\s*,\s*id:\s*\\\.self", line):
            emit("NO_FOREACH_INDICES", path, i + 1, f"Avoid ForEach(.indices, id: \\.self): {s}")

# R28: RevenueCat Billing Security Gates (Reinstall Sync + Fail-Closed Trial Eligibility + Restore + Live Stream)
paywall_path = os.path.join(app_dir, "SharedUI", "ProPaywallView.swift")
if os.path.exists(paywall_path):
    ptxt = open(paywall_path, encoding="utf-8").read()
    if "introductoryDiscount" in ptxt and "checkTrialOrIntroDiscountEligibility" not in ptxt:
        emit("REQUIRE_FAIL_CLOSED_TRIAL_ELIGIBILITY", paywall_path, 1, "ProPaywallView must verify trial eligibility via checkTrialOrIntroDiscountEligibility (fail-closed)")
    if "restoreProPurchases" not in ptxt or "/privacy" not in ptxt or "/terms" not in ptxt:
        emit("REQUIRE_PAYWALL_RESTORE_AND_LEGAL_LINKS", paywall_path, 1, "ProPaywallView must retain Restore Purchases, Privacy, and Terms links (Guideline 3.1.1/3.1.2)")

services_path = os.path.join(app_dir, "Services", "LiveServicesManager.swift")
if os.path.exists(services_path):
    stxt = open(services_path, encoding="utf-8").read()
    if "Transaction.currentEntitlements" not in stxt or "syncPurchases" not in stxt:
        emit("REQUIRE_REVENUECAT_REINSTALL_SYNC", services_path, 1, "LiveServicesManager must check StoreKit 2 Transaction.currentEntitlements and call syncPurchases() to prevent reinstall paywall bug")
    if "customerInfoStream" not in stxt:
        emit("REQUIRE_LIVE_ENTITLEMENT_STREAM", services_path, 1, "LiveServicesManager must observe Purchases.shared.customerInfoStream for Ask-to-Buy/renewal/refund updates")

# R29: App Store Privacy Manifest (PrivacyInfo.xcprivacy) & Export Compliance (ITSAppUsesNonExemptEncryption)
for target_name, target_dir in [("ReaderPodApp", app_dir), ("ShareExtension", ext_dir)]:
    manifest = os.path.join(target_dir, "PrivacyInfo.xcprivacy")
    if not os.path.exists(manifest):
        emit("REQUIRE_PRIVACY_MANIFEST", target_dir, 1, f"Missing {target_name}/PrivacyInfo.xcprivacy (App Store ITMS-91053 blocker)")
    else:
        mtxt = open(manifest, encoding="utf-8").read()
        if "NSPrivacyAccessedAPICategoryUserDefaults" not in mtxt:
            emit("REQUIRE_PRIVACY_MANIFEST", manifest, 1, "PrivacyInfo.xcprivacy must declare NSPrivacyAccessedAPICategoryUserDefaults (CA92.1)")

app_plist = os.path.join(app_dir, "Info.plist")
if os.path.exists(app_plist):
    ptxt = open(app_plist, encoding="utf-8").read()
    if "ITSAppUsesNonExemptEncryption" not in ptxt:
        emit("REQUIRE_EXPORT_COMPLIANCE_KEY", app_plist, 1, "Info.plist must declare ITSAppUsesNonExemptEncryption")
    if "NSAllowsArbitraryLoads" in ptxt:
        emit("NO_ATS_ARBITRARY_LOADS", app_plist, 1, "NSAllowsArbitraryLoads is forbidden in Info.plist")

# R30: Account Deletion Presence (App Store Guideline 5.1.1(v))
profile_path = os.path.join(app_dir, "Features", "Profile", "ProfileSheetView.swift")
if os.path.exists(profile_path):
    if "deleteCurrentAccount" not in open(profile_path, encoding="utf-8").read():
        emit("REQUIRE_ACCOUNT_DELETION", profile_path, 1, "ProfileSheetView must retain in-app Account Deletion (Guideline 5.1.1(v))")

# R31: Dark Mode Contrast Guard — forbid .buttonStyle(.borderedProminent) under .tint(.primary) (causes white-on-white invisible text in Dark Mode)
for path in swift_files:
    for i, line in enumerate(open(path, encoding="utf-8").readlines()):
        if not line.strip().startswith("//") and ".buttonStyle(.borderedProminent)" in line:
            emit("NO_DARK_MODE_WHITE_ON_WHITE_BUTTON", path, i + 1, "Avoid .buttonStyle(.borderedProminent) under .tint(.primary) — causes white text on white pill in Dark Mode; use explicit Color(uiColor: .systemBackground) on Color.primary capsule")

# R32: Prominent White Glass Contrast Guard — forbid light/pastel foregrounds on ANY readerPodGlassCapsule(prominent: ...)
low_contrast_fg_re = re.compile(r"\.foregroundStyle\(\s*(\.blue|\.cyan|\.mint|\.yellow|\.white|\.secondary|Color\.white)\b")
for path in swift_files:
    if path.endswith("LiquidGlassModifiers.swift"):
        continue
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        if not line.strip().startswith("//") and "readerPodGlassCapsule(prominent:" in line and "prominent: false" not in line:
            window = "".join(lines[max(0, i - 8):i + 1])
            m = low_contrast_fg_re.search(window)
            if m:
                emit("NO_LOW_CONTRAST_ON_PROMINENT_GLASS", path, i + 1, f"Low-contrast foreground {m.group(1)} on white prominent glass capsule (blinding/unreadable in Dark Mode); use dark ink Color(red: 0.08, green: 0.08, blue: 0.09)")

# R33: Native Swipe-Back Gesture Integrity — forbid .navigationBarBackButtonHidden(true) which disables iOS interactivePopGestureRecognizer
for path in swift_files:
    for i, line in enumerate(open(path, encoding="utf-8").readlines()):
        if not line.strip().startswith("//") and ".navigationBarBackButtonHidden(true)" in line:
            emit("NO_BROKEN_SWIPE_BACK_GESTURE", path, i + 1, "Do not use .navigationBarBackButtonHidden(true) — it disables the native iOS left-edge swipe-back gesture")

# R34: API Route Contract Guard — forbid hardcoded workers.dev preview hosts outside LiveServicesManager.swift
for path in swift_files:
    if path.endswith("LiveServicesManager.swift") or path.endswith("TranscriptReaderView.swift"):
        continue
    for i, line in enumerate(open(path, encoding="utf-8").readlines()):
        if not line.strip().startswith("//") and "orvilo-preview.workers.dev" in line:
            emit("NO_HARDCODED_PREVIEW_WORKERS_URL", path, i + 1, "Use LiveServicesManager.apiBaseURL instead of hardcoded workers.dev preview URL")

# R35: List Selection White-Flash Guard — forbid hidden NavigationLink { ... } label: { EmptyView() }.opacity(0) inside List
for path in swift_files:
    txt = open(path, encoding="utf-8").read()
    if "NavigationLink" in txt and ".opacity(0)" in txt:
        lines = txt.splitlines()
        for i, line in enumerate(lines):
            if ".opacity(0)" in line:
                window = "\n".join(lines[max(0, i - 8):i + 1])
                if "NavigationLink" in window and "EmptyView()" in window:
                    emit("NO_HIDDEN_NAVLINK_IN_LIST", path, i + 1, "Do not use hidden NavigationLink + EmptyView().opacity(0) in List rows (causes solid white cell highlight in Dark Mode on iOS 26/27); use Button(.plain) + .navigationDestination(item:)")
PYEOF
)

file_count="$(find "${ALL_IOS_DIRS[@]}" -name "*.swift" | wc -l | tr -d ' ')"
echo "ReaderPod 2026 iOS Architecture, UX, Billing & Security Guard checked ${file_count} Swift files (35 rules)."
if [[ "$violations" -gt 0 ]]; then
  echo "FAILED: $violations violation(s) found."
  exit 1
fi

echo "PASS: 0 layout-stability / hit-target / billing / security / App Store compliance violations."
