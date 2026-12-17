import Foundation
import Security

/// Deterministic startup decision for reconciling iOS Keychain auth persistence across
/// fresh installs, uninstall/reinstall cycles, and in-place app upgrades.
public enum InstallSessionResetDecision: Equatable, Sendable {
    /// The install sentinel is already set in `UserDefaults`; preserve existing sessions.
    case preserveSession
    /// Pre-sentinel ReaderPod `UserDefaults` keys exist (in-place upgrade from an earlier build);
    /// record the sentinel without touching Keychain or logging the user out.
    case preserveSessionAndMarkSentinel
    /// Both the install sentinel and all legacy ReaderPod `UserDefaults` keys are absent
    /// (or a prior fresh-install purge was deferred while the device was locked); purge stale
    /// Keychain auth/integration items before initializing auth SDKs.
    case purgeStaleKeychainSession
}

/// Classification of a single `SecItemDelete` `OSStatus` result during install-reset cleanup.
public enum KeychainPurgeStatus: Equatable, Sendable {
    /// Items were deleted (`errSecSuccess`) or none existed (`errSecItemNotFound`).
    case cleared
    /// Keychain was inaccessible because the device was locked (`errSecInteractionNotAllowed`).
    case deferredDeviceLocked
    /// Explicit Data Protection Keychain query is unavailable in an unentitled host environment
    /// (`errSecMissingEntitlement` on macOS/test processes).
    case unsupportedInEnvironment
    /// Unexpected Security framework error.
    case failed(OSStatus)
}

/// Result of a single Keychain purge query for diagnostics and test verification.
public struct KeychainPurgeAttempt: Equatable, Sendable {
    public let service: String
    public let isDataProtectionQuery: Bool
    public let status: OSStatus
    public let classification: KeychainPurgeStatus

    public init(
        service: String,
        isDataProtectionQuery: Bool,
        status: OSStatus,
        classification: KeychainPurgeStatus
    ) {
        self.service = service
        self.isDataProtectionQuery = isDataProtectionQuery
        self.status = status
        self.classification = classification
    }
}

/// Pure, `Sendable` policy that detects fresh installs / uninstall+reinstalls via `UserDefaults`
/// (which iOS wipes on uninstall) so orphaned iOS Keychain sessions (which iOS preserves across
/// uninstall/reinstall) are purged synchronously BEFORE `Clerk.configure(publishableKey:)` hydrates them.
///
/// In-place upgrades from pre-sentinel builds are protected by checking real ReaderPod
/// `UserDefaults.standard` keys that previous builds persist on launch/sign-in.
public enum InstallSessionResetPolicy: Sendable {
    /// Written to `UserDefaults.standard` once this installation has been reconciled.
    public static let installSentinelKey = "readerpod.app.installSentinel.v1"

    /// Written only if a fresh-install Keychain purge could not complete (e.g. prewarming while
    /// locked) so the next unlocked launch retries even if other `UserDefaults` keys were written.
    public static let pendingInstallPurgeKey = "readerpod.app.pendingInstallPurge.v1"

    /// `kSecAttrService` used by `IntegrationCredentialStore` for Gmail/Notion/Readwise secrets.
    public static let integrationKeychainService = "app.readerpod.integrations"

    /// Real `UserDefaults.standard` keys written by pre-sentinel ReaderPod builds
    /// (`ReaderPodAppStore`, `LiveServicesManager`, `AudioPlayerController`, `LanguagePreferences`,
    /// `CoreSpotlightIndexService`, `OnboardingPostCarouselFlow`, appearance & cache stores).
    /// Presence of any key proves an in-place upgrade rather than an uninstall+reinstall.
    public static let legacyPreSentinelKeys: [String] = [
        // ReaderPodAppStore core lifecycle & auth/onboarding keys
        "readerpod.hasCompletedOnboarding",
        "readerpod.seedVersion",
        "readerpod.forwarding.inboxAlias",
        "readerpod.account.email",
        "readerpod.telemetry.opted_out",
        "readerpod.onboarding.useCases",
        // ReaderPodAppStore persisted user data & library preferences
        "readerpod.persisted.subscriptions.v1",
        "readerpod.persisted.annotations.v1",
        "readerpod.persisted.languagePreferences.v1",
        "readerpod.readingActivity.lastReadAt.v1",
        "readerpod.discover.dismissedTargets.v1",
        "readerpod.discover.personalizationEnabled",
        "readerpod.getStartedDismissed",
        "readerpod.hasEnabledSaveFromPhone",
        "readerpod.connections.kindleEmail",
        "readerpod.customize.startTab",
        "readerpod.library.previewStyle",
        "readerpod.library.queueSort",
        "readerpod.queue.hasManualOrder",
        // Appearance & reader typography preferences
        "readerpod.appearance.appTheme",
        "readerpod.appearance.darkInterfaceColor",
        "readerpod.appearance.lightInterfaceColor",
        "readerpod.appearance.readerTheme",
        "readerpod.reader.theme",
        "readerpod.reader.themeExplicitOverride",
        "readerpod.reader.fontFamily",
        "readerpod.reader.chineseFontFamily",
        "readerpod.reader.fontSize",
        "readerpod.reader.lineSpacing",
        "readerpod.reader.marginWidth",
        "readerpod.reader.defaultMode",
        "readerpod.reader.preferredTranslationLayout",
        // AudioPlayerController & customization preferences
        "readerpod.audio.playbackRate",
        "readerpod.audio.voice",
        "readerpod.audio.enhanceDialogue",
        "readerpod.audio.highlightActivePassage",
        "readerpod.customize.ttsAutoDetect",
        "readerpod.customize.headphoneDouble",
        "readerpod.customize.headphoneTriple",
        "readerpod.customize.keepScreenAwake",
        "readerpod.customize.pushEnabled",
        // LanguagePreferences & CoreSpotlight privacy settings
        "readerpod.lang.followsSystemLanguage.v1",
        "readerpod.lang.preferredReadingLanguage.v1",
        "readerpod.lang.folioSummaryLanguageMode.v1",
        "readerpod.privacy.spotlightIndexingEnabled",
        "readerpod.privacy.spotlightIncludePrivateContent",
        "readerpod.privacy.spotlightIndexedDomainID",
        // Integration metadata & legacy cache keys
        "readerpod.gmail.followedSendersJSON",
        "readerpod.gmail.lastSyncTimestamp",
        "readerpod.gmail.lastSyncCount",
        "readerpod.author_avatar_cache.v1",
        "readerpod.author_avatar_cache.v2",
        "readerpod.podcast_artwork_cache.v1",
        "readerpod.authorDirectory.cache.v2",
        "readerpod.liveTranslationCache.v1"
    ]

    /// Pure boolean evaluation helper for deterministic testing.
    public static func evaluate(
        hasInstallSentinel: Bool,
        hasPendingPurge: Bool = false,
        hasAnyLegacyKey: Bool
    ) -> InstallSessionResetDecision {
        if hasPendingPurge {
            return .purgeStaleKeychainSession
        }
        if hasInstallSentinel {
            return .preserveSession
        }
        if hasAnyLegacyKey {
            return .preserveSessionAndMarkSentinel
        }
        return .purgeStaleKeychainSession
    }

    /// Evaluates whether the current app launch should preserve sessions, mark an upgraded
    /// pre-sentinel installation, or purge stale Keychain items from a previous installation.
    public static func evaluate(defaults: UserDefaults) -> InstallSessionResetDecision {
        let hasPendingPurge = (defaults.object(forKey: pendingInstallPurgeKey) as? Bool) == true
        if hasPendingPurge {
            return .purgeStaleKeychainSession
        }
        let hasInstallSentinel = (defaults.object(forKey: installSentinelKey) as? Bool) == true
        if hasInstallSentinel {
            return .preserveSession
        }
        let hasAnyLegacyKey = legacyPreSentinelKeys.contains { key in
            defaults.object(forKey: key) != nil
        }
        return evaluate(
            hasInstallSentinel: false,
            hasPendingPurge: false,
            hasAnyLegacyKey: hasAnyLegacyKey
        )
    }

    /// Records that this installation has been reconciled and clears any pending purge retry flag.
    public static func markInstalled(in defaults: UserDefaults) {
        defaults.set(true, forKey: installSentinelKey)
        defaults.removeObject(forKey: pendingInstallPurgeKey)
    }

    /// Records that a fresh-install purge was deferred (e.g. device locked) and must retry next launch.
    public static func markPurgePending(in defaults: UserDefaults) {
        defaults.set(true, forKey: pendingInstallPurgeKey)
        defaults.removeObject(forKey: installSentinelKey)
    }

    /// Returns the exact non-empty `kSecAttrService` identifiers owned by ClerkKit and ReaderPod
    /// whose `kSecClassGenericPassword` entries should be deleted on fresh install / reinstall.
    ///
    /// - ClerkKit default (`Clerk.Options.KeychainConfig.service`): `Bundle.main.bundleIdentifier`
    /// - ClerkKit app-local fallback service: `"\(bundleIdentifier).clerk.app"`
    /// - ReaderPod integration store (`IntegrationCredentialStore`): `"app.readerpod.integrations"`
    public static func staleKeychainServices(bundleIdentifier: String?) -> [String] {
        var services: [String] = []
        if let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty {
            services.append(bundleID)
            services.append("\(bundleID).clerk.app")
        }
        if !services.contains(integrationKeychainService) {
            services.append(integrationKeychainService)
        }
        return services
    }

    /// Classifies a `SecItemDelete` `OSStatus` code.
    public static func classifySecItemDeleteStatus(
        _ status: OSStatus,
        isDataProtectionQuery: Bool
    ) -> KeychainPurgeStatus {
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return .cleared
        case errSecInteractionNotAllowed:
            return .deferredDeviceLocked
        case errSecMissingEntitlement where isDataProtectionQuery:
            return .unsupportedInEnvironment
        default:
            return .failed(status)
        }
    }

    /// Synchronously executes scoped `kSecClassGenericPassword` deletions for every Clerk and
    /// ReaderPod Keychain service across both the default Keychain query and the explicit
    /// Data Protection Keychain query (`kSecUseDataProtectionKeychain: true`).
    ///
    /// Returns `(allCleared, attempts)` where `allCleared` is `true` iff every query succeeded,
    /// reported `errSecItemNotFound`, or returned `errSecMissingEntitlement` on the explicit
    /// Data Protection query in an unentitled host environment.
    public static func purgeKeychainItems(
        bundleIdentifier: String?,
        delete: (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    ) -> (allCleared: Bool, attempts: [KeychainPurgeAttempt]) {
        let services = staleKeychainServices(bundleIdentifier: bundleIdentifier)
        var attempts: [KeychainPurgeAttempt] = []
        attempts.reserveCapacity(services.count * 2)
        var allCleared = true

        for service in services {
            let defaultQuery: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service
            ]
            let defaultStatus = delete(defaultQuery as CFDictionary)
            let defaultClassification = classifySecItemDeleteStatus(
                defaultStatus,
                isDataProtectionQuery: false
            )
            attempts.append(
                KeychainPurgeAttempt(
                    service: service,
                    isDataProtectionQuery: false,
                    status: defaultStatus,
                    classification: defaultClassification
                )
            )
            switch defaultClassification {
            case .cleared, .unsupportedInEnvironment:
                break
            case .deferredDeviceLocked, .failed:
                allCleared = false
            }

            let dataProtectionQuery: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecUseDataProtectionKeychain: true
            ]
            let dataProtectionStatus = delete(dataProtectionQuery as CFDictionary)
            let dataProtectionClassification = classifySecItemDeleteStatus(
                dataProtectionStatus,
                isDataProtectionQuery: true
            )
            attempts.append(
                KeychainPurgeAttempt(
                    service: service,
                    isDataProtectionQuery: true,
                    status: dataProtectionStatus,
                    classification: dataProtectionClassification
                )
            )
            switch dataProtectionClassification {
            case .cleared, .unsupportedInEnvironment:
                break
            case .deferredDeviceLocked, .failed:
                allCleared = false
            }
        }

        return (allCleared, attempts)
    }
}
