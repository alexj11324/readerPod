import Foundation
import Observation
import os
import ReaderPodCore

/// Coordinates Apple-compliant App Store review prompts (`requestReview`) and remote-controlled
/// random promotional discount popups with strict session-level mutual exclusion, calm-surface gating,
/// and compact (< 2 KB) scalar persistence in `UserDefaults`.
@MainActor
@Observable
public final class GrowthEngagementCoordinator {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "GrowthEngagementCoordinator")
    private static let reviewSnapshotDefaultsKey = "readerpod.growth.reviewSnapshot.v1"
    private static let promoHistoryDefaultsKey = "readerpod.growth.promoHistory.v1"

    /// Incrementing nonce observed by `ReaderPodApp` to trigger SwiftUI `@Environment(\.requestReview)`.
    public var reviewRequestNonce: Int = 0
    /// Verified live StoreKit 2 / RevenueCat promotional offer awaiting modal presentation.
    public var pendingPromoOffer: ResolvedStoreKitPromoOffer? = nil

    @ObservationIgnored private var reviewSnapshot: InAppReviewEngagementSnapshot
    @ObservationIgnored private var promoHistory: PromoPopupHistorySnapshot
    @ObservationIgnored private var didShowReviewPromptThisSession: Bool = false
    @ObservationIgnored private var didShowPromoPopupThisSession: Bool = false
    @ObservationIgnored private var hasEvaluatedPromoRollThisSession: Bool = false
    @ObservationIgnored private var isFetchingPromoOffer: Bool = false
    @ObservationIgnored private var completedArticleIDsThisSession: Set<String> = []
    @ObservationIgnored private var evaluationTask: Task<Void, Never>?

    public init() {
        self.reviewSnapshot = Self.loadCodable(
            InAppReviewEngagementSnapshot.self,
            forKey: Self.reviewSnapshotDefaultsKey
        ) ?? InAppReviewEngagementSnapshot()
        self.promoHistory = Self.loadCodable(
            PromoPopupHistorySnapshot.self,
            forKey: Self.promoHistoryDefaultsKey
        ) ?? PromoPopupHistorySnapshot()
    }

    // MARK: - Lifecycle & Positive Engagement Milestones

    public func recordAppLaunch(now: Date = Date()) {
        if reviewSnapshot.firstLaunchAt == nil {
            reviewSnapshot.firstLaunchAt = now
        }
        if promoHistory.firstLaunchAt == nil {
            promoHistory.firstLaunchAt = now
        }
        promoHistory.launchCount += 1
        persistReviewSnapshot()
        persistPromoHistory()
    }

    /// Records a completed article read (`progressRatio >= 0.90` or explicit mark-as-read).
    /// Arms a deferred review trigger so the prompt fires ONLY after the user leaves the reader.
    public func recordArticleCompleted(itemID: String, now: Date = Date()) {
        guard !itemID.isEmpty, completedArticleIDsThisSession.insert(itemID).inserted else {
            return
        }
        if reviewSnapshot.firstLaunchAt == nil {
            reviewSnapshot.firstLaunchAt = now
        }
        reviewSnapshot.completedArticleCount += 1
        reviewSnapshot.pendingTriggerReason = .articleCompleted
        persistReviewSnapshot()
    }

    public func recordHighlightCreated(now: Date = Date()) {
        if reviewSnapshot.firstLaunchAt == nil {
            reviewSnapshot.firstLaunchAt = now
        }
        reviewSnapshot.highlightCount += 1
        if reviewSnapshot.pendingTriggerReason == nil {
            reviewSnapshot.pendingTriggerReason = .highlightCreated
        }
        persistReviewSnapshot()
    }

    public func recordFolioAnswered(now: Date = Date()) {
        if reviewSnapshot.firstLaunchAt == nil {
            reviewSnapshot.firstLaunchAt = now
        }
        reviewSnapshot.folioSuccessCount += 1
        if reviewSnapshot.pendingTriggerReason == nil {
            reviewSnapshot.pendingTriggerReason = .folioAnswered
        }
        persistReviewSnapshot()
    }

    public func recordArticleSaved(now: Date = Date()) {
        if reviewSnapshot.firstLaunchAt == nil {
            reviewSnapshot.firstLaunchAt = now
        }
        reviewSnapshot.savedArticleCount += 1
        if reviewSnapshot.pendingTriggerReason == nil {
            reviewSnapshot.pendingTriggerReason = .articleSaved
        }
        persistReviewSnapshot()
    }

    // MARK: - Calm-Surface Evaluation (Mutual Exclusion)

    public func cancelScheduledEvaluation() {
        evaluationTask?.cancel()
        evaluationTask = nil
    }

    /// Evaluates review prompt and random promotional popup eligibility after a short settle delay
    /// on a calm, non-reading surface. Never interrupts onboarding, active reading, or open modals.
    public func scheduleCalmSurfaceEvaluation(
        hasCompletedOnboarding: @escaping @MainActor () -> Bool,
        isProEntitled: @escaping @MainActor () -> Bool,
        isCalmSurface: @escaping @MainActor () -> Bool,
        delayMilliseconds: Int = 900
    ) {
        evaluationTask?.cancel()
        evaluationTask = Task { @MainActor [weak self] in
            if delayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            }
            guard !Task.isCancelled, let self else { return }
            await self.evaluateNow(
                hasCompletedOnboarding: hasCompletedOnboarding,
                isProEntitled: isProEntitled,
                isCalmSurface: isCalmSurface
            )
        }
    }

    private func evaluateNow(
        hasCompletedOnboarding: @escaping @MainActor () -> Bool,
        isProEntitled: @escaping @MainActor () -> Bool,
        isCalmSurface: @escaping @MainActor () -> Bool,
        now: Date = Date()
    ) async {
        let onboardingDone = hasCompletedOnboarding()
        let calm = isCalmSurface()

        // 1. Evaluate Apple native In-App Review Prompt first (highest trust, mutual exclusion with promos)
        let reviewEnabled = LiveServicesManager.isFeatureEnabled(.inAppReviewPromptEnabled)
        let reviewConfig = LiveServicesManager.inAppReviewRemoteConfig()
        let appVersion = Self.currentAppMarketingVersion
        let reviewContext = InAppReviewSurfaceContext(
            hasCompletedOnboarding: onboardingDone,
            isCalmSurface: calm,
            currentAppVersion: appVersion,
            didShowReviewPromptThisSession: didShowReviewPromptThisSession,
            didShowPromoPopupThisSession: didShowPromoPopupThisSession
        )

        switch InAppReviewPolicyEngine.evaluate(
            isFeatureEnabled: reviewEnabled,
            config: reviewConfig,
            snapshot: reviewSnapshot,
            context: reviewContext,
            now: now
        ) {
        case .requestReview(let reason):
            didShowReviewPromptThisSession = true
            InAppReviewPolicyEngine.recordPromptShown(
                in: &reviewSnapshot,
                appVersion: appVersion,
                now: now
            )
            persistReviewSnapshot()
            LiveServicesManager.track(
                "in_app_review_prompt_requested",
                properties: [
                    "trigger_reason": reason.rawValue,
                    "completed_articles": reviewSnapshot.completedArticleCount,
                    "total_positive_events": reviewSnapshot.totalPositiveEvents,
                    "prompts_in_365d": reviewSnapshot.promptHistoryDates.count,
                    "app_version": appVersion
                ]
            )
            Self.logger.info("Requesting native StoreKit review prompt (reason: \(reason.rawValue, privacy: .public))")
            reviewRequestNonce &+= 1
            return

        case .skip:
            break
        }

        // 2. Evaluate Random Promotional Discount Popup (only for Free users on calm surfaces, max 1 roll/session)
        guard !isFetchingPromoOffer, pendingPromoOffer == nil else { return }

        let promoEnabled = LiveServicesManager.isFeatureEnabled(.promoPopupEnabled)
        let promoConfig = LiveServicesManager.promoPopupRemoteConfig()
        let promoContext = PromoPopupSurfaceContext(
            hasCompletedOnboarding: onboardingDone,
            isCalmSurface: calm,
            didShowReviewPromptThisSession: didShowReviewPromptThisSession,
            didShowPromoPopupThisSession: didShowPromoPopupThisSession,
            hasEvaluatedPromoRollThisSession: hasEvaluatedPromoRollThisSession
        )

        let randomRoll = Double.random(in: 0.0..<1.0)
        let promoDecision = PromoPopupPolicyEngine.evaluateEligibility(
            isFeatureEnabled: promoEnabled,
            isProEntitled: isProEntitled(),
            config: promoConfig,
            history: promoHistory,
            context: promoContext,
            randomRoll: randomRoll,
            now: now
        )

        switch promoDecision {
        case .skip(let reason):
            if reason == .probabilityNotSelected {
                hasEvaluatedPromoRollThisSession = true
            }
            return

        case .eligibleToFetchOffer(let campaignID):
            hasEvaluatedPromoRollThisSession = true
            isFetchingPromoOffer = true
            defer { isFetchingPromoOffer = false }

            guard let resolvedOffer = await LiveServicesManager.resolveLivePromotionalOffer(
                config: promoConfig,
                now: now
            ) else {
                LiveServicesManager.track(
                    "promo_popup_skipped",
                    properties: [
                        "campaign_id": campaignID,
                        "reason": "no_verified_storekit_offer"
                    ]
                )
                return
            }

            // Re-verify calm surface & entitlement after async StoreKit fetch so we never interrupt mid-navigation.
            guard !Task.isCancelled,
                  hasCompletedOnboarding(),
                  !isProEntitled(),
                  isCalmSurface(),
                  !didShowReviewPromptThisSession,
                  !didShowPromoPopupThisSession
            else {
                return
            }

            didShowPromoPopupThisSession = true
            PromoPopupPolicyEngine.recordImpression(
                in: &promoHistory,
                campaignID: campaignID,
                now: Date()
            )
            persistPromoHistory()

            LiveServicesManager.track(
                "promo_popup_shown",
                properties: [
                    "campaign_id": campaignID,
                    "offer_kind": resolvedOffer.presentation.offerKind.rawValue,
                    "product_id": resolvedOffer.presentation.productID,
                    "offer_identifier": resolvedOffer.presentation.offerIdentifier ?? "default",
                    "trigger_probability": promoConfig.triggerProbability
                ]
            )
            Self.logger.info(
                "Presenting verified StoreKit promo popup (campaign: \(campaignID, privacy: .public), kind: \(resolvedOffer.presentation.offerKind.rawValue, privacy: .public))"
            )
            pendingPromoOffer = resolvedOffer
        }
    }

    public func handlePromoDismissed(offer: ResolvedStoreKitPromoOffer) {
        PromoPopupPolicyEngine.recordDismissal(in: &promoHistory)
        persistPromoHistory()
        if pendingPromoOffer?.id == offer.id {
            pendingPromoOffer = nil
        }
        LiveServicesManager.track(
            "promo_popup_dismissed",
            properties: [
                "campaign_id": offer.presentation.campaignID,
                "offer_kind": offer.presentation.offerKind.rawValue,
                "product_id": offer.presentation.productID
            ]
        )
    }

    public func handlePromoPurchased(offer: ResolvedStoreKitPromoOffer) {
        if pendingPromoOffer?.id == offer.id {
            pendingPromoOffer = nil
        }
        LiveServicesManager.track(
            "promo_popup_purchased",
            properties: [
                "campaign_id": offer.presentation.campaignID,
                "offer_kind": offer.presentation.offerKind.rawValue,
                "product_id": offer.presentation.productID
            ]
        )
    }

    // MARK: - Persistence Helpers

    private static var currentAppMarketingVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1.0.0"
    }

    private func persistReviewSnapshot() {
        Self.saveCodable(reviewSnapshot, forKey: Self.reviewSnapshotDefaultsKey)
    }

    private func persistPromoHistory() {
        Self.saveCodable(promoHistory, forKey: Self.promoHistoryDefaultsKey)
    }

    private static func loadCodable<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func saveCodable<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
