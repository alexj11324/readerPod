import Foundation
import Security
import Testing
@testable import ReaderPodCore

@Suite("InstallSessionResetPolicy")
struct InstallSessionResetPolicyTests {
    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "app.readerpod.tests.installReset.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func cleanupDefaults(_ defaults: UserDefaults, suiteName: String) {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Policy Evaluation

    @Test("Brand-new or post-uninstall empty UserDefaults triggers stale Keychain purge")
    func emptyDefaultsTriggersPurge() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { cleanupDefaults(defaults, suiteName: suiteName) }

        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .purgeStaleKeychainSession)
    }

    @Test("Normal subsequent launch with install sentinel preserves session")
    func sentinelTruePreservesSession() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { cleanupDefaults(defaults, suiteName: suiteName) }

        InstallSessionResetPolicy.markInstalled(in: defaults)
        #expect(defaults.bool(forKey: InstallSessionResetPolicy.installSentinelKey) == true)
        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .preserveSession)
    }

    @Test("Explicit false sentinel without legacy keys triggers stale Keychain purge")
    func sentinelFalseWithoutLegacyKeysTriggersPurge() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { cleanupDefaults(defaults, suiteName: suiteName) }

        defaults.set(false, forKey: InstallSessionResetPolicy.installSentinelKey)
        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .purgeStaleKeychainSession)
    }

    enum LegacyDefaultValue: Sendable {
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(String)
        case data(Data)

        func write(to defaults: UserDefaults, forKey key: String) {
            switch self {
            case .bool(let value):
                defaults.set(value, forKey: key)
            case .int(let value):
                defaults.set(value, forKey: key)
            case .double(let value):
                defaults.set(value, forKey: key)
            case .string(let value):
                defaults.set(value, forKey: key)
            case .data(let value):
                defaults.set(value, forKey: key)
            }
        }
    }

    @Test(
        "In-place upgrade from pre-sentinel build preserves session and marks sentinel",
        arguments: [
            ("readerpod.hasCompletedOnboarding", LegacyDefaultValue.bool(true)),
            ("readerpod.hasCompletedOnboarding", LegacyDefaultValue.bool(false)),
            ("readerpod.seedVersion", LegacyDefaultValue.int(5)),
            ("readerpod.forwarding.inboxAlias", LegacyDefaultValue.string("abc12345")),
            ("readerpod.account.email", LegacyDefaultValue.string("reader@example.com")),
            ("readerpod.telemetry.opted_out", LegacyDefaultValue.bool(true)),
            ("readerpod.audio.playbackRate", LegacyDefaultValue.double(1.3)),
            ("readerpod.reader.theme", LegacyDefaultValue.string("carbon")),
            ("readerpod.persisted.subscriptions.v1", LegacyDefaultValue.data(Data("[]".utf8))),
            ("readerpod.privacy.spotlightIndexingEnabled", LegacyDefaultValue.bool(true))
        ]
    )
    func inPlaceUpgradeWithLegacyKeyPreservesSession(legacyKey: String, value: LegacyDefaultValue) throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { cleanupDefaults(defaults, suiteName: suiteName) }

        value.write(to: defaults, forKey: legacyKey)
        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .preserveSessionAndMarkSentinel)

        InstallSessionResetPolicy.markInstalled(in: defaults)
        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .preserveSession)
    }

    @Test("Deferred locked purge retries even if app store subsequently wrote legacy keys")
    func deferredPendingPurgeRetriesNextLaunch() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { cleanupDefaults(defaults, suiteName: suiteName) }

        InstallSessionResetPolicy.markPurgePending(in: defaults)
        defaults.set(5, forKey: "readerpod.seedVersion")
        defaults.set("abc12345", forKey: "readerpod.forwarding.inboxAlias")

        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .purgeStaleKeychainSession)

        InstallSessionResetPolicy.markInstalled(in: defaults)
        #expect(defaults.object(forKey: InstallSessionResetPolicy.pendingInstallPurgeKey) == nil)
        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .preserveSession)
    }

    @Test("Unrelated non-ReaderPod UserDefaults keys do not falsely prevent fresh-install purge")
    func unrelatedKeysDoNotSuppressPurge() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { cleanupDefaults(defaults, suiteName: suiteName) }

        defaults.set("en_US", forKey: "AppleLocale")
        defaults.set(true, forKey: "NSConstraintBasedLayoutVisualizeMutuallyExclusiveConstraints")
        #expect(InstallSessionResetPolicy.evaluate(defaults: defaults) == .purgeStaleKeychainSession)
    }

    // MARK: - Keychain Query & OSStatus Handling

    @Test("Stale Keychain service scoping targets Clerk bundle, Clerk app-local, and integrations")
    func staleKeychainServicesScoping() {
        #expect(
            InstallSessionResetPolicy.staleKeychainServices(bundleIdentifier: "app.readerpod.ios") == [
                "app.readerpod.ios",
                "app.readerpod.ios.clerk.app",
                "app.readerpod.integrations"
            ]
        )
        #expect(
            InstallSessionResetPolicy.staleKeychainServices(bundleIdentifier: nil) == [
                "app.readerpod.integrations"
            ]
        )
        #expect(
            InstallSessionResetPolicy.staleKeychainServices(bundleIdentifier: "   ") == [
                "app.readerpod.integrations"
            ]
        )
    }

    @Test("purgeKeychainItems deletes both default and Data Protection generic-password queries per service")
    func purgeKeychainItemsQueriesAndSuccessStatuses() {
        var capturedQueries: [[String: Any]] = []
        let result = InstallSessionResetPolicy.purgeKeychainItems(
            bundleIdentifier: "app.readerpod.ios"
        ) { query in
            let dict = (query as NSDictionary) as? [String: Any] ?? [:]
            capturedQueries.append(dict)
            let isDataProtection = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
            return isDataProtection ? errSecItemNotFound : errSecSuccess
        }

        #expect(result.allCleared == true)
        #expect(result.attempts.count == 6)
        #expect(capturedQueries.count == 6)

        for query in capturedQueries {
            #expect((query[kSecClass as String] as? String) == (kSecClassGenericPassword as String))
            let service = query[kSecAttrService as String] as? String
            #expect(service != nil && !(service?.isEmpty ?? true))
        }

        let servicesDefault = capturedQueries
            .filter { ($0[kSecUseDataProtectionKeychain as String] as? Bool) != true }
            .compactMap { $0[kSecAttrService as String] as? String }
        let servicesDataProtection = capturedQueries
            .filter { ($0[kSecUseDataProtectionKeychain as String] as? Bool) == true }
            .compactMap { $0[kSecAttrService as String] as? String }

        #expect(servicesDefault == ["app.readerpod.ios", "app.readerpod.ios.clerk.app", "app.readerpod.integrations"])
        #expect(servicesDataProtection == ["app.readerpod.ios", "app.readerpod.ios.clerk.app", "app.readerpod.integrations"])
    }

    @Test("purgeKeychainItems treats errSecMissingEntitlement on Data Protection query as non-fatal")
    func purgeKeychainItemsHandlesUnentitledHost() {
        let result = InstallSessionResetPolicy.purgeKeychainItems(
            bundleIdentifier: "app.readerpod.ios"
        ) { query in
            let dict = (query as NSDictionary) as? [String: Any] ?? [:]
            let isDataProtection = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
            return isDataProtection ? errSecMissingEntitlement : errSecSuccess
        }

        #expect(result.allCleared == true)
        #expect(result.attempts.filter { $0.isDataProtectionQuery }.allSatisfy {
            $0.classification == .unsupportedInEnvironment
        })
    }

    @Test("purgeKeychainItems returns false when device is locked (errSecInteractionNotAllowed) or SecItemDelete fails")
    func purgeKeychainItemsFailsClosedOnLockedOrUnexpectedError() {
        let lockedResult = InstallSessionResetPolicy.purgeKeychainItems(
            bundleIdentifier: "app.readerpod.ios"
        ) { _ in
            errSecInteractionNotAllowed
        }
        #expect(lockedResult.allCleared == false)
        #expect(lockedResult.attempts.allSatisfy { $0.classification == .deferredDeviceLocked })

        let errorResult = InstallSessionResetPolicy.purgeKeychainItems(
            bundleIdentifier: "app.readerpod.ios"
        ) { _ in
            errSecParam
        }
        #expect(errorResult.allCleared == false)
        #expect(errorResult.attempts.allSatisfy { $0.classification == .failed(errSecParam) })
    }

    // MARK: - LiveServicesManager & App Contract Tests

    private static func iosRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ReaderPodCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ReaderPodCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
    }

    @Test("Contract: LiveServicesManager.configureIfNeeded evaluates InstallSessionResetPolicy and purges Keychain BEFORE Clerk.configure")
    func liveServicesManagerPurgesBeforeClerkConfigure() throws {
        let liveServicesURL = Self.iosRootURL()
            .appendingPathComponent("Apps/ReaderPodApp/Services/LiveServicesManager.swift")
        let source = try String(contentsOf: liveServicesURL, encoding: .utf8)

        let configureRange = try #require(
            source.range(of: "public static func configureIfNeeded()"),
            "LiveServicesManager.swift must define configureIfNeeded()"
        )
        let configureSlice = String(source[configureRange.lowerBound...])

        let policyEvalRange = try #require(
            configureSlice.range(of: "InstallSessionResetPolicy.evaluate(defaults: .standard)"),
            "configureIfNeeded() must evaluate InstallSessionResetPolicy before SDK configuration"
        )
        let purgeCaseRange = try #require(
            configureSlice.range(of: "case .purgeStaleKeychainSession:"),
            "configureIfNeeded() must handle .purgeStaleKeychainSession"
        )
        let purgeCallRange = try #require(
            configureSlice.range(of: "purgeStaleInstallKeychainItems()"),
            "configureIfNeeded() must synchronously purge stale Keychain items"
        )
        let clerkConfigureRange = try #require(
            configureSlice.range(of: "Clerk.configure(publishableKey:"),
            "configureIfNeeded() must configure Clerk"
        )
        let purchasesConfigureRange = try #require(
            configureSlice.range(of: "Purchases.configure(with: makeRevenueCatConfiguration(apiKey:"),
            "configureIfNeeded() must configure RevenueCat Purchases via makeRevenueCatConfiguration(apiKey:)"
        )
        #expect(
            source.contains(".with(entitlementVerificationMode: .informational)"),
            "RevenueCat configuration must explicitly request server-signed entitlement verification"
        )

        #expect(
            policyEvalRange.lowerBound < clerkConfigureRange.lowerBound,
            "InstallSessionResetPolicy.evaluate must execute BEFORE Clerk.configure(publishableKey:)"
        )
        #expect(
            purgeCaseRange.lowerBound < clerkConfigureRange.lowerBound,
            ".purgeStaleKeychainSession handling must execute BEFORE Clerk.configure(publishableKey:)"
        )
        #expect(
            purgeCallRange.lowerBound < clerkConfigureRange.lowerBound,
            "purgeStaleInstallKeychainItems() must execute synchronously BEFORE Clerk.configure(publishableKey:)"
        )
        #expect(
            clerkConfigureRange.lowerBound < purchasesConfigureRange.lowerBound,
            "Clerk.configure must precede Purchases.configure"
        )

        // Verify defensive post-configure cleanup for any residual Clerk session or non-anonymous Purchases user
        #expect(source.contains("Clerk.shared.user != nil || Clerk.shared.session != nil"))
        #expect(source.contains("!Purchases.shared.isAnonymous"))
        #expect(source.contains("Purchases.shared.logOut()"))
        #expect(source.contains("InstallSessionResetPolicy.markInstalled(in: .standard)"))
    }

    @Test("Contract: Account deletion wipe preserves install sentinel in UserDefaults")
    func accountDeletionPreservesInstallSentinel() throws {
        let featuresURL = Self.iosRootURL()
            .appendingPathComponent("Apps/ReaderPodApp/SharedUI/ReaderPodAppStore+Features.swift")
        let source = try String(contentsOf: featuresURL, encoding: .utf8)

        #expect(
            source.contains("InstallSessionResetPolicy.installSentinelKey"),
            "deleteAccountAndWipeLocalData() must preserve InstallSessionResetPolicy.installSentinelKey"
        )
    }
}
