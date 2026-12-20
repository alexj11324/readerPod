import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Account, subscription and presentation regression properties")
struct AccountAndPresentationPropertyTests {
    @Test("Only the returning account can keep a cached completion during refresh (#625, #669)")
    func onboardingAcrossOwnerChanges() throws {
        let suite = "onboarding.properties.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for index in 0..<24 {
            let current = "account-\(index)"
            let session = "session-\(index)"
            let receipt = CloudOnboardingCompletion(service: "prod", subject: current, session: session)
            receipt.save(in: defaults)
            for changed in [
                CloudOnboardingCompletion(service: "dev", subject: current, session: session),
                CloudOnboardingCompletion(service: "prod", subject: "other", session: session),
                CloudOnboardingCompletion(service: "prod", subject: current, session: session + "-new")
            ] {
                #expect(!changed.matches(in: defaults))
                changed.revoke(in: defaults)
                #expect(receipt.matches(in: defaults))
            }

            var flow = AccountOnboarding<String>()
            flow.select(current, cachedCompletion: receipt.matches(in: defaults))
            for _ in 0...index {
                let began = flow.begin(for: current, completing: false)
                #expect(began)
                flow.receive(required: nil, for: current, completing: false)
                #expect(flow.route(for: current) == .cachedCompleted)
            }
            flow.receive(required: nil, for: current, completing: false, authorizationRejected: true)
            #expect(flow.route(for: current) == .lookupUnavailable)
            flow.select("other")
            for stale in [true, false, nil] as [Bool?] {
                flow.receive(required: stale, for: current, completing: false)
                #expect(flow.route(for: "other") == .checking)
            }
            flow.select(nil)
            #expect(flow.route(for: nil) == .signedOut)
            receipt.revoke(in: defaults)
            #expect(!receipt.matches(in: defaults))
        }
    }

    @Test("An installation with unfinished cleanup cannot inherit a previous session (#625)")
    func installResetMatrix() {
        for sentinel in [true, false] {
            for legacy in [true, false] {
                for pending in [true, false] {
                    let actual = InstallSessionResetPolicy.evaluate(
                        hasInstallSentinel: sentinel, hasPendingPurge: pending, hasAnyLegacyKey: legacy
                    )
                    let purge = pending || (!sentinel && !legacy)
                    #expect((actual == .purgeStaleKeychainSession) == purge)
                    #expect((actual == .preserveSession) == (sentinel && !pending))
                }
            }
        }
    }

    @Test("Trial days decrease through outages and stop at the exact account deadline (#517, #625)")
    func trialBoundaries() {
        for duration in 1...7 {
            let start = Date(timeIntervalSince1970: 1_800_000_000 + 137 * Double(duration))
            let end = start.addingTimeInterval(Double(duration * 86_400))
            var trial = AccountComplimentaryTrial<Int>()
            trial.switchAccount(to: duration)
            trial.apply(.init(tier: .trial, paidTier: .free, trialActive: true,
                              trialStartedAt: start, trialExpiresAt: end,
                              trialDaysRemaining: duration), for: duration)
            #expect(trial.end(for: duration, at: start.addingTimeInterval(-1)) == nil)
            for day in 0...duration {
                let now = start.addingTimeInterval(Double(day * 86_400))
                #expect(trial.daysRemaining(for: duration, at: now) == duration - day)
                trial.apply(nil, for: duration)
                #expect(trial.daysRemaining(for: duration, at: now) == duration - day)
                #expect(trial.daysRemaining(for: duration + 1, at: now) == 0)
                #expect(!trial.confirmsFree(for: duration, at: now))
            }
        }
    }

    @Test("Savings derive from relative StoreKit daily prices, independent of currency scale")
    func localizedSavings() {
        for discount in 0...100 {
            for scale in [1, 10, 100, 1_000] {
                let savings = PromoPopupPolicyEngine.computeVerifiedSavingsPercent(
                    offerPrice: Decimal((100 - discount) * scale * 7), offerDays: 7,
                    regularPrice: Decimal(100 * scale * 30), regularDays: 30
                )
                let expected: Int? = (5...99).contains(discount) ? discount : nil
                #expect(savings == expected)
            }
        }
    }

    @Test("Add Sources changes route without stacking sheets or retaining a dismissed Gmail session (#714)")
    func sourceSheetTransitions() {
        var state = SourceAddStateMachine()
        let entries: [SourceAddEntryPoint] = [
            .followingToolbar, .followingEmptyState, .inboxEmptyState, .inboxExpiredBanner, .deepLink
        ]
        for entry in entries {
            for health in [GmailConnectionStateKind.disconnected, .connected, .sessionExpired] {
                state.presentGmailManagement(health: health, from: entry)
                #expect(state.activeRoute?.openGmailManagement == (health != .disconnected))
                for tab in SourceAddTab.allCases {
                    for submode in SourceAddNewsletterSubmode.allCases {
                        state.presentAddSources(tab: tab, newsletterSubmode: submode, from: .followingToolbar)
                        #expect(state.activeSheetDepth == 1)
                        #expect(state.activeRoute?.initialTab == tab)
                        #expect(state.activeRoute?.newsletterSubmode == submode)
                        #expect(state.activeRoute?.openGmailManagement == false)
                        #expect(state.activeEntryPoint == .followingToolbar)
                    }
                }
                state.dismiss()
                state.dismiss()
                #expect(state.activeEntryPoint == nil)
                #expect(state.activeSheetDepth == 0)
            }
        }
    }

    @Test("Telemetry drops free text and preserves only bounded, opaque correlation IDs (#55, #422)")
    func telemetryPrivacy() {
        for length in 1...76 {
            let identifier = String(repeating: "a", count: length)
            let unknownKey = "title-\(length)"
            let input: [String: ReliabilityPropertyValue] = [
                "request_id": .string(identifier),
                "sample_count": .int(length),
                "stage": .string("https://publisher.example/\(identifier)?private=1"),
                unknownKey: .string(identifier)
            ]
            let result = ReliabilityPrivacySanitizer.sanitize(input)
            #expect(result.droppedKeys == [unknownKey])
            #expect(result.sanitizedProperties["stage"] == nil)
            #expect(result.sanitizedProperties["sample_count"] == .int(length))
            #expect((result.sanitizedProperties["request_id"] != nil) == (8...64).contains(length))
            let repeated = ReliabilityPrivacySanitizer.sanitize(result.sanitizedProperties)
            #expect(repeated.sanitizedProperties == result.sanitizedProperties)
        }
    }

    @Test("Masthead colors remain readable and platform hosts keep their own identity (#39, #46)")
    func mastheadContrastAndDomains() throws {
        for value in 0...255 {
            let color = String(format: "#%02X%02X%02X", value, 255 - value, value / 2)
            let black = try #require(EditorialMastheadPolicy.contrastRatio(hexA: color, hexB: "#000000"))
            let white = try #require(EditorialMastheadPolicy.contrastRatio(hexA: "#ffffff", hexB: color))
            #expect(abs(black * white - 21.0) < 0.000001)
            #expect(max(black, white) >= 4.5)
            if let dark = EditorialMastheadPolicy.resolveDarkSurfaceHex(brandColorHex: color) {
                let ratio = try #require(EditorialMastheadPolicy.contrastRatio(hexA: dark, hexB: "#ffffff"))
                #expect(ratio >= 7)
            }
            let host = "writer\(value).weixin.qq.com"
            #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: host) == "wechat.com")
            #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: host + ".example") != "wechat.com")
            #expect(EditorialMastheadPolicy.canonicalBrandDomain(for: host, sourceType: .pdf).isEmpty)
        }
    }
}

extension AccountAndPresentationPropertyTests {
    @Test("Share Sheet edits survive retries and delete only the selected pending import")
    func shareQueueReplays() throws {
        for count in [1, 2, 5, 12] {
            let db = try ReaderPodDatabase.inMemory()
            let records = (0..<count).map { index in
                PendingImportRecord(
                    idempotencyKey: "share-\(index)",
                    submittedURL: "https://journal.example/post/\(index)",
                    createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index))
                )
            }
            for record in records.reversed() {
                try db.enqueuePendingImport(record)
                try db.enqueuePendingImport(record)
            }
            let initial = try db.fetchPendingImports()
            #expect(initial == records)
            for (index, record) in records.enumerated() {
                var edited = record
                edited.note = "Saved for later \(index)"
                edited.isFavorite = index.isMultiple(of: 2)
                edited.isArchived = index.isMultiple(of: 3)
                try db.enqueuePendingImport(edited)
                for failure in 0...index {
                    try db.recordPendingImportFailure(idempotencyKey: edited.id, error: "retry-\(failure)")
                }
                let queue = try db.fetchPendingImports()
                #expect(queue.count == count - index)
                let next = try #require(queue.first)
                #expect(next.savedVia == SavedVia.shareExtension.rawValue)
                #expect(next.submittedURL == edited.submittedURL)
                #expect(next.note == edited.note)
                #expect(next.isFavorite == edited.isFavorite)
                #expect(next.isArchived == edited.isArchived)
                #expect(next.retryCount == index + 1)
                #expect(next.lastError == "retry-\(index)")
                #expect(Array(queue.dropFirst()) == Array(records.dropFirst(index + 1)))
                try db.deletePendingImport(idempotencyKey: edited.id)
                try db.deletePendingImport(idempotencyKey: edited.id)
            }
            let empty = try db.fetchPendingImports()
            #expect(empty.isEmpty)
        }
    }
}
