import Foundation
import ReaderPodCore
import Testing

private struct MockFeatureFlagProvider: FeatureFlagRemoteProvider {
    let values: [String: FeatureFlagValue]

    func rawFlagValue(forKey key: String) -> FeatureFlagValue? {
        values[key]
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
    }

    @Test func remoteKillSwitchDisablesEveryFlagWhenOff() {
        let provider = MockFeatureFlagProvider(values: [
            ReaderPodFeatureFlag.aiFolioEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.bilingualTranslationEnabled.rawValue: .bool(false),
            ReaderPodFeatureFlag.extractionApifyFallback.rawValue: .bool(false),
            ReaderPodFeatureFlag.liquidGlassChrome.rawValue: .bool(false),
            ReaderPodFeatureFlag.markdownFirstReader.rawValue: .bool(false)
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
            ReaderPodFeatureFlag.markdownFirstReader.rawValue: .bool(true)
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
}
