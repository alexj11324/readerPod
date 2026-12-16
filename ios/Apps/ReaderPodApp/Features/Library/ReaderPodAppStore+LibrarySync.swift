import Foundation
import ReaderPodCore

// One request lease for one signed-in reader. A pin cannot be reused after
// logout, token rotation to a different reader, or an offline transition.
extension ReaderPodAppStore {
    func invalidateLibraryRequests() {
        episodeTranscripts.invalidate()
        speechModelRouting.reset()
        libraryWriteTask?.cancel()
        libraryWriteTask = nil
        libraryRestoreTask?.cancel()
        libraryRestoreTask = nil
        libraryRestoreID = nil
        for body in libraryBodyRequests.values { body.cancel() }
        libraryBodyRequests.removeAll()
        libraryPull = LibraryPullSession()
        discoverSaveRetryTask?.cancel()
        discoverSaveRetryTask = nil
        discoverSaveSyncBusy = false
        discoverSaveNotice = nil
        discoverLinkChoices = []
        discoverBookmarkIDs = []
        discoverGuardedBodyIDs = []
        discoverSaveCanRetry = false
        discoverSaveBindings = [:]
        libraryAnchorConflicts = []
    }

    func queueLibraryDelivery() {
        guard !isOfflineMode, signedReadingOwner != nil, let epoch = readingEpoch else { return }
        libraryWriteTask?.cancel()
        libraryWriteTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, self.readingEpoch == epoch else { return }
            // A new edit might have arrived after a running sync read its outbox.
            if let running = self.libraryRestoreTask { _ = await running.value }
            guard !Task.isCancelled, self.readingEpoch == epoch else { return }
            await self.refreshLibrary()
        }
    }

    @discardableResult
    func refreshLibrary(
        forceInventory: Bool = false, retryDiscoverSaves: Bool = false,
        reconcilingReadStatuses: [ReadingIntent] = [], acceptingLink: DiscoverLinkChoice? = nil
    ) async -> Bool {
        guard reconcilingReadStatuses.isEmpty || forceInventory,
              acceptingLink == nil || (forceInventory && !retryDiscoverSaves &&
                  acceptingLink?.belongs(to: signedReadingOwner) == true) else { return false }
        guard let owner = signedReadingOwner, let epoch = readingEpoch,
              !Task.isCancelled, !isOfflineMode, let apiClient, let libraryStore else { return false }
        guard await initializeProductAccount(), !Task.isCancelled,
              owner == signedReadingOwner, epoch == readingEpoch else { return false }
        if let task = libraryRestoreTask {
            let complete = await task.value
            if !forceInventory { return complete }
            guard !Task.isCancelled, owner == signedReadingOwner, epoch == readingEpoch else { return false }
        }
        let requestID = UUID()
        libraryRestoreID = requestID
        discoverSaveSyncBusy = true
        let job = Task { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.libraryRestoreID == requestID {
                    self.libraryRestoreTask = nil
                    self.libraryRestoreID = nil
                    self.discoverSaveSyncBusy = false
                }
            }
            let current: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return !Task.isCancelled && !self.isOfflineMode && self.libraryRestoreID == requestID
                    && self.signedReadingOwner == owner && self.readingEpoch == epoch
            }
            guard current() else { return false }
            let confirmed = Set(self.items.compactMap { item in
                item.readOwnerKey == owner && item.readRevision != nil ? item.id : nil
            })
            do {
                let pinned = try await apiClient.authorizedSnapshot()
                guard current() else { return false }
                try self.publishSignedShareOpening()
                let deviceID = try libraryStore.readingDeviceID(owner: owner)
                let previous = try libraryStore.libraryReplica(owner: owner)
                // No page resumed from before the rejection can authorize retirement.
                let pull = reconcilingReadStatuses.isEmpty ? self.libraryPull : LibraryPullSession()
                var replica = try await pull.restore(
                    client: pinned, owner: owner, epoch: epoch, deviceID: deviceID,
                    from: previous, forceInventory: forceInventory, isCurrent: current
                )
                guard current() else { return false }
                var delivery = LibraryDelivery()
                var sendingFailed = false
                do {
                    let receipts = try await libraryStore.deliverLibraryEdits(
                        client: pinned, owner: owner, deviceID: deviceID, replica: replica,
                        holdingDeletes: self.libraryDeletionHold, retryDiscoverSaves: retryDiscoverSaves,
                        acceptingLink: acceptingLink,
                        isCurrent: current
                    )
                    guard current() else { return false }
                    if receipts.requiresPull {
                        replica = try await pull.restore(
                            client: pinned, owner: owner, epoch: epoch, deviceID: deviceID,
                            from: replica, forceInventory: receipts.recheck, isCurrent: current
                        )
                    }
                    delivery = receipts
                    sendingFailed = receipts.hasDeferredSaves
                } catch {
                    // The first pull is authoritative for revocations even when
                    // an outgoing edit or its follow-up pull failed. Preserve
                    // every immutable outbox ID for replay on the next attempt.
                    guard current() else { return false }
                    sendingFailed = true
                }
                guard current() else { return false }
                let projection = try libraryStore.commitLibrary(
                    replica, owner: owner, deviceID: deviceID, replacing: previous,
                    delivery: delivery, confirmedBeforeRestore: confirmed,
                    reconcilingReadStatuses: reconcilingReadStatuses
                )
                self.applyLibrary(projection, owner: owner, previous: previous, replica: replica)
                if !sendingFailed || delivery.hasDeferredSaves {
                    self.showDiscoverSaveStatus(delivery)
                }
                if projection.hasMoreAnchors || projection.hasSaveEdits { self.queueLibraryDelivery() }
                if sendingFailed && !delivery.hasDeferredSaves {
                    self.bannerMessage = "Some library edits couldn’t sync. They’re still on this device."
                } else if !self.libraryAnchorConflicts.isEmpty {
                    self.bannerMessage = "Changes on another device need review in Notebook."
                } else if !self.libraryNoteReviewItems.isEmpty {
                    self.bannerMessage = "Review unsynced article notes in Notebook."
                } else if delivery.hasLocalAnchors {
                    self.bannerMessage = "Highlights are saved locally until sync is available."
                } else if delivery.hasConflict || projection.hasPrivateDrafts {
                    self.bannerMessage = "Your local edits were kept. Review the conflicting changes in your library."
                }
                // A deferred catalog entry does not invalidate a complete inventory.
                return !sendingFailed || delivery.hasDeferredSaves
            } catch {
                if current() {
                    self.bannerMessage = "Couldn’t refresh your library. Your saved items and changes are still on this device."
                }
                return false
            }
        }
        libraryRestoreTask = job
        return await job.value
    }

    func applyLibrary(_ projection: LibraryProjection, owner: String,
                      previous: LibraryReplica?, replica: LibraryReplica) {
        guard signedReadingOwner == owner, localLibraryScope == .account(owner),
              replica.ownerKey == owner, projection.records.allSatisfy({ $0.readOwnerKey == owner }) else { return }
        let existing = Dictionary(items.filter { $0.readOwnerKey == owner }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        // The committed projection already includes this account's pending
        // saves. Never merge a previous account or guest into the view.
        let guardedIDs = Set(replica.items.values.filter(\.guardedPublishedBody).map(\.id))
        let retainedPodcastRecords = projection.records.filter {
            $0.sourceType == SourceType.podcast.rawValue && $0.acceptsLibraryBody &&
                projection.invalidated.contains($0.articleID) && !guardedIDs.contains($0.id)
        }
        let retained = (try? libraryStore?.cachedLibraryBodies(
            for: retainedPodcastRecords, owner: owner, includeMarkdown: false
        )) ?? [:]
        var next: [LibraryItemViewModel] = []
        for record in projection.records {
            let local = existing[record.id]
            let unchanged = local?.readOwnerKey == owner && local?.articleID == record.articleID
                && local?.contentVersion == record.contentVersion && local?.accessState.rawValue == record.accessState
                && !projection.invalidated.contains(record.articleID)
            let guarded = guardedIDs.contains(record.id) ||
                (record.id.hasPrefix("discover-pending-") && record.sourceType == SourceType.web.rawValue)
            if unchanged, let local, !projection.changed.contains(record.id) {
                next.append(guarded ? local.withoutPublishedBody() : local)
                continue
            }
            var item = LibraryItemViewModel(
                from: record, blocks: unchanged ? local?.blocks ?? [] : [],
                transcriptSegments: unchanged ? local?.transcriptSegments ?? [] : retained[record.id]?.transcript ?? []
            )
            if let remote = replica.items[record.id] { item.authors = remote.article.authors }
            if unchanged, let local {
                item.transcriptMetadata = local.transcriptMetadata
                item.authorID = local.authorID
                item.authorAvatarURL = local.authorAvatarURL
                item.originalURL = local.originalURL
            }
            next.append(guarded ? item.withoutPublishedBody() : item)
        }
        discoverSaveBindings = projection.discoverBindings
        discoverBookmarkIDs = Set(replica.items.values.filter(\.isDiscoverLink).map(\.id))
        discoverGuardedBodyIDs = guardedIDs
        discoverLinkChoices = projection.pendingLinks.filter { $0.belongs(to: owner) }
        let rebound = applyDiscoverBindings(discoverSaveBindings, to: annotations, items: next)
        let annotationsNext = Self.projectLibraryAnnotations(
            local: rebound, items: next, previous: previous, new: replica,
            pending: projection.anchors, accepted: projection.resolvedAnchors
        )
        libraryAnchorConflicts = projection.anchors.filter(\.conflict)
        let visible = Set(next.flatMap { [$0.id, $0.articleID] })
        let obsolete = projection.removed.union(projection.invalidated).subtracting(visible)
        if let selected = selectedArticleID, projection.removed.contains(selected) {
            selectedArticleID = discoverSaveBindings[selected]?.itemID
            if selectedArticleID == nil { pendingJumpLocatorID = nil }
        }
        // A player retains the media it was given, independently of the
        // rows rendered by Queue. End that lease before publishing a removal,
        // owner/edition change or withdrawal; never follow a URL alias.
        if let active = audioPlayer.activeItem, active.readOwnerKey != nil {
            let bound = existing[active.id] != nil || active.readRevision != nil ||
                active.id.hasPrefix("discover-pending-")
            let current = next.first { $0.id == active.id }
            let sameRecordingAndStoredCues = current.map { row in
                row.sourceType == .podcast && active.sourceType == .podcast &&
                    row.readOwnerKey == owner && active.readOwnerKey == owner &&
                    row.articleID == active.articleID && row.accessState == active.accessState &&
                    (row.accessState == .publicFull || row.accessState == .authorizedFull) &&
                    row.importStatus == ImportStatus.ready.rawValue &&
                    !active.transcriptSegments.isEmpty && row.transcriptSegments == active.transcriptSegments &&
                    row.audioEnclosureURL != nil && row.audioEnclosureURL == active.audioEnclosureURL
            } ?? false
            if !sameRecordingAndStoredCues && (
                active.readOwnerKey != owner || projection.invalidated.contains(active.articleID) ||
                    (bound && !AudioPlayerController.canContinue(active, after: current))
            ) {
                audioPlayer.stop()
            }
        }
        if !projection.invalidated.isEmpty {
            ArticleDocumentProjectionCache.shared.clearAll()
            LiveTranslationCache.shared.clearAll()
        }
        if !projection.changed.isEmpty || items != next { items = next }
        if annotations != annotationsNext { annotations = annotationsNext }
        if projection.removed.contains(where: { discoverSaveBindings[$0] != nil }) {
            let epoch = readingEpoch
            Task { @MainActor [weak self] in
                guard let self, self.readingEpoch == epoch, self.signedReadingOwner == owner,
                      !self.recentReadingRows.isEmpty else { return }
                await self.reloadRecentReading()
            }
        }
        if !obsolete.isEmpty {
            scheduleSpotlightDelete(canonicalIDs: Array(obsolete))
            for id in obsolete { lastReadTimestamps.removeValue(forKey: id) }
        }
        for item in next where projection.changed.contains(item.id) {
            scheduleSpotlightUpsert(for: item)
        }
    }

    func supportsPassageAnnotations(_ item: LibraryItemViewModel) -> Bool {
        if needsGuardedPublishedBody(item) || item.id.hasPrefix("discover-pending-") { return false }
        if item.publishedReadingProof != nil {
            // An on-open reading grant ordinarily becomes a guarded save,
            // not a retained body with a syncable anchor source.
            return items.contains {
                $0.id == item.id && $0.articleID == item.articleID && $0.readOwnerKey == item.readOwnerKey &&
                    $0.readRevision != nil && !needsGuardedPublishedBody($0)
            }
        }
        return true
    }

    func needsGuardedPublishedBody(_ item: LibraryItemViewModel) -> Bool {
        guard hasCurrentProductAccount, let owner = signedReadingOwner,
              item.readOwnerKey == owner, item.readRevision != nil,
              item.savedVia == .manual, !isConfirmedLibraryLink(item) else { return false }
        return discoverGuardedBodyIDs.contains(item.id)
    }

    /// View-owned body only. This method does not use the global projection cache,
    /// the library database, prefetch, search indexing, or an extraction fallback.
    func fetchGuardedPublishedBody(
        _ item: LibraryItemViewModel
    ) async throws -> (payload: ArticleContentPayload, edition: PublishedReadingEdition) {
        guard needsGuardedPublishedBody(item), !isOfflineMode, let epoch = readingEpoch,
              let owner = signedReadingOwner, let apiClient,
              let canonical = URL(string: item.canonicalURL), canonical.absoluteString == item.canonicalURL
        else { throw URLError(.userAuthenticationRequired) }
        func isCurrent() -> Bool {
            !Task.isCancelled && !isOfflineMode && readingEpoch == epoch && signedReadingOwner == owner &&
            items.contains { current in
                current.id == item.id && current.articleID == item.articleID && current.contentVersion == item.contentVersion
                    && needsGuardedPublishedBody(current)
            }
        }
        let client = try await apiClient.authorizedSnapshot()
        guard isCurrent() else { throw CancellationError() }
        let current = try await client.openGuardedPublishedArticle(itemID: item.id, canonicalURL: canonical)
        guard isCurrent() else { throw CancellationError() }
        guard current.payload.articleID == item.articleID, current.payload.contentVersion == item.contentVersion else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        return current
    }

    /// Fetch a body only when the user opens the save. Never fall back to
    /// scraping a server-owned URL when remote access or version is unknown.
    func loadSavedBody(_ item: LibraryItemViewModel, verifyEpisode: Bool = false) async {
        guard !needsGuardedPublishedBody(item), !isOfflineMode,
              let owner = signedReadingOwner, item.readOwnerKey == owner,
              let epoch = readingEpoch, let apiClient,
              item.accessState == .publicFull || item.accessState == .authorizedFull,
              !(item.sourceType == .podcast && item.hasUsableTranscript),
              item.blocks.isEmpty && item.transcriptSegments.isEmpty || item.bodyCompleteness != .full
                  || (verifyEpisode && item.sourceType == .podcast),
              item.importStatus == ImportStatus.ready.rawValue,
              !Self.isPoisonedGmailLoginItem(item) else { return }
        let key = "\(epoch):\(item.id):\(item.articleID):\(item.contentVersion)"
        if let request = libraryBodyRequests[key] { await request.value; return }
        let request = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.libraryBodyRequests[key] = nil }
            @MainActor func liveIndex() -> Int? {
                guard !Task.isCancelled, self.signedReadingOwner == owner, self.readingEpoch == epoch,
                      !self.isOfflineMode else { return nil }
                return self.items.firstIndex {
                    $0.id == item.id && $0.readOwnerKey == owner && $0.articleID == item.articleID
                        && $0.contentVersion == item.contentVersion && $0.accessState == item.accessState
                        && $0.audioEnclosureURL == item.audioEnclosureURL && $0.importStatus == item.importStatus
                }
            }
            do {
                let client = try await apiClient.authorizedSnapshot()
                guard liveIndex() != nil else { return }
                let markdown = LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
                let payload = try await client.getArticleContent(itemID: item.id, preferMarkdown: markdown)
                guard let index = liveIndex() else { return }
                guard payload.articleID == item.articleID && payload.contentVersion == item.contentVersion else {
                    await self.refreshLibrary(forceInventory: true)
                    return
                }
                var live = self.items[index]
                if live.hasUsableTranscript { return }
                let segments = payload.transcript?.segments.filter {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } ?? []
                let projected = ArticleDocumentProjectionCache.shared.projectAndCache(
                    payload: payload, preferMarkdown: markdown
                )
                guard !projected.blocks.isEmpty || !segments.isEmpty else {
                    self.episodeTranscripts.observe(payload, item: live, store: self)
                    return
                }
                if live.bodyCompleteness == .full && !live.blocks.isEmpty && segments.isEmpty {
                    self.episodeTranscripts.observe(payload, item: live, store: self)
                    return
                }
                if !projected.blocks.isEmpty { live.blocks = projected.blocks }
                if !segments.isEmpty, let transcript = payload.transcript {
                    live.transcriptSegments = segments
                    live.transcriptMetadata = TranscriptMetadata(
                        audioLanguage: transcript.audioLanguage, transcriptLanguage: transcript.transcriptLanguage,
                        sourceKind: transcript.sourceKind, isTranslatedTrack: transcript.isTranslatedTrack
                    )
                }
                live.summary = projected.blocks.first(where: { $0.blockType == "paragraph" })?.plainText
                    ?? segments.first?.text ?? live.summary
                guard !Self.isPoisonedGmailLoginItem(live) else { return }
                live.bodyCompleteness = segments.isEmpty ? BodyCompletenessPolicy.inferLegacyCompleteness(
                    accessState: live.accessState, importStatus: live.importStatus,
                    blocks: live.blocks, savedVia: live.savedVia.rawValue
                ) : .full
                guard let libraryStore = self.libraryStore else { throw LibrarySyncError.staleCommit }
                do {
                    try libraryStore.cacheLibraryBody(
                        for: live.toLocalRecord, blocks: live.blocks, transcript: live.transcriptSegments,
                        document: self.storedDocument(payload)
                    )
                } catch {
                    guard liveIndex() != nil else { return }
                    self.bannerMessage = "The saved item changed or couldn’t be stored. Refresh and try again."
                    return
                }
                self.items[index] = live
                self.episodeTranscripts.observe(payload, item: live, store: self)
                self.audioPlayer.acceptVerifiedTranscript(live)
                self.scheduleSpotlightUpsert(for: live)
            } catch {
                if liveIndex() != nil {
                    self.bannerMessage = "Couldn’t load this saved item. Try again when you’re online."
                }
            }
        }
        libraryBodyRequests[key] = request
        await request.value
    }
}
