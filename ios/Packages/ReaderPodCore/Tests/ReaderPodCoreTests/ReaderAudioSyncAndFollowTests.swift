import Foundation
import Testing
@testable import ReaderPodCore

@Suite("TTS word-by-word highlight timeline, identity matching & Jump-to-Playing policy")
struct ReaderAudioSyncAndFollowTests {

    @Test("SpokenTextProgress emits grapheme-safe progressive and exact active-word ranges across English, CJK, and emoji")
    func spokenTextProgressWordByWordAcrossScripts() throws {
        let english = "AI 10X acceleration, in real-time: don't blink!"
        let progress = SpokenTextProgress(text: english)

        #expect(progress.range(elapsed: 0, duration: 6.0) == nil)
        #expect(progress.activeWordRange(elapsed: 0, duration: 6.0) == nil)

        let early = try #require(progress.activeProgress(elapsed: 0.15, duration: 6.0))
        let mid = try #require(progress.activeProgress(elapsed: 2.8, duration: 6.0))
        let end = try #require(progress.activeProgress(elapsed: 6.0, duration: 6.0))

        #expect(early.spokenRange.location == 0)
        #expect(early.spokenRange.length < mid.spokenRange.length)
        #expect(mid.spokenRange.length < end.spokenRange.length)
        #expect(end.spokenRange.length == english.utf16.count)

        let earlyRange = try #require(Range(early.wordRange, in: english))
        let midRange = try #require(Range(mid.wordRange, in: english))
        let endRange = try #require(Range(end.wordRange, in: english))
        let earlyWord = String(english[earlyRange])
        let midWord = String(english[midRange])
        let endWord = String(english[endRange])
        #expect(earlyWord == "AI")
        #expect(!midWord.isEmpty && !midWord.contains(" "))
        #expect(endWord == "blink")

        // Mixed CJK + English + ZWJ emoji never splits surrogate pairs and advances progressively.
        let mixed = "甲👩🏽‍💻测试AI十倍加速，继续阅读下一段。"
        let mixedProgress = SpokenTextProgress(text: mixed)
        var seenWordEnds: Set<Int> = []
        for step in 1...20 {
            let t = Double(step) * 0.5
            let resolved = try #require(mixedProgress.activeProgress(elapsed: t, duration: 10.0))
            #expect(Range(resolved.spokenRange, in: mixed) != nil)
            #expect(Range(resolved.wordRange, in: mixed) != nil)
            #expect(resolved.wordRange.length > 0)
            seenWordEnds.insert(NSMaxRange(resolved.wordRange))
        }
        #expect(seenWordEnds.count >= 8, "Expected fine-grained CJK/word progression, got \(seenWordEnds.count) distinct steps")
    }

    @Test("SpokenTextProgress effectiveDuration trusts exact decoded duration after EOF and pads only during streaming")
    func effectiveDurationStreamingVsFinalized() {
        // After streaming finishes, exact decoded duration wins even when estimate was much longer.
        let finalizedShort = SpokenTextProgress.effectiveDuration(
            decodedDuration: 4.2,
            estimatedDuration: 9.5,
            isStreaming: false
        )
        #expect(abs(finalizedShort - 4.2) < 0.0001)

        // While streaming, if decoded has not overtaken estimate, keep estimate.
        let streamingUnder = SpokenTextProgress.effectiveDuration(
            decodedDuration: 2.0,
            estimatedDuration: 6.0,
            isStreaming: true
        )
        #expect(abs(streamingUnder - 6.0) < 0.0001)

        // While streaming, if decoded overtakes estimate, apply bounded headroom so highlight doesn't pin at 100%.
        let streamingOver = SpokenTextProgress.effectiveDuration(
            decodedDuration: 8.0,
            estimatedDuration: 5.0,
            isStreaming: true
        )
        #expect(streamingOver > 8.0)
        #expect(streamingOver <= 9.5)
    }

    @Test("ReaderAudioArticleIdentity matches across preview-to-saved ID changes and tracking-param URL variants")
    func articleIdentityMatchesAcrossPreviewSaveAndXTrackingParams() {
        // Same article after bookmarking a Discover/X preview item (ID changed from preview-* to UUID).
        #expect(
            ReaderAudioArticleIdentity.matches(
                activeID: "preview-x-123",
                activeArticleID: "art_x_10x",
                activeCanonicalURL: "https://x.com/karpathy/status/1234567890?s=20&t=abc",
                currentID: "9F8B-UUID-SAVED",
                currentArticleID: "art_x_10x",
                currentCanonicalURL: "https://x.com/karpathy/status/1234567890"
            )
        )

        // Same article matched purely via canonical URL normalization when articleID is empty.
        #expect(
            ReaderAudioArticleIdentity.matches(
                activeID: "local-1",
                activeArticleID: "",
                activeCanonicalURL: "https://www.example.com/essays/ai-10x/?utm_source=x#top",
                currentID: "local-2",
                currentArticleID: "",
                currentCanonicalURL: "https://example.com/essays/ai-10x"
            )
        )

        // Distinct articles must NEVER match.
        #expect(
            !ReaderAudioArticleIdentity.matches(
                activeID: "item-a",
                activeArticleID: "art-a",
                activeCanonicalURL: "https://x.com/alice/status/111",
                currentID: "item-b",
                currentArticleID: "art-b",
                currentCanonicalURL: "https://x.com/alice/status/222"
            )
        )
    }

    @Test("ReaderAudioArticleIdentity resolves locators through direct match, projection aliases, and re-extracted text")
    func resolveActiveLocatorIDHandlesAliasesAndReextraction() {
        let blocks: [(locatorID: String, plainText: String)] = [
            ("blk_v2_0001_aa", "Opening paragraph."),
            ("blk_v2_0002_bb", "AI 10X acceleration changes everything."),
            ("blk_v2_0003_cc", "Closing remarks.")
        ]

        // 1. Direct match
        #expect(
            ReaderAudioArticleIdentity.resolveActiveLocatorID(
                rawLocatorID: "blk_v2_0002_bb",
                spokenText: nil,
                orderedBlocks: blocks
            ) == "blk_v2_0002_bb"
        )

        // 2. Alias match
        #expect(
            ReaderAudioArticleIdentity.resolveActiveLocatorID(
                rawLocatorID: "blk_v1_0002_old",
                spokenText: nil,
                orderedBlocks: blocks,
                locatorAliases: ["blk_v1_0002_old": "blk_v2_0002_bb"]
            ) == "blk_v2_0002_bb"
        )

        // 3. Exact spoken-text match after X tweet rehydration shifted block indices
        #expect(
            ReaderAudioArticleIdentity.resolveActiveLocatorID(
                rawLocatorID: "blk_v1_0001_stale",
                spokenText: "AI 10X acceleration changes everything.",
                orderedBlocks: blocks
            ) == "blk_v2_0002_bb"
        )
    }

    @Test("ReaderAudioFollowPolicy detects scroll-away direction, top-hero scroll, paused sessions, and return-to-follow")
    func jumpToPlayingScrollAwayAndDirectionDetection() {
        let locators = ["blk_0", "blk_1", "blk_2", "blk_3", "blk_4", "blk_5"]

        // On screen and following -> hidden.
        let onScreen = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: true,
            activeLocatorID: "blk_1",
            orderedLocatorIDs: locators,
            visibleLocatorIDs: ["blk_0", "blk_1", "blk_2"],
            hasReportedVisibility: true,
            centeredLocatorID: "blk_1",
            followsAudioPlayback: true
        )
        #expect(!onScreen.isScrolledAway)
        #expect(!onScreen.shouldShowJumpToPlaying)

        // User scrolled DOWN past active block (blk_1) -> shows ↑ Jump to Playing.
        let scrolledDown = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: true,
            activeLocatorID: "blk_1",
            orderedLocatorIDs: locators,
            visibleLocatorIDs: ["blk_4", "blk_5"],
            hasReportedVisibility: true,
            centeredLocatorID: "blk_4",
            followsAudioPlayback: false
        )
        #expect(scrolledDown.isScrolledAway)
        #expect(scrolledDown.shouldShowJumpToPlaying)
        #expect(scrolledDown.isActiveBlockAboveViewport)

        // User scrolled UP above active block (blk_4) -> shows ↓ Jump to Playing (even if followsAudioPlayback stayed true, e.g. Find/re-open).
        let scrolledUp = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: true,
            activeLocatorID: "blk_4",
            orderedLocatorIDs: locators,
            visibleLocatorIDs: ["blk_0", "blk_1"],
            hasReportedVisibility: true,
            centeredLocatorID: "blk_0",
            followsAudioPlayback: true
        )
        #expect(scrolledUp.isScrolledAway)
        #expect(scrolledUp.shouldShowJumpToPlaying)
        #expect(!scrolledUp.isActiveBlockAboveViewport)

        // User scrolled all the way into top hero/masthead (empty visibleLocatorIDs after visibility reported) while playing blk_3 -> ↓ Jump to Playing.
        let atHeroTop = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: true,
            activeLocatorID: "blk_3",
            orderedLocatorIDs: locators,
            visibleLocatorIDs: [],
            hasReportedVisibility: true,
            centeredLocatorID: nil,
            followsAudioPlayback: false
        )
        #expect(atHeroTop.isScrolledAway)
        #expect(atHeroTop.shouldShowJumpToPlaying)
        #expect(!atHeroTop.isActiveBlockAboveViewport)

        // User dragged slightly so active block is still visible but auto-follow disengaged -> still offers Jump to Playing to resume follow.
        let draggedInPlace = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: true,
            activeLocatorID: "blk_2",
            orderedLocatorIDs: locators,
            visibleLocatorIDs: ["blk_1", "blk_2", "blk_3"],
            hasReportedVisibility: true,
            centeredLocatorID: "blk_2",
            followsAudioPlayback: false
        )
        #expect(!draggedInPlace.isScrolledAway)
        #expect(draggedInPlace.shouldShowJumpToPlaying)

        // Inactive on this article -> always hidden.
        let inactive = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: false,
            activeLocatorID: "blk_2",
            orderedLocatorIDs: locators,
            visibleLocatorIDs: ["blk_5"],
            hasReportedVisibility: true,
            centeredLocatorID: "blk_5",
            followsAudioPlayback: false
        )
        #expect(inactive == .hidden)
    }

    @Test("Static contract: TextKit2 spoken ranges subscribe in SwiftUI View.body, Jump-to-Playing uses isolated observable state, and Reader toolbar uses speaker icon")
    func readerTTSHighlightJumpAndSpeakerIconContracts() throws {
        let iosDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let stableSpoken = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/DesignSystem/StableSpokenText.swift"), encoding: .utf8)
        let textKit2 = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift"), encoding: .utf8)
        let contentBlock = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Reader/ReaderContentBlockView.swift"), encoding: .utf8)
        let supportViews = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Reader/ReaderSupportViews.swift"), encoding: .utf8)
        let readerView = try String(contentsOf: iosDir.appendingPathComponent("Apps/ReaderPodApp/Features/Reader/ArticleReaderView.swift"), encoding: .utf8)

        // 1. TextKit2ParagraphView must take value-type spokenRange/activeWordRange (never read @Observable tickState only inside updateUIView).
        #expect(stableSpoken.contains("struct SpokenTextKit2ParagraphView: View"))
        #expect(stableSpoken.contains("audioTickState.activeSpokenRange"))
        #expect(stableSpoken.contains("tickState?.activeSpokenRange"))
        #expect(textKit2.contains("var spokenRange: NSRange?"))
        #expect(textKit2.contains("var activeWordRange: NSRange?"))
        #expect(!textKit2.contains("audioTickState?.activeSpokenRange"), "TextKit2ParagraphView must receive value-type spokenRange from a SwiftUI View.body observer")

        // 2. Jump-to-Playing uses reactive isolated ReaderAudioFollowOverlayState + ReaderJumpToPlayingOverlay.
        #expect(contentBlock.contains("final class ReaderAudioFollowOverlayState"))
        #expect(contentBlock.contains("struct ReaderJumpToPlayingOverlay: View"))
        #expect(readerView.contains("audioFollowOverlayState = ReaderAudioFollowOverlayState()"))
        #expect(readerView.contains("ReaderJumpToPlayingOverlay("))

        // 3. Reader toolbar & inline listen button use speaker iconography (never raw play triangle).
        #expect(supportViews.contains("struct ReaderListenToolbarButton: View"))
        #expect(supportViews.contains("\"speaker.wave.2.fill\" : \"speaker.wave.2\""))
        #expect(supportViews.contains("accessibilityReduceMotion"))
        #expect(readerView.contains("ReaderListenToolbarButton("))
        #expect(contentBlock.contains("Image(systemName: \"speaker.wave.2\")"))
    }
}
