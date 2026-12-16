import Foundation
import ReaderPodCore

/// Coalesces foreground, reconnect and Read Now. One bounded capture is
/// decoded at a time; an account transition invalidates the entire queue.
@MainActor
final class SharedImportInbox {
    private var epoch: UUID?
    private var pending: [String] = []
    private var opening: String?
    private var active: String?
    private var recent: [String: String] = [:]
    private var worker: Task<OfflineFlushReport?, Never>?

    func schedule(
        store: ReaderPodAppStore, database: ReaderPodDatabase, recipient: String, session: UUID,
        read key: String? = nil
    ) -> Int {
        guard store.relatedSession?.epoch == session,
              (try? database.currentShareRecipient()) == recipient else { return 0 }
        if epoch != session {
            worker?.cancel()
            worker = nil
            pending.removeAll()
            recent.removeAll()
            opening = nil
            active = nil
            epoch = session
        }
        if let key, let id = recent.removeValue(forKey: key) {
            open(id: id, store: store)
            return 0
        }
        guard let available = try? database.sharedImportKeys(recipient: recipient) else {
            store.bannerMessage = "Couldn’t check shared links. Try opening ReaderPod again."
            return 0
        }
        if let key {
            guard available.contains(key) else {
                store.bannerMessage = "This share is unavailable in the current library."
                return 0
            }
            opening = key
        }
        let newKeys = available.filter { $0 != active && !pending.contains($0) }
        pending.append(contentsOf: newKeys)
        if let key, let index = pending.firstIndex(of: key) {
            pending.remove(at: index)
            pending.insert(key, at: 0)
        }
        guard worker == nil, !pending.isEmpty else { return newKeys.count }
        worker = Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return nil }
            defer {
                if self.epoch == session {
                    self.worker = nil
                    self.active = nil
                    self.opening = nil
                }
            }
            var needsDelivery = false
            var report: OfflineFlushReport?
            while !self.pending.isEmpty || needsDelivery {
                guard !Task.isCancelled, self.epoch == session, store.relatedSession?.epoch == session else { return nil }
                if self.pending.isEmpty {
                    needsDelivery = false
                    report = await store.flushSharedDeliveries()
                    continue
                }
                let key = self.pending.removeFirst()
                self.active = key
                // detached-justification: Bounded App Group read and CPU-only DOM parsing off the main actor.
                let prepared = await Task.detached(priority: .userInitiated) { () -> (PendingShare, ExtractedWebArticle?)? in
                    guard let share = try? database.sharedImport(key: key, recipient: recipient) else { return nil }
                    let article = share.capturedHTML.flatMap {
                        LiveWebArticleExtractor.extractFromCapturedHTML(html: $0, baseURL: share.url)
                    }
                    return (share, article)
                }.value
                guard !Task.isCancelled, self.epoch == session, store.relatedSession?.epoch == session else { return nil }
                guard let (share, extraction) = prepared,
                      let item = store.materializeShare(share, extraction: extraction) else {
                    store.bannerMessage = "Shared link changed or unavailable. Reopen ReaderPod to check it."
                    continue
                }
                if self.opening == key {
                    self.opening = nil
                    self.open(id: item.id, store: store)
                } else {
                    // Foreground ingestion can beat the Read Now callback.
                    // This is a one-use in-memory lookup, not a URL grant.
                    if self.recent.count >= 32, let first = self.recent.keys.first {
                        self.recent.removeValue(forKey: first)
                    }
                    self.recent[key] = item.id
                }
                if share.capturedHTML == nil && item.readOwnerKey != nil && item.readRevision == nil {
                    needsDelivery = true
                }
            }
            return report
        }
        return newKeys.count
    }

    func remap(_ ids: [String: String], session: UUID) {
        guard epoch == session else { return }
        recent = recent.mapValues { ids[$0] ?? $0 }
    }

    private func open(id: String, store: ReaderPodAppStore) {
        guard let item = store.item(for: id), item.readOwnerKey == store.signedReadingOwner else { return }
        if store.hasCompletedOnboarding {
            store.selectedArticleID = item.id
        } else {
            store.bannerMessage = "Saved on this device. Finish setup to read."
        }
    }

    func finishLocalWork() async -> OfflineFlushReport? { await worker?.value }
}

extension ReaderPodAppStore {
    func materializeShare(_ share: PendingShare, extraction: ExtractedWebArticle?) -> LibraryItemViewModel? {
        let record = share.record
        guard let recipient = shareRecipient, record.ownerKey == recipient, let libraryStore else { return nil }
        if share.capturedHTML == nil {
            return saveURL(
                record.submittedURL, tags: record.tags, note: record.note, savedVia: .shareExtension,
                silentDuplicateBanner: true, consumingShare: share
            )?.item
        }

        // A rendered document is a private device copy. It never takes the
        // identity of a public save, nor is it queued for URL extraction.
        let captured = extraction?.blocks.filter { block in
            block.mediaRef == nil && !block.plainText.isEmpty &&
                !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(block.plainText)
        } ?? []
        let readable = !captured.isEmpty
        let item = LibraryItemViewModel(
            id: UUID().uuidString, articleID: UUID().uuidString, sourceType: .web,
            canonicalURL: record.submittedURL, sourceDomain: share.url.host ?? "",
            title: extraction?.title ?? LiveWebArticleExtractor.cleanFallbackTitle(for: share.url),
            authors: extraction?.authors ?? [], summary: captured.first?.plainText ?? "",
            state: record.isArchived ? .archive : .queue, queueOrder: (items.map(\.queueOrder).min() ?? 1000) - 100,
            isPinned: false, isFavorite: record.isFavorite, tags: record.tags,
            note: record.note.trimmingCharacters(in: .whitespacesAndNewlines),
            accessState: readable ? .authorizedFull : .paywallPreview,
            fallbackReason: readable ? nil : "Open the original website to read this page.",
            importStatus: readable ? "ready" : "fallback",
            estimatedMinutes: extraction?.estimatedReadingMinutes ?? 1, publishedAt: extraction?.publishedAt,
            savedAt: record.createdAt, progressLocatorID: nil, progressRatio: 0, readOwnerKey: signedReadingOwner,
            blocks: captured, transcriptMetadata: nil, transcriptSegments: [],
            savedVia: .authorizedWeb, bodyCompleteness: readable ? .partial : .empty
        )
        do {
            try libraryStore.cacheLibraryBody(
                for: item.toLocalRecord, blocks: captured, transcript: [], consumingShare: share
            )
        } catch { return nil }
        items.insert(item, at: 0)
        return item
    }
}
