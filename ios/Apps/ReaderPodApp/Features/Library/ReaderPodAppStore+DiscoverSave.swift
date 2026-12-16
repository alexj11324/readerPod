import Foundation
import ReaderPodCore

extension ReaderPodAppStore {
    func confirmDiscoverLink(_ choice: DiscoverLinkChoice, epoch: UUID) async {
        guard let owner = signedReadingOwner, readingEpoch == epoch,
              choice.belongs(to: owner), discoverLinkChoices.contains(choice),
              let row = item(for: choice.id), isVisibleLibraryItem(row),
              row.readOwnerKey == owner, row.readRevision == nil,
              row.accessState == .metadataOnly, !discoverSaveSyncBusy, !isOfflineMode,
              !libraryDeletionHold.contains(row.id) else { return }
        let completed = await refreshLibrary(forceInventory: true, acceptingLink: choice)
        guard !Task.isCancelled, signedReadingOwner == owner, readingEpoch == epoch else { return }
        if completed, let binding = discoverSaveBindings[choice.id],
           discoverBookmarkIDs.contains(binding.itemID),
           self.item(for: binding.itemID)?.articleID == binding.articleID {
            bannerMessage = "Link saved. No article copy was saved."
        } else if !completed || discoverLinkChoices.contains(choice) {
            bannerMessage = "Link save not confirmed. Check the library before trying again."
        }
    }

    func showDiscoverSaveStatus(_ delivery: LibraryDelivery) {
        discoverSaveRetryTask?.cancel()
        discoverSaveRetryTask = nil
        discoverSaveCanRetry = delivery.discoverRetryRequired
        var notices: [String] = []
        if delivery.discoverUnavailable {
            notices.append("A Discover item is no longer available to sync. Its link and notes are still here.")
        }
        if delivery.discoverServerUnsupported {
            notices.append("Discover saves are on this device until cloud sync is available.")
        }
        if delivery.discoverRetryRequired {
            notices.append("Some Discover saves couldn’t sync. They’re still on this device.")
        }
        if let retry = delivery.nextDiscoverRetry, let owner = signedReadingOwner, let epoch = readingEpoch {
            notices.append("Some Discover saves are waiting to sync. We’ll retry shortly.")
            discoverSaveRetryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, retry.timeIntervalSinceNow))) }
                catch { return }
                guard let self, !Task.isCancelled, self.signedReadingOwner == owner,
                      self.readingEpoch == epoch, !self.isOfflineMode else { return }
                self.queueLibraryDelivery()
            }
        }
        discoverSaveNotice = notices.isEmpty ? nil : notices.joined(separator: " ")
    }

    /// Guest / private / RSS saves keep their own transport. Only an
    /// explicit Save of a signed public Discover card enters this outbox.
    func commitDiscoverCapture(
        _ item: LibraryItemViewModel, signedPreview: Bool, edition: PublishedReadingEdition? = nil,
        advertisedVersion: String? = nil
    ) -> Bool {
        if signedPreview {
            do {
                guard let owner = signedReadingOwner, owner == item.readOwnerKey, let libraryStore else {
                    throw LibrarySyncError.staleCommit
                }
                let condition: DiscoverSaveCondition?
                if let advertisedVersion, edition == nil, !item.isTranscriptItem {
                    guard let requested = DiscoverSaveCondition(
                        source: item.canonicalURL, advertisedVersion: advertisedVersion
                    ) else { throw LibrarySyncError.staleCommit }
                    condition = requested
                } else {
                    condition = nil
                }
                try libraryStore.stageDiscoverSave(
                    item.toLocalRecord, owner: owner, edition: edition, cardCondition: condition
                )
                queueLibraryDelivery()
            } catch {
                bannerMessage = "Couldn’t save to Queue. Please try again."
                return false
            }
        }
        let stored = persist(item, includeContent: !item.blocks.isEmpty || !item.transcriptSegments.isEmpty)
        // Signed staging has already atomically persisted the item and the
        // immutable import. A secondary body-cache miss cannot undo the save.
        guard signedPreview || stored else {
            bannerMessage = "Couldn’t save to Queue. Please try again."
            return false
        }
        return true
    }

    func confirmedDiscoverIndex(for id: String, articleID: String) -> Int? {
        guard let owner = signedReadingOwner, let binding = discoverSaveBindings[id],
              binding.provisionalID == id, binding.provisionalArticleID == articleID,
              let index = itemIndexByID[binding.itemID], items.indices.contains(index),
              items[index].readOwnerKey == owner, items[index].readRevision != nil,
              items[index].articleID == binding.articleID else { return nil }
        return index
    }

    func applyDiscoverBindings(
        _ bindings: [String: DiscoverSaveBinding],
        to annotations: [ReaderAnnotation], items: [LibraryItemViewModel]
    ) -> [ReaderAnnotation] {
        guard !bindings.isEmpty, let owner = signedReadingOwner else { return annotations }
        let saves = Dictionary(items.filter { $0.readOwnerKey == owner && $0.readRevision != nil }
            .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return annotations.map { draft in
            guard let link = bindings[draft.itemID], link.provisionalID == draft.itemID,
                  link.provisionalArticleID == draft.articleID,
                  let item = saves[link.itemID], item.articleID == link.articleID else { return draft }
            return draft.boundToSave(id: item.id, articleID: item.articleID, title: item.title, domain: item.sourceDomain)
        }
    }
}

extension ReaderAnnotation {
    func boundToSave(id itemID: String, articleID: String, title: String?, domain: String?) -> ReaderAnnotation {
        ReaderAnnotation(
            id: id, itemID: itemID, articleID: articleID, articleTitle: title ?? articleTitle,
            sourceDomain: domain ?? sourceDomain, locatorID: locatorID,
            utf16Start: utf16Start, utf16Length: utf16Length, quotedText: quotedText,
            prefixContext: prefixContext, suffixContext: suffixContext, track: track,
            isLegacyTrackInferred: isLegacyTrackInferred, contentVersion: contentVersion,
            presentationStyle: presentationStyle, noteBody: noteBody, color: color,
            viewLanguage: viewLanguage, createdAt: createdAt, updatedAt: updatedAt
        )
    }
}
