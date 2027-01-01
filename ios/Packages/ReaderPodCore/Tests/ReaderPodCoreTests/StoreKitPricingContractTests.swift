import Foundation
import Testing
@testable import ReaderPodCore

// MARK: - StoreKit Configuration v3 Codable Schema

private struct StoreKitConfigVersion: Decodable, Equatable, Sendable {
    let major: Int
    let minor: Int
}

private struct StoreKitIntroOffer: Decodable, Equatable, Sendable {
    let internalID: String
    let paymentMode: String
    let subscriptionPeriod: String
}

private struct StoreKitAdHocOffer: Decodable, Equatable, Sendable {
    let internalID: String
    let offerID: String
    let displayPrice: String
    let paymentMode: String
    let subscriptionPeriod: String
}

private struct StoreKitCodeOffer: Decodable, Equatable, Sendable {
    let internalID: String
    let referenceName: String
    let displayPrice: String
    let eligibility: [String]
    let paymentMode: String
    let subscriptionPeriod: String
}

private struct StoreKitSubscriptionItem: Decodable, Equatable, Sendable {
    let productID: String
    let displayPrice: String
    let recurringSubscriptionPeriod: String
    let referenceName: String
    let subscriptionGroupID: String
    let type: String
    let introductoryOffer: StoreKitIntroOffer?
    let adHocOffers: [StoreKitAdHocOffer]?
    let codeOffers: [StoreKitCodeOffer]?
}

private struct StoreKitSubscriptionGroup: Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let subscriptions: [StoreKitSubscriptionItem]
}

private struct StoreKitConfigurationFile: Decodable, Equatable, Sendable {
    let identifier: String
    let subscriptionGroups: [StoreKitSubscriptionGroup]
    let version: StoreKitConfigVersion
}

// MARK: - Deterministic StoreKit 2 / RevenueCat Pricing & Entitlement State Machine

private enum TrialEligibilityStatus: Equatable, Sendable {
    case eligible
    case ineligible
    case unknown
}

private struct StoreLocalizedProductSnapshot: Equatable, Sendable {
    let productID: String
    let localizedPriceString: String
    let price: Decimal
    let currencyCode: String
    let introFreeTrialDays: Int?
}

private enum PaywallPricingDisplayState: Equatable, Sendable {
    case unavailable(reason: String)
    case loaded(plans: [PaywallPlanDisplayModel])
}

private struct PaywallPlanDisplayModel: Equatable, Sendable {
    let productID: String
    let headlinePrice: String
    let savingsBadge: String?
    let trialNote: String?
}

private enum PaywallPricingEvaluator: Sendable {
    static func buildDisplayState(
        annual: StoreLocalizedProductSnapshot?,
        monthly: StoreLocalizedProductSnapshot?,
        eligibilityByProductID: [String: TrialEligibilityStatus]
    ) -> PaywallPricingDisplayState {
        var plans: [PaywallPlanDisplayModel] = []

        if let annual {
            let eligible = eligibilityByProductID[annual.productID] == .eligible
            let trialNote: String? = (eligible && (annual.introFreeTrialDays ?? 0) > 0)
                ? "Try free for \(annual.introFreeTrialDays ?? 0) days"
                : nil
            let badge = computeSavingsBadge(annual: annual, monthly: monthly)
            plans.append(
                PaywallPlanDisplayModel(
                    productID: annual.productID,
                    headlinePrice: annual.localizedPriceString,
                    savingsBadge: badge,
                    trialNote: trialNote
                )
            )
        }

        if let monthly {
            let eligible = eligibilityByProductID[monthly.productID] == .eligible
            let trialNote: String? = (eligible && (monthly.introFreeTrialDays ?? 0) > 0)
                ? "Try free for \(monthly.introFreeTrialDays ?? 0) days"
                : nil
            plans.append(
                PaywallPlanDisplayModel(
                    productID: monthly.productID,
                    headlinePrice: monthly.localizedPriceString,
                    savingsBadge: nil,
                    trialNote: trialNote
                )
            )
        }

        guard !plans.isEmpty else {
            return .unavailable(reason: "Check your connection and try again.")
        }
        return .loaded(plans: plans)
    }

    static func computeSavingsBadge(
        annual: StoreLocalizedProductSnapshot,
        monthly: StoreLocalizedProductSnapshot?
    ) -> String? {
        guard let monthly else { return nil }
        let annualCost = Double("\(annual.price)") ?? 0
        let yearlyMonthlyCost = (Double("\(monthly.price)") ?? 0) * 12.0
        guard yearlyMonthlyCost > 0, annualCost > 0, annualCost < yearlyMonthlyCost else {
            return nil
        }
        let percentSaved = Int(((1.0 - (annualCost / yearlyMonthlyCost)) * 100.0).rounded())
        guard percentSaved >= 5 else { return nil }
        return "Save \(percentSaved)%"
    }
}

private enum EntitlementLifecycleStatus: String, Equatable, Sendable {
    case free
    case pendingApproval
    case activeTrial
    case active
    case billingGrace
    case expired
    case revoked
}

private enum StoreKitLifecycleEvent: Equatable, Sendable {
    case purchaseCompleted(
        productID: String,
        jwsVerified: Bool,
        isTrial: Bool,
        expiresAt: Date,
        eventTimestampMs: Int64
    )
    case purchaseUserCancelled
    case purchasePendingApproval
    case renewal(productID: String, expiresAt: Date, eventTimestampMs: Int64)
    case cancellation(expiresAt: Date, eventTimestampMs: Int64)
    case billingGraceStarted(graceExpiresAt: Date, eventTimestampMs: Int64)
    case refundedOrRevoked(revocationDate: Date, eventTimestampMs: Int64)
    case expired(expiredAt: Date, eventTimestampMs: Int64)
    case restoreCompleted(activeProductID: String?, expiresAt: Date?, eventTimestampMs: Int64)
    case reinstallStoreKitRepair(
        verifiedCurrentEntitlementProductID: String?,
        revocationDate: Date?,
        expiresAt: Date?,
        eventTimestampMs: Int64
    )
    case networkRefreshFailed
}

private struct EntitlementStateMachine: Equatable, Sendable {
    private static let knownProductIDs: Set<String> = [
        "app.readerpod.pro.annual",
        "app.readerpod.pro.monthly"
    ]

    var status: EntitlementLifecycleStatus = .free
    var activeProductID: String?
    var expiresAt: Date?
    var gracePeriodExpiresAt: Date?
    var lastEventTimestampMs: Int64 = 0
    var localUserLibraryItemCount: Int = 12
    var localHighlightCount: Int = 34

    var isProEntitled: Bool {
        switch status {
        case .active, .activeTrial, .billingGrace:
            return true
        case .free, .pendingApproval, .expired, .revoked:
            return false
        }
    }

    mutating func apply(_ event: StoreKitLifecycleEvent, now: Date) {
        switch event {
        case .purchaseUserCancelled:
            // User cancellation leaves prior entitlement untouched
            return

        case .purchasePendingApproval:
            // Ask-to-Buy / deferred approval MUST NOT unlock Pro early
            if !isProEntitled {
                status = .pendingApproval
            }

        case .networkRefreshFailed:
            // Fail-safe: network errors never wipe user library or invent Pro access
            return

        case .purchaseCompleted(let productID, let jwsVerified, let isTrial, let exp, let ts):
            guard jwsVerified, Self.knownProductIDs.contains(productID) else {
                // Fail-closed: unverified JWS or unknown product ID never unlocks Pro
                return
            }
            guard ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            activeProductID = productID
            expiresAt = exp
            gracePeriodExpiresAt = nil
            status = isTrial ? .activeTrial : .active

        case .renewal(let productID, let exp, let ts):
            guard Self.knownProductIDs.contains(productID), ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            activeProductID = productID
            expiresAt = exp
            gracePeriodExpiresAt = nil
            status = .active

        case .cancellation(let exp, let ts):
            guard ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            expiresAt = exp
            status = exp > now ? .active : .expired

        case .billingGraceStarted(let graceExp, let ts):
            guard ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            gracePeriodExpiresAt = graceExp
            status = graceExp > now ? .billingGrace : .expired

        case .refundedOrRevoked(let revDate, let ts):
            guard ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            expiresAt = revDate
            gracePeriodExpiresAt = nil
            status = .revoked

        case .expired(let expAt, let ts):
            guard ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            expiresAt = expAt
            gracePeriodExpiresAt = nil
            status = .expired

        case .restoreCompleted(let productID, let exp, let ts):
            guard ts >= lastEventTimestampMs else { return }
            lastEventTimestampMs = ts
            if let productID, Self.knownProductIDs.contains(productID), let exp, exp > now {
                activeProductID = productID
                expiresAt = exp
                gracePeriodExpiresAt = nil
                status = .active
            } else {
                activeProductID = nil
                status = .free
            }

        case .reinstallStoreKitRepair(let productID, let revocationDate, let exp, let ts):
            guard ts >= lastEventTimestampMs else { return }
            guard let productID,
                  Self.knownProductIDs.contains(productID),
                  revocationDate == nil,
                  let exp,
                  exp > now
            else {
                return
            }
            lastEventTimestampMs = ts
            activeProductID = productID
            expiresAt = exp
            gracePeriodExpiresAt = nil
            status = .active
        }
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

private func containsRegexMatch(_ pattern: String, in text: String) throws -> Bool {
    let regex = try Regex(pattern)
    return text.firstMatch(of: regex) != nil
}

/// Extracts all Swift string literal text segments from source code while skipping `//`, `///`,
/// and nested `/* ... */` comments. Handles raw (`#"..."#`), multiline (`"""..."""`), escaped,
/// and interpolated (`\(...)`) string literals accurately.
private func extractSwiftStringLiterals(from source: String) -> [String] {
    struct StringContext {
        let hashes: Int
        let isMultiline: Bool
        var interpolationParenDepth: Int
    }

    let chars = Array(source)
    let count = chars.count
    var index = 0
    var literals: [String] = []
    var currentLiteral = ""
    var blockCommentDepth = 0
    var stringStack: [StringContext] = []

    func isInsideStringText() -> Bool {
        guard let top = stringStack.last else { return false }
        return top.interpolationParenDepth == 0
    }

    func matches(at pos: Int, _ target: Character, repeat times: Int) -> Bool {
        guard times >= 0, pos + times <= count else { return false }
        for offset in 0..<times where chars[pos + offset] != target {
            return false
        }
        return true
    }

    while index < count {
        let ch = chars[index]

        if blockCommentDepth > 0 {
            if ch == "/", index + 1 < count, chars[index + 1] == "*" {
                blockCommentDepth += 1
                index += 2
            } else if ch == "*", index + 1 < count, chars[index + 1] == "/" {
                blockCommentDepth -= 1
                index += 2
            } else {
                index += 1
            }
            continue
        }

        if isInsideStringText() {
            let ctx = stringStack[stringStack.count - 1]
            if ctx.isMultiline {
                if matches(at: index, "\"", repeat: 3) && matches(at: index + 3, "#", repeat: ctx.hashes) {
                    literals.append(currentLiteral)
                    currentLiteral = ""
                    stringStack.removeLast()
                    index += 3 + ctx.hashes
                    continue
                }
            } else if ch == "\"" && matches(at: index + 1, "#", repeat: ctx.hashes) {
                literals.append(currentLiteral)
                currentLiteral = ""
                stringStack.removeLast()
                index += 1 + ctx.hashes
                continue
            }

            if ch == "\\" && matches(at: index + 1, "#", repeat: ctx.hashes) {
                let afterHashes = index + 1 + ctx.hashes
                if afterHashes < count && chars[afterHashes] == "(" {
                    literals.append(currentLiteral)
                    currentLiteral = ""
                    stringStack[stringStack.count - 1].interpolationParenDepth = 1
                    index = afterHashes + 1
                    continue
                } else if afterHashes < count {
                    for k in index...afterHashes {
                        currentLiteral.append(chars[k])
                    }
                    index = afterHashes + 1
                    continue
                }
            }

            currentLiteral.append(ch)
            index += 1
            continue
        }

        if ch == "/", index + 1 < count, chars[index + 1] == "/" {
            index += 2
            while index < count && chars[index] != "\n" {
                index += 1
            }
            continue
        }
        if ch == "/", index + 1 < count, chars[index + 1] == "*" {
            blockCommentDepth = 1
            index += 2
            continue
        }

        if !stringStack.isEmpty {
            if ch == "(" {
                stringStack[stringStack.count - 1].interpolationParenDepth += 1
                index += 1
                continue
            } else if ch == ")" {
                stringStack[stringStack.count - 1].interpolationParenDepth -= 1
                index += 1
                continue
            }
        }

        var hashCount = 0
        if ch == "#" {
            while index + hashCount < count && chars[index + hashCount] == "#" {
                hashCount += 1
            }
        }
        let quotePos = index + hashCount
        if quotePos < count && chars[quotePos] == "\"" {
            if matches(at: quotePos, "\"", repeat: 3) {
                stringStack.append(StringContext(hashes: hashCount, isMultiline: true, interpolationParenDepth: 0))
                currentLiteral = ""
                index = quotePos + 3
                continue
            } else {
                stringStack.append(StringContext(hashes: hashCount, isMultiline: false, interpolationParenDepth: 0))
                currentLiteral = ""
                index = quotePos + 1
                continue
            }
        }

        index += 1
    }

    return literals
}

private func findBannedVendorStringLiterals(in source: String) throws -> [String] {
    // Matches third-party AI/TTS/STT vendor names in user-facing copy while ignoring internal
    // snake_case wire identifiers like `"fish_audio"`, `"edge_tts"`, `"xiaomi_mimo"`, or `"mimo_en_chloe"`.
    let bannedPattern = #"(?i)(?:fish\s+audio|edge\s+tts|microsoft\s+edge|edge\s+neural|xiaomi\s+mimo|\bmimo\b|\bxiaomi\b|\bgemini\b|\bvertex\b|\bopenai\b|\banthropic\b|\belevenlabs\b|\bdeepseek\b|\bazure\b)"#
    let regex = try Regex(bannedPattern)
    return extractSwiftStringLiterals(from: source).filter { literal in
        literal.firstMatch(of: regex) != nil
    }
}

private func findRevenueCatVendorStringLiterals(in source: String) throws -> [String] {
    let pattern = #"(?i)\brevenue\s*cat\b"#
    let regex = try Regex(pattern)
    return extractSwiftStringLiterals(from: source).filter { literal in
        literal.firstMatch(of: regex) != nil
    }
}

/// Extracts the brace-balanced body of `func <name>(` from Swift source text.
private func extractSwiftFunctionBody(named functionName: String, in source: String) -> String? {
    guard let signatureRange = source.range(of: "func \(functionName)(") else {
        return nil
    }
    var index = signatureRange.upperBound
    while index < source.endIndex && source[index] != "{" {
        index = source.index(after: index)
    }
    guard index < source.endIndex else { return nil }

    var depth = 0
    var cursor = index
    var inString = false
    var inLineComment = false
    var blockCommentDepth = 0

    while cursor < source.endIndex {
        let ch = source[cursor]
        let nextIndex = source.index(after: cursor)
        let nextChar: Character? = nextIndex < source.endIndex ? source[nextIndex] : nil

        if inLineComment {
            if ch == "\n" { inLineComment = false }
            cursor = nextIndex
            continue
        }
        if blockCommentDepth > 0 {
            if ch == "/" && nextChar == "*" {
                blockCommentDepth += 1
                cursor = source.index(after: nextIndex)
            } else if ch == "*" && nextChar == "/" {
                blockCommentDepth -= 1
                cursor = source.index(after: nextIndex)
            } else {
                cursor = nextIndex
            }
            continue
        }
        if inString {
            if ch == "\\" && nextIndex < source.endIndex {
                cursor = source.index(after: nextIndex)
                continue
            }
            if ch == "\"" { inString = false }
            cursor = nextIndex
            continue
        }
        if ch == "/" && nextChar == "/" {
            inLineComment = true
            cursor = source.index(after: nextIndex)
            continue
        }
        if ch == "/" && nextChar == "*" {
            blockCommentDepth = 1
            cursor = source.index(after: nextIndex)
            continue
        }
        if ch == "\"" {
            inString = true
            cursor = nextIndex
            continue
        }
        if ch == "{" {
            depth += 1
        } else if ch == "}" {
            depth -= 1
            if depth == 0 {
                return String(source[index...cursor])
            }
        }
        cursor = nextIndex
    }
    return nil
}

// MARK: - Gate D StoreKit Pricing & Entitlement Contract Tests

struct StoreKitPricingContractTests {
    @Test func storeKitConfigurationV3MatchesLiveServicesProductIDs() throws {
        let iosDir = iosDirectoryURL()
        let storekitURL = iosDir.appendingPathComponent("Config/ReaderPod.storekit")
        let data = try Data(contentsOf: storekitURL)
        let config = try JSONDecoder().decode(StoreKitConfigurationFile.self, from: data)

        #expect(config.version.major == 3)
        #expect(!config.identifier.isEmpty)
        #expect(config.subscriptionGroups.count == 1)

        let subscriptions = try #require(config.subscriptionGroups.first?.subscriptions)
        let productIDs = Set(subscriptions.map(\.productID))
        #expect(
            productIDs == [
                "app.readerpod.plus.annual",
                "app.readerpod.plus.monthly",
                "app.readerpod.pro.annual",
                "app.readerpod.pro.monthly"
            ]
        )

        let annual = try #require(subscriptions.first(where: { $0.productID == "app.readerpod.pro.annual" }))
        let monthly = try #require(subscriptions.first(where: { $0.productID == "app.readerpod.pro.monthly" }))
        let plusAnnual = try #require(subscriptions.first(where: { $0.productID == "app.readerpod.plus.annual" }))
        let plusMonthly = try #require(subscriptions.first(where: { $0.productID == "app.readerpod.plus.monthly" }))
        #expect(annual.recurringSubscriptionPeriod == "P1Y")
        #expect(monthly.recurringSubscriptionPeriod == "P1M")
        #expect(plusAnnual.recurringSubscriptionPeriod == "P1Y")
        #expect(plusMonthly.recurringSubscriptionPeriod == "P1M")
        #expect(annual.displayPrice == "143.99")
        #expect(monthly.displayPrice == "19.99")
        #expect(plusAnnual.displayPrice == "83.99")
        #expect(plusMonthly.displayPrice == "9.99")
        #expect(annual.type == "RecurringSubscription")
        #expect(monthly.type == "RecurringSubscription")
        #expect(plusAnnual.type == "RecurringSubscription")
        #expect(plusMonthly.type == "RecurringSubscription")
        #expect(annual.introductoryOffer?.paymentMode == "free")
        #expect(annual.adHocOffers?.contains(where: { $0.offerID == "readerpod_pro_annual_promo_30" }) == true)
        #expect(annual.codeOffers?.contains(where: { $0.referenceName == "READERPOD30" }) == true)

        // The StoreKit fixture and the consumer both use the same canonical catalog.
        let liveServicesURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/Services/LiveServicesManager.swift")
        let liveServicesSrc = try String(contentsOf: liveServicesURL, encoding: .utf8)
        #expect(productIDs == ReaderPodSubscriptionCatalog.allKnownProductIDs)
        #expect(liveServicesSrc.contains("ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(transaction.productID)"))
        #expect(liveServicesSrc.contains("Transaction.currentEntitlements"))
        #expect(liveServicesSrc.contains("transaction.revocationDate == nil"))
    }

    @Test func proPaywallUsesDynamicStorePricesAndZeroHardcodedPricesOrFakeDiscounts() throws {
        let iosDir = iosDirectoryURL()
        let paywallURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProPaywallView.swift")
        let src = try String(contentsOf: paywallURL, encoding: .utf8)

        // Must bind to live localized StoreKit / RevenueCat price APIs
        #expect(src.contains("package.localizedPriceString"))
        #expect(src.contains("product.price"))
        #expect(src.contains("product.currencyCode"))
        #expect(src.contains("checkTrialOrIntroDiscountEligibility"))
        #expect(src.contains("offeringState = .unavailable("))

        // Must reflect honest, shipped Free / Plus / Pro entitlements (zero REST API, zero free unlimited voices, zero Co-Reader, zero CLI/Notion/Kindle)
        #expect(src.contains("Queue, offline reader & highlights"))
        #expect(src.contains("RSS feeds & Following"))
        #expect(src.contains("Newsletter forwarding & Gmail sync"))
        #expect(src.contains("Discover editorial picks"))
        #expect(src.contains("MCP access (OAuth)"))
        #expect(src.contains("Bilingual translation"))
        #expect(src.contains("Folio AI assistant"))
        #expect(src.contains("Standard AI voices"))
        #expect(src.contains("Frontier AI voices"))
        #expect(!src.contains("Standard AI voices (unlimited)"))
        #expect(!src.contains("REST API access"))
        #expect(!src.contains("Co-Reader"))
        #expect(!src.contains("Co" + "Reader"))

        // Discover, Newsletters, and Standard AI voices must enforce the Plus/Pro gate for Free / expired-trial users,
        // while RSS Feeds (Inbox) and Following remain open to Free users (up to 50 feeds).
        let inboxSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Inbox/InboxListView.swift"), encoding: .utf8)
        let discoverSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/DiscoverView.swift"), encoding: .utf8)
        let followingSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Subscriptions/SubscriptionsView.swift"), encoding: .utf8)
        let addSourcesSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Subscriptions/AddSourcesView.swift"), encoding: .utf8)
        let gmailDetailSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Profile/ProfileGmailConnectionView.swift"), encoding: .utf8)
        let newslettersSetupSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Inbox/InboxGmailAndNewslettersView.swift"), encoding: .utf8)
        let connectionsSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Profile/ProfileConnectionsView.swift"), encoding: .utf8)
        let voiceCatalogSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Audio/TTSVoiceCatalog.swift"), encoding: .utf8)
        let audioControllerSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Audio/AudioPlayerController.swift"), encoding: .utf8)
        let readerBodySrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Reader/ArticleReaderView+BodyCompleteness.swift"), encoding: .utf8)
        #expect(discoverSrc.contains(".proFeatureGate("))
        #expect(addSourcesSrc.contains(".proFeatureGate("))
        #expect(addSourcesSrc.contains("guard store.hasPlusAccess"))
        #expect(gmailDetailSrc.contains(".proFeatureGate("))
        #expect(gmailDetailSrc.contains("guard store.hasPlusAccess"))
        #expect(newslettersSetupSrc.contains(".proFeatureGate("))
        #expect(connectionsSrc.contains("guard store.hasPlusAccess"))
        #expect(!followingSrc.contains(".proFeatureGate("))
        #expect(!inboxSrc.contains("forceProGatePreview || !store.hasProAccess"))
        #expect(voiceCatalogSrc.contains("hasStandardTTSAccess"))
        #expect(voiceCatalogSrc.contains("hasFrontierTTSAccess"))
        #expect(audioControllerSrc.contains("hasStandardTTSAccess"))
        #expect(audioControllerSrc.contains("tryFallbackToStandardVoiceAfterFrontierQuota"))
        // Reader's actual start gate delegates to the shared audio admission
        // owner. Preserve the old Standard access contract and prove the
        // denial returns before the synthesis entry, with direct media exempt.
        let readerStart = try #require(extractSwiftFunctionBody(named: "startAudio", in: readerBodySrc))
        let direct = try #require(readerStart.range(of: "if AudioPlayerController.directAudioStreamURL(for: liveItem) == nil,"))
        let gate = try #require(readerStart.range(of: "let failure = store.audioAdmission(for: .plus)"))
        let start = try #require(readerStart.range(of: "store.audioPlayer.startListening("))
        try #require(direct.lowerBound < gate.lowerBound && gate.lowerBound < start.lowerBound)
        let denied = readerStart[gate.upperBound..<start.lowerBound]
        #expect(denied.contains("failure.preferredUpgradeTier"))
        #expect(denied.contains("failure.signInAction"))
        #expect(denied.contains("return\n        }"))
        let audioPolicySrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Audio/AudioPlaybackStateMachine.swift"), encoding: .utf8)
        let policy = try #require(extractSwiftFunctionBody(named: "audioAdmission", in: audioPolicySrc))
        #expect(policy.contains("AudioPlaybackFailure.localAdmission("))
        #expect(policy.contains("hasAccess: requiredTier == .pro ? hasFrontierTTSAccess : hasStandardTTSAccess"))
        #expect(policy.contains("signedIn: LiveServicesManager.productReadLease != nil"))
        #expect(policy.contains("confirmedFree: isConfirmedFree"))
        #expect(policy.contains("verifiedPaidTier: subscriptionVerification?.tier"))
        let accountSrc = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift"), encoding: .utf8)
        #expect(accountSrc.contains("var hasStandardTTSAccess: Bool {\n        hasPlusAccess"))
        #expect(accountSrc.contains("var hasPlusAccess: Bool {\n        paidSubscriptionTier >= .plus || isReverseTrialActive"))

        // Must keep Restore Purchases + Privacy + Terms via canonical ReaderPodLegalURLs (App Store Guidelines 3.1.1 / 3.1.2)
        #expect(src.contains("Restore Purchases"))
        #expect(src.contains("ReaderPodLegalURLs.privacy"))
        #expect(src.contains("ReaderPodLegalURLs.terms"))
        #expect(ReaderPodLegalURLs.privacy?.absoluteString == "https://getreaderpod.app/privacy")
        #expect(ReaderPodLegalURLs.terms?.absoluteString == "https://getreaderpod.app/terms")

        // Negative checks: ZERO hardcoded currency price literals or hardcoded discount percentages
        let hardcodedPricePattern = #""[^"\\\n]*[\$€£¥]\s*[0-9]+(?:\.[0-9]{1,2})?"#
        let hardcodedFakeDiscountPattern = #""Save\s+[0-9]+%""#
        #expect(try containsRegexMatch(hardcodedPricePattern, in: src) == false)
        #expect(try containsRegexMatch(hardcodedFakeDiscountPattern, in: src) == false)

        // Prove the negative regex guard genuinely fires on injected violation samples
        let injectedPriceSample = "Text(\"Subscribe for " + "$" + "9.99/mo\")"
        let injectedYenSample = "Text(\"Only " + "¥" + "58/mo\")"
        let injectedFakeDiscountSample = "Text(\"Save " + "50%\")"
        #expect(try containsRegexMatch(hardcodedPricePattern, in: injectedPriceSample) == true)
        #expect(try containsRegexMatch(hardcodedPricePattern, in: injectedYenSample) == true)
        #expect(try containsRegexMatch(hardcodedFakeDiscountPattern, in: injectedFakeDiscountSample) == true)
    }

    @Test func paywallMatrixAndFeatureGateOverlayStayHonestAcrossFreePlusAndPro() throws {
        let iosDir = iosDirectoryURL()
        let paywallURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProPaywallView.swift")
        let componentsURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProPaywallComponents.swift")
        let gateURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProFeatureGateOverlay.swift")

        let paywallSrc = try String(contentsOf: paywallURL, encoding: .utf8)
        let componentsSrc = try String(contentsOf: componentsURL, encoding: .utf8)
        let gateSrc = try String(contentsOf: gateURL, encoding: .utf8)
        let combinedPaywallSrc = paywallSrc + "\n" + componentsSrc

        // Architecture guard safety: ProPaywallView.swift must remain strictly under 1,200 lines
        let paywallLineCount = paywallSrc.split(separator: "\n", omittingEmptySubsequences: false).count
        #expect(paywallLineCount < 1200, "ProPaywallView.swift has \(paywallLineCount) lines (must stay < 1,200)")

        // Zero retired, unlaunched, or legacy-branded strings across Paywall views
        #expect(try containsRegexMatch(#"\bCLI\b"#, in: combinedPaywallSrc) == false)
        #expect(!combinedPaywallSrc.contains("Co-Reader"))
        #expect(!combinedPaywallSrc.contains("Co" + "Reader"))
        #expect(!combinedPaywallSrc.contains("Notion"))
        #expect(!combinedPaywallSrc.contains("Kindle"))
        #expect(!combinedPaywallSrc.contains("Sync newsletters"))
        #expect(!combinedPaywallSrc.contains("Podcast & YouTube transcription"))
        #expect(!combinedPaywallSrc.contains("MiMo"))

        // Comparison matrix must accurately reflect the owner-approved Free / Plus / Pro plan table
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Queue, offline reader & highlights", free: .included, plus: .included, pro: .included)"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "RSS feeds & Following", free: .count(50), plus: .count(500), pro: .count(2000))"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Newsletter forwarding & Gmail sync", free: .unavailable, plus: .included, pro: .included)"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Discover editorial picks", free: .unavailable, plus: .included, pro: .included)"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "MCP access (OAuth)", free: .perDay(5), plus: .unlimited, pro: .unlimited)"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Bilingual translation", free: .perMonth(15), plus: .perMonth(150), pro: .perMonth(500))"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Folio AI assistant", free: .perMonth(30), plus: .perMonth(200), pro: .perMonth(600))"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Standard AI voices", free: .unavailable, plus: .unlimited, pro: .unlimited)"#
            )
        )
        #expect(
            paywallSrc.contains(
                #"PaywallComparisonRow(feature: "Frontier AI voices", free: .unavailable, plus: .unavailable, pro: .hoursPerMonth(5))"#
            )
        )

        // ProFeatureGateOverlay must accurately represent Plus & Pro access (not misleading Pro-only badge/copy)
        #expect(gateSrc.contains(#"defaultBadgeLabel = "PLUS & PRO""#))
        #expect(!gateSrc.contains(#"LiquidMetalProBadge(label: "PRO""#))
        #expect(gateSrc.contains(#"requires Plus or Pro"#))
        #expect(gateSrc.contains("normalizedTitle(for:"))
        #expect(!gateSrc.contains("Co-Reader"))

        // Primary purchase CTA must always be the real purchase action (never a status-check label),
        // the publication marquee must stay restored, and both modal close buttons must be addressable.
        let promoSrc = try String(
            contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/PromotionalOfferPopupView.swift"),
            encoding: .utf8
        )
        #expect(!paywallSrc.contains("Check subscription status"))
        #expect(!paywallSrc.contains("Checking subscription…"))
        #expect(!promoSrc.contains("Subscription status unverified"))
        #expect(paywallSrc.contains("ContinuousPressMarquee("))
        #expect(componentsSrc.contains("struct ContinuousPressMarquee: View"))
        #expect(!paywallSrc.contains("supportedFormatsStrip"))
        #expect(paywallSrc.contains("\"paywall.close_button\""))
        #expect(promoSrc.contains("\"promo.close_button\""))
        #expect(paywallSrc.contains(".readerPodGlassCircle(interactive: false)"))
        #expect(promoSrc.contains(".readerPodGlassCircle(interactive: false)"))
        #expect(!paywallSrc.contains(".readerPodGlassCircle()"))
        #expect(!promoSrc.contains(".readerPodGlassCircle()"))
        #expect(paywallSrc.contains("@Environment(\\.dismiss) private var dismiss"))
        #expect(promoSrc.contains("@Environment(\\.dismiss) private var dismiss"))
        #expect(paywallSrc.contains("LiveServicesManager.currentCheckoutBlock"))
        #expect(promoSrc.contains("LiveServicesManager.currentCheckoutBlock"))
        #expect(paywallSrc.contains("LiveServicesManager.offerCodeSignInRequiredMessage"))
        #expect(promoSrc.contains("LiveServicesManager.offerCodeSignInRequiredMessage"))

        // RevenueCat Test Store keys are Debug-only and must be rejected by the Release key validator.
        let projectYml = try String(contentsOf: iosDir.appendingPathComponent("project.yml"), encoding: .utf8)
        #expect(projectYml.contains("case \"${REVENUECAT_PUBLIC_API_KEY:-}\" in\n            *test_*)"))
        let liveServicesSrc = try String(
            contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Services/LiveServicesManager.swift"),
            encoding: .utf8
        )
        let testStoreStart = try #require(liveServicesSrc.range(of: "static var usesRevenueCatTestStore: Bool {"))
        let testStoreBody = liveServicesSrc[testStoreStart.upperBound...].prefix(400)
        #expect(testStoreBody.contains("#if DEBUG"))
        #expect(testStoreBody.contains("#else\n        false"))
    }

    @Test func userFacingStringsContainZeroThirdPartyAIVendorNames() throws {
        let iosDir = iosDirectoryURL()
        let guardedFiles = [
            "Apps/ReaderPodApp/SharedUI/ProPaywallView.swift",
            "Apps/ReaderPodApp/SharedUI/ProPaywallComponents.swift",
            "Apps/ReaderPodApp/SharedUI/PromotionalOfferPopupView.swift",
            "Apps/ReaderPodApp/SharedUI/ProFeatureGateOverlay.swift",
            "Apps/ReaderPodApp/SharedUI/TranscriptReaderView.swift",
            "Apps/ReaderPodApp/SharedUI/AudioPlayerViews.swift",
            "Apps/ReaderPodApp/Features/Audio/AudioPlayerController.swift",
            "Apps/ReaderPodApp/Features/Audio/TTSVoiceCatalog.swift",
            "Apps/ReaderPodApp/Features/Profile/ProfileSubscriptionStatusView.swift",
            "Apps/ReaderPodApp/Features/Profile/ProfileAppearanceView.swift",
            "Apps/ReaderPodApp/Features/Profile/ProfileSheetView.swift",
            "Packages/ReaderPodCore/Sources/ReaderPodCore/CloudSTTClient.swift",
            "Packages/ReaderPodCore/Sources/ReaderPodCore/SubscriptionTier.swift",
            "Packages/ReaderPodCore/Sources/ReaderPodCore/QuotaStatusModels.swift",
            "Packages/ReaderPodCore/Sources/ReaderPodCore/PromotionalOfferPolicy.swift"
        ]

        for relativePath in guardedFiles {
            let fileURL = iosDir.appendingPathComponent(relativePath)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let violations = try findBannedVendorStringLiterals(in: source)
            #expect(
                violations.isEmpty,
                "Found banned third-party AI/TTS/STT vendor name(s) in \(relativePath): \(violations)"
            )
        }

        // Verify ProPaywall uses vendor-free "frontier models" copy and clean header breathing room
        let paywallSrc = try String(
            contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProPaywallView.swift"),
            encoding: .utf8
        )
        #expect(paywallSrc.contains("Lifelike frontier models for immersive long-form listening."))
        #expect(paywallSrc.contains(".padding(.top, DesignTokens.Spacing.md)"))
        #expect(paywallSrc.contains(".padding(.bottom, DesignTokens.Spacing.md)"))

        // Self-test: prove the guard fires on injected vendor-name literals, ignores comments,
        // and allows internal snake_case wire identifiers.
        let injectedViolations = """
        // Fish Audio and Edge TTS in comments must be ignored
        /// Xiaomi MiMo and Microsoft Edge doc comments must be ignored
        /* Nested /* Fish Audio */ block comments must be ignored */
        let wire1 = "fish_audio"
        let wire2 = "edge_tts"
        let wire3 = "xiaomi_mimo"
        let wire4 = "mimo_en_chloe"
        let bad1 = "Lifelike Fish Audio voices for immersive long-form listening."
        let bad2 = "Powered by Edge TTS"
        let bad3 = "Microsoft Edge neural synthesis"
        let bad4 = "Xiaomi MiMo voice"
        let bad5 = "MiMo speech model"
        """
        let detected = try findBannedVendorStringLiterals(in: injectedViolations)
        #expect(detected.count == 5)
        #expect(detected.contains("Lifelike Fish Audio voices for immersive long-form listening."))
        #expect(detected.contains("Powered by Edge TTS"))
        #expect(detected.contains("Microsoft Edge neural synthesis"))
        #expect(detected.contains("Xiaomi MiMo voice"))
        #expect(detected.contains("MiMo speech model"))
    }

    @Test func permanentAntiRegressionGuardForRetiredAPIAccessAndFreeVoiceClaims() throws {
        let iosDir = iosDirectoryURL()
        let bannedPatterns: [(label: String, regex: String)] = [
            ("REST API", #"\bREST\s+API\b"#),
            ("API access", #"\bAPI\s+[Aa]ccess\b"#),
            ("API token", #"\bAPI\s+[Tt]okens?\b"#),
            ("API key copy", #"\bAPI\s+[Kk]eys?\b"#),
            ("Token placeholder", #"<YOUR_API_TOKEN>"#),
            ("Retired CLI libraryCommand", #"libraryCommand"#),
            ("Retired API/CLI debug route", #""api_cli""#),
            ("Retired PAT creation copy", #"Give this token a descriptive name"#),
            ("Free unlimited standard voices row", #"Standard AI voices \(unlimited\)"#),
            ("Legacy unlimited standard voices fallback", #"Unlimited standard voices remain available"#),
            ("Unlimited translation claim", #"\b[Uu]nlimited\s+translation\b"#),
            ("Unlimited Folio claim", #"\b[Uu]nlimited\s+Folio\b"#),
            ("Bundled RSS and newsletter row", #"RSS\s*&\s*[Nn]ewsletter\s+[Ff]orwarding"#)
        ]

        let retiredViewFile = iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Profile/ProfileAPIAndCLISettingsView.swift")
        let canonicalMCPViewFile = iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Profile/ProfileMCPSettingsView.swift")
        #expect(!FileManager.default.fileExists(atPath: retiredViewFile.path))
        #expect(FileManager.default.fileExists(atPath: canonicalMCPViewFile.path))

        let scanRoots = [
            iosDir.appendingPathComponent("Apps/ReaderPodApp"),
            iosDir.appendingPathComponent("Packages/ReaderPodCore/Sources")
        ]
        var violations: [String] = []
        let fileManager = FileManager.default
        for root in scanRoots {
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let fileURL as URL in enumerator {
                let ext = fileURL.pathExtension.lowercased()
                guard ext == "swift" || ext == "xcstrings" else { continue }
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                let relative = fileURL.path.replacingOccurrences(of: iosDir.path + "/", with: "")
                for rule in bannedPatterns {
                    if try containsRegexMatch(rule.regex, in: text) {
                        violations.append("\(relative): matched banned rule '\(rule.label)'")
                    }
                }
            }
        }
        #expect(violations.isEmpty, "Found retired pricing/API/voice copy in iOS sources/catalogs: \(violations)")

        // Self-test: prove every critical anti-regression pattern genuinely triggers on injected bad copy
        let injectedBadCopy = [
            "PaywallComparisonRow(feature: \"REST API access\", free: .included)",
            "PaywallComparisonRow(feature: \"Standard AI voices (unlimited)\", free: .included)",
            "Text(\"Unlimited standard voices remain available.\")",
            "Text(\"Create a personal API token\")",
            "Text(\"RSS & newsletter forwarding\")",
            "ReaderPodLinks.libraryCommand(baseURL: url)",
            "case \"api_cli\":",
            "Text(\"Give this token a descriptive name\")"
        ]
        for sample in injectedBadCopy {
            let matched = try bannedPatterns.contains { try containsRegexMatch($0.regex, in: sample) }
            #expect(matched, "Expected anti-regression guard to catch: \(sample)")
        }
    }

    @Test func promotionalOfferPopupAndReviewSettingsComplyWithAppleGuidelines() throws {
        let iosDir = iosDirectoryURL()
        let promoURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/PromotionalOfferPopupView.swift")
        let promoSrc = try String(contentsOf: promoURL, encoding: .utf8)

        // Must retain Restore Purchases, Offer Code Redemption, Privacy, Terms, and dynamic renewal disclosure
        #expect(promoSrc.contains("Restore Purchases"))
        #expect(promoSrc.contains("offerCodeRedemption"))
        #expect(promoSrc.contains("ReaderPodLegalURLs.privacy"))
        #expect(promoSrc.contains("ReaderPodLegalURLs.terms"))
        #expect(promoSrc.contains("presentation.renewalDisclosureText"))

        // Zero hardcoded currency literals or hardcoded discount percentages
        let hardcodedPricePattern = #""[^"\\\n]*[\$€£¥]\s*[0-9]+(?:\.[0-9]{1,2})?"#
        let hardcodedFakeDiscountPattern = #""Save\s+[0-9]+%""#
        #expect(try containsRegexMatch(hardcodedPricePattern, in: promoSrc) == false)
        #expect(try containsRegexMatch(hardcodedFakeDiscountPattern, in: promoSrc) == false)

        // Settings "Rate ReaderPod" button must use Apple's write-review URL builder when App Store ID is configured
        let profileURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Profile/ProfileSheetView.swift")
        let profileSrc = try String(contentsOf: profileURL, encoding: .utf8)
        #expect(profileSrc.contains("InAppReviewPolicyEngine.writeReviewURL"))
        #expect(!profileSrc.contains("SKStoreReviewController"))

        // All build configurations must embed ReaderPod's verified App Store Connect numeric ID (6844244508)
        for cfg in ["Debug.xcconfig", "Staging.xcconfig", "Release.xcconfig"] {
            let cfgURL = iosDir.appendingPathComponent("Config/\(cfg)")
            let cfgSrc = try String(contentsOf: cfgURL, encoding: .utf8)
            #expect(cfgSrc.contains("APP_STORE_ID = 6844244508"), "\(cfg) missing APP_STORE_ID = 6844244508")
        }
    }

    @Test func offerCodeRedemptionIsCompliantAndTierAwareAcrossAllSurfaces() throws {
        let iosDir = iosDirectoryURL()

        // The sheet is not a restore request. The SDK posts new transactions; a pre-existing
        // paid entitlement or a sheet dismissal alone must not produce a redemption confirmation.
        let liveServicesURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/Services/LiveServicesManager.swift")
        let liveServicesSrc = try String(contentsOf: liveServicesURL, encoding: .utf8)
        let start = try #require(liveServicesSrc.range(of: "static func refreshSubscriptionTierAfterOfferCodeRedemption("))
        let end = try #require(liveServicesSrc[start.upperBound...].range(of: "\n    }"))
        let redemption = liveServicesSrc[start.lowerBound..<end.lowerBound]
        #expect(!redemption.contains("AppStore.sync("))
        #expect(!redemption.contains("syncPurchases("))
        #expect(!redemption.contains("restorePurchases("))
        #expect(redemption.contains("transaction.offer?.type == .code"))
        #expect(redemption.contains("transaction.purchaseDate >= openedAt"))
        #expect(redemption.contains("subscriptionVerification(from: info, allowingFree: false)"))
        #expect(redemption.contains("$0.productIdentifier == transaction.productID"))
        #expect(liveServicesSrc.contains("Purchases.shared.restorePurchases()"))

        // 2. ProPaywallView must expose feature-flagged Redeem Code, wire .offerCodeRedemption, track PostHog events,
        //    and activate exact Plus/Pro SubscriptionTier
        let paywallURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProPaywallView.swift")
        let paywallSrc = try String(contentsOf: paywallURL, encoding: .utf8)
        #expect(paywallSrc.contains("LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled)"))
        #expect(paywallSrc.contains("\"Redeem Code\""))
        #expect(paywallSrc.contains(".offerCodeRedemption(isPresented:"))
        #expect(paywallSrc.contains("LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption(for: account, since: offerCodeSheetOpenedAt)"))
        #expect(paywallSrc.contains("onActivateTier("))
        #expect(paywallSrc.contains("\"offer_code_sheet_opened\""))
        #expect(paywallSrc.contains("\"offer_code_redeemed\""))
        #expect(paywallSrc.contains("\"offer_code_redemption_failed\""))

        // 3. ProfileSubscriptionStatusView must gate Redeem Offer Code by feature flag and apply exact tier (never legacy isProEntitled = true)
        let profileSubURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Profile/ProfileSubscriptionStatusView.swift")
        let profileSubSrc = try String(contentsOf: profileSubURL, encoding: .utf8)
        #expect(profileSubSrc.contains("LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled)"))
        #expect(profileSubSrc.contains(".offerCodeRedemption(isPresented:"))
        #expect(profileSubSrc.contains("LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption(for: account, since: offerCodeSheetOpenedAt)"))
        #expect(!profileSubSrc.contains("store.isProEntitled = true"))

        // 4. PromotionalOfferPopupView must gate Redeem Code by feature flag, use tier-aware redemption refresh, and pass exact tier
        let promoURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/PromotionalOfferPopupView.swift")
        let promoSrc = try String(contentsOf: promoURL, encoding: .utf8)
        #expect(promoSrc.contains("LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled)"))
        #expect(promoSrc.contains("LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption(for: account, since: offerCodeSheetOpenedAt)"))
        #expect(promoSrc.contains("onActivateTier(resolvedTier)"))

        // An offer code initiates sync; only RevenueCat's resulting entitlement can upgrade Plus to Pro.
        #expect(ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: ["plus"]) == .plus)
        #expect(ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: ["plus", "pro"]) == .pro)
    }

    @Test func paywallPricingFailsClosedWhenProductsUnavailableAndHidesIneligibleTrials() {
        // Unavailable offerings -> fail closed with zero fake prices
        let emptyState = PaywallPricingEvaluator.buildDisplayState(
            annual: nil,
            monthly: nil,
            eligibilityByProductID: [:]
        )
        #expect(emptyState == .unavailable(reason: "Check your connection and try again."))

        let annual = StoreLocalizedProductSnapshot(
            productID: "app.readerpod.pro.annual",
            localizedPriceString: "¥428.00",
            price: Decimal(428),
            currencyCode: "CNY",
            introFreeTrialDays: 7
        )
        let monthly = StoreLocalizedProductSnapshot(
            productID: "app.readerpod.pro.monthly",
            localizedPriceString: "¥58.00",
            price: Decimal(58),
            currencyCode: "CNY",
            introFreeTrialDays: nil
        )

        // Eligible user sees localized store price + dynamically computed discount + trial copy
        let eligibleState = PaywallPricingEvaluator.buildDisplayState(
            annual: annual,
            monthly: monthly,
            eligibilityByProductID: ["app.readerpod.pro.annual": .eligible]
        )
        if case .loaded(let plans) = eligibleState {
            #expect(plans.count == 2)
            #expect(plans[0].headlinePrice == "¥428.00")
            #expect(plans[0].savingsBadge == "Save 39%")
            #expect(plans[0].trialNote == "Try free for 7 days")
            #expect(plans[1].headlinePrice == "¥58.00")
            #expect(plans[1].trialNote == nil)
        } else {
            Issue.record("Expected loaded state for valid store products")
        }

        // Ineligible or unknown eligibility -> fail-closed: trial note MUST be nil
        let ineligibleState = PaywallPricingEvaluator.buildDisplayState(
            annual: annual,
            monthly: monthly,
            eligibilityByProductID: ["app.readerpod.pro.annual": .unknown]
        )
        if case .loaded(let plans) = ineligibleState {
            #expect(plans[0].trialNote == nil)
        } else {
            Issue.record("Expected loaded state for ineligible trial user")
        }

        // Without monthly reference -> savingsBadge MUST be nil (never fabricate discount)
        let annualOnly = PaywallPricingEvaluator.buildDisplayState(
            annual: annual,
            monthly: nil,
            eligibilityByProductID: [:]
        )
        if case .loaded(let plans) = annualOnly {
            #expect(plans[0].savingsBadge == nil)
        } else {
            Issue.record("Expected loaded state for annual-only catalog")
        }
    }

    @Test func entitlementLifecycleCoversPurchaseCancelRefundRestoreTrialRenewalGraceRevokeAndCrossDevice() {
        let baseNow = Date(timeIntervalSince1970: 1_796_800_000) // 2026-12-09 UTC
        let oneMonthLater = baseNow.addingTimeInterval(30 * 86_400)
        let oneYearLater = baseNow.addingTimeInterval(365 * 86_400)
        let twoYearsLater = baseNow.addingTimeInterval(730 * 86_400)

        var iphone = EntitlementStateMachine()
        #expect(iphone.isProEntitled == false)

        // 1. Unverified JWS purchase -> fail-closed (never unlocks Pro)
        iphone.apply(
            .purchaseCompleted(
                productID: "app.readerpod.pro.annual",
                jwsVerified: false,
                isTrial: false,
                expiresAt: oneYearLater,
                eventTimestampMs: 1_000
            ),
            now: baseNow
        )
        #expect(iphone.isProEntitled == false)

        // 2. User cancels sheet -> remains Free
        iphone.apply(.purchaseUserCancelled, now: baseNow)
        #expect(iphone.isProEntitled == false)

        // 3. Pending Ask-to-Buy -> pendingApproval, NOT unlocked
        iphone.apply(.purchasePendingApproval, now: baseNow)
        #expect(iphone.status == .pendingApproval)
        #expect(iphone.isProEntitled == false)

        // 4. Verified free trial purchase -> activeTrial (Pro active)
        iphone.apply(
            .purchaseCompleted(
                productID: "app.readerpod.pro.annual",
                jwsVerified: true,
                isTrial: true,
                expiresAt: baseNow.addingTimeInterval(7 * 86_400),
                eventTimestampMs: 2_000
            ),
            now: baseNow
        )
        #expect(iphone.status == .activeTrial)
        #expect(iphone.isProEntitled == true)

        // 5. Renewal -> active Pro extended
        iphone.apply(
            .renewal(
                productID: "app.readerpod.pro.annual",
                expiresAt: oneYearLater,
                eventTimestampMs: 3_000
            ),
            now: baseNow
        )
        #expect(iphone.status == .active)
        #expect(iphone.isProEntitled == true)

        // 6. Billing issue -> grace period retains access while grace valid
        iphone.apply(
            .billingGraceStarted(
                graceExpiresAt: baseNow.addingTimeInterval(7 * 86_400),
                eventTimestampMs: 4_000
            ),
            now: baseNow
        )
        #expect(iphone.status == .billingGrace)
        #expect(iphone.isProEntitled == true)

        // 7. Recovery renewal -> returns to active, clears grace
        iphone.apply(
            .renewal(
                productID: "app.readerpod.pro.annual",
                expiresAt: twoYearsLater,
                eventTimestampMs: 5_000
            ),
            now: baseNow
        )
        #expect(iphone.status == .active)
        #expect(iphone.gracePeriodExpiresAt == nil)

        // 8. Stale out-of-order expiration event (older timestamp) MUST NOT overwrite newer renewal
        iphone.apply(.expired(expiredAt: baseNow, eventTimestampMs: 4_500), now: baseNow)
        #expect(iphone.status == .active)
        #expect(iphone.isProEntitled == true)

        // 9. Voluntary cancellation with remaining paid period keeps Pro until period ends
        iphone.apply(.cancellation(expiresAt: oneMonthLater, eventTimestampMs: 6_000), now: baseNow)
        #expect(iphone.status == .active)
        #expect(iphone.isProEntitled == true)

        // 10. Refund / revocation immediately revokes Pro with ZERO user data loss
        iphone.apply(.refundedOrRevoked(revocationDate: baseNow, eventTimestampMs: 7_000), now: baseNow)
        #expect(iphone.status == .revoked)
        #expect(iphone.isProEntitled == false)
        #expect(iphone.localUserLibraryItemCount == 12)
        #expect(iphone.localHighlightCount == 34)

        // 11. Restore with no active subscription stays Free; restore with active recovers Pro
        iphone.apply(.restoreCompleted(activeProductID: nil, expiresAt: nil, eventTimestampMs: 8_000), now: baseNow)
        #expect(iphone.isProEntitled == false)
        iphone.apply(
            .restoreCompleted(
                activeProductID: "app.readerpod.pro.monthly",
                expiresAt: oneMonthLater,
                eventTimestampMs: 9_000
            ),
            now: baseNow
        )
        #expect(iphone.status == .active)
        #expect(iphone.activeProductID == "app.readerpod.pro.monthly")
        #expect(iphone.isProEntitled == true)

        // 12. Network refresh failure preserves state & never loses user data
        iphone.apply(.networkRefreshFailed, now: baseNow)
        #expect(iphone.isProEntitled == true)
        #expect(iphone.localUserLibraryItemCount == 12)

        // 13. Cross-device iPad / reinstall repair via StoreKit 2 Transaction.currentEntitlements
        var ipad = EntitlementStateMachine()
        #expect(ipad.isProEntitled == false)
        // Revoked StoreKit transaction MUST NOT unlock on iPad
        ipad.apply(
            .reinstallStoreKitRepair(
                verifiedCurrentEntitlementProductID: "app.readerpod.pro.annual",
                revocationDate: baseNow,
                expiresAt: oneYearLater,
                eventTimestampMs: 10_000
            ),
            now: baseNow
        )
        #expect(ipad.isProEntitled == false)
        // Verified non-revoked StoreKit entitlement repairs iPad state
        ipad.apply(
            .reinstallStoreKitRepair(
                verifiedCurrentEntitlementProductID: "app.readerpod.pro.annual",
                revocationDate: nil,
                expiresAt: oneYearLater,
                eventTimestampMs: 10_001
            ),
            now: baseNow
        )
        #expect(ipad.status == .active)
        #expect(ipad.isProEntitled == true)
    }

    @Test func purchaseAndRestoreFlowsRouteThroughLiveServicesManagerWithVendorFreeDiagnostics() throws {
        let iosDir = iosDirectoryURL()
        let liveServicesURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/Services/LiveServicesManager.swift")
        let paywallURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/ProPaywallView.swift")
        let promoURL = iosDir.appendingPathComponent("Apps/ReaderPodApp/SharedUI/PromotionalOfferPopupView.swift")

        let liveServicesSrc = try String(contentsOf: liveServicesURL, encoding: .utf8)
        let paywallSrc = try String(contentsOf: paywallURL, encoding: .utf8)
        let promoSrc = try String(contentsOf: promoURL, encoding: .utf8)

        // 1. Both paywall & promotional popup MUST route purchases through LiveServicesManager.purchasePackage(
        //    and classify purchase/restore errors through LiveServicesManager.classifyPurchaseError(
        //    with ZERO direct Purchases.shared.purchase( bypasses.
        for (name, src) in [("ProPaywallView.swift", paywallSrc), ("PromotionalOfferPopupView.swift", promoSrc)] {
            #expect(src.contains("LiveServicesManager.purchasePackage("), "\(name) must route purchases through LiveServicesManager.purchasePackage(")
            #expect(src.contains("LiveServicesManager.classifyPurchaseError("), "\(name) must classify errors through LiveServicesManager.classifyPurchaseError(")
            #expect(!src.contains("Purchases.shared.purchase("), "\(name) must not call Purchases.shared.purchase( directly")
            #expect(src.contains(".shouldShowAlert"), "\(name) must suppress alerts when shouldShowAlert == false")
            #expect(src.contains(".isRetryable"), "\(name) must clear pendingRetryAction when isRetryable == false")
        }

        // 2. LiveServicesManager must expose single-source-of-truth purchase outcome & error classification APIs,
        //    sync Clerk -> RevenueCat identity before checkout, recover already-purchased entitlements,
        //    and emit structured os.Logger + PostHog diagnostics.
        #expect(liveServicesSrc.contains("public enum PurchaseFlowOutcome: Sendable, Equatable"))
        #expect(liveServicesSrc.contains("public struct PurchaseErrorPresentation: Sendable, Equatable"))
        #expect(liveServicesSrc.contains("public static func purchasePackage("))
        #expect(liveServicesSrc.contains("public nonisolated static func classifyPurchaseError("))
        #expect(liveServicesSrc.contains("syncRevenueCatIdentity(userID:"))
        #expect(liveServicesSrc.contains("Purchases.shared.appUserID"))
        #expect(liveServicesSrc.contains(#"Logger(subsystem: "app.readerpod.ios", category: "Purchases")"#))
        #expect(liveServicesSrc.contains(#"track("purchase_failed""#))
        #expect(liveServicesSrc.contains(#""rc_error_code""#))
        #expect(liveServicesSrc.contains(#""error_domain""#))
        #expect(liveServicesSrc.contains(#""error_code""#))
        #expect(liveServicesSrc.contains(#""product_id""#))

        // 3. Required error codes MUST be explicitly classified and handled
        let requiredErrorCases = [
            ".purchaseCancelledError",
            ".userCancelled",
            ".paymentCancelled",
            ".paymentPendingError",
            ".productAlreadyPurchasedError",
            ".purchaseNotAllowedError",
            ".receiptAlreadyInUseError",
            ".invalidCredentialsError",
            ".configurationError",
            ".invalidReceiptError",
            ".missingReceiptFileError",
            ".storeProblemError",
            ".productNotAvailableForPurchaseError",
            ".networkError",
            ".offlineConnectionError"
        ]
        for token in requiredErrorCases {
            #expect(
                liveServicesSrc.contains(token),
                "LiveServicesManager.swift missing handling for \(token)"
            )
        }

        // 4. User-facing alert copy inside classifyPurchaseError MUST contain ZERO "RevenueCat" vendor references
        let classifyBody = try #require(
            extractSwiftFunctionBody(named: "classifyPurchaseError", in: liveServicesSrc),
            "Could not locate classifyPurchaseError body in LiveServicesManager.swift"
        )
        let rcVendorViolations = try findRevenueCatVendorStringLiterals(in: classifyBody)
        #expect(
            rcVendorViolations.isEmpty,
            "classifyPurchaseError must never expose 'RevenueCat' in user-facing alert strings: \(rcVendorViolations)"
        )
        let aiVendorViolations = try findBannedVendorStringLiterals(in: classifyBody)
        #expect(
            aiVendorViolations.isEmpty,
            "classifyPurchaseError must not contain third-party vendor names: \(aiVendorViolations)"
        )

        // Prove the vendor-name guard genuinely fires on an injected violation sample
        let injectedSample = #"let title = "RevenueCat Verification Failed""#
        #expect(try findRevenueCatVendorStringLiterals(in: injectedSample) == ["RevenueCat Verification Failed"])
    }
}
