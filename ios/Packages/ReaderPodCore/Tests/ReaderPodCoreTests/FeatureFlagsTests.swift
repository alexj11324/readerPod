import Foundation
import ReaderPodCore
import Testing

private struct MockFeatureFlagProvider: FeatureFlagRemoteProvider {
    let values: [String: FeatureFlagValue]
    let payloads: [String: Data]

    init(
        values: [String: FeatureFlagValue] = [:],
        payloads: [String: Data] = [:]
    ) {
        self.values = values
        self.payloads = payloads
    }

    func rawFlagValue(forKey key: String) -> FeatureFlagValue? {
        values[key]
    }

    func rawPayloadData(forKey key: String) -> Data? {
        payloads[key]
    }
}

struct FeatureFlagsTests {
    @Test func unconfiguredProviderFallsBackToSafeLocalDefaults() {
        let evaluator = FeatureFlagEvaluator(provider: nil)

        #expect(evaluator.isEnabled(.aiFolioEnabled) == true)
        #expect(evaluator.isEnabled(.bilingualTranslationEnabled) == true)
        #expect(evaluator.isEnabled(.extractionApifyFallback) == false)
        #expect(evaluator.isEnabled(.liquidGlassChrome) == true)
        #expect(evaluator.isEnabled(.markdownFirstReader) == true)
        #expect(evaluator.isEnabled(.inAppReviewPromptEnabled) == true)
        #expect(evaluator.isEnabled(.promoPopupEnabled) == false)
        #expect(evaluator.isEnabled(.externalAppImportEnabled) == false)
        #expect(evaluator.isEnabled(.offerCodeRedemptionEnabled) == true)
        #expect(ReaderPodFeatureFlag.offerCodeRedemptionEnabled.rawValue == "offer_code_redemption_enabled")
        #expect(evaluator.isEnabled(.gmailNewsletterSyncEnabled) == false)
        #expect(evaluator.isEnabled(.dataExportEnabled) == false)
        #expect(evaluator.isEnabled(.mimoVoicesEnabled) == false)
        #expect(evaluator.isEnabled(.feedsCloudSyncOnly) == false)
        #expect(ReaderPodFeatureFlag.feedsCloudSyncOnly.rawValue == "feeds_cloud_sync_only")
        #expect(evaluator.isEnabled(.proManualFeedRefreshEnabled) == false)
        #expect(ReaderPodFeatureFlag.proManualFeedRefreshEnabled.rawValue == "pro_manual_feed_refresh_enabled")
    }

    @Test func remoteKillSwitchDisablesEveryFlagWhenOff() {
        let provider = MockFeatureFlagProvider(values: [
            ReaderPodFeatureFlag.aiFolioEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.bilingualTranslationEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.extractionApifyFallback.rawValue: .bool(false),
            ReaderPodFeatureFlag.liquidGlassChrome.rawValue: .bool(false),
            ReaderPodFeatureFlag.markdownFirstReader.rawValue: .bool(false),
            ReaderPodFeatureFlag.inAppReviewPromptEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.promoPopupEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.externalAppImportEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.offerCodeRedemptionEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.gmailNewsletterSyncEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.dataExportEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.mimoVoicesEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.feedsCloudSyncOnly.rawValue: .bool(false),
            ReaderPodFeatureFlag.proManualFeedRefreshEnabled.rawValue: .bool(false)
        ])
        let evaluator = FeatureFlagEvaluator(provider: provider)

        for flag in ReaderPodFeatureFlag.allCases {
            #expect(evaluator.isEnabled(flag) == false, "Expected \(flag.rawValue) to be OFF")
        }
    }

    @Test func remoteFlagsEnableEveryFlagWhenOn() {
        let provider = MockFeatureFlagProvider(values: [
            ReaderPodFeatureFlag.aiFolioEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.bilingualTranslationEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.extractionApifyFallback.rawValue: .bool(true),
            ReaderPodFeatureFlag.liquidGlassChrome.rawValue: .bool(true),
            ReaderPodFeatureFlag.markdownFirstReader.rawValue: .bool(true),
            ReaderPodFeatureFlag.inAppReviewPromptEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.promoPopupEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.externalAppImportEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.offerCodeRedemptionEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.gmailNewsletterSyncEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.dataExportEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.mimoVoicesEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.feedsCloudSyncOnly.rawValue: .bool(true),
            ReaderPodFeatureFlag.proManualFeedRefreshEnabled.rawValue: .bool(true)
        ])
        let evaluator = FeatureFlagEvaluator(provider: provider)

        for flag in ReaderPodFeatureFlag.allCases {
            #expect(evaluator.isEnabled(flag) == true, "Expected \(flag.rawValue) to be ON")
        }
    }

    @Test func stringVariantsAndMalformedRemotePayloadsDegradeSafely() {
        let provider = MockFeatureFlagProvider(values: [
            ReaderPodFeatureFlag.aiFolioEnabled.rawValue: .string("off"),
            ReaderPodFeatureFlag.extractionApifyFallback.rawValue: .string("enabled"),
            ReaderPodFeatureFlag.bilingualTranslationEnabled.rawValue: .string("unexpected-variant"),
            ReaderPodFeatureFlag.liquidGlassChrome.rawValue: .string("FALSE")
        ])
        let evaluator = FeatureFlagEvaluator(provider: provider)

        #expect(evaluator.isEnabled(.aiFolioEnabled) == false)
        #expect(evaluator.isEnabled(.extractionApifyFallback) == true)
        // Unrecognized variant falls back to local defaultValue (true)
        #expect(evaluator.isEnabled(.bilingualTranslationEnabled) == true)
        #expect(evaluator.isEnabled(.liquidGlassChrome) == false)
    }

    @Test func localOverrideTakesPrecedenceOverRemoteValue() {
        let provider = MockFeatureFlagProvider(values: [
            ReaderPodFeatureFlag.aiFolioEnabled.rawValue: .bool(true),
            ReaderPodFeatureFlag.extractionApifyFallback.rawValue: .bool(false)
        ])
        let evaluator = FeatureFlagEvaluator(
            provider: provider,
            overrides: [
                .aiFolioEnabled: false,
                .extractionApifyFallback: true
            ]
        )

        #expect(evaluator.isEnabled(.aiFolioEnabled) == false)
        #expect(evaluator.isEnabled(.extractionApifyFallback) == true)
    }

    @Test func parseRemoteObjectHandlesPostHogBridgeTypes() {
        #expect(FeatureFlagEvaluator.parseRemoteObject(true) == .bool(true))
        #expect(FeatureFlagEvaluator.parseRemoteObject(false) == .bool(false))
        #expect(FeatureFlagEvaluator.parseRemoteObject("disabled") == .string("disabled"))
        #expect(FeatureFlagEvaluator.parseRemoteObject(nil) == nil)
        #expect(FeatureFlagEvaluator.parseRemoteObject(["nested": "dict"]) == nil)
    }

    @Test func decodePayloadSupportsRemoteJSONAndLocalOverrides() throws {
        let remoteJSON = #"{"trigger_probability": 0.4, "cooldown_days": 10, "campaign_id": "spring_sale"}"#
        let remoteData = try #require(FeatureFlagEvaluator.serializePayloadObject(remoteJSON))
        let provider = MockFeatureFlagProvider(
            values: [ReaderPodFeatureFlag.promoPopupEnabled.rawValue: .bool(true)],
            payloads: [ReaderPodFeatureFlag.promoPopupEnabled.rawValue: remoteData]
        )

        let evaluator = FeatureFlagEvaluator(provider: provider)
        let decoded = try #require(evaluator.decodePayload(PromoPopupRemoteConfig.self, for: .promoPopupEnabled))
        #expect(decoded.campaignID == "spring_sale")
        #expect(decoded.triggerProbability == 0.4)
        #expect(decoded.cooldownDays == 10)

        let dictPayload = FeatureFlagEvaluator.serializePayloadObject(["min_completed_articles": 5])
        #expect(dictPayload != nil)
        #expect(FeatureFlagEvaluator.serializePayloadObject("not-json") == nil)
        #expect(FeatureFlagEvaluator.serializePayloadObject(nil) == nil)

        let overrideData = try JSONEncoder().encode(
            PromoPopupRemoteConfig(campaignID: "qa_override", triggerProbability: 1.0)
        )
        let overriddenEvaluator = FeatureFlagEvaluator(
            provider: provider,
            payloadOverrides: [.promoPopupEnabled: overrideData]
        )
        let overridden = try #require(
            overriddenEvaluator.decodePayload(PromoPopupRemoteConfig.self, for: .promoPopupEnabled)
        )
        #expect(overridden.campaignID == "qa_override")
        #expect(overridden.triggerProbability == 1.0)
    }

    @Test func offerCodeRedemptionFlagDefaultsOnAndHonorsRemoteKillSwitchAndLocalOverride() {
        #expect(ReaderPodFeatureFlag.offerCodeRedemptionEnabled.rawValue == "offer_code_redemption_enabled")
        #expect(FeatureFlagEvaluator(provider: nil).isEnabled(.offerCodeRedemptionEnabled) == true)

        let remoteOffProvider = MockFeatureFlagProvider(values: [
            ReaderPodFeatureFlag.offerCodeRedemptionEnabled.rawValue: .string("off")
        ])
        #expect(FeatureFlagEvaluator(provider: remoteOffProvider).isEnabled(.offerCodeRedemptionEnabled) == false)

        let overridden = FeatureFlagEvaluator(
            provider: remoteOffProvider,
            overrides: [.offerCodeRedemptionEnabled: true]
        )
        #expect(overridden.isEnabled(.offerCodeRedemptionEnabled) == true)
    }
}
