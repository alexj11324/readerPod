import CryptoKit
import Foundation

/// Compares a rendered fenced block with the current, already authorized reader projection.
/// This type does not resolve a reader, authorize content, or write to the clipboard.
public enum FencedCodeCopy {
    /// Offline does not mint or extend proof; the same current lease and exact body still have to match.
    public static func keepsCurrentEvidenceWhenOffline(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return urlError.code == .notConnectedToInternet || urlError.code == .dataNotAllowed
    }

    /// Digests for unambiguous fenced blocks in an already authorized projection.
    public struct Fingerprints: Sendable {
        private let values: [String: SHA256.Digest]

        public init(blocks: [ContentBlock]) {
            var seen = Set<String>()
            var values: [String: SHA256.Digest] = [:]
            for block in blocks {
                guard seen.insert(block.locatorID).inserted else {
                    values[block.locatorID] = nil
                    continue
                }
                if block.blockType == "code" {
                    values[block.locatorID] = SHA256.hash(data: Array(block.plainText.utf8))
                }
            }
            self.values = values
        }

        public var isEmpty: Bool { values.isEmpty }
        public func contains(_ locatorID: String) -> Bool { values[locatorID] != nil }
        public func matches(_ text: String, at locatorID: String) -> Bool {
            values[locatorID] == SHA256.hash(data: Array(text.utf8))
        }
    }

    public static func matchingText(for rendered: ContentBlock, in currentBlocks: [ContentBlock]) -> String? {
        guard rendered.blockType == "code" else { return nil }
        var match: ContentBlock?
        for current in currentBlocks where current.locatorID == rendered.locatorID {
            guard match == nil, current.blockType == "code" else { return nil }
            match = current
        }
        guard let match, match.plainText.utf8.elementsEqual(rendered.plainText.utf8) else { return nil }
        return match.plainText
    }
}
