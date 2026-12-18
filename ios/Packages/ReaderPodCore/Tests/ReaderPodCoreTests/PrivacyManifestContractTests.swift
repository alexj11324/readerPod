import Foundation
import Testing

// MARK: - Apple Privacy Manifest (`PrivacyInfo.xcprivacy`) Plist Schema

private struct PrivacyManifestDocument: Decodable, Equatable, Sendable {
    let tracking: Bool
    let trackingDomains: [String]
    let collectedDataTypes: [CollectedDataTypeDeclaration]
    let accessedAPITypes: [AccessedAPITypeDeclaration]

    enum CodingKeys: String, CodingKey {
        case tracking = "NSPrivacyTracking"
        case trackingDomains = "NSPrivacyTrackingDomains"
        case collectedDataTypes = "NSPrivacyCollectedDataTypes"
        case accessedAPITypes = "NSPrivacyAccessedAPITypes"
    }
}

private struct CollectedDataTypeDeclaration: Decodable, Equatable, Sendable {
    let dataType: String
    let linked: Bool
    let tracking: Bool
    let purposes: [String]

    enum CodingKeys: String, CodingKey {
        case dataType = "NSPrivacyCollectedDataType"
        case linked = "NSPrivacyCollectedDataTypeLinked"
        case tracking = "NSPrivacyCollectedDataTypeTracking"
        case purposes = "NSPrivacyCollectedDataTypePurposes"
    }
}

private struct AccessedAPITypeDeclaration: Decodable, Equatable, Sendable {
    let apiType: String
    let reasons: [String]

    enum CodingKeys: String, CodingKey {
        case apiType = "NSPrivacyAccessedAPIType"
        case reasons = "NSPrivacyAccessedAPITypeReasons"
    }
}

// MARK: - Helpers

private func iosDirectoryURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // ReaderPodCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // ReaderPodCore
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // ios
}

private func loadPrivacyManifest(relativePath: String) throws -> PrivacyManifestDocument {
    let manifestURL = iosDirectoryURL().appendingPathComponent(relativePath)
    let data = try Data(contentsOf: manifestURL)
    return try PropertyListDecoder().decode(PrivacyManifestDocument.self, from: data)
}

// MARK: - Permanent Privacy Manifest Contract Tests

struct PrivacyManifestContractTests {
    private static let approvedReasonCodesByCategory: [String: Set<String>] = [
        "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1", "1C8F.1", "C56D.1", "AC6B.1"],
        "NSPrivacyAccessedAPICategoryFileTimestamp": ["DDA9.1", "C617.1", "3B52.1", "0A2A.1"],
        "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1", "8FFB.1", "3D61.1"],
        "NSPrivacyAccessedAPICategoryDiskSpace": ["85F4.1", "E174.1", "7D9E.1", "B728.1"],
        "NSPrivacyAccessedAPICategoryActiveKeyboards": ["3EC4.1", "54BD.1"]
    ]

    private static let approvedCollectionPurposes: Set<String> = [
        "NSPrivacyCollectedDataTypePurposeThirdPartyAdvertising",
        "NSPrivacyCollectedDataTypePurposeDeveloperAdvertising",
        "NSPrivacyCollectedDataTypePurposeAnalytics",
        "NSPrivacyCollectedDataTypePurposeProductPersonalization",
        "NSPrivacyCollectedDataTypePurposeAppFunctionality",
        "NSPrivacyCollectedDataTypePurposeOther"
    ]

    @Test func readerPodAppManifestDeclaresTrackingDisabled() throws {
        let manifest = try loadPrivacyManifest(relativePath: "Apps/ReaderPodApp/PrivacyInfo.xcprivacy")

        #expect(manifest.tracking == false)
        #expect(manifest.trackingDomains.isEmpty == true)
    }

    @Test func readerPodAppManifestDeclaresRequiredReasonAPIs() throws {
        let manifest = try loadPrivacyManifest(relativePath: "Apps/ReaderPodApp/PrivacyInfo.xcprivacy")

        let apiTypes = manifest.accessedAPITypes.map(\.apiType)
        #expect(Set(apiTypes).count == apiTypes.count)

        let reasonsByCategory = Dictionary(
            uniqueKeysWithValues: manifest.accessedAPITypes.map { ($0.apiType, $0.reasons) }
        )

        for (category, reasons) in reasonsByCategory {
            #expect(reasons.isEmpty == false)
            #expect(Set(reasons).count == reasons.count)
            let approvedCodes = try #require(Self.approvedReasonCodesByCategory[category])
            #expect(Set(reasons).isSubset(of: approvedCodes))
        }

        let userDefaultsReasons = try #require(reasonsByCategory["NSPrivacyAccessedAPICategoryUserDefaults"])
        #expect(Set(userDefaultsReasons) == ["CA92.1", "1C8F.1"])

        let fileTimestampReasons = try #require(reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"])
        #expect(Set(fileTimestampReasons) == ["C617.1", "3B52.1"])
    }

    @Test func readerPodAppManifestDeclaresCollectedDataTypesAccurately() throws {
        let manifest = try loadPrivacyManifest(relativePath: "Apps/ReaderPodApp/PrivacyInfo.xcprivacy")

        let dataTypes = manifest.collectedDataTypes.map(\.dataType)
        #expect(Set(dataTypes).count == dataTypes.count)

        let declarationsByType = Dictionary(
            uniqueKeysWithValues: manifest.collectedDataTypes.map { ($0.dataType, $0) }
        )

        for declaration in manifest.collectedDataTypes {
            #expect(declaration.tracking == false)
            #expect(declaration.purposes.isEmpty == false)
            #expect(Set(declaration.purposes).count == declaration.purposes.count)
            #expect(Set(declaration.purposes).isSubset(of: Self.approvedCollectionPurposes))
        }

        let email = try #require(declarationsByType["NSPrivacyCollectedDataTypeEmailAddress"])
        #expect(email.linked == true)
        #expect(email.tracking == false)
        #expect(Set(email.purposes) == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])

        let userID = try #require(declarationsByType["NSPrivacyCollectedDataTypeUserID"])
        #expect(userID.linked == true)
        #expect(userID.tracking == false)
        #expect(
            Set(userID.purposes) == [
                "NSPrivacyCollectedDataTypePurposeAppFunctionality",
                "NSPrivacyCollectedDataTypePurposeAnalytics"
            ]
        )

        let purchaseHistory = try #require(declarationsByType["NSPrivacyCollectedDataTypePurchaseHistory"])
        #expect(purchaseHistory.linked == true)
        #expect(purchaseHistory.tracking == false)
        #expect(Set(purchaseHistory.purposes) == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])

        // PostHogSDK.shared.identify(userID) links product interaction events to the signed-in account.
        let productInteraction = try #require(declarationsByType["NSPrivacyCollectedDataTypeProductInteraction"])
        #expect(productInteraction.linked == true)
        #expect(productInteraction.tracking == false)
        #expect(Set(productInteraction.purposes) == ["NSPrivacyCollectedDataTypePurposeAnalytics"])

        // MetricKit crash diagnostics are privacy-sanitized daily device aggregates.
        let crashData = try #require(declarationsByType["NSPrivacyCollectedDataTypeCrashData"])
        #expect(crashData.linked == false)
        #expect(crashData.tracking == false)
        #expect(Set(crashData.purposes) == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])

        // MetricKit launch, hang, hitch, CPU, memory, and disk IO performance diagnostics.
        let performanceData = try #require(declarationsByType["NSPrivacyCollectedDataTypePerformanceData"])
        #expect(performanceData.linked == false)
        #expect(performanceData.tracking == false)
        #expect(Set(performanceData.purposes) == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])

        // Saved URLs, notes, highlights, tags, and Folio AI reading assistant queries.
        let otherUserContent = try #require(declarationsByType["NSPrivacyCollectedDataTypeOtherUserContent"])
        #expect(otherUserContent.linked == true)
        #expect(otherUserContent.tracking == false)
        #expect(Set(otherUserContent.purposes) == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
    }

    @Test func readerPodAppManifestStaysAlignedWithTelemetryAndFileAccessCode() throws {
        let iosDir = iosDirectoryURL()
        let manifest = try loadPrivacyManifest(relativePath: "Apps/ReaderPodApp/PrivacyInfo.xcprivacy")

        let reasonsByCategory = Dictionary(
            uniqueKeysWithValues: manifest.accessedAPITypes.map { ($0.apiType, Set($0.reasons)) }
        )
        let declarationsByType = Dictionary(
            uniqueKeysWithValues: manifest.collectedDataTypes.map { ($0.dataType, $0) }
        )

        let liveServicesSource = try String(
            contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Services/LiveServicesManager.swift"),
            encoding: .utf8
        )
        if liveServicesSource.contains("PostHogSDK.shared.identify(") {
            #expect(declarationsByType["NSPrivacyCollectedDataTypeProductInteraction"]?.linked == true)
            #expect(declarationsByType["NSPrivacyCollectedDataTypeUserID"]?.linked == true)
        }

        let appStoreFeaturesSource = try String(
            contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ReaderPodAppStore+Features.swift"),
            encoding: .utf8
        )
        if appStoreFeaturesSource.contains("UserDefaults(suiteName:") {
            #expect(reasonsByCategory["NSPrivacyAccessedAPICategoryUserDefaults"]?.contains("1C8F.1") == true)
        }

        let fileImportSource = try String(
            contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Services/FileImportParsers.swift"),
            encoding: .utf8
        )
        if fileImportSource.contains("startAccessingSecurityScopedResource()")
            && fileImportSource.contains(".contentModificationDateKey")
        {
            #expect(reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"]?.contains("3B52.1") == true)
        }
    }

    @Test func shareExtensionManifestParsesAndMatchesExtensionScope() throws {
        let manifest = try loadPrivacyManifest(relativePath: "Apps/ShareExtension/PrivacyInfo.xcprivacy")

        #expect(manifest.tracking == false)
        #expect(manifest.trackingDomains.isEmpty == true)
        #expect(manifest.collectedDataTypes.isEmpty == true)

        let apiTypes = manifest.accessedAPITypes.map(\.apiType)
        #expect(Set(apiTypes).count == apiTypes.count)

        let reasonsByCategory = Dictionary(
            uniqueKeysWithValues: manifest.accessedAPITypes.map { ($0.apiType, $0.reasons) }
        )
        for (category, reasons) in reasonsByCategory {
            #expect(reasons.isEmpty == false)
            #expect(Set(reasons).count == reasons.count)
            let approvedCodes = try #require(Self.approvedReasonCodesByCategory[category])
            #expect(Set(reasons).isSubset(of: approvedCodes))
        }

        let userDefaultsReasons = try #require(reasonsByCategory["NSPrivacyAccessedAPICategoryUserDefaults"])
        #expect(userDefaultsReasons.contains("CA92.1") == true)
    }
}
