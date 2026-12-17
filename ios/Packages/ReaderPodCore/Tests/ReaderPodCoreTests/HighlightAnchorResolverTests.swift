import Foundation
import ReaderPodCore
import Testing

@Suite("Highlight Anchor Resolver Tests (#47)")
struct HighlightAnchorResolverTests {

    @Test("Repeated identical quotes in same paragraph resolve to distinct exact UTF-16 ranges")
    func repeatedQuotesDisambiguatedByExactUTF16Offset() throws {
        let paragraph = "Read a river like a river, and let the river carry ideas downstream."
        let firstAnchor = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0001_aaaaaaaa",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 7, length: 5),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )
        let secondAnchor = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0001_aaaaaaaa",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 20, length: 5),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )
        let thirdAnchor = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0001_aaaaaaaa",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 39, length: 5),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )

        let batch = HighlightAnchorResolver.resolveBatch(
            anchors: [firstAnchor, secondAnchor, thirdAnchor],
            in: paragraph,
            targetLocatorID: "blk_v1_0001_aaaaaaaa",
            targetTrack: .original
        )

        #expect(batch.count == 3)
        #expect(batch[0].status == .exactOffset)
        #expect(batch[0].utf16Range == UTF16TextRange(location: 7, length: 5))
        #expect(batch[1].status == .exactOffset)
        #expect(batch[1].utf16Range == UTF16TextRange(location: 20, length: 5))
        #expect(batch[2].status == .exactOffset)
        #expect(batch[2].utf16Range == UTF16TextRange(location: 39, length: 5))
    }

    @Test("Repeated quote re-anchors via prefix/suffix context after content_version shift")
    func repeatedQuoteReanchorsViaContextAfterEdit() throws {
        let v1 = "Read a river like a river, and let the river carry ideas downstream."
        let thirdAnchor = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0001_aaaaaaaa",
                in: v1,
                selectedUTF16Range: UTF16TextRange(location: 39, length: 5),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )

        // Editor prepends a 14-UTF16-unit phrase in contentVersion 2, shifting all offsets by +14.
        let v2 = "Always start: Read a river like a river, and let the river carry ideas downstream."
        let resolved = HighlightAnchorResolver.resolve(
            anchor: thirdAnchor,
            in: v2,
            targetLocatorID: "blk_v1_0001_aaaaaaaa",
            targetTrack: .original
        )

        #expect(resolved.status == .contextDisambiguated)
        #expect(resolved.utf16Range == UTF16TextRange(location: 53, length: 5))
    }

    @Test("Overlapping highlights in the same paragraph both resolve independently")
    func overlappingHighlightsResolveIndependently() throws {
        let paragraph = "Native TextKit 2 highlights avoid thick multi-line slabs."
        let outer = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0002_bbbbbbbb",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 7, length: 20),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )
        let inner = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0002_bbbbbbbb",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 17, length: 16),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )

        let outerRes = HighlightAnchorResolver.resolve(
            anchor: outer,
            in: paragraph,
            targetLocatorID: "blk_v1_0002_bbbbbbbb",
            targetTrack: .original
        )
        let innerRes = HighlightAnchorResolver.resolve(
            anchor: inner,
            in: paragraph,
            targetLocatorID: "blk_v1_0002_bbbbbbbb",
            targetTrack: .original
        )

        #expect(outerRes.utf16Range == UTF16TextRange(location: 7, length: 20))
        #expect(innerRes.utf16Range == UTF16TextRange(location: 17, length: 16))
    }

    @Test("CJK + emoji UTF-16 surrogate pairs resolve accurately and reject mid-surrogate splits")
    func cjkAndEmojiUTF16SurrogateSafety() throws {
        let text = "🌊把待读清单当作一条河流，👨‍👩‍👧‍👦不必喝光整条河流。"
        let firstRiverRange = try #require(text.range(of: "河流"))
        let secondRiverRange = try #require(text.range(of: "河流", range: firstRiverRange.upperBound..<text.endIndex))
        let secondUTF16 = UTF16TextRange(
            location: text.utf16.distance(from: text.utf16.startIndex, to: secondRiverRange.lowerBound),
            length: text.utf16.distance(from: secondRiverRange.lowerBound, to: secondRiverRange.upperBound)
        )

        let anchor = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0003_cccccccc",
                in: text,
                selectedUTF16Range: secondUTF16,
                track: .translation,
                viewLanguage: "zh-Hans",
                contentVersion: 2
            )
        )
        let resolved = HighlightAnchorResolver.resolve(
            anchor: anchor,
            in: text,
            targetLocatorID: "blk_v1_0003_cccccccc",
            targetTrack: .translation,
            targetLanguage: "zh-Hans"
        )
        #expect(resolved.status == .exactOffset)
        #expect(resolved.utf16Range == secondUTF16)

        // Mid-surrogate offset (location 1 splits "🌊" at 0..2) must be rejected cleanly.
        #expect(HighlightAnchorResolver.swiftRange(for: UTF16TextRange(location: 1, length: 2), in: text) == nil)
    }

    @Test("Unresolved highlight NEVER expands to whole paragraph")
    func unresolvedNeverExpandsToWholeParagraph() {
        let paragraph = "This paragraph was substantially rewritten after the highlight was created."
        let staleAnchor = HighlightAnchor(
            locatorID: "blk_v1_0004_dddddddd",
            utf16Start: 5,
            utf16Length: 18,
            quotedText: "deleted quote text",
            prefixContext: "old prefix ",
            suffixContext: " old suffix",
            track: .original,
            viewLanguage: "en",
            contentVersion: 1
        )

        let resolved = HighlightAnchorResolver.resolve(
            anchor: staleAnchor,
            in: paragraph,
            targetLocatorID: "blk_v1_0004_dddddddd",
            targetTrack: .original
        )

        #expect(resolved.status == .unresolved)
        #expect(resolved.utf16Range == nil)
        #expect(resolved.failureReason == .quoteNotFound)
    }

    @Test("Legacy unanchored annotation recovers on unique match and fails closed on ambiguous duplicate")
    func legacyAnnotationRecoveryAndAmbiguityFailClosed() {
        let uniqueParagraph = "Books rarely transfer tacit knowledge without spaced retrieval."
        let legacyUnique = HighlightAnchor(
            locatorID: "blk_v1_0005_eeeeeeee",
            quotedText: "tacit knowledge",
            track: .original,
            viewLanguage: "en",
            contentVersion: 1
        )

        let uniqueRes = HighlightAnchorResolver.resolve(
            anchor: legacyUnique,
            in: uniqueParagraph,
            targetLocatorID: "blk_v1_0005_eeeeeeee",
            targetTrack: .original
        )
        #expect(uniqueRes.status == .legacyUniqueMatch)
        #expect(uniqueRes.utf16Range != nil)

        // Ambiguous legacy highlight with repeated phrase and zero offsets/context MUST NOT blindly pick first!
        let repeatedParagraph = "Focus builds clarity, and clarity builds trust."
        let legacyAmbiguous = HighlightAnchor(
            locatorID: "blk_v1_0005_eeeeeeee",
            quotedText: "clarity",
            track: .original,
            viewLanguage: "en",
            contentVersion: 1
        )
        let ambiguousRes = HighlightAnchorResolver.resolve(
            anchor: legacyAmbiguous,
            in: repeatedParagraph,
            targetLocatorID: "blk_v1_0005_eeeeeeee",
            targetTrack: .original
        )
        #expect(ambiguousRes.status == .unresolved)
        #expect(ambiguousRes.utf16Range == nil)
        #expect(ambiguousRes.failureReason == .ambiguousQuote(matchCount: 2))
    }

    @Test("Original and translation tracks never cross-bind on the same locatorID")
    func trackIsolationPreventsCrossBinding() {
        let english = "Treat your queue like a river."
        let chinese = "把待读队列当作一条河流。"
        let zhAnchor = HighlightAnchor(
            locatorID: "blk_v1_0006_11111111",
            utf16Start: 9,
            utf16Length: 2,
            quotedText: "河流",
            track: .translation,
            viewLanguage: "zh-Hans",
            contentVersion: 1
        )

        let onOriginal = HighlightAnchorResolver.resolve(
            anchor: zhAnchor,
            in: english,
            targetLocatorID: "blk_v1_0006_11111111",
            targetTrack: .original
        )
        #expect(onOriginal.status == .unresolved)
        #expect(onOriginal.failureReason == .trackMismatch)

        let onTranslation = HighlightAnchorResolver.resolve(
            anchor: zhAnchor,
            in: chinese,
            targetLocatorID: "blk_v1_0006_11111111",
            targetTrack: .translation,
            targetLanguage: "zh-Hans"
        )
        #expect(onTranslation.status == .exactOffset)
        #expect(onTranslation.utf16Range == UTF16TextRange(location: 9, length: 2))

        // Different translation target language (e.g. ja vs zh-Hans) must not cross-bind.
        let wrongLang = HighlightAnchorResolver.resolve(
            anchor: zhAnchor,
            in: chinese,
            targetLocatorID: "blk_v1_0006_11111111",
            targetTrack: .translation,
            targetLanguage: "ja"
        )
        #expect(wrongLang.status == .unresolved)
        #expect(wrongLang.failureReason == .trackMismatch)
    }

    @Test("Sidecar locatorAliases transparently remap legacy block locators and terminate on cycles")
    func sidecarLocatorAliasesRemapAndTerminateOnCycles() {
        let text = "Markdown-first migration preserves historical reader highlights."
        let legacyAnchor = HighlightAnchor(
            locatorID: "legacy_blk_0007",
            quotedText: "historical reader highlights",
            track: .original,
            viewLanguage: "en",
            contentVersion: 1
        )
        let aliases = [
            "legacy_blk_0007": "blk_v1_0007_mid",
            "blk_v1_0007_mid": "blk_v1_0007_abcdef12"
        ]

        let sidecar = MarkdownSidecar(
            contentFormat: "markdown_v1",
            offsetEncoding: "utf16",
            locatorAliases: aliases
        )

        let resolved = HighlightAnchorResolver.resolve(
            anchor: legacyAnchor,
            in: text,
            targetLocatorID: "blk_v1_0007_abcdef12",
            targetTrack: .original,
            sidecar: sidecar
        )
        #expect(resolved.status == .legacyUniqueMatch)
        #expect(resolved.resolvedLocatorID == "blk_v1_0007_abcdef12")
        #expect(resolved.utf16Range != nil)

        // Cycle protection via canonical LocatorBuilder.resolveLocator
        let cyclic = ["a": "b", "b": "a"]
        let resolvedCycle = HighlightAnchorResolver.resolveLocatorAlias("a", aliases: cyclic)
        #expect(resolvedCycle == "b")
    }

    @Test("Legacy track inference distinguishes source language from translated reading language")
    func legacyTrackInference() {
        #expect(HighlightAnchorResolver.inferredLegacyTrack(viewLanguage: "en", articleDetectedLanguage: "en") == .original)
        #expect(HighlightAnchorResolver.inferredLegacyTrack(viewLanguage: "zh-Hans", articleDetectedLanguage: "en") == .translation)
        #expect(HighlightAnchorResolver.inferredLegacyTrack(viewLanguage: "zh-CN", articleDetectedLanguage: "zh-Hans") == .original)
    }

    @Test("makeAnchor trims leading/trailing whitespace while keeping exact UTF-16 offsets")
    func makeAnchorTrimsSelectionWhitespace() throws {
        let paragraph = "Start   core insight   end."
        // Select "  core insight  " (locations 6..<22)
        let anchor = try #require(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0008_88888888",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 6, length: 16),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )
        #expect(anchor.quotedText == "core insight")
        #expect(anchor.utf16Start == 8)
        #expect(anchor.utf16Length == 12)
    }
}
