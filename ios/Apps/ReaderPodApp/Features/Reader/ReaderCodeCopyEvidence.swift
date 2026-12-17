import Foundation
import ReaderPodCore
#if canImport(UIKit)
import UIKit
#endif

/// Transient proof derived only from an existing authenticated Library content
/// read. It carries no article text and is never persisted.
struct ReaderCodeCopyEvidence {
    let lease: LiveServicesManager.ProductReadLease
    let itemID: String
    let articleID: String
    let version: Int
    let readID: UUID
    private let codeFingerprints: FencedCodeCopy.Fingerprints

    init?(item: LibraryItemDTO, payload: ArticleContentPayload, preferMarkdown: Bool,
          lease: LiveServicesManager.ProductReadLease, readID: UUID) {
        guard payload.articleID == item.article.id, payload.contentVersion > 0,
              item.article.accessState == .publicFull || item.article.accessState == .authorizedFull,
              payload.blocks.contains(where: { $0.blockType == "code" })
                  || (preferMarkdown && payload.markdownBody.map { $0.contains("```") || $0.contains("~~~") } == true)
        else { return nil }
        // Never use the shared projection cache or a merged local body to
        // derive proof of what the authenticated server just returned.
        let blocks = MarkdownBlockProjector.resolveBlocks(from: payload, preferMarkdown: preferMarkdown).blocks
        let fingerprints = FencedCodeCopy.Fingerprints(blocks: blocks)
        guard !fingerprints.isEmpty else { return nil }
        self.lease = lease
        self.itemID = item.id
        self.articleID = payload.articleID
        self.version = payload.contentVersion
        self.readID = readID
        self.codeFingerprints = fingerprints
    }

    func includes(_ locatorID: String) -> Bool { codeFingerprints.contains(locatorID) }

    func matches(_ text: String, at locatorID: String) -> Bool {
        codeFingerprints.matches(text, at: locatorID)
    }

    @MainActor static func token(for lease: LiveServicesManager.ProductReadLease) async -> String? {
        guard LiveServicesManager.productReadLease == lease else { return nil }
        let token = try? await ClerkAuthTokenProvider().bearerToken()
        guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { return nil }
        return token
    }
}

extension ReaderPodAppStore {
    func matchesCurrentLibraryCode(_ rendered: ContentBlock, for item: LibraryItemViewModel) -> Bool {
        let matching = items.filter { $0.id == item.id }
        guard matching.count == 1, let row = matching.first, row.articleID == item.articleID,
              row.accessState == .publicFull || row.accessState == .authorizedFull else { return false }
        return FencedCodeCopy.matchingText(for: rendered, in: row.blocks) != nil
    }

    func currentReaderCodeCopyEvidence(for item: LibraryItemViewModel, contentVersion: Int) -> ReaderCodeCopyEvidence? {
        guard let proof = readerCopyEvidenceByItem[item.id],
              proof.itemID == item.id, proof.articleID == item.articleID, proof.version == contentVersion,
              LiveServicesManager.hasProductAdmission(proof.lease),
              item.accessState == .publicFull || item.accessState == .authorizedFull,
              items.contains(where: { $0.id == item.id && $0.articleID == item.articleID }) else { return nil }
        return proof
    }
}

extension ArticleReaderView {
    func copyCodeAction(
        for block: ContentBlock, item: LibraryItemViewModel, contentVersion: Int
    ) -> (() -> Void)? {
        #if canImport(UIKit)
        guard block.blockType == "code",
              let proof = store.currentReaderCodeCopyEvidence(for: item, contentVersion: contentVersion),
              proof.includes(block.locatorID) else { return nil }
        return {
            guard isPresentingCopySource else { return }
            let itemNow = liveItem
            let version = ArticleDocumentProjectionCache.shared.contentVersion(for: itemNow.articleID)
            guard itemNow.id == item.id, itemNow.articleID == item.articleID,
                  let current = store.currentReaderCodeCopyEvidence(for: itemNow, contentVersion: version),
                  current.readID == proof.readID,
                  let original = FencedCodeCopy.matchingText(for: block, in: displayBlocks),
                  store.matchesCurrentLibraryCode(block, for: itemNow),
                  current.matches(original, at: block.locatorID) else { return }
            UIPasteboard.general.string = original
            showToast(icon: "doc.on.doc", message: "Code copied")
            UIAccessibility.post(notification: .announcement, argument: "Code copied")
        }
        #else
        return nil
        #endif
    }
}
