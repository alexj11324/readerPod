import Foundation

/// Remote-controllable feature flags and kill-switches backed by PostHog.
/// Every flag has a deterministic fail-safe local default so offline or
/// unconfigured builds degrade cleanly without crashing.
public enum ReaderPodFeatureFlag: String, CaseIterable, Sendable, Codable {
    /// PostHog remote kill-switch key retained as `"ai_coreader_enabled"` for backwards compatibility.
    case aiFolioEnabled = "ai_coreader_enabled"
    case bilingualTranslationEnabled = "bilingual_translation_enabled"
    case extractionApifyFallback = "extraction_apify_fallback"
    case liquidGlassChrome = "liquid_glass_chrome"
    case markdownFirstReader = "reader_markdown_first_enabled"
    /// Remote-controlled App Store native review prompt (`requestReview`) + JSON tuning payload.
    case inAppReviewPromptEnabled = "in_app_review_prompt_enabled"
    /// Remote-controlled random StoreKit 2 / RevenueCat promotional discount popup + JSON campaign payload.
    case promoPopupEnabled = "promo_popup_enabled"
    /// Remote-controlled UI visibility for importing libraries from external reading apps (Pocket, Instapaper, Readwise, etc.).
    case externalAppImportEnabled = "external_app_import_enabled"
    /// Remote-controlled App Store Offer Code / Redeem Code visibility across Paywall, Subscription Status, and Promo Popup.
    case offerCodeRedemptionEnabled = "offer_code_redemption_enabled"
    /// Remote-controlled Gmail OAuth newsletter sync visibility (kept off until Google CASA Tier 2 verification completes).
    case gmailNewsletterSyncEnabled = "gmail_newsletter_sync_enabled"
    /// Remote-controlled Export Data & note-app export UI visibility (Obsidian/Roam/Logseq/JSON/Markdown).
    case dataExportEnabled = "data_export_enabled"
    /// Remote-controlled Xiaomi MiMo TTS voice visibility (kept off while EDGE_MIMO_TTS_APPROVED is disabled).
    case mimoVoicesEnabled = "mimo_voices_enabled"
    /// Spec 011 (ADR-0957 / ADR-0564): switches iOS Feeds pull-to-refresh to pure cloud sync (0 client upstream scrapes).
    case feedsCloudSyncOnly = "feeds_cloud_sync_only"
    /// Spec 011 Phase 4 (ADR-0957 / ADR-0564): enables optional Pro single-source manual feed refresh with 15m server cooldown.
    case proManualFeedRefreshEnabled = "pro_manual_feed_refresh_enabled"

    /// Fail-safe local default used when PostHog is unconfigured, offline,
    /// or has not defined a remote value for this flag.
    public var defaultValue: Bool {
        switch self {
        case .aiFolioEnabled:
            return true
        case .bilingualTranslationEnabled:
            return true
        case .extractionApifyFallback:
            // Paid extraction fallback stays fail-closed unless explicitly enabled remotely.
            return false
        case .liquidGlassChrome:
            return true
        case .markdownFirstReader:
            return true
        case .inAppReviewPromptEnabled:
            return true
        case .promoPopupEnabled:
            // Separate discount popup stays off by default unless explicitly activated remotely in PostHog.
            return false
        case .externalAppImportEnabled:
            // External app library import UI stays hidden by default until explicitly enabled remotely.
            return false
        case .offerCodeRedemptionEnabled:
            return true
        case .gmailNewsletterSyncEnabled:
            // Restricted Google OAuth scope stays hidden until CASA verification completes.
            return false
        case .dataExportEnabled:
            // Export Data / Obsidian / Roam / Logseq UI stays hidden by default until re-enabled remotely.
            return false
        case .mimoVoicesEnabled:
            // Xiaomi MiMo voices stay hidden while server billing approval is off.
            return false
        case .feedsCloudSyncOnly:
            // Pure cloud-sync Feeds pull-to-refresh stays off until Phase 3 PostHog rollout.
            return false
        case .proManualFeedRefreshEnabled:
            // Pro manual single-source refresh stays off until Phase 4 rollout.
            return false
        }
    }
}

/// Typed representation of a raw remote feature-flag payload.
public enum FeatureFlagValue: Equatable, Sendable {
    case bool(Bool)
    case string(String)

    /// Resolves boolean and canonical string variants (`true`/`on`/`enabled`/`1` vs
    /// `false`/`off`/`disabled`/`0`). Returns `nil` for unrecognized payloads so the
    /// evaluator can fall back safely to `ReaderPodFeatureFlag.defaultValue`.
    public var resolvedBool: Bool? {
        switch self {
        case .bool(let value):
            return value
        case .string(let raw):
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "on", "enabled", "1":
                return true
            case "false", "off", "disabled", "0":
                return false
            default:
                return nil
            }
        }
    }
}

/// Abstraction over a remote feature-flag backend (e.g. PostHog SDK) so flag evaluation
/// and JSON remote-config payloads are 100% deterministic and unit-testable in `ReaderPodCoreTests`.
public protocol FeatureFlagRemoteProvider: Sendable {
    func rawFlagValue(forKey key: String) -> FeatureFlagValue?
    func rawPayloadData(forKey key: String) -> Data?
}

public extension FeatureFlagRemoteProvider {
    func rawPayloadData(forKey key: String) -> Data? {
        nil
    }
}

/// Pure, thread-safe evaluator combining local overrides, remote PostHog values/payloads,
/// and fail-safe local defaults.
public struct FeatureFlagEvaluator: Sendable {
    private let provider: (any FeatureFlagRemoteProvider)?
    private let overrides: [ReaderPodFeatureFlag: Bool]
    private let payloadOverrides: [ReaderPodFeatureFlag: Data]

    public init(
        provider: (any FeatureFlagRemoteProvider)? = nil,
        overrides: [ReaderPodFeatureFlag: Bool] = [:],
        payloadOverrides: [ReaderPodFeatureFlag: Data] = [:]
    ) {
        self.provider = provider
        self.overrides = overrides
        self.payloadOverrides = payloadOverrides
    }

    public func isEnabled(_ flag: ReaderPodFeatureFlag) -> Bool {
        if let override = overrides[flag] {
            return override
        }
        if let remoteValue = provider?.rawFlagValue(forKey: flag.rawValue)?.resolvedBool {
            return remoteValue
        }
        return flag.defaultValue
    }

    /// Decodes a typed JSON remote-config payload associated with a feature flag.
    /// Returns `nil` when no payload exists or decoding fails so callers always fall back safely.
    public func decodePayload<T: Decodable>(_ type: T.Type, for flag: ReaderPodFeatureFlag) -> T? {
        let data = payloadOverrides[flag] ?? provider?.rawPayloadData(forKey: flag.rawValue)
        guard let data, !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Safely bridges an untyped SDK payload (`Any?`, e.g. from `PostHogSDK.shared.getFeatureFlag(_:)`)
    /// into a `FeatureFlagValue`.
    public static func parseRemoteObject(_ object: Any?) -> FeatureFlagValue? {
        guard let object else { return nil }
        if let boolValue = object as? Bool {
            return .bool(boolValue)
        }
        if let stringValue = object as? String {
            return .string(stringValue)
        }
        return nil
    }

    /// Safely serializes an untyped PostHog feature-flag payload (`String`, `Data`, `Dictionary`, `Array`)
    /// into UTF-8 JSON `Data` for typed `Decodable` decoding.
    public static func serializePayloadObject(_ object: Any?) -> Data? {
        guard let object else { return nil }
        if let data = object as? Data {
            return data.isEmpty ? nil : data
        }
        if let string = object as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) != nil ? data : nil
        }
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [])
    }
}
