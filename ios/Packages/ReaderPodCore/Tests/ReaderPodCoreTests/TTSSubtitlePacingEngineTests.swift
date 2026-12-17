import Foundation
import Testing
@testable import ReaderPodCore

@Suite("TTSSubtitlePacingEngine & SpokenTextTimeline tests")
struct TTSSubtitlePacingEngineTests {
    @Test("Non-streaming / cached block uses exact decodedDuration, never inflated estimate")
    func nonStreamingUsesExactDecodedDuration() {
        // Fast voice finished in 12s while naive initial estimate was 20s.
        let fastBlock = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 12.0,
            estimatedDuration: 20.0,
            isStreaming: false
        )
        #expect(fastBlock == 12.0)

        // Short heading decoded in 0.85s while legacy floor would have been 4.0s.
        let shortHeading = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 0.85,
            estimatedDuration: 4.0,
            isStreaming: false
        )
        #expect(shortHeading == 0.85)

        // Very short clip (< 0.5s) still uses exact decodedDuration.
        let briefClip = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 0.35,
            estimatedDuration: 1.4,
            isStreaming: false
        )
        #expect(briefClip == 0.35)

        // Slower-than-estimated completed block also uses exact decodedDuration.
        let slowBlock = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 16.5,
            estimatedDuration: 10.0,
            isStreaming: false
        )
        #expect(slowBlock == 16.5)

        // Defensive fallback if decodedDuration is zero or non-finite.
        let fallbackZero = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 0,
            estimatedDuration: 6.0,
            isStreaming: false
        )
        #expect(fallbackZero == 6.0)

        let fallbackNaN = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: .nan,
            estimatedDuration: 6.0,
            isStreaming: false
        )
        #expect(fallbackNaN == 6.0)
    }

    @Test("Streaming block uses calibrated estimate until decoded audio overtakes it, then snaps on EOF")
    func streamingEffectiveDurationProgression() {
        let midStream = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 3.5,
            estimatedDuration: 14.0,
            isStreaming: true
        )
        #expect(midStream == 14.0)

        // Slow voice still streaming past initial estimate gets bounded headroom so highlight
        // does not prematurely pin to 100% before EOF.
        let slowStreaming = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 15.0,
            estimatedDuration: 12.0,
            isStreaming: true
        )
        #expect(slowStreaming > 15.0)
        #expect(slowStreaming <= 16.5)

        // The instant streaming finishes, exact decodedDuration takes over.
        let finalized = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: 15.8,
            estimatedDuration: 12.0,
            isStreaming: false
        )
        #expect(finalized == 15.8)
    }

    @Test("Fast voice calibrates per-voice EMA speech rate and immediately tightens subsequent block estimates")
    func fastVoiceCalibratesDownward() {
        var calibrator = TTSSpeechRateCalibrator()
        let fastVoice = TTSVoiceRateKey(voiceID: "fish_en_aria", languageCode: "en-US")
        let slowVoice = TTSVoiceRateKey(voiceID: "mimo_en_dean", languageCode: "en-US")

        let paragraph = """
        Modern streaming audio pipelines decode compressed frames incrementally so playback can begin \
        within a fraction of a second, even on long essays with complex phrasing and varied cadence.
        """
        let timeline = SpokenTextTimeline(text: paragraph)
        let initialEstimate = calibrator.estimatedDuration(for: timeline, voiceKey: fastVoice)

        // Simulate a fast voice speaking the paragraph 35% faster than the initial prior.
        let actualFastDuration = initialEstimate * 0.65
        calibrator.recordObservation(timeline: timeline, actualDuration: actualFastDuration, voiceKey: fastVoice)

        let afterOneBlock = calibrator.estimatedDuration(for: timeline, voiceKey: fastVoice)
        #expect(calibrator.observationCount(for: fastVoice) == 1)
        #expect(afterOneBlock < initialEstimate)
        #expect(abs(afterOneBlock - actualFastDuration) / actualFastDuration < 0.12)

        // Two more blocks tighten convergence further.
        calibrator.recordObservation(timeline: timeline, actualDuration: actualFastDuration, voiceKey: fastVoice)
        calibrator.recordObservation(timeline: timeline, actualDuration: actualFastDuration, voiceKey: fastVoice)
        let afterThreeBlocks = calibrator.estimatedDuration(for: timeline, voiceKey: fastVoice)
        #expect(abs(afterThreeBlocks - actualFastDuration) / actualFastDuration < 0.05)

        // Separate voice remains completely unaffected.
        #expect(calibrator.observationCount(for: slowVoice) == 0)
        #expect(calibrator.estimatedDuration(for: timeline, voiceKey: slowVoice) == initialEstimate)
    }

    @Test("Slow voice calibrates upward cleanly and language keys normalize consistently")
    func slowVoiceCalibratesUpwardAndNormalizesLanguage() {
        var calibrator = TTSSpeechRateCalibrator()
        let zhCN = TTSVoiceRateKey(voiceID: "fish_bohan", languageCode: "zh-CN")
        let zhHans = TTSVoiceRateKey(voiceID: "FISH_BOHAN", languageCode: "zh-Hans")
        #expect(zhCN == zhHans)

        let chineseParagraph = "这是一段用于测试中文语音合成语速校准的长段落，包含逗号、顿号、分号与句号。它会逐步适应不同音色的真实朗读节奏。"
        let timeline = SpokenTextTimeline(text: chineseParagraph)
        let initialEstimate = calibrator.estimatedDuration(for: timeline, voiceKey: zhCN)

        // Simulate a slow, deliberate voice taking 45% longer than initial estimate.
        let actualSlowDuration = initialEstimate * 1.45
        calibrator.recordObservation(timeline: timeline, actualDuration: actualSlowDuration, voiceKey: zhCN)

        let updatedEstimate = calibrator.estimatedDuration(for: timeline, voiceKey: zhHans)
        #expect(updatedEstimate > initialEstimate)
        #expect(abs(updatedEstimate - actualSlowDuration) / actualSlowDuration < 0.14)
    }

    @Test("Calibrator ignores tiny/invalid samples and clamps extreme outliers")
    func calibratorIgnoresNoiseAndClampsOutliers() {
        var calibrator = TTSSpeechRateCalibrator()
        let key = TTSVoiceRateKey(voiceID: "edge_en_aria", languageCode: "en")
        let baseline = calibrator.unitsPerSecond(for: key)

        // Tiny single-word sample below weight/duration threshold should be ignored.
        calibrator.recordObservation(timeline: SpokenTextTimeline(text: "Hi."), actualDuration: 0.2, voiceKey: key)
        calibrator.recordObservation(timeline: SpokenTextTimeline(text: "Hello world."), actualDuration: .nan, voiceKey: key)
        calibrator.recordObservation(timeline: SpokenTextTimeline(text: "Hello world."), actualDuration: -3.0, voiceKey: key)
        #expect(calibrator.observationCount(for: key) == 0)
        #expect(calibrator.unitsPerSecond(for: key) == baseline)

        // Corrupted impossibly fast duration gets clamped to maxUnitsPerSecond.
        let longText = "This paragraph has enough words to exceed the minimum calibration weight threshold easily."
        let longTimeline = SpokenTextTimeline(text: longText)
        for _ in 0..<8 {
            calibrator.recordObservation(timeline: longTimeline, actualDuration: 0.5, voiceKey: key)
        }
        #expect(calibrator.unitsPerSecond(for: key) <= TTSSpeechRateCalibrator.maxUnitsPerSecond)
    }

    @Test(
        "Playback rates preserve 1:1 audio-timeline proportional subtitle position without double-scaling",
        arguments: [0.75, 1.0, 1.3, 1.5, 1.8, 2.0]
    )
    func playbackRateProportionality(rate: Double) throws {
        let text = "One two three four five six seven eight nine ten eleven twelve."
        let timeline = SpokenTextTimeline(text: text)
        let decodedDuration: TimeInterval = 10.0

        // At any playback rate R, wall-clock midpoint is (decodedDuration / 2) / R.
        // Because StreamingMP3AudioPlayer.currentTime reports 1.0x audio-timeline seconds
        // (wallClock * R), audioPosition at wall-clock midpoint is always 5.0s.
        let wallMidpoint = (decodedDuration * 0.5) / rate
        let audioTimelineTime = wallMidpoint * rate

        let referenceRange = try #require(
            TTSSubtitlePacingEngine.spokenRange(
                at: 5.0,
                effectiveDuration: decodedDuration,
                timeline: timeline
            )
        )
        let rateRange = try #require(
            TTSSubtitlePacingEngine.spokenRange(
                at: audioTimelineTime,
                effectiveDuration: decodedDuration,
                timeline: timeline
            )
        )
        #expect(rateRange == referenceRange)

        // At 25% and 75% wall-clock progress, audio-timeline positions match 2.5s and 7.5s exactly.
        let q1Range = try #require(
            TTSSubtitlePacingEngine.spokenRange(
                at: (decodedDuration * 0.25 / rate) * rate,
                effectiveDuration: decodedDuration,
                timeline: timeline
            )
        )
        let q3Range = try #require(
            TTSSubtitlePacingEngine.spokenRange(
                at: (decodedDuration * 0.75 / rate) * rate,
                effectiveDuration: decodedDuration,
                timeline: timeline
            )
        )
        #expect(q1Range.length < rateRange.length)
        #expect(rateRange.length < q3Range.length)
    }

    @Test("English punctuation pauses hold highlight across periods, commas, and em-dashes and snap to word boundaries")
    func englishPunctuationPausesAndWordBoundaries() throws {
        let text = "Wait, stop! Go — now."
        let timeline = SpokenTextTimeline(text: text)

        // Expect 4 spoken tokens: "Wait,", "stop!", "Go", "now."
        #expect(timeline.segments.count == 4)
        #expect(timeline.segments[0].pauseWeight == 3.2) // comma
        #expect(timeline.segments[1].pauseWeight == 6.2) // exclamation
        #expect(timeline.segments[2].pauseWeight == 3.2) // em-dash
        #expect(timeline.segments[3].pauseWeight <= 1.5) // paragraph-final period capped

        // Verify that because of the heavy `,` and `!` pauses in the first half, at 50% of the
        // audio duration we are still holding on "Wait, stop!" rather than jumping prematurely to "Go".
        let duration: TimeInterval = 4.0
        let midpointRange = try #require(
            TTSSubtitlePacingEngine.spokenRange(
                at: 2.0,
                effectiveDuration: duration,
                timeline: timeline
            )
        )
        let highlightedAtMid = String(text[try #require(Range(midpointRange, in: text))])
        #expect(highlightedAtMid == "Wait, stop!")

        // Every sample across the entire clip snaps cleanly to a valid segment end and is monotonic.
        let allowedEnds = Set(timeline.segments.map(\.utf16End))
        var prevLen = 0
        for step in 0...80 {
            let t = duration * Double(step) / 80.0
            let range = try #require(
                TTSSubtitlePacingEngine.spokenRange(at: t, effectiveDuration: duration, timeline: timeline)
            )
            #expect(range.location == 0)
            #expect(range.length >= prevLen)
            #expect(allowedEnds.contains(range.length))
            #expect(Range(range, in: text) != nil)
            prevLen = range.length
        }
        #expect(prevLen == text.utf16.count)
    }

    @Test("CJK text advances smoothly character-by-character instead of jumping to paragraph end")
    func cjkSmoothTrackingAndCommaPause() throws {
        let text = "今天天气真好，我们一起去公园散步吧。"
        let timeline = SpokenTextTimeline(text: text)

        // 16 Hanzi characters (punctuation attaches cleanly to preceding character).
        #expect(timeline.segments.count == 16)
        #expect(timeline.segments[5].pauseWeight == 3.2) // "好，" holds comma pause

        let duration: TimeInterval = 4.0
        // At 10% through the clip, ONLY the first 1-3 characters should be highlighted —
        // never the whole paragraph (regression guard for whitespace-only word snapping).
        let earlyRange = try #require(
            TTSSubtitlePacingEngine.spokenRange(at: 0.4, effectiveDuration: duration, timeline: timeline)
        )
        #expect(earlyRange.length >= 1)
        #expect(earlyRange.length <= 3)

        // At 50% through the clip, roughly halfway through the sentence.
        let midRange = try #require(
            TTSSubtitlePacingEngine.spokenRange(at: 2.0, effectiveDuration: duration, timeline: timeline)
        )
        #expect(midRange.length >= 6)
        #expect(midRange.length <= 11)

        // At end of clip, full paragraph is highlighted.
        let endRange = try #require(
            TTSSubtitlePacingEngine.spokenRange(at: duration, effectiveDuration: duration, timeline: timeline)
        )
        #expect(endRange.length == text.utf16.count)
    }

    @Test("Mixed CJK and English preserves every token and snaps English words without splitting")
    func mixedCJKAndEnglishPreservesAllTokens() throws {
        let text = "在 Cloudflare Workers 上，部署 Claude 3.7 非常快！"
        let timeline = SpokenTextTimeline(text: text)

        // Expected tokens: "在", "Cloudflare", "Workers", "上，", "部", "署", "Claude", "3.7", "非", "常", "快！"
        #expect(timeline.segments.count == 11)

        let tokenTexts = try timeline.segments.map { seg -> String in
            let swiftRange = try #require(Range(NSRange(location: seg.utf16Start, length: seg.utf16End - seg.utf16Start), in: text))
            return String(text[swiftRange])
        }
        #expect(tokenTexts == ["在", "Cloudflare", "Workers", "上，", "部", "署", "Claude", "3.7", "非", "常", "快！"])
    }

    @Test("URLs, decimals, contractions, currency, and emoji surrogate pairs stay valid and well-weighted")
    func specialTokensAndEmojiSafety() throws {
        let text = "Don't pay $3.14 at https://example.com/articles/2026/a-very-long-url-slug-here 🚀🎉 ok!"
        let timeline = SpokenTextTimeline(text: text)

        // URL segment weight is bounded so it cannot dominate the paragraph budget.
        let urlSeg = try #require(timeline.segments.first { seg in
            guard let r = Range(NSRange(location: seg.utf16Start, length: seg.utf16End - seg.utf16Start), in: text) else {
                return false
            }
            return text[r].hasPrefix("https://")
        })
        #expect(urlSeg.speechWeight <= 14.0)

        // Every sampled range converts cleanly to a Swift String range (no broken UTF-16 surrogates).
        for step in 0...50 {
            let t = 5.0 * Double(step) / 50.0
            let range = try #require(
                TTSSubtitlePacingEngine.spokenRange(at: t, effectiveDuration: 5.0, timeline: timeline)
            )
            #expect(Range(range, in: text) != nil)
        }
    }

    @Test("Empty and whitespace-only strings return nil safely")
    func emptyAndWhitespaceSafety() {
        #expect(TTSSubtitlePacingEngine.spokenRange(at: 1.0, effectiveDuration: 5.0, timeline: SpokenTextTimeline(text: "")) == nil)
        #expect(TTSSubtitlePacingEngine.spokenRange(at: 1.0, effectiveDuration: 5.0, timeline: SpokenTextTimeline(text: "   \n\t  ")) == nil)
    }
}
