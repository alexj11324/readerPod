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
/// is 100% deterministic and unit-testable in `ReaderPodCoreTests`.
public protocol FeatureFlagRemoteProvider: Sendable {
    func rawFlagValue(forKey key: String) -> FeatureFlagValue?
}

/// Pure, thread-safe evaluator combining local overrides, remote PostHog values,
/// and fail-safe local defaults.
public struct FeatureFlagEvaluator: Sendable {
    private let provider: (any FeatureFlagRemoteProvider)?
    private let overrides: [ReaderPodFeatureFlag: Bool]

    public init(
        provider: (any FeatureFlagRemoteProvider)? = nil,
        overrides: [ReaderPodFeatureFlag: Bool] = [:]
    ) {
        self.provider = provider
        self.overrides = overrides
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
}
