import Foundation
import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Fenced code copy bytes")
struct FencedCodeCopyTests {
    @Test func exactProjectionPreservesOriginalBytes() throws {
        let text = "\tlet literal = \"资料🙂 | 猫\"  \n\n    print(literal)\n    // preserve tail  "
        let rendered = block(text)
        let second = block("  SELECT 'emoji🙂';  \n\n\t-- second fence\n  -- second tail  ", locator: "second")
        for expected in [rendered, second] {
            let actual = try #require(FencedCodeCopy.matchingText(for: expected, in: [rendered, second]))
            #expect(actual.utf8.elementsEqual(expected.plainText.utf8))
        }
    }

    @Test func noCopyWhenCurrentProjectionIsMissingReplacedOrAmbiguous() {
        let rendered = block("\tcode  \n\n🙂 ")
        let replacements = [
            [ContentBlock](),
            [block(rendered.plainText, locator: "other")],
            [block(rendered.plainText, kind: "paragraph")],
            [block(rendered.plainText.trimmingCharacters(in: .whitespacesAndNewlines))],
            [block(" code  \n🙂 ")],
            [rendered, rendered],
            [rendered, block(rendered.plainText, kind: "paragraph")]
        ]
        for current in replacements {
            #expect(FencedCodeCopy.matchingText(for: rendered, in: current) == nil)
        }
        #expect(FencedCodeCopy.matchingText(for: block("code", kind: "paragraph"), in: [block("code")]) == nil)
    }

    @Test func canonicallyEquivalentUnicodeStillRequiresIdenticalBytes() {
        let precomposed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        #expect(precomposed == decomposed)
        #expect(FencedCodeCopy.matchingText(for: block(precomposed), in: [block(decomposed)]) == nil)
    }

    @Test func proofFingerprintsBindRawBytesAndRejectDuplicateLocators() {
        let first = block("\t🙂  \n\n")
        let second = block("second", locator: "other")
        let receipt = FencedCodeCopy.Fingerprints(blocks: [first, second])
        #expect(receipt.contains(first.locatorID))
        #expect(receipt.matches(first.plainText, at: first.locatorID))
        #expect(!receipt.matches(first.plainText, at: second.locatorID))
        #expect(!receipt.matches("🙂", at: first.locatorID))
        #expect(FencedCodeCopy.Fingerprints(blocks: [first, first, first]).isEmpty)
        #expect(FencedCodeCopy.Fingerprints(blocks: [block("x", kind: "paragraph"), first]).isEmpty)
    }

    @Test func failedReadPreservesOnlyTheExactLiveAdmittedOfflineEvidence() {
        typealias Disposition = FencedCodeCopy.FailedReadDisposition
        func settle(_ code: URLError.Code, current: Bool = true, cancelled: Bool = false,
                    admitted: Bool = true) -> Disposition {
            FencedCodeCopy.resolveFailedRead(
                isCurrent: current, isCancelled: cancelled, isAdmitted: admitted, error: URLError(code)
            )
        }
        #expect(settle(.notConnectedToInternet) == .retain)
        #expect(settle(.dataNotAllowed) == .retain)
        #expect(settle(.notConnectedToInternet, cancelled: true) == .invalidate)
        #expect(settle(.notConnectedToInternet, admitted: false) == .invalidate)
        #expect(settle(.notConnectedToInternet, current: false, cancelled: true, admitted: false) == .ignore)
        #expect(settle(.userAuthenticationRequired, current: false) == .ignore)
        #expect(settle(.userAuthenticationRequired) == .invalidate)
        #expect(settle(.cancelled) == .invalidate)
        #expect(settle(.timedOut) == .invalidate)
        #expect(FencedCodeCopy.resolveFailedRead(
            isCurrent: true, isCancelled: false, isAdmitted: true, error: CocoaError(.fileReadCorruptFile)
        ) == .invalidate)
    }

    private func block(_ text: String, locator: String = "code", kind: String = "code") -> ContentBlock {
        ContentBlock(locatorID: locator, position: 0, blockType: kind, plainText: text)
    }
}
