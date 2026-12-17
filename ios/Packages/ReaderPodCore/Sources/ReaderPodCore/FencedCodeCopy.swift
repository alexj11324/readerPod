import Foundation

/// Compares a rendered fenced block with the current, already authorized reader projection.
/// This type does not resolve a reader, authorize content, or write to the clipboard.
public enum FencedCodeCopy {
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
