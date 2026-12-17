import Foundation

/// A Save confirmation is the existing signed Library row plus its actual readable edition.
public enum DiscoverQueueSaveReceipt {
    public static func matchesArticle(_ item: LibraryItemDTO, canonicalMatches: Bool) -> Bool {
        canonicalMatches && item.articleID == item.article.id
    }

    public static func matchesReadableBody(_ item: LibraryItemDTO, content: ArticleContentPayload) -> Bool {
        guard item.importStatus == .ready,
              item.article.accessState == .publicFull || item.article.accessState == .authorizedFull,
              item.articleID == content.articleID, item.article.contentVersion == content.contentVersion
        else { return false }
        return content.blocks.contains { block in
            !["image", "video", "cover"].contains(block.blockType)
                && !block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !block.plainText.hasPrefix("Queued for extraction")
        }
    }
}
