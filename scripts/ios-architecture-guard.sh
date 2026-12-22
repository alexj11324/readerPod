#!/usr/bin/env bash
set -euo pipefail

# ReaderPod 2026 iOS Architecture, UX Craft, Billing, Security & App Store Guard (73 Rules)
# Runs locally and in GitHub Actions CI (.github/workflows/ios-ci.yml) on ubuntu-latest & macOS.

ROOT_DIR="${READERPOD_GUARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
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

# Rule 1: No bare AsyncImage anywhere in iOS targets (must use CachedRemoteImage / FixedAspectImage backed by RemoteImageCache)
while IFS=: read -r file line content; do
  [[ -z "$file" ]] && continue
  trimmed="$(echo "$content" | sed 's/^[[:space:]]*//')"
  [[ "$trimmed" == //* ]] && continue
  report_violation "NO_BARE_ASYNC_IMAGE" "$file" "$line" "Use CachedRemoteImage or FixedAspectImage (RemoteImageCache) instead of bare AsyncImage: $content"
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
  "$APP_DIR/SharedUI/PromotionalOfferPopupView.swift" \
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
import glob, json, os, plistlib, re, sys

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
legacy_storekit_re = re.compile(r"\b(SKProductsRequest|SKPaymentQueue|SKProduct|SKPaymentTransaction|SKStoreReviewController)\b")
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

# R28: RevenueCat Billing Security Gates (Account-bound reinstall recovery + Fail-Closed Trial Eligibility + Restore + Live Stream)
legal_urls_path = os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Sources", "ReaderPodCore", "SubscriptionTier.swift")
legal_urls_valid = False
if os.path.exists(legal_urls_path):
    ltxt = open(legal_urls_path, encoding="utf-8").read()
    legal_urls_valid = "https://getreaderpod.app/privacy" in ltxt and "https://getreaderpod.app/terms" in ltxt

paywall_path = os.path.join(app_dir, "SharedUI", "ProPaywallView.swift")
if os.path.exists(paywall_path):
    ptxt = open(paywall_path, encoding="utf-8").read()
    has_paywall_privacy = "/privacy" in ptxt or (legal_urls_valid and "ReaderPodLegalURLs.privacy" in ptxt)
    has_paywall_terms = "/terms" in ptxt or (legal_urls_valid and "ReaderPodLegalURLs.terms" in ptxt)
    if "introductoryDiscount" in ptxt and "checkTrialOrIntroDiscountEligibility" not in ptxt:
        emit("REQUIRE_FAIL_CLOSED_TRIAL_ELIGIBILITY", paywall_path, 1, "ProPaywallView must verify trial eligibility via checkTrialOrIntroDiscountEligibility (fail-closed)")
    if ("restoreProPurchases" not in ptxt and "restoreSubscriptionTier" not in ptxt) or not has_paywall_privacy or not has_paywall_terms:
        emit("REQUIRE_PAYWALL_RESTORE_AND_LEGAL_LINKS", paywall_path, 1, "ProPaywallView must retain Restore Purchases, Privacy, and Terms links (Guideline 3.1.1/3.1.2)")

promo_popup_path = os.path.join(app_dir, "SharedUI", "PromotionalOfferPopupView.swift")
if os.path.exists(promo_popup_path):
    pmtxt = open(promo_popup_path, encoding="utf-8").read()
    has_promo_privacy = "/privacy" in pmtxt or (legal_urls_valid and "ReaderPodLegalURLs.privacy" in pmtxt)
    has_promo_terms = "/terms" in pmtxt or (legal_urls_valid and "ReaderPodLegalURLs.terms" in pmtxt)
    if "LiveServicesManager.restoreSubscriptionTier()" not in pmtxt or not has_promo_privacy or not has_promo_terms or "offerCodeRedemption" not in pmtxt:
        emit("REQUIRE_PROMO_POPUP_COMPLIANCE_LINKS", promo_popup_path, 1, "PromotionalOfferPopupView must retain Restore Purchases, Offer Code Redemption, Privacy, and Terms links (Guideline 3.1.1/3.1.2)")

services_path = os.path.join(app_dir, "Services", "LiveServicesManager.swift")
if os.path.exists(services_path):
    stxt = open(services_path, encoding="utf-8").read()
    if "Purchases.shared.customerInfo(" not in stxt or "Purchases.shared.restorePurchases()" not in stxt:
        emit("REQUIRE_REVENUECAT_REINSTALL_SYNC", services_path, 1, "Read RevenueCat CustomerInfo for the identified user and preserve explicit purchase restoration after reinstall")
    if "customerInfoStream" not in stxt:
        emit("REQUIRE_LIVE_ENTITLEMENT_STREAM", services_path, 1, "LiveServicesManager must observe Purchases.shared.customerInfoStream for Ask-to-Buy/renewal/refund updates")

# R29: App Store Privacy Manifest (PrivacyInfo.xcprivacy) & Export Compliance (ITSAppUsesNonExemptEncryption)
privacy_manifests_parsed = {}
for target_name, target_dir in [("ReaderPodApp", app_dir), ("ShareExtension", ext_dir)]:
    manifest = os.path.join(target_dir, "PrivacyInfo.xcprivacy")
    if not os.path.exists(manifest):
        emit("REQUIRE_PRIVACY_MANIFEST", target_dir, 1, f"Missing {target_name}/PrivacyInfo.xcprivacy (App Store ITMS-91053 blocker)")
        continue
    try:
        with open(manifest, "rb") as mf:
            manifest_doc = plistlib.load(mf)
        if not isinstance(manifest_doc, dict):
            raise ValueError("root element must be a <dict>")
    except Exception as exc:
        emit("INVALID_PRIVACY_MANIFEST_XML", manifest, 1, f"Malformed {target_name}/PrivacyInfo.xcprivacy XML plist: {exc}")
        continue
    privacy_manifests_parsed[target_name] = (manifest, manifest_doc)
    if not isinstance(manifest_doc.get("NSPrivacyTracking"), bool):
        emit("INVALID_PRIVACY_MANIFEST_XML", manifest, 1, f"{target_name}/PrivacyInfo.xcprivacy must declare boolean NSPrivacyTracking")
    accessed_types = manifest_doc.get("NSPrivacyAccessedAPITypes")
    if not isinstance(accessed_types, list):
        emit("INVALID_PRIVACY_MANIFEST_XML", manifest, 1, f"{target_name}/PrivacyInfo.xcprivacy must declare array NSPrivacyAccessedAPITypes")
    else:
        declared_categories = {}
        for entry in accessed_types:
            if not isinstance(entry, dict):
                emit("INVALID_PRIVACY_MANIFEST_XML", manifest, 1, f"{target_name}/PrivacyInfo.xcprivacy contains non-dict entry in NSPrivacyAccessedAPITypes")
                continue
            api_type = entry.get("NSPrivacyAccessedAPIType")
            reasons = entry.get("NSPrivacyAccessedAPITypeReasons")
            if not isinstance(api_type, str) or not api_type.strip():
                emit("INVALID_PRIVACY_MANIFEST_XML", manifest, 1, f"{target_name}/PrivacyInfo.xcprivacy entry missing NSPrivacyAccessedAPIType string")
                continue
            if not isinstance(reasons, list) or not reasons or not all(isinstance(r, str) and r.strip() for r in reasons):
                emit("REQUIRE_PRIVACY_MANIFEST", manifest, 1, f"{target_name}/PrivacyInfo.xcprivacy category {api_type} must declare at least one non-empty reason code")
                continue
            declared_categories[api_type] = reasons
        if "NSPrivacyAccessedAPICategoryUserDefaults" not in declared_categories:
            emit("REQUIRE_PRIVACY_MANIFEST", manifest, 1, "PrivacyInfo.xcprivacy must declare NSPrivacyAccessedAPICategoryUserDefaults (CA92.1)")

for target_name, target_dir in [("ReaderPodApp", app_dir), ("ShareExtension", ext_dir)]:
    plist_path = os.path.join(target_dir, "Info.plist")
    if not os.path.exists(plist_path):
        continue
    try:
        with open(plist_path, "rb") as pf:
            plist_doc = plistlib.load(pf)
        if not isinstance(plist_doc, dict):
            raise ValueError("root element must be a <dict>")
    except Exception as exc:
        emit("INVALID_INFO_PLIST_XML", plist_path, 1, f"Malformed {target_name}/Info.plist XML plist: {exc}")
        continue
    if target_name == "ReaderPodApp" and not isinstance(plist_doc.get("ITSAppUsesNonExemptEncryption"), bool):
        emit("REQUIRE_EXPORT_COMPLIANCE_KEY", plist_path, 1, "Info.plist must declare boolean ITSAppUsesNonExemptEncryption")
    ats = plist_doc.get("NSAppTransportSecurity")
    ats_bad = bool(plist_doc.get("NSAllowsArbitraryLoads"))
    if isinstance(ats, dict) and (ats.get("NSAllowsArbitraryLoads") is True or ats.get("NSAllowsArbitraryLoadsInWebContent") is True or "NSAllowsArbitraryLoads" in ats):
        ats_bad = True
    if ats_bad:
        emit("NO_ATS_ARBITRARY_LOADS", plist_path, 1, f"NSAllowsArbitraryLoads is forbidden in {target_name}/Info.plist")

project_yml_path = os.path.join(root_dir, "ios", "project.yml")
if os.path.exists(project_yml_path):
    for i, line in enumerate(open(project_yml_path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("#"):
            continue
        if re.search(r"NSAllowsArbitraryLoads\s*:\s*true\b", line, re.I):
            emit("NO_ATS_ARBITRARY_LOADS", project_yml_path, i, "NSAllowsArbitraryLoads: true is forbidden in ios/project.yml")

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

# R36: Swift 6 UIPasteboard Background-Queue Isolation Guard — UIPasteboard.detectPatterns/detectValues invokes its
# completion handler on a UIKit background dispatch queue. Calling it inside a SwiftUI View or @MainActor context
# causes Swift 6 to infer @MainActor isolation on the completion closure and trap with _dispatch_assert_queue_fail (SIGTRAP).
pasteboard_detect_re = re.compile(r"UIPasteboard[^/\n]*\.detect(?:Patterns|Values)\s*\(")
enclosing_type_re = re.compile(r"^\s*(?:(?:public|internal|fileprivate|private)\s+)?(?:final\s+)?(struct|class|enum|actor)\s+(\w+)(.*)$")
enclosing_func_re = re.compile(r"^\s*(?:(?:@MainActor|nonisolated|public|internal|fileprivate|private|static|class|override|mutating)\s+)*func\s+\w+")
for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("//") or stripped.startswith("*"):
            continue
        if not pasteboard_detect_re.search(line):
            continue
        # Walk backwards to find the nearest enclosing function and enclosing type declaration
        enclosing_func_line = ""
        enclosing_func_has_mainactor = False
        enclosing_type_is_mainactor_or_view = False
        for j in range(i - 1, -1, -1):
            candidate = lines[j]
            cstrip = candidate.strip()
            if not enclosing_func_line and enclosing_func_re.match(candidate):
                enclosing_func_line = candidate
                func_prefix = candidate.split("func ", 1)[0]
                prev_attr = lines[j - 1].strip() if j > 0 else ""
                if "@MainActor" in func_prefix or (not prev_attr.startswith("//") and "@MainActor" in prev_attr):
                    enclosing_func_has_mainactor = True
            tm = enclosing_type_re.match(candidate)
            if tm:
                prev_attr = lines[j - 1].strip() if j > 0 else ""
                rest = tm.group(3)
                if "@MainActor" in candidate or (not prev_attr.startswith("//") and "@MainActor" in prev_attr) or re.search(r":\s*[^{]*\bView\b", rest):
                    enclosing_type_is_mainactor_or_view = True
                break
        is_explicit_nonisolated_func = "nonisolated" in enclosing_func_line
        if enclosing_type_is_mainactor_or_view or enclosing_func_has_mainactor or not is_explicit_nonisolated_func:
            emit(
                "NO_MAINACTOR_PASTEBOARD_COMPLETION_HANDLER",
                path,
                i + 1,
                "UIPasteboard.detectPatterns/detectValues invokes its completionHandler on a UIKit background queue — calling it from a SwiftUI View or @MainActor context traps with Swift 6 _dispatch_assert_queue_fail (SIGTRAP). Wrap it in an explicit 'nonisolated static func' outside any @MainActor/View type."
            )

# R36b: Swift 6 PostHog reloadFeatureFlags Background-Queue Isolation Guard
# PostHogSDK.shared.reloadFeatureFlags(_ callback:) invokes its completion callback on a background serial queue.
# Calling it with a trailing/closure callback inside a @MainActor type or SwiftUI View causes Swift 6 to infer
# @MainActor isolation on the callback and trap with _dispatch_assert_queue_fail (SIGTRAP).
posthog_reload_cb_re = re.compile(r"PostHogSDK\.shared\.reloadFeatureFlags\s*(?:\([^)]+\)|\{)")
for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("//") or stripped.startswith("*"):
            continue
        if not posthog_reload_cb_re.search(line):
            continue
        enclosing_func_line = ""
        enclosing_func_has_mainactor = False
        enclosing_type_is_mainactor_or_view = False
        for j in range(i - 1, -1, -1):
            candidate = lines[j]
            if not enclosing_func_line and enclosing_func_re.match(candidate):
                enclosing_func_line = candidate
                func_prefix = candidate.split("func ", 1)[0]
                prev_attr = lines[j - 1].strip() if j > 0 else ""
                if "@MainActor" in func_prefix or (not prev_attr.startswith("//") and "@MainActor" in prev_attr):
                    enclosing_func_has_mainactor = True
            tm = enclosing_type_re.match(candidate)
            if tm:
                prev_attr = lines[j - 1].strip() if j > 0 else ""
                rest = tm.group(3)
                if "@MainActor" in candidate or (not prev_attr.startswith("//") and "@MainActor" in prev_attr) or re.search(r":\s*[^{]*\bView\b", rest):
                    enclosing_type_is_mainactor_or_view = True
                break
        is_explicit_nonisolated_func = "nonisolated" in enclosing_func_line
        if enclosing_type_is_mainactor_or_view or enclosing_func_has_mainactor or not is_explicit_nonisolated_func:
            emit(
                "NO_MAINACTOR_POSTHOG_RELOAD_CALLBACK",
                path,
                i + 1,
                "PostHogSDK.shared.reloadFeatureFlags(_:) invokes its callback on a background DispatchQueue — calling it from a @MainActor type or SwiftUI View traps with Swift 6 _dispatch_assert_queue_fail (SIGTRAP). Route through a nonisolated helper outside any @MainActor/View type."
            )

# R37: Ratchet — Raw Color(red:/#) / UIColor(red:) literals outside DesignTokens.swift (baseline cap: 209)
R37_COLOR_BASELINE = 209
raw_color_re = re.compile(r'Color\s*\(\s*(?:red:|#)|UIColor\s*\(\s*red:')
raw_color_hits = []
for path in swift_files:
    if path.endswith("DesignSystem/DesignTokens.swift"):
        continue
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if raw_color_re.search(line):
            raw_color_hits.append((path, i, line.strip()))
if len(raw_color_hits) > R37_COLOR_BASELINE:
    last_path, last_line, _ = raw_color_hits[-1]
    emit(
        "RATCHET_RAW_COLOR_LITERALS",
        last_path,
        last_line,
        f"Raw Color(red:/#)/UIColor(red:) count ({len(raw_color_hits)}) exceeds ratchet baseline ({R37_COLOR_BASELINE}). Use DesignTokens.Colors or semantic system colors instead."
    )

# R38: Ratchet — Hardcoded .font(.system(size:)) calls breaking Dynamic Type (baseline cap: 197)
R38_FONT_SIZE_BASELINE = 197
hardcoded_font_re = re.compile(r'\.font\(\s*\.system\(\s*size:')
hardcoded_font_hits = []
for path in swift_files:
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if hardcoded_font_re.search(line):
            hardcoded_font_hits.append((path, i, line.strip()))
if len(hardcoded_font_hits) > R38_FONT_SIZE_BASELINE:
    last_path, last_line, _ = hardcoded_font_hits[-1]
    emit(
        "RATCHET_HARDCODED_FONT_SIZE",
        last_path,
        last_line,
        f"Hardcoded .font(.system(size:)) count ({len(hardcoded_font_hits)}) exceeds ratchet baseline ({R38_FONT_SIZE_BASELINE}). Use DesignTokens.Typography or Dynamic Type text styles instead."
    )

# R39: Apple iOS 26 HIG — No Content-Layer Liquid Glass cards (.readerPodGlassRoundedRect)
# Banned in ProPaywallView, InboxListView, ReaderContentBlockView, and inside any List / LazyVStack content row.
content_glass_banned_files = ("ProPaywallView.swift", "PromotionalOfferPopupView.swift", "InboxListView.swift", "ReaderContentBlockView.swift")
list_container_re = re.compile(r'\b(List|LazyVStack)\s*(\(|\{)')
for path in swift_files:
    if path.endswith("DesignSystem/LiquidGlassModifiers.swift"):
        continue
    lines = open(path, encoding="utf-8").readlines()
    is_banned_file = any(path.endswith(name) for name in content_glass_banned_files)
    container_depths = []
    brace_depth = 0
    for i, line in enumerate(lines):
        s = line.strip()
        if s.startswith("//"):
            continue
        if list_container_re.search(line):
            container_depths.append(brace_depth)
        brace_depth += line.count("{") - line.count("}")
        while container_depths and brace_depth <= container_depths[-1]:
            container_depths.pop()
        if ".readerPodGlassRoundedRect(" in line:
            if is_banned_file:
                emit(
                    "NO_CONTENT_LAYER_GLASS_CARD",
                    path,
                    i + 1,
                    "Do not use .readerPodGlassRoundedRect on scrolling content cards/rows — use native grouped surfaces (DesignTokens.Colors.groupedSurface + 0.5pt hairline border)."
                )
            elif container_depths:
                emit(
                    "NO_CONTENT_LAYER_GLASS_CARD",
                    path,
                    i + 1,
                    "Do not use .readerPodGlassRoundedRect inside List/LazyVStack content rows (Apple iOS 26 HIG: Liquid Glass is strictly for floating chrome)."
                )

# R39b: Discover feed must not nest lazy layout containers. The outer feed is lazy;
# section rows are bounded to a small visible card budget and must remain plain VStack/HStack content.
for path in swift_files:
    if os.path.basename(path) != "DiscoverView.swift":
        continue
    lazy_stack_lines = []
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if re.search(r'\bLazyVStack\s*\(', line):
            lazy_stack_lines.append(i)
    if len(lazy_stack_lines) > 1:
        emit(
            "NO_NESTED_LAZY_LAYOUT_IN_DISCOVER",
            path,
            lazy_stack_lines[1],
            "Do not nest LazyVStack inside Discover sections; nested lazy placement caused an intermittent 100%-CPU scroll hang. Keep bounded section rows in plain VStack/HStack."
        )

# R40: Swift 6 Concurrency — Zero nonisolated(unsafe) in ReaderPodApp
nonisolated_unsafe_re = re.compile(r'\bnonisolated\s*\(\s*unsafe\s*\)')
for path in sorted(glob.glob(f"{app_dir}/**/*.swift", recursive=True)):
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if nonisolated_unsafe_re.search(line):
            emit(
                "NO_NONISOLATED_UNSAFE_IN_APP",
                path,
                i,
                "Avoid nonisolated(unsafe) in ReaderPodApp — use an actor or OSAllocatedUnfairLock/NSLock wrapper instead."
            )

# R41: Repository Hygiene — Zero hardcoded /Users/ or /home/ local paths in ios/UITests & ios/Tests
test_swift_files = sorted(
    glob.glob(f"{root_dir}/ios/UITests/**/*.swift", recursive=True)
    + glob.glob(f"{root_dir}/ios/Tests/**/*.swift", recursive=True)
)
for path in test_swift_files:
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if "/Users/" in line or "/home/" in line:
            emit(
                "NO_HARDCODED_LOCAL_PATHS_IN_TESTS",
                path,
                i,
                "Never hardcode local /Users/ or /home/ paths in iOS tests; use NSTemporaryDirectory() or XCTAttachment."
            )

# R42: Zero Direct URLSession.shared usage in ReaderPodApp & ShareExtension (tightened from 25 -> 0; all HTTP traffic must use ReaderPodAPIClient / ResilientHTTPClient)
R42_URLSESSION_BASELINE = 0
urlsession_shared_re = re.compile(r'\bURLSession\.shared\b')
urlsession_hits = []
for path in swift_files:
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if urlsession_shared_re.search(line):
            urlsession_hits.append((path, i, line.strip()))
if len(urlsession_hits) > R42_URLSESSION_BASELINE:
    for hit_path, hit_line, _ in urlsession_hits:
        emit(
            "RATCHET_BARE_URLSESSION_SHARED",
            hit_path,
            hit_line,
            f"Direct URLSession.shared usage is forbidden (count {len(urlsession_hits)} > baseline {R42_URLSESSION_BASELINE}). Route requests through ReaderPodAPIClient / ResilientHTTPClient."
        )

# R43: Release Config Isolation — Release.xcconfig must never contain pk_test_ or preview.workers.dev
release_xcconfig = os.path.join(root_dir, "ios", "Config", "Release.xcconfig")
if os.path.exists(release_xcconfig):
    for i, line in enumerate(open(release_xcconfig, encoding="utf-8").readlines(), 1):
        s = line.strip()
        if s.startswith("//"):
            continue
        if "pk_test_" in line or "preview.workers.dev" in line:
            emit(
                "NO_DEV_SECRETS_IN_RELEASE_XCCONFIG",
                release_xcconfig,
                i,
                f"Release.xcconfig must never contain dev Clerk keys (pk_test_) or preview worker URLs: {s}"
            )

# R44: iOS 26 Tab Bar Visibility Guard — MainTabView must never force .visible for .tabBar (overrides pushed Reader),
# and ArticleReaderView must explicitly hide .tabBar.
main_tab_view = os.path.join(root_dir, "ios", "Apps", "ReaderPodApp", "iPhone", "MainTabView.swift")
# Rule 44: No .visible tabBar override anywhere in iOS views (leaks Tab Bar into pushed ArticleReaderView on iOS 26)
visible_tabbar_re = re.compile(r'\.toolbar(?:Visibility)?\([^)]*\.visible[^)]*for:\s*\.tabBar\s*\)')
for path in swift_files:
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if visible_tabbar_re.search(line):
            emit(
                "NO_TABBAR_VISIBLE_OVERRIDE",
                path,
                i,
                "Never pass .visible to .toolbarVisibility(..., for: .tabBar); use .automatic instead so pushed ArticleReaderView's .hidden is never overridden on iOS 26."
            )

article_reader_view = os.path.join(root_dir, "ios", "Apps", "ReaderPodApp", "Features", "Reader", "ArticleReaderView.swift")
if os.path.exists(article_reader_view):
    reader_src = open(article_reader_view, encoding="utf-8").read()
    tab_hidden_re = re.compile(r'\.toolbar(?:Visibility)?\(\s*\.hidden\s*,\s*for:\s*\.tabBar\s*\)')
    if not tab_hidden_re.search(reader_src):
        emit(
            "NO_TABBAR_VISIBLE_OVERRIDE",
            article_reader_view,
            1,
            "ArticleReaderView must declare .toolbarVisibility(.hidden, for: .tabBar) (or .toolbar(.hidden, for: .tabBar)) so the Tab Bar never leaks into the Reader."
        )
    # Rule 45: Reader scroll-anchor guard on translation toggle (prevent top-of-article & mid-article scroll jumps)
    if "preserveReadingAnchor" not in reader_src or "disablesAnimations = true" not in reader_src:
        emit(
            "READER_SCROLL_ANCHOR_REQUIRED",
            article_reader_view,
            1,
            "ArticleReaderView must preserve reading position via non-animated scroll anchoring on languageMode/targetLanguage toggle."
        )

reader_models = os.path.join(root_dir, "ios", "Apps", "ReaderPodApp", "Features", "Reader", "ReaderModels.swift")
if os.path.exists(reader_models):
    models_src = open(reader_models, encoding="utf-8").read()
    if re.search(r'windowStart\s*=\s*max\(0,\s*anchorIdx\s*-\s*\d+\)', models_src):
        emit(
            "READER_NO_ABOVE_VIEWPORT_TRANSLATION_CLS",
            reader_models,
            1,
            "Viewport translation must start at anchorIdx (never anchorIdx - N) so async translations above the viewport do not cause CLS scroll jumps."
        )

# Rule 46: Leading toolbar titles must declare .fixedSize() or .minimumScaleFactor(...) so iOS 26 toolbar layout never truncates titles like "Queue" -> "Q..."
# Rule 47: Ban hand-written root tab titles inside ToolbarItem(placement: .topBarLeading); MUST use official .navigationTitle(...) + .navigationBarTitleDisplayMode(.large).
top_leading_re = re.compile(r'ToolbarItem\(\s*placement:\s*\.topBarLeading\s*\)\s*\{')
fake_root_title_re = re.compile(r'Text\(\s*"(Queue|Inbox|Feeds|Discover|Search)"\s*\)')
for path in swift_files:
    src = open(path, encoding="utf-8").read()
    for match in top_leading_re.finditer(src):
        after = src[match.end():match.end() + 400]
        next_item = after.find("ToolbarItem")
        snippet = after[:next_item] if next_item != -1 else after
        line_no = src[:match.start()].count("\n") + 1
        if fake_root_title_re.search(snippet):
            emit(
                "BAN_FAKE_TOOLBAR_TITLE",
                path,
                line_no,
                "Never hand-write root screen titles ('Queue'/'Inbox'/'Discover'/'Search') inside ToolbarItem(.topBarLeading). Use official .navigationTitle(...) + .navigationBarTitleDisplayMode(.large)."
            )
        elif "Text(" in snippet and ".fixedSize(" not in snippet and ".minimumScaleFactor(" not in snippet:
            emit(
                "NO_UNFIXED_TOOLBAR_TITLE",
                path,
                line_no,
                "Text inside ToolbarItem(placement: .topBarLeading) must include .fixedSize() or .minimumScaleFactor(...) so iOS 26 never truncates titles to 'Q...'."
            )

# Rule 47b: Ban empty .navigationTitle("") in the 4 root tab views (prevents fake 28pt toolbar titles disguised in helper properties)
for root_tab_name in ("DiscoverView.swift", "InboxListView.swift", "QueueListView.swift", "LibrarySearchView.swift"):
    for path in swift_files:
        if os.path.basename(path) != root_tab_name:
            continue
        for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
            if line.strip().startswith("//"):
                continue
            if re.search(r'\.navigationTitle\(\s*""\s*\)', line):
                emit(
                    "BAN_FAKE_TOOLBAR_TITLE",
                    path,
                    i,
                    f"{root_tab_name} must use Apple's official .navigationTitle(\"...\") + .navigationBarTitleDisplayMode(.large), never empty .navigationTitle(\"\") with a fake toolbar label."
                )

# Rule 48: Ban hand-rolled fake segmented glass pills (Capsule().fill(Color.primary.opacity(...)) + matchedGeometryEffect); MUST use Apple native Picker(.segmented) or real GlassEffectContainer(.glassEffect).
for path in swift_files:
    src = open(path, encoding="utf-8").read()
    if "matchedGeometryEffect" in src and re.search(r'Capsule\(\)\s*\.\s*fill\(\s*Color\.primary\.opacity', src):
        emit(
            "BAN_FAKE_GLASS_SEGMENT_PILL",
            path,
            1,
            "Never hand-roll fake frosted segmented pills with Capsule().fill(Color.primary.opacity(...)) + matchedGeometryEffect. Use Apple native Picker(.segmented) or real iOS 26 .glassEffect(.regular.interactive())."
        )

# Rule 49: Full-screen media safe-area & Safari OpenURLAction guard
# Full-screen media viewers (ArticleHeroVideoBannerView, FixedAspectImage) must use .safeAreaInset(edge: .top)
# instead of .overlay(alignment: .top) over ignoresSafeArea content, and ArticleHeroVideoBannerView must open
# external Safari URLs via UIApplication.shared.open(...) on iOS (never bare openURL(...) which Reader's
# OpenURLAction can hijack).
top_overlay_re = re.compile(r'\.overlay\s*\(\s*alignment:\s*\.top(?:Leading|Trailing)?\b')
bare_open_url_re = re.compile(r'(?<![A-Za-z0-9_.])openURL\s*\(')
media_viewer_paths = [
    os.path.join(app_dir, "Features", "Reader", "ArticleHeroVideoBannerView.swift"),
    os.path.join(app_dir, "DesignSystem", "FixedAspectImage.swift"),
]
for mv_path in media_viewer_paths:
    if not os.path.exists(mv_path):
        continue
    mv_lines = open(mv_path, encoding="utf-8").readlines()
    for i, line in enumerate(mv_lines, 1):
        s = line.strip()
        if s.startswith("//"):
            continue
        if top_overlay_re.search(line):
            emit(
                "NO_TOP_OVERLAY_ON_FULLSCREEN_MEDIA",
                mv_path,
                i,
                "Use .safeAreaInset(edge: .top) instead of .overlay(alignment: .top) over ignoresSafeArea full-screen media viewers."
            )

video_banner_path = media_viewer_paths[0]
if os.path.exists(video_banner_path):
    vb_lines = open(video_banner_path, encoding="utf-8").readlines()
    vb_src = "".join(vb_lines)
    if "UIApplication.shared.open(" not in vb_src:
        emit(
            "REQUIRE_UIAPPLICATION_OPEN_IN_VIDEO_PLAYER",
            video_banner_path,
            1,
            "ArticleHeroVideoBannerView full-screen video sheets must use UIApplication.shared.open(...) for 'Open in Safari' so Reader's OpenURLAction cannot hijack it."
        )
    if_stack = []
    for i, line in enumerate(vb_lines, 1):
        s = line.strip()
        if s.startswith("//"):
            continue
        if s.startswith("#if "):
            cond = s[4:].strip()
            if cond == "!canImport(UIKit)":
                if_stack.append("non_uikit")
            elif cond == "canImport(UIKit)":
                if_stack.append("uikit")
            else:
                if_stack.append("other")
            continue
        if s.startswith("#else"):
            if if_stack:
                if if_stack[-1] == "uikit":
                    if_stack[-1] = "non_uikit"
                elif if_stack[-1] == "non_uikit":
                    if_stack[-1] = "uikit"
            continue
        if s.startswith("#endif"):
            if if_stack:
                if_stack.pop()
            continue
        if "non_uikit" not in if_stack and bare_open_url_re.search(line):
            emit(
                "NO_BARE_OPENURL_IN_VIDEO_PLAYER",
                video_banner_path,
                i,
                "Do not call bare openURL(...) in ArticleHeroVideoBannerView on iOS — use UIApplication.shared.open(...) so Reader's OpenURLAction never hijacks 'Open in Safari'."
            )

# Rule 50: Never web-scrape Gmail or forwarded newsletter items (prevents accounts.google.com login-wall poisoning)
app_store_path = os.path.join(app_dir, "Features", "Library", "ReaderPodAppStore.swift")
if os.path.exists(app_store_path):
    store_src = open(app_store_path, encoding="utf-8").read()
    required_guard_tokens = ("gmail-", "fwd-", "mail.google.com", "accounts.google.com")
    if "isEmailNewsletterItem" not in store_src or not all(tok in store_src for tok in required_guard_tokens):
        emit(
            "NO_WEB_SCRAPE_ON_GMAIL_ITEMS",
            app_store_path,
            1,
            "ReaderPodAppStore must define isEmailNewsletterItem guarding gmail-, fwd-, mail.google.com, and accounts.google.com against LiveWebArticleExtractor."
        )
    for fn_name in ("healIncompleteQueueItems", "ensureExtractedIfPlaceholder"):
        m = re.search(rf"func\s+{fn_name}\s*\([^)]*\)[^{{]*\{{", store_src)
        if not m:
            continue
        fn_line = store_src[:m.start()].count("\n") + 1
        fn_slice = store_src[m.start():m.start() + 2600]
        if "isEmailNewsletterItem" not in fn_slice:
            emit(
                "NO_WEB_SCRAPE_ON_GMAIL_ITEMS",
                app_store_path,
                fn_line,
                f"{fn_name} must guard Gmail/forwarded items with isEmailNewsletterItem so LiveWebArticleExtractor never scrapes mail.google.com."
            )
        if fn_name == "healIncompleteQueueItems" and "purgePoisonedGmailItems" not in fn_slice:
            emit(
                "NO_WEB_SCRAPE_ON_GMAIL_ITEMS",
                app_store_path,
                fn_line,
                "healIncompleteQueueItems must call purgePoisonedGmailItems() to remove previously poisoned accounts.google.com Gmail login items."
            )

store_features_path = os.path.join(app_dir, "SharedUI", "ReaderPodAppStore+Features.swift")
if os.path.exists(store_features_path):
    feat_lines = open(store_features_path, encoding="utf-8").readlines()
    feat_src = "".join(feat_lines)
    if "readerpod-mail://" not in feat_src:
        emit(
            "NO_WEB_SCRAPE_ON_GMAIL_ITEMS",
            store_features_path,
            1,
            "ingestGmailNewsletters must assign readerpod-mail:// canonicalURLs instead of https://mail.google.com/."
        )
    for i, line in enumerate(feat_lines, 1):
        s = line.strip()
        if s.startswith("//"):
            continue
        if re.search(r'\bcanonicalURL\s*=\s*"https://mail\.google\.com/', line):
            emit(
                "NO_WEB_SCRAPE_ON_GMAIL_ITEMS",
                store_features_path,
                i,
                "Never assign https://mail.google.com/ as canonicalURL on ingested Gmail items; use readerpod-mail://gmail/<id>."
            )

# Rule 51: Canonical Folio Naming Guard — forbid legacy CoReader / coReader filenames or Swift symbols under ios/
# (HTTP wire paths like /v1/co-reader/... and PostHog remote flag keys like "ai_coreader_enabled" stay intact.)
folio_scan_roots = [
    app_dir,
    ext_dir,
    os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Sources"),
    os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Tests"),
    os.path.join(root_dir, "ios", "Tests"),
    os.path.join(root_dir, "ios", "UITests"),
]
legacy_coreader_symbol_re = re.compile(r"(?:CoReader|coReader)")
legacy_coreader_filename_re = re.compile(r"co[-_]?reader", re.I)
for scan_root in folio_scan_roots:
    if not os.path.isdir(scan_root):
        continue
    for path in sorted(glob.glob(f"{scan_root}/**/*.swift", recursive=True)):
        basename = os.path.basename(path)
        if legacy_coreader_filename_re.search(basename):
            emit(
                "NO_LEGACY_COREADER_NAMING",
                path,
                1,
                f"Legacy CoReader Swift filename '{basename}' is forbidden; use canonical 'Folio*' naming."
            )
        for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
            if legacy_coreader_symbol_re.search(line):
                emit(
                    "NO_LEGACY_COREADER_NAMING",
                    path,
                    i,
                    f"Legacy CoReader/coReader symbol is forbidden under ios/; use canonical 'Folio' naming: {line.strip()}"
                )

# Rule 52: Viewport Translation Top-Anchor & Visible Spinner Guard
# Prevents skipping opening/top-half paragraphs when centeredBlockLocatorID sits at 45% midline
# and prevents prematurely hiding the toolbar spinner while visible paragraphs are still untranslated.
if os.path.exists(article_reader_view):
    reader_src = open(article_reader_view, encoding="utf-8").read()
    if re.search(r'priorityLocatorID:\s*centeredBlockLocatorID', reader_src):
        emit(
            "READER_TRANSLATION_TOP_ANCHOR_REQUIRED",
            article_reader_view,
            1,
            "Never pass centeredBlockLocatorID (45% midline) as priorityLocatorID to requestArticleTranslation; resolve the top-visible block via TranslationViewportPlanner.firstVisibleAnchorIndex so opening/top-half paragraphs are never skipped."
        )
    if "hasVisibleUntranslatedProse" not in reader_src:
        emit(
            "READER_TRANSLATION_VISIBLE_SPINNER_REQUIRED",
            article_reader_view,
            1,
            "ArticleReaderView must drive ReaderTranslateToolbarButton.isTranslating from TranslationViewportPlanner.hasVisibleUntranslatedProse (never whole-article hasAnyTranslatedBlock)."
        )

# Rule 53: Zero Hardcoded Publisher/Editorial Domain Lists & Fail-Closed Author Feed Guard (AGENTS.md D9)
# Prevents agents from sneaking back hardcoded newspaper/magazine domain lists, social-only card domain
# blacklists, duplicate bundled icon sets, or fail-open client-side `https://<domain>/feed` guessing.
domain_guard_roots = [
    app_dir,
    ext_dir,
    os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Sources"),
]
sanctioned_editorial_domain_files = {
    # Sanctioned registries (bundled .xcassets icons, offline paywall compliance fallback, library seed catalog)
    "SourceFaviconView.swift",
    "LiveWebArticleExtractor.swift",
    "LibrarySeedCatalog.swift",
    "ProfileGmailConnectionView.swift",
}
banned_domain_list_symbols = re.compile(
    r"\b(multiAuthorDomains|multiAuthorPublicationDomains|socialOnlyCardDomains|bundledDomains)\b"
)
editorial_publisher_literal_re = re.compile(
    r'"(?:theguardian\.com|nytimes\.com|theatlantic\.com|newyorker\.com|economist\.com|aeon\.co|quantamagazine\.org|noemamag\.com|longreads\.com|wired\.com|bbc\.com|bbc\.co\.uk|theverge\.com|techcrunch\.com|washingtonpost\.com|ft\.com)"'
)
for scan_root in domain_guard_roots:
    if not os.path.isdir(scan_root):
        continue
    for path in sorted(glob.glob(f"{scan_root}/**/*.swift", recursive=True)):
        basename = os.path.basename(path)
        src_lines = open(path, encoding="utf-8").readlines()
        for i, line in enumerate(src_lines, 1):
            s = line.strip()
            if s.startswith("//"):
                continue
            m = banned_domain_list_symbols.search(line)
            if m:
                emit(
                    "NO_HARDCODED_PUBLISHER_DOMAIN_LISTS",
                    path,
                    i,
                    f"Banned hardcoded domain list symbol '{m.group(1)}'; use signal-driven + fail-closed logic (AGENTS.md D9)."
                )
        if basename not in sanctioned_editorial_domain_files:
            matched_domains = set()
            first_match_line = 1
            for i, line in enumerate(src_lines, 1):
                s = line.strip()
                if s.startswith("//"):
                    continue
                for dm in editorial_publisher_literal_re.findall(line):
                    if not matched_domains:
                        first_match_line = i
                    matched_domains.add(dm)
            if len(matched_domains) >= 3:
                emit(
                    "NO_HARDCODED_PUBLISHER_DOMAIN_LISTS",
                    path,
                    first_match_line,
                    f"Logic file hardcodes {len(matched_domains)} editorial publisher domains ({', '.join(sorted(matched_domains))}); use signal-driven + fail-closed design instead of publisher whitelists/blacklists (AGENTS.md D9)."
                )

author_detail_view_path = os.path.join(app_dir, "Features", "Reader", "AuthorDetailView.swift")
if os.path.exists(author_detail_view_path):
    for i, line in enumerate(open(author_detail_view_path, encoding="utf-8").readlines(), 1):
        s = line.strip()
        if s.startswith("//"):
            continue
        if re.search(r'"https://\\\([^)]+\)/feed"', line):
            emit(
                "NO_FAIL_OPEN_FEED_GUESSING",
                author_detail_view_path,
                i,
                "Never fabricate guessed `https://<domain>/feed` URLs on the client; resolved feeds must come from verified discovery or Edge /v1/authors/resolve."
            )

# Rule 54: Strict Author Registry V2 Isolation Guard (Anti-Cross-Author Cache Poisoning)
# 1. Forbids ANY bare AuthorDirectory.profile(forDomain:) call in Reader/Author Detail views (must use profile(forAuthorID:authorName:domain:)).
# 2. Forbids fallback chaining `AuthorDirectory.profile(forAuthorName:/forAuthorID:) ?? ... AuthorDirectory.profile(forDomain:)` anywhere in ReaderPodApp.
# 3. Verifies AuthorDirectory.recordDiscovered guards `isPersonalSite` and uses v3 schema (`author_directory_v3.json`).
author_domain_banned_views = (
    os.path.join(app_dir, "Features", "Reader", "AuthorDetailView.swift"),
    os.path.join(app_dir, "Features", "Reader", "ArticleReaderView.swift"),
    os.path.join(app_dir, "Features", "Reader", "ReaderSupportViews.swift"),
)
bare_domain_lookup_re = re.compile(r"AuthorDirectory\.profile\s*\(\s*forDomain:")
author_lookup_re = re.compile(r"AuthorDirectory\.profile\s*\(\s*(?:forAuthorName|forAuthorID):")
for view_path in author_domain_banned_views:
    if not os.path.exists(view_path):
        continue
    for i, line in enumerate(open(view_path, encoding="utf-8").readlines(), 1):
        s = line.strip()
        if s.startswith("//"):
            continue
        if bare_domain_lookup_re.search(line):
            emit(
                "NO_UNGUARDED_AUTHOR_DOMAIN_FALLBACK",
                view_path,
                i,
                "Reader and Author Detail views must use AuthorDirectory.profile(forAuthorID:authorName:domain:) — never bare AuthorDirectory.profile(forDomain:)."
            )

for path in swift_files:
    lines = open(path, encoding="utf-8").readlines()
    for i, line in enumerate(lines):
        if line.strip().startswith("//"):
            continue
        if author_lookup_re.search(line):
            window = "".join(lines[i:min(len(lines), i + 3)])
            if "??" in window and bare_domain_lookup_re.search(window):
                emit(
                    "NO_UNGUARDED_AUTHOR_DOMAIN_FALLBACK",
                    path,
                    i + 1,
                    "Never chain AuthorDirectory.profile(forAuthorName:/forAuthorID:) into a bare AuthorDirectory.profile(forDomain:) fallback."
                )

author_dir_path = os.path.join(app_dir, "Services", "AuthorDirectory.swift")
author_store_path = os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Sources", "ReaderPodCore", "AuthorRegistryStore.swift")
if os.path.exists(author_dir_path):
    dir_src = open(author_dir_path, encoding="utf-8").read()
    rec_match = re.search(r"func\s+recordDiscovered\s*\([^)]*\)[^{]*\{", dir_src, re.S)
    if not rec_match or "guard isPersonalSite else { return }" not in dir_src[rec_match.end():rec_match.end() + 200]:
        emit(
            "REQUIRE_PERSONAL_SITE_GUARD_IN_RECORD_DISCOVERED",
            author_dir_path,
            1,
            "AuthorDirectory.recordDiscovered must begin with `guard isPersonalSite else { return }` to prevent multi-author domain cache poisoning."
        )
if os.path.exists(author_store_path):
    store_src = open(author_store_path, encoding="utf-8").read()
    if "author_directory_v3.json" not in store_src or "guard isPersonalSite else { return }" not in store_src:
        emit(
            "REQUIRE_AUTHOR_REGISTRY_V3_ISOLATION",
            author_store_path,
            1,
            "AuthorRegistryCacheStore must persist schema v3 (author_directory_v3.json) and enforce `guard isPersonalSite else { return }` in recordDiscovered."
        )

# Rule 55: Canonical Brand Mark & Zero Masthead Seed-Whitelist Guard
# 1. Forbids fake Unicode mathematical `𝕏` Text(...) glyphs across ReaderPodApp — use canonical `BrandXMarkView` backed by `BrandX`.
# 2. Forbids `AuthorDirectory.curatedSeedProfile` inside `ArticleMastheadAndHeaderViews.swift` — publication mastheads must resolve from first-party `og:site_name` / Brandfetch Logo API.
fake_x_re = re.compile(r'Text\s*\(\s*"[^"]*𝕏')
for path in swift_files:
    if not path.startswith(app_dir):
        continue
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if fake_x_re.search(line):
            emit(
                "NO_FAKE_UNICODE_X_GLYPH",
                path,
                i,
                "Never render fake Unicode `𝕏` glyphs in Text(...); use canonical `BrandXMarkView` backed by the bundled `BrandX` asset."
            )

masthead_view_path = os.path.join(app_dir, "Features", "Reader", "ArticleMastheadAndHeaderViews.swift")
if os.path.exists(masthead_view_path):
    for i, line in enumerate(open(masthead_view_path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if "curatedSeedProfile" in line:
            emit(
                "NO_SEED_WHITELIST_IN_MASTHEAD",
                masthead_view_path,
                i,
                "ArticlePublicationMastheadView must not look up AuthorDirectory.curatedSeedProfile; use permanent Cloudflare R2 EditorialBrandMetadataCache / PublisherWordmarkService."
            )

# Rule 55b: Zero Direct Brandfetch Client ID / CDN Coupling on iOS
for path in swift_files:
    if not path.startswith(app_dir):
        continue
    for i, line in enumerate(open(path, encoding="utf-8").readlines(), 1):
        if line.strip().startswith("//"):
            continue
        if "BRANDFETCH_CLIENT_ID" in line or "cdn.brandfetch.io" in line:
            emit(
                "NO_DIRECT_BRANDFETCH_ON_IOS",
                path,
                i,
                "iOS must NEVER depend on BRANDFETCH_CLIENT_ID or hotlink cdn.brandfetch.io; consume Edge R2 PNG assets (/v1/publishers/asset/:key) converted via @resvg/resvg-wasm."
            )

# Rules 56-59: Permanent SwiftUI Main-Thread Hitch & Invalidation Prevention Guards (ReaderPodApp)
_swift_code_special_re = re.compile(r'//|/\*|#+"|#+/|"')

def _strip_swift_lines(lines):
    """Strip Swift // comments, nested /* ... */ comments, extended #/.../# regexes, and string
    literals (including raw #"..."# and multiline \"\"\"...\"\"\") while preserving code tokens
    (including inside \\(...) interpolations) and exact brace/paren balance."""
    out = []
    block_comment_depth = 0
    regex_hashes = 0
    # Stack entries: (hashes_count, is_multiline, interp_paren_depth)
    # interp_paren_depth == -1 means scanning literal chars; >= 0 means inside \(...)
    str_stack = []
    for raw in lines:
        if block_comment_depth == 0 and regex_hashes == 0 and not str_stack:
            if '"' not in raw and "/" not in raw:
                out.append(raw)
                continue
        i = 0
        n = len(raw)
        buf = []
        while i < n:
            if block_comment_depth == 0 and regex_hashes == 0 and not str_stack:
                m = _swift_code_special_re.search(raw, i)
                if not m:
                    buf.append(raw[i:])
                    break
                if m.start() > i:
                    buf.append(raw[i:m.start()])
                i = m.start()
            ch = raw[i]
            nxt = raw[i + 1] if i + 1 < n else ""
            if block_comment_depth > 0:
                if ch == "/" and nxt == "*":
                    block_comment_depth += 1
                    i += 2
                elif ch == "*" and nxt == "/":
                    block_comment_depth -= 1
                    i += 2
                else:
                    i += 1
                continue
            if regex_hashes > 0:
                if ch == "/" and raw[i + 1:i + 1 + regex_hashes] == "#" * regex_hashes:
                    i += 1 + regex_hashes
                    regex_hashes = 0
                    buf.append(" ")
                else:
                    i += 1
                continue
            if str_stack and str_stack[-1][2] == -1:
                hashes, is_multi, _ = str_stack[-1]
                if (
                    ch == "\\"
                    and raw[i + 1:i + 1 + hashes] == "#" * hashes
                    and i + 1 + hashes < n
                    and raw[i + 1 + hashes] == "("
                ):
                    str_stack[-1] = (hashes, is_multi, 0)
                    buf.append(" ")
                    i += 2 + hashes
                    continue
                if ch == "\\" and raw[i + 1:i + 1 + hashes] == "#" * hashes:
                    i += 2 + hashes
                    continue
                if is_multi:
                    if raw[i:i + 3] == '"""' and raw[i + 3:i + 3 + hashes] == "#" * hashes:
                        str_stack.pop()
                        buf.append('""')
                        i += 3 + hashes
                        continue
                else:
                    if ch == '"' and raw[i + 1:i + 1 + hashes] == "#" * hashes:
                        str_stack.pop()
                        buf.append('""')
                        i += 1 + hashes
                        continue
                i += 1
                continue
            if ch == "/" and nxt == "/":
                break
            if ch == "/" and nxt == "*":
                block_comment_depth += 1
                i += 2
                continue
            if ch == "#":
                j = i
                while j < n and raw[j] == "#":
                    j += 1
                if j < n and raw[j] == '"':
                    hashes = j - i
                    if raw[j:j + 3] == '"""':
                        str_stack.append((hashes, True, -1))
                        i = j + 3
                        continue
                    str_stack.append((hashes, False, -1))
                    i = j + 1
                    continue
                if j < n and raw[j] == "/":
                    regex_hashes = j - i
                    i = j + 1
                    continue
            if ch == '"':
                if raw[i:i + 3] == '"""':
                    str_stack.append((0, True, -1))
                    i += 3
                    continue
                str_stack.append((0, False, -1))
                i += 1
                continue
            if str_stack and str_stack[-1][2] >= 0:
                if ch == "(":
                    h, m_flag, pd = str_stack[-1]
                    str_stack[-1] = (h, m_flag, pd + 1)
                elif ch == ")":
                    h, m_flag, pd = str_stack[-1]
                    if pd == 0:
                        str_stack[-1] = (h, m_flag, -1)
                        i += 1
                        continue
                    str_stack[-1] = (h, m_flag, pd - 1)
                buf.append(ch)
                i += 1
                continue
            buf.append(ch)
            i += 1
        out.append("".join(buf))
    return out

def _split_trailing_parens(hdr):
    """If hdr ends with a balanced (...) group, return (prefix_before_parens, inner_args); else (hdr, None)."""
    s = hdr.rstrip()
    if not s.endswith(")"):
        return s, None
    depth = 0
    for idx in range(len(s) - 1, -1, -1):
        ch = s[idx]
        if ch == ")":
            depth += 1
        elif ch == "(":
            depth -= 1
            if depth == 0:
                return s[:idx].rstrip(), s[idx + 1:-1]
    return s, None

def _has_filter_after_annotations_call(tail):
    """Return True if tail (starting at `store.annotations(for:`) closes its parens and immediately chains `.filter`."""
    open_idx = tail.find("(")
    if open_idx == -1:
        return False
    depth = 0
    end_idx = -1
    for i in range(open_idx, len(tail)):
        ch = tail[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                end_idx = i
                break
    if end_idx == -1:
        return False
    if re.search(r"\blocatorID\s*:", tail[open_idx + 1:end_idx]):
        return False
    return bool(re.match(r"\s*\.filter\b", tail[end_idx + 1:]))

app_swift_files = sorted(glob.glob(f"{app_dir}/**/*.swift", recursive=True))
ext_swift_files = sorted(glob.glob(f"{ext_dir}/**/*.swift", recursive=True))
core_sources_dir = os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Sources", "ReaderPodCore")
shaders_sources_dir = os.path.join(root_dir, "ios", "Packages", "ReaderPodCore", "Sources", "ReaderPodShaders")
core_swift_files = sorted(glob.glob(f"{core_sources_dir}/**/*.swift", recursive=True)) if os.path.isdir(core_sources_dir) else []
shaders_swift_files = sorted(glob.glob(f"{shaders_sources_dir}/**/*.swift", recursive=True)) if os.path.isdir(shaders_sources_dir) else []
all_prod_swift_files = app_swift_files + ext_swift_files + core_swift_files + shaders_swift_files

r56_on_geom_re = re.compile(r"\.onGeometryChange\s*\(")
r56_geom_call_re = re.compile(r"\bGeometryReader\s*\(")
r56_geom_trailing_re = re.compile(r"\bGeometryReader\s*$")
r56_no_allowlist_files = {"ArticleReaderView.swift", "AuthorDetailView.swift"}

r57_userdefaults_re = re.compile(r"\bUserDefaults\.standard\b")
r57_view_decl_re = re.compile(
    r"\bvar\s+body\s*:\s*some\s+View\b|\bvar\s+\w+\s*:\s*some\s+View\b|\bfunc\s+\w+[^{]*->\s*some\s+View\b"
)
r57_view_builder_decl_re = re.compile(r"@ViewBuilder\b[^{()]*\b(?:var|func)\s+\w+")
r57_callback_mod_tail_re = re.compile(
    r"\.(?:onAppear|onDisappear|onChange|task|onSubmit|onReceive|onTapGesture|onLongPressGesture|refreshable|onOpenURL|onContinueUserActivity|onPreferenceChange|onMove|onDelete|onDrag|onDrop|onHover|onKeyPress)\s*$"
)
r60_scroll_cb_mod_re = re.compile(
    r"\.(?:onGeometryChange|onScrollGeometryChange|onScrollTargetVisibilityChange|onChanged)\s*$|\bfunc\s+scrollViewDidScroll\s*\("
)
r57_callback_label_tail_re = re.compile(
    r"\b(?:action|perform|completion|dismiss|set|on[A-Z][A-Za-z0-9_]*)\s*:\s*$"
)
r57_task_tail_re = re.compile(r"\bTask(?:\.detached)?\s*$")
r57_button_tail_re = re.compile(r"\bButton\s*$")
r57_other_decl_re = re.compile(
    r"(?<!\.)\b(?:(?:struct|class|enum|actor|extension|protocol)\s+\w+|init\s*[?!]?\s*(?:<[^>]+>\s*)?\(|func\s+\w+)"
)
r60_view_struct_re = re.compile(r"(?<!\.)\bstruct\s+\w+[^{]*:\s*[^{]*\bView\b", re.S)
r60_type_decl_re = re.compile(r"(?<!\.)\b(?:struct|class|enum|actor)\s+\w+")
r60_init_decl_re = re.compile(r"(?<!\.)\binit\s*[?!]?\s*(?:<[^>]+>\s*)?\(")
r60_sync_disk_io_re = re.compile(
    r"\bData\s*\(\s*contentsOf\s*:|"
    r"\bNSData\s*\(\s*contentsOf\s*:|"
    r"\bString\s*\(\s*contentsOf\s*:|"
    r"\.resourceValues\s*\(\s*forKeys\s*:|"
    r"\bFileManager\.default\.(?:contents\s*\(\s*atPath\s*:|contentsOfDirectory\s*\(|attributesOfItem\s*\(|fileExists\s*\()|"
    r"\bDispatchSemaphore\b[^{;\n]*\.wait\s*\("
)

r58_ann_for_re = re.compile(r"\bstore\.annotations\s*\(\s*for:")

for path in (app_swift_files + ext_swift_files):
    is_app_file = path.startswith(app_dir)
    rel_path = os.path.relpath(path, root_dir).replace("\\", "/")
    is_service_file = "/Services/" in f"/{rel_path}"
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    basename = os.path.basename(path)
    brace_depth = 0
    paren_depth = 0
    # Entries: (brace_depth_before_open, kind) where kind in
    # {"foreach", "view_body", "view_init", "scroll_cb", "view_struct", "non_view_type", "callback", "other_decl"}
    scope_stack = []
    # Paren depths at which `ForEach(` opened
    pending_foreach_parens = []
    recent_header = ""
    last_closed_scroll_cb_depth = -1

    def _in_foreach():
        return any(k == "foreach" for _, k in scope_stack)

    def _nearest_type_is_view():
        for _, k in reversed(scope_stack):
            if k == "view_struct":
                return True
            if k == "non_view_type":
                return False
        return False

    def _in_sync_view_body():
        for _, k in reversed(scope_stack):
            if k in ("callback", "scroll_cb", "other_decl", "view_struct", "non_view_type"):
                return False
            if k == "view_body":
                return True
        return False

    def _in_sync_view_hot_path():
        for _, k in reversed(scope_stack):
            if k in ("callback", "other_decl", "non_view_type"):
                return False
            if k in ("view_body", "view_init", "scroll_cb"):
                return True
        return False

    def _in_callback():
        for _, k in reversed(scope_stack):
            if k in ("callback", "scroll_cb"):
                return True
            if k in ("foreach", "view_body", "view_init", "other_decl", "view_struct", "non_view_type"):
                return False
        return False

    for idx, (raw, code) in enumerate(zip(raw_lines, code_lines)):
        line_no = idx + 1
        prev_raw = raw_lines[idx - 1] if idx > 0 else ""
        has_r56_allow = (
            basename not in r56_no_allowlist_files
            and ("guard:allow-foreach-geometry" in raw or "guard:allow-foreach-geometry" in prev_raw)
        )

        parts = re.split(r"([{}])", code)
        for part in parts:
            if part == "{":
                hdr = recent_header.strip()
                tail_before_parens, tail_args = _split_trailing_parens(hdr)
                stmt_hdr = hdr.rsplit(";", 1)[-1].strip()
                stmt_hdr_no_generics = re.sub(r"<[^>]*>", "", stmt_hdr)

                # Rule 56: GeometryReader { inside ForEach
                if is_app_file and _in_foreach() and r56_geom_trailing_re.search(hdr) and not has_r56_allow:
                    emit(
                        "NO_PER_CELL_GEOMETRY_IN_FOREACH",
                        path,
                        line_no,
                        "Forbid GeometryReader inside ForEach (causes per-row MainActor layout callbacks during scroll/swipe-back); use container-level .onScrollTargetVisibilityChange(idType:) or .onScrollGeometryChange instead."
                    )

                pushed_kinds = []
                if pending_foreach_parens:
                    fp = pending_foreach_parens[-1]
                    if paren_depth == fp or (paren_depth == fp + 1 and re.search(r"\bcontent\s*:\s*$", hdr)):
                        pending_foreach_parens.pop()
                        pushed_kinds.append("foreach")

                # Classify block for Rules 57, 58, and 60 scope tracking
                is_view_decl = bool(r57_view_decl_re.search(stmt_hdr)) or bool(r57_view_builder_decl_re.search(stmt_hdr))
                is_scroll_cb_action = (
                    last_closed_scroll_cb_depth == brace_depth
                    and bool(re.match(r"^action\s*:$", hdr))
                )
                if is_view_decl:
                    pushed_kinds.append("view_body")
                elif r60_scroll_cb_mod_re.search(tail_before_parens) or r60_scroll_cb_mod_re.search(stmt_hdr) or is_scroll_cb_action:
                    pushed_kinds.append("scroll_cb")
                elif (
                    r57_callback_label_tail_re.search(hdr)
                    or r57_callback_mod_tail_re.search(tail_before_parens)
                    or r57_task_tail_re.search(tail_before_parens)
                    or (
                        r57_button_tail_re.search(tail_before_parens)
                        and (tail_args is None or not re.search(r"\baction\s*:", tail_args))
                    )
                ):
                    pushed_kinds.append("callback")
                elif r60_view_struct_re.search(stmt_hdr_no_generics):
                    pushed_kinds.append("view_struct")
                elif r60_type_decl_re.search(stmt_hdr_no_generics):
                    pushed_kinds.append("non_view_type")
                elif r60_init_decl_re.search(stmt_hdr) and _nearest_type_is_view():
                    pushed_kinds.append("view_init")
                elif r57_other_decl_re.search(stmt_hdr) and not r57_view_decl_re.search(stmt_hdr):
                    pushed_kinds.append("other_decl")

                last_closed_scroll_cb_depth = -1
                for k in pushed_kinds:
                    scope_stack.append((brace_depth, k))
                brace_depth += 1
                recent_header = ""
            elif part == "}":
                brace_depth = max(0, brace_depth - 1)
                closed_scroll_cb = False
                while scope_stack and brace_depth <= scope_stack[-1][0]:
                    _, popped_kind = scope_stack.pop()
                    if popped_kind == "scroll_cb":
                        closed_scroll_cb = True
                last_closed_scroll_cb_depth = brace_depth if closed_scroll_cb else -1
                recent_header = ""
            else:
                # Rule 56: .onGeometryChange( or GeometryReader( inside ForEach
                if is_app_file and _in_foreach() and (r56_on_geom_re.search(part) or r56_geom_call_re.search(part)):
                    if not has_r56_allow:
                        emit(
                            "NO_PER_CELL_GEOMETRY_IN_FOREACH",
                            path,
                            line_no,
                            "Forbid .onGeometryChange / GeometryReader inside ForEach (triggers per-row MainActor callbacks during scroll and interactive swipe-back); use container-level .onScrollTargetVisibilityChange(idType:) or .onScrollGeometryChange instead."
                        )

                # Rule 57: Synchronous UserDefaults.standard inside SwiftUI body / @ViewBuilder
                if is_app_file and _in_sync_view_body() and r57_userdefaults_re.search(part):
                    emit(
                        "NO_USERDEFAULTS_IN_SWIFTUI_BODY",
                        path,
                        line_no,
                        "Do not call UserDefaults.standard synchronously inside SwiftUI body or @ViewBuilder properties; snapshot into @State in .onAppear/.task or use @AppStorage."
                    )

                # Rule 58: O(blocks x annotations) store.annotations(for:).filter inside ForEach render body
                if is_app_file and _in_foreach() and not _in_callback() and "annotations" in part:
                    for am in r58_ann_for_re.finditer(part):
                        tail = part[am.start():] + "\n" + "\n".join(code_lines[idx + 1:min(len(code_lines), idx + 3)])
                        if _has_filter_after_annotations_call(tail):
                            emit(
                                "NO_ANNOTATION_FILTER_IN_FOREACH",
                                path,
                                line_no,
                                "Do not chain store.annotations(for:).filter inside ForEach (O(blocks x annotations) per render); pre-group with Dictionary(grouping:) before ForEach or use O(1) store.annotations(for:locatorID:)."
                            )

                # Rule 60: Synchronous disk/blocking I/O inside SwiftUI View body / @ViewBuilder / View.init / scroll callbacks
                if not is_service_file and _in_sync_view_hot_path():
                    m_r60 = r60_sync_disk_io_re.search(part)
                    if m_r60:
                        emit(
                            "NO_SYNC_DISK_IO_IN_SWIFTUI_VIEW",
                            path,
                            line_no,
                            f"Do not call synchronous file/disk/blocking I/O `{m_r60.group(0).strip()}` directly inside SwiftUI View body, @ViewBuilder, View.init, or scroll callbacks; offload I/O to an async .task or background actor/service."
                        )

                # Track ForEach(...) paren balance precisely across lines (fast-path when no ForEach active)
                if not pending_foreach_parens and "ForEach" not in part:
                    paren_depth = max(0, paren_depth + part.count("(") - part.count(")"))
                else:
                    fe_starts = {m.end() - 1 for m in re.finditer(r"\bForEach\s*\(", part)}
                    for ci, ch in enumerate(part):
                        if ci in fe_starts:
                            pending_foreach_parens.append(paren_depth)
                        if ch == "(":
                            paren_depth += 1
                        elif ch == ")":
                            paren_depth = max(0, paren_depth - 1)
                        elif not ch.isspace() and pending_foreach_parens and paren_depth == pending_foreach_parens[-1]:
                            pending_foreach_parens.pop()

                if part.strip():
                    recent_header = (recent_header + "\n" + part)[-400:]

def _extract_brace_block(code_list, start_line_idx, start_col=0):
    """Given line index and column of the construct opening '{', return list of (line_no, code_slice) through its matching '}'."""
    depth = 0
    started = False
    block = []
    for li in range(start_line_idx, len(code_list)):
        cl = code_list[li][start_col:] if li == start_line_idx else code_list[li]
        line_chars = []
        for ch in cl:
            line_chars.append(ch)
            if ch == "{":
                depth += 1
                started = True
            elif ch == "}":
                depth -= 1
                if started and depth == 0:
                    block.append((li + 1, "".join(line_chars)))
                    return block
        block.append((li + 1, "".join(line_chars)))
    return block

# Rule 59: NO_UNGUARDED_READER_DEPTH_THRASH
# Ensure ArticleReaderView.swift never unconditionally decrements store.activeReaderDepth in .onDisappear
# when pushing child routes like AuthorDetailView (isShowingAuthorDetail) or similar articles (pushedSimilarArticle).
if os.path.exists(article_reader_view):
    r59_raw = open(article_reader_view, encoding="utf-8").readlines()
    r59_code = _strip_swift_lines(r59_raw)
    r59_dec_re = re.compile(r"\bactiveReaderDepth\s*(?:-=|=[^{;\n]*\bactiveReaderDepth\s*-\s*1\b)")
    r59_cond_open_re = re.compile(r"\b(?:if|else|switch)\b")

    # Collect helper computed vars/funcs in ArticleReaderView whose body checks isShowingAuthorDetail / pushedSimilarArticle
    r59_guard_tokens = {"isShowingAuthorDetail", "pushedSimilarArticle", "isReaderInNavigationStack"}
    r59_member_blocks = {}
    for li, cl in enumerate(r59_code):
        for mm in re.finditer(r"\b(?:var|func)\s+(\w+)\b", cl):
            if "{" in cl[mm.start():]:
                mname = mm.group(1)
                blk = _extract_brace_block(r59_code, li, mm.start())
                r59_member_blocks[mname] = blk
                blk_text = "\n".join(x for _, x in blk)
                if "isShowingAuthorDetail" in blk_text or "pushedSimilarArticle" in blk_text:
                    r59_guard_tokens.add(mname)

    r59_guard_token_re = re.compile(r"\b(?:" + "|".join(re.escape(t) for t in sorted(r59_guard_tokens)) + r")\b")

    def _check_r59_block(block_lines):
        """Check a .onDisappear (or helper called from .onDisappear) block for unguarded activeReaderDepth decrements."""
        rel_depth = 0
        cond_depths = []
        guard_depths = []
        seen_text = []
        for lno, cl in block_lines:
            # Check inline `if ... { ... activeReaderDepth ... }` before mutating stack
            if r59_dec_re.search(cl):
                before_dec = cl.split("activeReaderDepth", 1)[0]
                prefix_text = "\n".join(seen_text + [before_dec])
                is_inline_cond = bool(re.search(r"\bif\b[^{]*\{", before_dec))
                has_active_guard = any(gd <= rel_depth for gd in guard_depths)
                is_conditional = bool(cond_depths) or has_active_guard or is_inline_cond
                has_route_guard = bool(r59_guard_token_re.search(prefix_text))
                if not (is_conditional and has_route_guard):
                    emit(
                        "NO_UNGUARDED_READER_DEPTH_THRASH",
                        article_reader_view,
                        lno,
                        "ArticleReaderView must guard store.activeReaderDepth decrements in .onDisappear against pushed child routes (isShowingAuthorDetail / pushedSimilarArticle / isReaderInNavigationStack) so push/swipe-back transitions never bounce activeReaderDepth 1 -> 0 -> 1."
                    )
            seen_text.append(cl)
            # Detect `guard ... else` statements active at current block depth
            if rel_depth >= 1 and re.search(r"\bguard\b", cl):
                guard_depths.append(rel_depth)
            # Track conditional brace depth inside block
            hdr_buf = ""
            for part in re.split(r"([{}])", cl):
                if part == "{":
                    if rel_depth >= 1 and r59_cond_open_re.search(hdr_buf):
                        cond_depths.append(rel_depth)
                    rel_depth += 1
                    hdr_buf = ""
                elif part == "}":
                    rel_depth = max(0, rel_depth - 1)
                    while cond_depths and rel_depth <= cond_depths[-1]:
                        cond_depths.pop()
                    while guard_depths and rel_depth < guard_depths[-1]:
                        guard_depths.pop()
                    hdr_buf = ""
                else:
                    hdr_buf += part

    for li, cl in enumerate(r59_code):
        for odm in re.finditer(r"\.onDisappear\b", cl):
            if "{" in cl[odm.start():]:
                od_block = _extract_brace_block(r59_code, li, odm.start())
                _check_r59_block(od_block)
                od_text = "\n".join(x for _, x in od_block)
                # Also audit any helper func directly invoked from .onDisappear
                for fn_name, fn_block in r59_member_blocks.items():
                    if re.search(rf"\b{re.escape(fn_name)}\s*\(", od_text):
                        fn_text = "\n".join(x for _, x in fn_block)
                        if r59_dec_re.search(fn_text):
                            _check_r59_block(fn_block)

# Rule 61: Unjustified Task.detached guard (Gate C — Concurrency Isolation & Cancellation)
# Every Task.detached in production Swift sources must carry an explicit `// detached-justification:` comment.
r61_detached_re = re.compile(r"\bTask\.detached\b")
r61_just_re = re.compile(r"//\s*detached-justification:\s*\S")
for path in all_prod_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    for idx, code in enumerate(code_lines):
        if r61_detached_re.search(code):
            context_window = raw_lines[max(0, idx - 2):idx + 1]
            if not any(r61_just_re.search(ln) for ln in context_window):
                emit(
                    "REQUIRE_DETACHED_TASK_JUSTIFICATION",
                    path,
                    idx + 1,
                    "Task.detached breaks structured actor isolation and cancellation propagation; prefer Task { } or add an explicit '// detached-justification: <reason>' comment directly above."
                )

# Rule 62: Unjustified @unchecked Sendable guard (Gate C — Swift 6 Concurrency Safety)
# Every @unchecked Sendable type in production Swift sources must either wrap an explicit lock/mutex
# synchronization primitive (NSLock / NSRecursiveLock / OSAllocatedUnfairLock / Mutex / os_unfair_lock)
# inside its body OR declare an explicit '// unchecked-sendable-justification: <reason>' comment.
r62_unchecked_re = re.compile(r"@unchecked\s+Sendable\b")
r62_just_re = re.compile(r"//\s*unchecked-sendable-justification:\s*\S")
r62_sync_prim_re = re.compile(r"\b(?:NSLock|NSRecursiveLock|OSAllocatedUnfairLock|Mutex|os_unfair_lock)\b")
for path in all_prod_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    for idx, code in enumerate(code_lines):
        if not r62_unchecked_re.search(code):
            continue
        context_window = raw_lines[max(0, idx - 2):idx + 1]
        if any(r62_just_re.search(ln) for ln in context_window):
            continue
        open_line = None
        open_col = 0
        for look in range(idx, min(len(code_lines), idx + 6)):
            pos = code_lines[look].find("{")
            if pos != -1:
                open_line = look
                open_col = pos
                break
        has_sync_prim = False
        if open_line is not None:
            type_block = _extract_brace_block(code_lines, open_line, open_col)
            body_text = "\n".join(x for _, x in type_block)
            if r62_sync_prim_re.search(body_text):
                has_sync_prim = True
        if not has_sync_prim:
            emit(
                "REQUIRE_UNCHECKED_SENDABLE_SYNC_OR_JUSTIFICATION",
                path,
                idx + 1,
                "@unchecked Sendable in production code must declare an explicit synchronization primitive (NSLock/OSAllocatedUnfairLock/Mutex) in its body or a '// unchecked-sendable-justification: <reason>' comment."
            )

# Rule 63: Required-Reason API Cross-Check against PrivacyInfo.xcprivacy (Gate C — App Store ITMS-91053)
# Verifies that UserDefaults, FileTimestamp, and DiskSpace required-reason API usage in each target
# is backed by a matching category + non-empty reason list in that target's PrivacyInfo.xcprivacy.
r63_api_detectors = [
    (
        "NSPrivacyAccessedAPICategoryUserDefaults",
        re.compile(r"\bUserDefaults\b|@AppStorage\b"),
        "CA92.1",
    ),
    (
        "NSPrivacyAccessedAPICategoryFileTimestamp",
        re.compile(r"\.(?:contentModificationDateKey|creationDateKey|fileModificationDate|fileCreationDate)\b|FileAttributeKey\.(?:modificationDate|creationDate)\b"),
        "C617.1",
    ),
    (
        "NSPrivacyAccessedAPICategoryDiskSpace",
        re.compile(r"\.(?:volumeAvailableCapacityKey|volumeAvailableCapacityForImportantUsageKey|volumeAvailableCapacityForOpportunisticUsageKey|volumeTotalCapacityKey|systemFreeSize|systemSize)\b"),
        "E174.1",
    ),
]
target_source_sets = {
    "ReaderPodApp": app_swift_files + core_swift_files + shaders_swift_files,
    "ShareExtension": ext_swift_files + core_swift_files,
}
for target_name, source_files in target_source_sets.items():
    if target_name not in privacy_manifests_parsed:
        continue
    manifest_path, manifest_doc = privacy_manifests_parsed[target_name]
    declared_map = {}
    for entry in (manifest_doc.get("NSPrivacyAccessedAPITypes") or []):
        if isinstance(entry, dict) and isinstance(entry.get("NSPrivacyAccessedAPIType"), str):
            reasons = entry.get("NSPrivacyAccessedAPITypeReasons")
            if isinstance(reasons, list) and any(isinstance(r, str) and r.strip() for r in reasons):
                declared_map[entry["NSPrivacyAccessedAPIType"]] = reasons
    stripped_target_code = "\n".join(
        "\n".join(_strip_swift_lines(open(p, encoding="utf-8").readlines()))
        for p in source_files
    )
    for category, detector_re, example_reason in r63_api_detectors:
        if detector_re.search(stripped_target_code) and category not in declared_map:
            emit(
                "REQUIRE_REQUIRED_REASON_API_DECLARATIONS",
                manifest_path,
                1,
                f"{target_name} uses APIs requiring {category} (e.g. {example_reason}), but {os.path.relpath(manifest_path, root_dir)} does not declare it."
            )

# Rule 64: Module Dependency Direction Guard (Gate C — Clean Layering)
# ReaderPodCore MUST remain platform-agnostic domain/persistence/networking/audio logic (no SwiftUI/UIKit/WebKit/App imports).
# ReaderPodShaders MUST never reach upward into ReaderPodApp or ShareExtension.
r64_core_forbidden_import_re = re.compile(
    r"^\s*(?:@\w+\s+)*import\s+(?:SwiftUI|UIKit|AppKit|WebKit|WidgetKit|ReaderPodApp|ReaderPodShaders|ShareExtension)\b"
)
r64_shaders_forbidden_import_re = re.compile(
    r"^\s*(?:@\w+\s+)*import\s+(?:ReaderPodApp|ShareExtension)\b"
)
for path in core_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    for idx, code in enumerate(code_lines):
        if r64_core_forbidden_import_re.match(code):
            emit(
                "NO_UPWARD_OR_UI_IMPORT_IN_CORE",
                path,
                idx + 1,
                f"ReaderPodCore must remain UI/App-independent; forbidden import: {code.strip()}"
            )
for path in shaders_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    for idx, code in enumerate(code_lines):
        if r64_shaders_forbidden_import_re.match(code):
            emit(
                "NO_UPWARD_OR_UI_IMPORT_IN_CORE",
                path,
                idx + 1,
                f"ReaderPodShaders must not import app/extension targets: {code.strip()}"
            )

# Rule 65: ShareExtension Extension-Safe API Guard (Gate C — APPLICATION_EXTENSION_API_ONLY)
# ShareExtension must never call UIApplication.shared, UIWindowScene, responder-chain UIApplication casts,
# or reach upward into ReaderPodApp.
r65_ext_unsafe_re = re.compile(
    r"\bUIApplication\.shared\b|\bUIWindowScene\b|as\?\s*UIApplication\b|^\s*(?:@\w+\s+)*import\s+ReaderPodApp\b"
)
for path in ext_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    for idx, code in enumerate(code_lines):
        m = r65_ext_unsafe_re.search(code)
        if m:
            emit(
                "NO_EXTENSION_UNSAFE_API_IN_SHARE_EXTENSION",
                path,
                idx + 1,
                f"ShareExtension builds with APPLICATION_EXTENSION_API_ONLY=YES and must not use extension-unsafe API or upward app import: {m.group(0).strip()}"
            )

def _strip_comments_keep_strings(lines):
    """Strip Swift // and nested /* ... */ comments while keeping string literal contents intact."""
    out = []
    block_depth = 0
    in_string = False
    for raw in lines:
        i = 0
        n = len(raw)
        buf = []
        while i < n:
            ch = raw[i]
            nxt = raw[i + 1] if i + 1 < n else ""
            if block_depth > 0:
                if ch == "/" and nxt == "*":
                    block_depth += 1
                    i += 2
                elif ch == "*" and nxt == "/":
                    block_depth -= 1
                    i += 2
                else:
                    i += 1
                continue
            if in_string:
                buf.append(ch)
                if ch == "\\" and i + 1 < n:
                    buf.append(raw[i + 1])
                    i += 2
                    continue
                if ch == '"':
                    in_string = False
                i += 1
                continue
            if ch == "/" and nxt == "/":
                break
            if ch == "/" and nxt == "*":
                block_depth += 1
                i += 2
                continue
            if ch == '"':
                in_string = True
                buf.append(ch)
                i += 1
                continue
            buf.append(ch)
            i += 1
        out.append("".join(buf))
    return out

import datetime as _dt
_guard_date_env = os.environ.get("READERPOD_GUARD_DATE", "").strip()
_guard_today = _dt.date.fromisoformat(_guard_date_env) if _guard_date_env else _dt.date.today()

# Rule 67: Native First / OSS Second Duplicate Parser Guard (ADR-0031, Issue #31)
# Blocks introducing duplicate hand-rolled ZIP/EPUB binary archive parsers, duplicate Swift XML/RSS/Atom
# feed parsers, hand-rolled MIME parsers, or regex HTML-to-Markdown converters in production Swift targets.
# Dated temporary debt exceptions exist ONLY for tracked legacy files (fail closed automatically on expiry).
r67_zip_debt = {
    "ios/Apps/ReaderPodApp/Services/FileImportParsers.swift": ("#50", "@task5-file-import", "2027-02-28"),
}
r67_xml_debt = {
    "ios/Apps/ReaderPodApp/Services/RSSFeedFetcher.swift": ("#49", "@task1-reliability", "2027-02-28"),
    "ios/Apps/ReaderPodApp/Services/FileImportParsers.swift": ("#50", "@task5-file-import", "2027-02-28"),
    "ios/Apps/ReaderPodApp/Services/LiveWebArticleExtractor.swift": ("#38", "@task1-reliability", "2027-02-28"),
}
r67_zip_re = re.compile(
    r"\b(?:0x04034b50|0x06054b50|0x02014b50|MinimalZIPArchive|ZipArchiveParser|EPUBArchiveReader)\b",
    re.I,
)
r67_xml_delegate_re = re.compile(r"\bXMLParserDelegate\b")
r67_strong_feed_tag_re = re.compile(r'"(?:channel|rss|pubDate|enclosure|content:encoded)"', re.I)
r67_rss_item_re = re.compile(r'"item"', re.I)
r67_rss_companion_re = re.compile(r'"(?:pubDate|channel|rss|enclosure|guid)"', re.I)
r67_atom_entry_re = re.compile(r'"entry"', re.I)
r67_atom_companion_re = re.compile(r'"(?:feed|published|updated|summary)"', re.I)
r67_regex_feed_re = re.compile(r"<(?:item|entry|channel)\b[^>]*>.*?</(?:item|entry|channel)>", re.I)
r67_mime_re = re.compile(
    r"\b(?:parseRawMime|parseMimeHeaders|decodeQuotedPrintable|QuotedPrintableDecoder|MultipartMimeParser)\b"
)
r67_html_md_re = re.compile(
    r"\b(?:func\s+(?:htmlToMarkdown|convertHTMLToMarkdown|convertHtmlToMarkdown)|(?:struct|enum|class)\s+HTMLToMarkdown\w*)\b"
)

# Rule 68: Direct Paid AI / Extraction / Media Host Bypass Guard (ADR-0031, Gate C/D)
r68_paid_host_re = re.compile(
    r"https?://(?:api\.openai\.com|api\.anthropic\.com|generativelanguage\.googleapis\.com|"
    r"api\.firecrawl\.dev|api\.elevenlabs\.io|api\.deepgram\.com|api\.groq\.com|api\.fish\.audio)\b",
    re.I,
)

# Rule 69: Dead Legacy Custom Tab Bar Reintroduction Guard (ADR-0031, Issue #31)
r69_dead_tabbar_re = re.compile(
    r"\b(?:struct\s+BorderlessTabBar|readerPodTabPillGlass|readerPodHorizontalGlassLens|horizontalGlassLens)\b"
)

# Rule 70: Liquid Glass Interactive Hit-Testing Guard (iOS 26/27 UIPlatformGlassInteractionView)
# Interactive Liquid Glass inside Button/Menu/ShareLink labels or multi-control containers steals
# touches on iOS 26/27. Always default readerPodGlass* to interactive: false and use ButtonStyle
# (.readerPodGlassCircle / .readerPodGlassCapsule) or non-interactive glass chrome instead.
r70_interactive_wrapper_re = re.compile(
    r"\.readerPodGlass(?:Circle|Capsule|RoundedRect)\s*\([^)]*\binteractive\s*:\s*true\b"
)
r70_raw_interactive_glass_re = re.compile(
    r"\.glassEffect\s*\([^)]*\.interactive\s*\("
)
r70_default_interactive_true_re = re.compile(
    r"func\s+readerPodGlass(?:Circle|Capsule|RoundedRect)\s*\([^)]*\binteractive\s*:\s*Bool\s*=\s*true\b"
)

for path in all_prod_swift_files:
    rel_path = os.path.relpath(path, root_dir).replace("\\", "/")
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    comment_stripped = _strip_comments_keep_strings(raw_lines)

    # 67a: Duplicate ZIP/EPUB binary archive parser
    for idx, code in enumerate(code_lines, 1):
        m = r67_zip_re.search(code)
        if m:
            debt = r67_zip_debt.get(rel_path)
            if debt is None:
                emit(
                    "NATIVE_FIRST_NO_DUPLICATE_PARSER",
                    path,
                    idx,
                    f"Native First / OSS Second (ADR-0031): Do not introduce a hand-rolled ZIP/EPUB parser (`{m.group(0)}`); adopt a mature ZIP library (tracked under #50)."
                )
            elif _guard_today > _dt.date.fromisoformat(debt[2]):
                emit(
                    "NATIVE_FIRST_NO_DUPLICATE_PARSER",
                    path,
                    idx,
                    f"Temporary ZIP parser debt in {rel_path} ({debt[0]}, owner {debt[1]}) EXPIRED on {debt[2]}."
                )
            break

    # 67b: Duplicate RSS/Atom feed XML parser (Apple Foundation.XMLParser for EPUB OPF <manifest><item/> / XHTML is allowed)
    xml_hit = None
    cs_blob = "\n".join(comment_stripped)
    has_feed_signals = bool(
        r67_strong_feed_tag_re.search(cs_blob)
        or (r67_rss_item_re.search(cs_blob) and r67_rss_companion_re.search(cs_blob))
        or (r67_atom_entry_re.search(cs_blob) and r67_atom_companion_re.search(cs_blob))
    )
    for idx, (code, cs) in enumerate(zip(code_lines, comment_stripped), 1):
        if r67_regex_feed_re.search(cs) or (has_feed_signals and r67_xml_delegate_re.search(code)):
            xml_hit = idx
            break
    if xml_hit is not None:
        debt = r67_xml_debt.get(rel_path)
        if debt is None:
            emit(
                "NATIVE_FIRST_NO_DUPLICATE_PARSER",
                path,
                xml_hit,
                "Native First / OSS Second (ADR-0031 / ADR-0038): Do not introduce a duplicate RSS/Atom XML feed parser in Swift; consume Edge canonical feedsmith SSOT."
            )
        elif _guard_today > _dt.date.fromisoformat(debt[2]):
            emit(
                "NATIVE_FIRST_NO_DUPLICATE_PARSER",
                path,
                xml_hit,
                f"Temporary RSS/Atom XML parser debt in {rel_path} ({debt[0]}, owner {debt[1]}) EXPIRED on {debt[2]}."
            )

    # 67c & 67d: Hand-rolled MIME email parser or regex HTML-to-Markdown converter (zero debt)
    for idx, code in enumerate(code_lines, 1):
        m_mime = r67_mime_re.search(code)
        if m_mime:
            emit(
                "NATIVE_FIRST_NO_DUPLICATE_PARSER",
                path,
                idx,
                f"Native First / OSS Second (ADR-0038): Hand-rolled MIME parser `{m_mime.group(0)}` is forbidden on iOS; Edge postal-mime is SSOT."
            )
        m_md = r67_html_md_re.search(code)
        if m_md:
            emit(
                "NATIVE_FIRST_NO_DUPLICATE_PARSER",
                path,
                idx,
                f"Native First / OSS Second (ADR-0019 / ADR-0031): Duplicate HTML-to-Markdown converter `{m_md.group(0)}` is forbidden on iOS; Edge defuddle/full is SSOT."
            )

    # 68: Direct paid AI/extraction/media API call bypassing Edge Gateway
    for idx, cs in enumerate(comment_stripped, 1):
        m_paid = r68_paid_host_re.search(cs)
        if m_paid:
            emit(
                "NO_DIRECT_PAID_OR_AI_BYPASS",
                path,
                idx,
                f"Direct paid third-party AI/extraction/media API call `{m_paid.group(0)}` is forbidden on iOS; route through Cloudflare Edge Gateway (`LiveServicesManager.apiBaseURL`) so quota/cost controls cannot be bypassed."
            )

    # 69: Reintroduction of removed legacy custom tab bar shims
    for idx, code in enumerate(code_lines, 1):
        m_dead = r69_dead_tabbar_re.search(code)
        if m_dead:
            emit(
                "NO_DEAD_CUSTOM_TABBAR_REINTRODUCTION",
                path,
                idx,
                f"Removed legacy custom tab bar symbol `{m_dead.group(0)}` must not be reintroduced; iPhone navigation uses native SwiftUI TabView + Tab(...)."
            )

    # 70: Liquid Glass interactive hit-testing guard
    is_glass_modifiers_file = rel_path.endswith("DesignSystem/LiquidGlassModifiers.swift")
    for idx, code in enumerate(code_lines, 1):
        if is_glass_modifiers_file:
            if r70_default_interactive_true_re.search(code):
                emit(
                    "NO_INTERACTIVE_GLASS_IN_CONTROL",
                    path,
                    idx,
                    "readerPodGlassCircle/Capsule/RoundedRect must default to `interactive: false` so decorative glass inside Button/Menu/ShareLink labels or containers never steals touches on iOS 26/27."
                )
        else:
            if r70_interactive_wrapper_re.search(code):
                emit(
                    "NO_INTERACTIVE_GLASS_IN_CONTROL",
                    path,
                    idx,
                    "Do not pass `interactive: true` to `.readerPodGlassCircle/.readerPodGlassCapsule/.readerPodGlassRoundedRect` inside controls or multi-control containers — iOS 26/27 interactive glass mounts a touch-intercepting view and drops taps. Use `.buttonStyle(.readerPodGlassCircle)` / `.buttonStyle(.readerPodGlassCapsule)` or `interactive: false`."
                )
            elif r70_raw_interactive_glass_re.search(code):
                emit(
                    "NO_INTERACTIVE_GLASS_IN_CONTROL",
                    path,
                    idx,
                    "Do not call `.glassEffect(.regular.interactive(), ...)` directly outside LiquidGlassModifiers.swift; use `.buttonStyle(.readerPodGlassCircle)` / `.buttonStyle(.readerPodGlassCapsule)` or non-interactive glass chrome."
                )
# Rule 72: Permanent D9 Zero-Hardcoding Feed / Writer Directory Guard
# Forbids reintroducing static publication/writer catalogs (`feed-directory-v1.json`, `DiscoverWritersCatalog`,
# `bundledFallbackDirectory`, `bundledFallbackStarterPacks`, `FeedDirectoryBundleDTO`, `AuthorDirectory.curatedSeeds`,
# or static hardcoded publication arrays in `ios/Apps/` or `feed-directory-config.json`).
for banned_pattern in (
    f"{os.path.join(root_dir, 'ios')}/**/feed-directory-v1.json",
    f"{os.path.join(root_dir, 'shared')}/**/feed-directory-v1.json",
):
    for banned_json in sorted(glob.glob(banned_pattern, recursive=True)):
        emit(
            "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
            banned_json,
            1,
            "Legacy hardcoded static publication directory `feed-directory-v1.json` is permanently banned (AGENTS.md D9); consume live `/v1/feeds/directory` + Application Support last-refresh disk cache."
        )

ios_config_json = os.path.join(app_dir, "Resources", "feed-directory-config.json")
if os.path.exists(ios_config_json):
    try:
        cfg_raw = open(ios_config_json, encoding="utf-8").read()
        cfg_doc = json.loads(cfg_raw)
        for forbidden_key in ("items", "writers", "starter_packs", "item_ids"):
            if forbidden_key in cfg_doc:
                emit(
                    "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
                    ios_config_json,
                    1,
                    f"feed-directory-config.json must be pure structural (route_builders only); forbidden key '{forbidden_key}' detected (AGENTS.md D9)."
                )
        if '"feed_url"' in cfg_raw or '"item_ids"' in cfg_raw or '"sparkles"' in cfg_raw:
            emit(
                "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
                ios_config_json,
                1,
                "feed-directory-config.json must contain ZERO hardcoded feed_url, item_ids, or sparkles references (AGENTS.md D9)."
            )
    except Exception as exc:
        emit(
            "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
            ios_config_json,
            1,
            f"feed-directory-config.json failed JSON validation: {exc}"
        )

r72_banned_app_symbols_re = re.compile(
    r"\b(?:DiscoverWritersCatalog|bundledFallbackDirectory|bundledFallbackStarterPacks|FeedDirectoryBundleDTO|curatedSeedProfile)\b"
)
r72_curated_seeds_decl_re = re.compile(r"\b(?:let|var)\s+curatedSeeds\b")
r72_static_item_ctor_re = re.compile(r"\bFeedDirectoryItemDTO\s*\(")
for path in app_swift_files + ext_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    static_item_hits = []
    for idx, (raw, code) in enumerate(zip(raw_lines, code_lines), 1):
        stripped = raw.strip()
        if stripped.startswith("//"):
            continue
        m_sym = r72_banned_app_symbols_re.search(code)
        if m_sym:
            emit(
                "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
                path,
                idx,
                f"Banned hardcoded static directory/catalog symbol `{m_sym.group(0)}`; feed & writer discovery must be 100% live Edge-backed with honest offline disk cache (AGENTS.md D9)."
            )
        if r72_curated_seeds_decl_re.search(code):
            emit(
                "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
                path,
                idx,
                "Hardcoded `curatedSeeds` author table is forbidden in iOS app targets; populate AuthorRegistryCacheStore strictly from live backend responses (AGENTS.md D9)."
            )
        if "feed-directory-v1" in raw:
            emit(
                "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
                path,
                idx,
                "References to removed `feed-directory-v1` static catalog are forbidden (AGENTS.md D9)."
            )
        if r72_static_item_ctor_re.search(code):
            static_item_hits.append(idx)
    if len(static_item_hits) >= 3:
        emit(
            "NO_STATIC_FEED_OR_WRITER_DIRECTORY",
            path,
            static_item_hits[0],
            f"Detected {len(static_item_hits)} hardcoded FeedDirectoryItemDTO literals in production app file; static publication catalogs are forbidden (AGENTS.md D9)."
        )

# Rule 73: TOAST_MUST_SUPPORT_SWIPE_DISMISS — every bottom dark toast surface and Toast View primitive
# under ReaderPodApp MUST wire the canonical `.toastSwipeToDismiss(` modifier so users can always
# swipe down 1:1 to dismiss (unless explicitly annotated `// toast-non-dismissible-loading:` for
# transient in-flight progress indicators).
r73_toast_view_decl_re = re.compile(r"\bstruct\s+([A-Za-z0-9_]*Toast[A-Za-z0-9_]*)\s*:\s*[^{]*\bView\b")
r73_type_boundary_re = re.compile(r"^\s*(?:(?:public|internal|private|fileprivate|final)\s+)*(?:struct|class|enum|actor|extension)\b")
for path in app_swift_files:
    base = os.path.basename(path)
    if base in ("DesignTokens.swift", "ToastSwipeDismiss.swift"):
        continue
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    reported_lines = set()

    # Check A: Every `DesignTokens.Colors.toastSurface(` usage must wire `.toastSwipeToDismiss(` in its enclosing toast block.
    for idx, (raw, code) in enumerate(zip(raw_lines, code_lines), 1):
        if "DesignTokens.Colors.toastSurface(" not in code:
            continue
        start_i = max(0, idx - 26)
        for scan_i in range(idx - 2, start_i - 1, -1):
            if r73_type_boundary_re.match(code_lines[scan_i]):
                start_i = scan_i
                break
        end_i = min(len(raw_lines), idx + 45)
        for scan_i in range(idx, end_i):
            if r73_type_boundary_re.match(code_lines[scan_i]):
                end_i = scan_i
                break
        window_raw = "".join(raw_lines[start_i:end_i])
        window_code = "".join(code_lines[start_i:end_i])
        if "// toast-non-dismissible-loading:" in window_raw:
            continue
        if ".toastSwipeToDismiss(" not in window_code:
            reported_lines.add(idx)
            emit(
                "TOAST_MUST_SUPPORT_SWIPE_DISMISS",
                path,
                idx,
                "Toast surface (`DesignTokens.Colors.toastSurface`) must wire `.toastSwipeToDismiss(...)` (or annotate pure in-flight progress indicators with `// toast-non-dismissible-loading:`)."
            )

    # Check B: Every custom `*Toast*` SwiftUI `View` struct (including dark/tap-only banners) must wire `.toastSwipeToDismiss(`.
    i = 0
    while i < len(raw_lines):
        m_toast = r73_toast_view_decl_re.search(code_lines[i])
        if not m_toast:
            i += 1
            continue
        struct_name = m_toast.group(1)
        start_line = i + 1
        depth = 0
        opened = False
        j = i
        while j < len(raw_lines):
            depth += code_lines[j].count("{") - code_lines[j].count("}")
            if "{" in code_lines[j]:
                opened = True
            if opened and depth <= 0:
                break
            j += 1
        end_idx = min(len(raw_lines), j + 1)
        block_raw = "".join(raw_lines[i:end_idx])
        block_code = "".join(code_lines[i:end_idx])
        already_flagged = any(start_line <= ln <= end_idx for ln in reported_lines)
        if not already_flagged and "// toast-non-dismissible-loading:" not in block_raw and ".toastSwipeToDismiss(" not in block_code:
            emit(
                "TOAST_MUST_SUPPORT_SWIPE_DISMISS",
                path,
                start_line,
                f"Toast view `{struct_name}` must wire `.toastSwipeToDismiss(...)` instead of tap-only or non-swipeable dismissal."
            )
        i = end_idx

# Rule 74: NO_CONDITIONAL_TOOLBAR_ITEM_GROUP — on iOS 26/27 Liquid Glass, conditional `if`/`switch`
# branches or `Menu(..., primaryAction:)` inside a `ToolbarItemGroup` trigger SwiftUI/UIKit
# `UIBarButtonItemGroup` slot-recycling and hit-target misrouting (e.g., first tap on Translate
# firing adjacent Save-to-Queue bookmark toast). Keep conditional toolbar actions in independent
# top-level `ToolbarItem`s with explicit `.id(...)`, and never pack `Menu(..., primaryAction:)`
# inside a `ToolbarItemGroup`.
r74_group_re = re.compile(r"\bToolbarItemGroup\b")
r74_top_cond_re = re.compile(r"^\s*(?:if|switch)\b")
r74_primary_action_re = re.compile(r"\bprimaryAction\s*:")
for path in app_swift_files:
    raw_lines = open(path, encoding="utf-8").readlines()
    code_lines = _strip_swift_lines(raw_lines)
    i = 0
    while i < len(raw_lines):
        if not r74_group_re.search(code_lines[i]):
            i += 1
            continue
        group_start = i + 1
        depth = 0
        opened = False
        j = i
        while j < len(raw_lines):
            line_code = code_lines[j]
            line_raw = raw_lines[j]
            # Check conditional branches that sit directly inside the ToolbarItemGroup body (depth == 1)
            # before opening nested closures/views, excluding compiler directives (`#if`).
            if opened and depth == 1:
                stripped_raw = line_raw.lstrip()
                if not stripped_raw.startswith("#") and r74_top_cond_re.match(line_code):
                    emit(
                        "NO_CONDITIONAL_TOOLBAR_ITEM_GROUP",
                        path,
                        j + 1,
                        "Conditional `if`/`switch` inside `ToolbarItemGroup` causes iOS 26/27 Liquid Glass toolbar slot recycling and wrong-button taps; move conditions outside into separate `ToolbarItem`s with explicit `.id(...)`."
                    )
            if opened and depth >= 1 and r74_primary_action_re.search(line_code):
                emit(
                    "NO_CONDITIONAL_TOOLBAR_ITEM_GROUP",
                    path,
                    j + 1,
                    "`Menu(..., primaryAction:)` inside `ToolbarItemGroup` causes iOS 26/27 Liquid Glass gesture/hit-target collisions with sibling buttons; place it in its own dedicated `ToolbarItem`."
                )
            depth += line_code.count("{") - line_code.count("}")
            if "{" in line_code:
                opened = True
            if opened and depth <= 0:
                break
            j += 1
        i = max(i + 1, j + 1)
PYEOF
)

# Rule 66: NO_SPARKLES_AI_SLOP — permanently ban the generic four-pointed `sparkles` SF Symbol across iOS app UI.
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  file_path="${hit%%:*}"
  rest="${hit#*:}"
  line_num="${rest%%:*}"
  echo "::error file=${file_path},line=${line_num}::[NO_SPARKLES_AI_SLOP] Do not use the generic 'sparkles' SF Symbol; use domain-specific editorial icons (e.g. text.alignleft, bubble.left, flame)."
  violations=$((violations + 1))
done < <(grep -rnE '"sparkles"' "${ALL_IOS_DIRS[@]}" || true)

# Rule 71: NO_MISANCHORED_CONFIRMATION_DIALOG — on iOS 26+, `.confirmationDialog` on an outer container renders as a floating mis-anchored Liquid Glass popover.
# Binary destructive/account confirmations MUST use centered native `.alert(...)`; genuine multi-option button-anchored menus must carry `// confirmation-dialog-anchored-menu:`.
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  file_path="${hit%%:*}"
  rest="${hit#*:}"
  line_num="${rest%%:*}"
  prev_line=""
  if [[ "$line_num" -gt 1 ]]; then
    prev_line="$(sed -n "$((line_num - 1))p" "$file_path" || true)"
  fi
  if [[ "$hit" != *"confirmation-dialog-anchored-menu:"* && "$prev_line" != *"confirmation-dialog-anchored-menu:"* ]]; then
    echo "::error file=${file_path},line=${line_num}::[NO_MISANCHORED_CONFIRMATION_DIALOG] Use centered native .alert(...) for binary confirmations on iOS 26+ (or annotate button-anchored multi-choice menus with '// confirmation-dialog-anchored-menu:')."
    violations=$((violations + 1))
  fi
done < <(grep -rnE '\.confirmationDialog\(' "${ALL_IOS_DIRS[@]}" || true)

file_count="$(find "${ALL_IOS_DIRS[@]}" -name "*.swift" | wc -l | tr -d ' ')"
echo "ReaderPod 2026 iOS Architecture, UX, Billing & Security Guard checked ${file_count} Swift files (74 rules)."
if [[ "$violations" -gt 0 ]]; then
  echo "FAILED: $violations violation(s) found."
  exit 1
fi

echo "PASS: 0 layout-stability / hit-target / billing / security / App Store compliance violations."
