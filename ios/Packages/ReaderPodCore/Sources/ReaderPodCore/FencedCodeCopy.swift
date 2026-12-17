import CryptoKit
import Foundation

/// Compares a rendered fenced block with the current, already authorized reader projection.
/// This type does not resolve a reader, authorize content, or write to the clipboard.
public enum FencedCodeCopy {
    public enum FailedReadDisposition: Equatable { case ignore, retain, invalidate }

    /// A superseded operation cannot mutate the newer read's proof. Cancellation
    /// and lost admission win even when the transport concurrently reports offline.
    public static func resolveFailedRead(
        isCurrent: Bool, isCancelled: Bool, isAdmitted: Bool, error: Error
    ) -> FailedReadDisposition {
        guard isCurrent else { return .ignore }
        guard !isCancelled, isAdmitted, let urlError = error as? URLError else { return .invalidate }
        return urlError.code == .notConnectedToInternet || urlError.code == .dataNotAllowed ? .retain : .invalidate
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
