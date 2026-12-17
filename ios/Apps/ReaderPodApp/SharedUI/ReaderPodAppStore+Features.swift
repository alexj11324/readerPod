import Foundation
import ReaderPodCore
import SwiftUI
import UserNotifications

// MARK: - 002–007 Feature Extensions on ReaderPodAppStore

@MainActor
public extension ReaderPodAppStore {
    // MARK: - 002 Discover Logic

    var visibleDiscoverSections: [DiscoverSectionModel] {
        guard canShowCurrentDiscoverPresentation else { return [] }
        let completed = currentHomeExclusions
        return discoverCatalog.compactMap { section in
            if section.key.isPersonalized && !personalizationEnabled {
                return nil
            }
            let filteredItems = section.items.filter { card in
                guard let key = DiscoverProjection.storyKey(card.canonicalURL) else { return false }
                return !completed.contains(key) && !isCardDismissed(card)
            }
            guard !filteredItems.isEmpty else { return nil }
            return DiscoverSectionModel(key: section.key, items: filteredItems)
        }
    }

    var visibleLiveDiscoverSections: [LiveDiscoverSectionModel] {
        guard canShowCurrentDiscoverPresentation else { return [] }
        let source: [LiveDiscoverSectionModel]
        if !liveDiscoverSections.isEmpty {
            source = liveDiscoverSections
        } else {
            source = discoverCatalog.map { section in
                LiveDiscoverSectionModel(
                    slug: section.key.rawValue,
                    title: section.key.title,
                    subtitle: section.key.subtitle,
                    isPersonalized: section.key.isPersonalized,
                    items: section.items
                )
            }
        }
        return DiscoverProjection.visible(
            source, reserve: discoverReserve, completed: currentHomeExclusions,
            personal: personalizationEnabled, dismissed: { isCardDismissed($0) }
        )
    }

    internal func visibleRelatedCards(
        _ rows: [LiveDiscoverCard], seed: DiscoverRelatedSeed
    ) -> [DiscoverCardItem] {
        DiscoverProjection.related(
            rows, seed: seed, completed: currentCompletedKeys,
            dismissed: { isCardDismissed($0) }
        )
    }


    func isCardDismissed(_ card: DiscoverCardItem) -> Bool {
        guard discoverSignalSession == discoverHidden.session else { return false }
        return discoverHidden.contains(card.canonicalURL)
    }

    static func normalizedCanonicalURLKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        components.scheme = components.scheme?.lowercased()
        if let host = components.host?.lowercased() {
            components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid" && name != "ref"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        var result = (components.string ?? trimmed).lowercased()
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    internal func ensureItemsIndexUpToDate() {
        let currentRevision = itemsRevision
        guard indexedItemsRevision != currentRevision else { return }

        var newIndexByID: [String: Int] = [:]
        var byStory: [String: [Int]] = [:]
        var newItemIDsByArticleID: [String: [String]] = [:]
        newIndexByID.reserveCapacity(items.count)
        byStory.reserveCapacity(items.count)
        newItemIDsByArticleID.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            guard newIndexByID[item.id] == nil else { continue }
            newIndexByID[item.id] = idx
            newItemIDsByArticleID[item.articleID, default: []].append(item.id)
            guard let key = DiscoverProjection.storyKey(item.canonicalURL) else { continue }
            byStory[key, default: []].append(idx)
        }
        itemIndexByID = newIndexByID
        itemIndicesByPublicStory = byStory
        itemIDsByArticleID = newItemIDsByArticleID
        indexedItemsRevision = currentRevision
    }

    private func matchesPublicScope(_ index: Int, owner: String?) -> Bool {
        guard items.indices.contains(index) else { return false }
        let row = items[index]
        return row.readOwnerKey == owner && row.savedVia != .authorizedWeb
            && row.accessState != .authorizedFull && !Self.isEmailNewsletterItem(row)
    }

    // Public card IDs are not durable body IDs. In the rare case that
    // the same external article ID is already occupied by another save,
    // keep the new presentation independent of that cache and annotations.
    private func isolatedStoryID(_ story: String, owner: String?) -> String {
        "local-story-" + LocatorBuilder.sha256Hex((owner ?? "guest") + "\n" + story)
    }

    /// A saved-item ID and a public presentation ID are different namespaces.
    /// A URL narrows candidates, but must never decide between two saves.
    internal func matchingLibraryItemIndex(
        forCanonicalURL canonicalURL: String,
        articleID: String,
        id: String? = nil
    ) -> Int? {
        ensureItemsIndexUpToDate()
        if let id, !id.hasPrefix("preview-") {
            if let confirmed = confirmedDiscoverIndex(for: id, articleID: articleID) { return confirmed }
            guard let index = itemIndexByID[id], items.indices.contains(index),
                  items[index].articleID == articleID,
                  items[index].readOwnerKey == ReadingProjection.ownerKey(LiveServicesManager.currentUserID) else { return nil }
            return index
        }
        guard let key = DiscoverProjection.storyKey(canonicalURL) else { return nil }
        let owner = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
        let matches = (itemIndicesByPublicStory[key] ?? []).filter { matchesPublicScope($0, owner: owner) }
        if !articleID.isEmpty {
            let exact = matches.filter { items[$0].articleID == articleID }
            if exact.count == 1 { return exact[0] }
            let isolated = isolatedStoryID(key, owner: owner)
            let copy = matches.filter { items[$0].articleID == isolated }
            if copy.count == 1 { return copy[0] }
            guard itemIDsByArticleID[articleID] == nil else { return nil }
        }
        // A server may send a different presentation ID for the same public story.
        return matches.count == 1 ? matches[0] : nil
    }

    private func matchingLibraryItem(
        forCanonicalURL canonicalURL: String,
        articleID: String,
        id: String? = nil
    ) -> LibraryItemViewModel? {
        guard let idx = matchingLibraryItemIndex(
            forCanonicalURL: canonicalURL,
            articleID: articleID,
            id: id
        ) else {
            return nil
        }
        return items[idx]
    }

    func isCanonicalURLSaved(_ urlString: String) -> Bool {
        guard let index = matchingLibraryItemIndex(forCanonicalURL: urlString, articleID: "") else { return false }
        return items[index].state == .queue
    }

    internal func isArticleIDSaved(_ articleID: String) -> Bool {
        guard !articleID.isEmpty else { return false }
        ensureItemsIndexUpToDate()
        let owner = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
        let matches = (itemIDsByArticleID[articleID] ?? []).compactMap { itemIndexByID[$0] }
            .filter { matchesPublicScope($0, owner: owner) }
        return matches.count == 1 && items[matches[0]].state == .queue
    }

    func isDiscoverCardSaved(_ card: DiscoverCardItem) -> Bool {
        matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID)?.state == .queue
    }

    func isItemSavedInQueue(_ item: LibraryItemViewModel) -> Bool {
        guard let idx = matchingLibraryItemIndex(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) else {
            return false
        }
        return items[idx].state == .queue
    }

    // An explicit Queue link has no extractable body. It can coexist with a
    // separately entitled, *transient* current Discover edition. Never use a
    // local URL, title, fallback reason or history row to infer that exception.
    private func isIndependentPublishedLink(
        _ candidate: LibraryItemViewModel, url: String, version: String?
    ) -> Bool {
        guard let version, PublishedReadingEdition.isValid(version),
              candidate.canonicalURL.utf8.elementsEqual(url.utf8) else { return false }
        return isConfirmedLibraryLink(candidate)
    }

    // Only a signed inventory or a matching owner-scoped replica marker
    // establishes link-only intent. Empty bodies and import failures do not.
    func isConfirmedLibraryLink(_ candidate: LibraryItemViewModel) -> Bool {
        guard let owner = signedReadingOwner, candidate.readOwnerKey == owner,
              candidate.readRevision != nil, candidate.accessState == .metadataOnly,
              candidate.importStatus == ImportStatus.fallback.rawValue else { return false }
        return discoverBookmarkIDs.contains(candidate.id)
    }

    private func readingMatch(for item: LibraryItemViewModel) -> LibraryItemViewModel? {
        guard let current = matchingLibraryItem(
            forCanonicalURL: item.canonicalURL, articleID: item.articleID, id: item.id
        ) else { return nil }
        if item.publicationRequestURL != nil, item.readOwnerKey == signedReadingOwner,
           isIndependentPublishedLink(current, url: item.canonicalURL, version: item.requestedPublicationVersion) {
            return nil
        }
        return current
    }

    func resolvedLibraryItem(for item: LibraryItemViewModel) -> LibraryItemViewModel {
        // An offline capture can belong to a reader before it has a
        // revision. Never return an earlier account's navigation value, even
        // when an unrelated save shares the URL. Keep guest previews intact.
        if isVisibleLibraryItem(item) {
            if let current = readingMatch(for: item) { return current }
            if item.readRevision == nil && !item.articleID.hasPrefix("saved.v1:")
                && !item.id.hasPrefix("discover-pending-") { return item }
        }
        var unavailable = item
        unavailable.accessState = .metadataOnly
        unavailable.bodyCompleteness = .empty
        unavailable.blocks = []
        unavailable.transcriptSegments = []
        unavailable.transcriptMetadata = nil
        unavailable.summary = ""
        unavailable.note = ""
        unavailable.tags = []
        unavailable.title = "Saved item unavailable"
        unavailable.authors = []
        unavailable.authorID = nil
        unavailable.sourceDomain = ""
        unavailable.canonicalURL = ""
        unavailable.audioEnclosureURL = nil
        unavailable.authorAvatarURL = nil
        unavailable.originalURL = nil
        unavailable.discoverPreviewURL = nil
        unavailable.dropPublishedBodyAuthority()
        unavailable.noteLineage = NoteLineage()
        unavailable.fallbackReason = nil
        unavailable.progressLocatorID = nil
        unavailable.progressRatio = 0
        unavailable.readCompleted = nil
        unavailable.isFavorite = false
        unavailable.isPinned = false
        return unavailable
    }

    func makePreviewItem(from card: DiscoverCardItem) -> LibraryItemViewModel {
        if card.primaryAuthorID != nil || card.authorAvatarURL != nil {
            AuthorDirectory.hydrateFrameZeroAuthor(
                authorID: card.primaryAuthorID,
                authorName: card.primaryAuthor,
                domain: card.sourceDomain,
                avatarURL: card.authorAvatarURL,
                itemID: card.articleID
            )
        }
        if var existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID) {
            if !card.id.hasPrefix("feed-"), card.discoverSourceType != .podcast,
               isIndependentPublishedLink(existing, url: card.canonicalURL, version: card.advertisedPublicationVersion) {
                var candidate = freshPublicItem(card, id: "preview-\(card.id)", state: .inbox, order: 0)
                candidate.discoverPreviewURL = card.canonicalURL
                candidate.requestedPublicationVersion = card.advertisedPublicationVersion
                // No list-payload shortcut: require a fresh, pinned /extract,
                // even if this listing happened to carry complete blocks.
                candidate.blocks = []
                candidate.bodyCompleteness = .empty
                candidate.accessState = .partialExtraction
                candidate.importStatus = "queued"
                return candidate
            }
            if existing.authorID == nil { existing.authorID = card.primaryAuthorID }
            if existing.authorAvatarURL == nil { existing.authorAvatarURL = card.authorAvatarURL }
            return existing
        }
        var preview = freshPublicItem(card, id: "preview-\(card.id)", state: .inbox, order: 0)
        if !card.id.hasPrefix("feed-"), !card.canonicalURL.isEmpty {
            preview.discoverPreviewURL = card.canonicalURL
            preview.requestedPublicationVersion = card.advertisedPublicationVersion
        }
        return preview
    }

    private func freshPublicItem(
        _ card: DiscoverCardItem, id: String, state: LibraryState, order: Double
    ) -> LibraryItemViewModel {
        let owner = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
        let story = DiscoverProjection.storyKey(card.canonicalURL) ?? card.id
        let articleID = card.articleID.isEmpty || itemIDsByArticleID[card.articleID] != nil
            ? isolatedStoryID(story, owner: owner) : card.articleID
        let isVerifiedFullCard = card.bodyCompleteness == .full && !card.blocks.isEmpty
        return LibraryItemViewModel(
            id: id,
            articleID: articleID,
            sourceType: card.discoverSourceType,
            canonicalURL: card.canonicalURL,
            sourceDomain: card.sourceDomain,
            title: card.title,
            authors: card.authors,
            summary: card.summary,
            state: state,
            queueOrder: order,
            isPinned: false,
            isFavorite: false,
            tags: card.topics,
            note: "",
            accessState: isVerifiedFullCard ? .publicFull : .partialExtraction,
            fallbackReason: nil,
            importStatus: isVerifiedFullCard ? "ready" : "queued",
            estimatedMinutes: max(1, card.readingTimeMinutes),
            publishedAt: card.publishedAt == .distantPast ? nil : card.publishedAt,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            readOwnerKey: owner,
            blocks: isVerifiedFullCard ? card.blocks : [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorID: card.primaryAuthorID,
            authorAvatarURL: card.authorAvatarURL,
            savedVia: card.id.hasPrefix("feed-") ? .rss : .manual,
            bodyCompleteness: isVerifiedFullCard ? .full : .empty,
            contentVersion: card.contentVersion,
            audioEnclosureURL: card.isPodcast ? card.audioURL : nil
        )
    }

    func queueChangeMessage(for card: DiscoverCardItem, saved: Bool) -> String {
        guard saved else { return "Archived" }
        let current = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID)
        return current?.queueCaptureMessage ?? "Couldn’t confirm this change."
    }

    @discardableResult
    func toggleDiscoverCardInQueue(
        _ card: DiscoverCardItem,
        section: String? = nil,
        suppressBanner: Bool = false
    ) -> Bool {
        if let existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID),
           existing.state == .queue {
            // A bookmark changes queue membership; it must never delete a reader's work.
            moveItem(existing.id, to: .archive)
            return isDiscoverCardSaved(card)
        }
        _ = saveDiscoverCard(card, section: section, suppressBanner: suppressBanner)
        return isDiscoverCardSaved(card)
    }

    @discardableResult
    func savePreviewItemToQueue(
        _ item: LibraryItemViewModel,
        suppressBanner: Bool = false
    ) -> LibraryItemViewModel {
        if let existing = matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) {
            if existing.state != .queue {
                moveItem(existing.id, to: .queue)
            }
            return self.item(for: existing.id) ?? existing
        }

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        guard isVisibleLibraryItem(item),
              item.readRevision == nil, !item.id.hasPrefix("discover-pending-") else {
            bannerMessage = "This item is no longer available."
            return resolvedLibraryItem(for: item)
        }
        let signedPreview = item.id.hasPrefix("preview-") && item.readOwnerKey != nil &&
            item.discoverPreviewURL == item.canonicalURL && item.savedVia == .manual
        var newItem = LibraryItemViewModel(
            id: signedPreview ? "discover-pending-" + UUID().uuidString.lowercased() : UUID().uuidString,
            articleID: item.articleID,
            sourceType: item.sourceType,
            canonicalURL: item.canonicalURL,
            sourceDomain: item.sourceDomain,
            title: item.title,
            authors: item.authors,
            summary: item.summary,
            state: .queue,
            queueOrder: topOrder,
            isPinned: false,
            isFavorite: item.isFavorite,
            tags: item.tags,
            note: item.note,
            accessState: item.accessState,
            fallbackReason: item.fallbackReason,
            importStatus: item.importStatus,
            estimatedMinutes: max(1, item.estimatedMinutes),
            publishedAt: item.publishedAt,
            savedAt: Date(),
            progressLocatorID: item.progressLocatorID,
            progressRatio: item.progressRatio,
            readCompleted: item.readCompleted,
            readOwnerKey: item.readOwnerKey,
            blocks: item.blocks,
            transcriptMetadata: item.transcriptMetadata,
            transcriptSegments: item.transcriptSegments,
            authorID: item.authorID,
            authorAvatarURL: item.authorAvatarURL,
            savedVia: item.savedVia,
            bodyCompleteness: item.bodyCompleteness,
            contentVersion: item.contentVersion,
            audioEnclosureURL: item.audioEnclosureURL
        )
        let edition: PublishedReadingEdition?
        if signedPreview, let proof = item.publishedReadingProof {
            guard let epoch = readingEpoch, item.confirmsPublishedBody(in: epoch) else {
                bannerMessage = "This selection changed. Reopen it before saving."
                return item
            }
            edition = proof.edition
        } else {
            edition = nil
        }
        if signedPreview, !newItem.isTranscriptItem { newItem = newItem.withoutPublishedBody() }
        guard commitDiscoverCapture(
            newItem, signedPreview: signedPreview, edition: edition,
            advertisedVersion: item.requestedPublicationVersion
        ) else { return item }
        items.insert(newItem, at: 0)
        rekeyAnnotations(
            fromItemID: item.id,
            oldArticleID: item.articleID,
            toItemID: newItem.id,
            newArticleID: newItem.articleID,
            title: newItem.title,
            sourceDomain: newItem.sourceDomain
        )
        if !suppressBanner {
            bannerMessage = newItem.queueCaptureMessage
        }
        return newItem
    }

    /// The manual/share holding pen must never release a scraper. Published
    /// previews have a separate, signed, no-fallback path and stay transient.
    func canOpenPreview(_ item: LibraryItemViewModel, generation: UUID) -> Bool {
        guard !Task.isCancelled, relatedSession?.epoch == generation, shareRecipient != nil,
              isVisibleLibraryItem(item), item.readOwnerKey == signedReadingOwner,
              Self.permitsAutomaticHydration(item) else { return false }
        if item.discoverPreviewURL != nil && !item.isTranscriptItem {
            return item.publicationRequestURL != nil && self.item(for: item.id) == nil
        }
        return canHydrateOwner(item)
    }

    func extractPreviewItem(_ item: LibraryItemViewModel) async -> LibraryItemViewModel {
        if item.readOwnerKey != nil && item.readRevision != nil {
            await loadSavedBody(resolvedLibraryItem(for: item))
            return resolvedLibraryItem(for: item)
        }
        if !Self.permitsAutomaticHydration(item) {
            return item
        }
        guard let epoch = relatedSession?.epoch, canOpenPreview(item, generation: epoch)
        else { return resolvedLibraryItem(for: item) }
        if let existing = readingMatch(for: item) {
            await ensureExtractedIfPlaceholder(for: existing.id)
            return self.item(for: existing.id) ?? existing
        }

        let proseCount = item.blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
        }.count
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: item.accessState,
            bodyCompleteness: item.bodyCompleteness,
            importStatus: item.importStatus,
            proseBlockCount: proseCount,
            isTranscriptOrMedia: item.isTranscriptItem
        )
        let canonicalHost = URL(string: item.canonicalURL)?.host ?? item.sourceDomain
        let hasLegacyInterstitialBlocks = item.blocks.contains(where: {
            LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        })
        let isLegacyPaywallNeedingHeal = item.accessState == .paywallPreview && (
            hasLegacyInterstitialBlocks
                || LiveWebArticleExtractor.isAggregatorWrapperHost(canonicalHost)
                || LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(item.title)
                || (ArticleEditorialMetadata.heroImageURL(for: item) == nil
                    && LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(item.summary))
        )
        let targetURL = isLegacyPaywallNeedingHeal
            ? (item.appleNewsURL ?? URL(string: item.canonicalURL))
            : URL(string: item.canonicalURL)
        guard openAction == .showSkeletonAndFetchFull || isLegacyPaywallNeedingHeal,
              let url = targetURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return item
        }

        var updated = item
        let result: Result<ExtractedWebArticle, ExtractionError>
        if item.discoverPreviewURL != nil, !item.isTranscriptItem {
            guard let source = item.publicationRequestURL else { return resolvedLibraryItem(for: item) }
            #if DEBUG && targetEnvironment(simulator)
            if ReaderPodIsolatedAcceptance.requested && ReaderPodLoopbackSession.active == nil {
                return item
            }
            #endif
            let client: ReaderPodAPIClient
            if let owner = item.readOwnerKey {
                guard signedReadingOwner == owner, let apiClient,
                      let pinned = try? await apiClient.authorizedSnapshot(),
                      signedReadingOwner == owner, canOpenPreview(item, generation: epoch) else { return resolvedLibraryItem(for: item) }
                client = pinned
            } else {
                guard !isAuthenticated, LiveServicesManager.currentUserID == nil else { return item }
                client = ReaderPodAPIClient(baseURL: LiveServicesManager.apiBaseURL,
                    tokenProvider: StaticAuthTokenProvider(token: nil), requireAuthToken: false)
            }
            result = await LiveWebArticleExtractor.publishedReading(
                client: client, url: source, expectedOwnerKey: item.readOwnerKey,
                expectedEdition: item.requestedPublicationVersion
            )
        } else {
            result = await LiveWebArticleExtractor.fetchAndExtractResult(url: url, expectedOwnerKey: item.readOwnerKey)
        }
        guard canOpenPreview(item, generation: epoch) else { return resolvedLibraryItem(for: item) }
        if let existing = readingMatch(for: item) { return existing }
        updated.dropPublishedBodyAuthority()
        switch result {
        case .success(let extracted) where !extracted.blocks.isEmpty || extracted.accessState == .paywallPreview:
            let incomingProseBlocks = extracted.blocks.filter {
                $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
            }
            let incomingChars = incomingProseBlocks.reduce(0) { $0 + $1.plainText.count }
            let isPaywall = extracted.accessState == .paywallPreview
                || extracted.paywallPolicy == "allowlist_handoff"
                || LiveWebArticleExtractor.isNonAllowlistedPaywallHost(updated.sourceDomain)
            let incomingCompleteness: BodyCompleteness = {
                if isPaywall { return .partial }
                if extracted.accessState == .fetchFailed { return .empty }
                if extracted.accessState == .partialExtraction { return .partial }
                if extracted.isPodcast || incomingProseBlocks.count >= 2 || incomingChars >= 240 {
                    return .full
                }
                return incomingProseBlocks.isEmpty ? .empty : .partial
            }()
            let currentChars = updated.blocks.reduce(0) { $0 + $1.plainText.count }
            let decision = BodyCompletenessPolicy.evaluateUpdate(
                currentCompleteness: updated.bodyCompleteness,
                currentBlockCount: updated.blocks.count,
                currentCharCount: currentChars,
                currentContentVersion: updated.contentVersion,
                hasRenderedNonPlaceholderBody: false,
                incomingCompleteness: incomingCompleteness,
                incomingBlockCount: extracted.blocks.count,
                incomingCharCount: incomingChars,
                incomingIsPaywall: isPaywall
            )
            if decision.blockedShorterOverwrite {
                return updated
            }
            let existingTitle = updated.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateTitle = extracted.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateURLForSlugCheck = extracted.canonicalURL ?? URL(string: updated.canonicalURL)
            let candidateIsSlugFallback = LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(candidateTitle)
                || (candidateURLForSlugCheck.map {
                    candidateTitle.caseInsensitiveCompare(LiveWebArticleExtractor.cleanFallbackTitle(for: $0)) == .orderedSame
                } ?? false)
            let existingTitleIsReal = !existingTitle.isEmpty
                && !LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(existingTitle)
                && !(candidateURLForSlugCheck.map {
                    existingTitle.caseInsensitiveCompare(LiveWebArticleExtractor.cleanFallbackTitle(for: $0)) == .orderedSame
                } ?? false)
            if !candidateTitle.isEmpty && !(candidateIsSlugFallback && existingTitleIsReal) {
                updated.title = candidateTitle
            }
            if !extracted.authors.isEmpty {
                updated.authors = extracted.authors
            }
            if let extractedAuthorID = extracted.authorID, !extractedAuthorID.isEmpty {
                updated.authorID = extractedAuthorID
            }
            if let extractedAvatar = extracted.authorAvatarURL?.absoluteString, !extractedAvatar.isEmpty {
                updated.authorAvatarURL = extractedAvatar
            }
            let cleanedSummary = extracted.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedSummary.isEmpty && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(cleanedSummary) {
                updated.summary = cleanedSummary
            } else if LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(updated.summary) {
                updated.summary = ""
            }
            if extracted.accessState == .paywallPreview {
                let existingCover = updated.blocks.first(where: { $0.blockType == "cover" })
                let existingCleanPreview = updated.blocks.filter {
                    $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                        && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
                }
                var mergedBlocks = extracted.blocks
                if !mergedBlocks.contains(where: { $0.blockType == "cover" }), let existingCover {
                    mergedBlocks.insert(existingCover, at: 0)
                }
                let extractedCleanPreview = mergedBlocks.filter {
                    $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                        && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
                }
                if extractedCleanPreview.isEmpty && !existingCleanPreview.isEmpty {
                    mergedBlocks.append(contentsOf: existingCleanPreview)
                }
                updated.blocks = mergedBlocks
            } else {
                updated.blocks = extracted.blocks
            }
            ArticleDocumentProjectionCache.shared.cacheExtracted(
                articleID: updated.articleID,
                blocks: updated.blocks,
                markdownBody: extracted.markdownBody,
                contentSha256: extracted.contentSha256,
                tables: extracted.projectedTables,
                codeLanguages: extracted.projectedCodeLanguages,
                locatorAliases: extracted.sidecar?.locatorAliases ?? [:]
            )
            // Unsaved previews are memory-only; commit a document only with a matching library save.
            updated.accessState = isPaywall ? .paywallPreview : extracted.accessState
            updated.fallbackReason = extracted.fallbackReason ?? extracted.paywallPolicy
            updated.bodyCompleteness = decision.nextCompleteness
            updated.contentVersion = decision.nextContentVersion
            if let source = item.publicationRequestURL {
                // publishedReading has checked the exact canonical URL, response
                // marker, private/no-store and full public body. No scrape may
                // mint this ephemeral evidence, even for the same article URL.
                updated.confirmPublishedBody(source: source, generation: epoch, edition: extracted.publicationEdition)
            }
            updated.importStatus = updated.accessState == .fetchFailed
                ? "failed"
                : (isPaywall || updated.accessState == .partialExtraction ? "fallback" : "ready")
            updated.estimatedMinutes = max(1, extracted.estimatedReadingMinutes)
            if let publishedAt = extracted.publishedAt {
                updated.publishedAt = publishedAt
            }
            if let heroURL = extracted.heroImageURL {
                PodcastArtworkCache.store(
                    url: heroURL,
                    itemID: updated.id,
                    canonicalURL: updated.canonicalURL,
                    title: updated.title
                )
            }
            if updated.authorID != nil || extracted.authorAvatarURL != nil {
                AuthorDirectory.hydrateFrameZeroAuthor(
                    authorID: updated.authorID,
                    authorName: updated.authors.first ?? updated.effectiveBylineDisplay,
                    domain: updated.effectivePublisherDomain,
                    avatarURL: extracted.authorAvatarURL?.absoluteString ?? updated.authorAvatarURL,
                    itemID: updated.id
                )
            }
        case .success:
            updated.accessState = .fetchFailed
            updated.fallbackReason = "unreadable_content"
            updated.bodyCompleteness = updated.summary.isEmpty ? .empty : .summaryOnly
            updated.importStatus = "failed"
        case .failure(let error):
            updated.accessState = .fetchFailed
            updated.fallbackReason = error.localizedDescription
            updated.bodyCompleteness = updated.summary.isEmpty ? .empty : .summaryOnly
            updated.importStatus = "failed"
        }
        return updated
    }

    @discardableResult
    func saveDiscoverCard(
        _ card: DiscoverCardItem,
        section: String? = nil,
        recordSaveSignal: Bool = true,
        suppressBanner: Bool = false
    ) -> LibraryItemViewModel {
        func recordSave() {
            if recordSaveSignal { sendDiscoverSignal(itemURL: card.canonicalURL, signal: "save", section: section) }
        }
        if let existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID) {
            let wasQueued = existing.state == .queue
            if !wasQueued {
                moveItem(existing.id, to: .queue)
            }
            guard let current = item(for: existing.id), current.state == .queue else { return existing }
            recordSave()
            if !suppressBanner {
                bannerMessage = wasQueued ? "Already in your Queue." : existing.queueCaptureMessage
            }
            return item(for: existing.id) ?? existing
        }

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let signedPreview = signedReadingOwner != nil && !card.id.hasPrefix("feed-")
        let id = signedPreview ? "discover-pending-" + UUID().uuidString.lowercased() : UUID().uuidString
        let cardItem = freshPublicItem(card, id: id, state: .queue, order: topOrder)
        let newItem = signedPreview && !cardItem.isTranscriptItem ? cardItem.withoutPublishedBody() : cardItem
        guard commitDiscoverCapture(
            newItem, signedPreview: signedPreview, advertisedVersion: card.advertisedPublicationVersion
        ) else { return makePreviewItem(from: card) }
        items.insert(newItem, at: 0)
        recordSave()
        if card.primaryAuthorID != nil || card.authorAvatarURL != nil {
            AuthorDirectory.hydrateFrameZeroAuthor(
                authorID: card.primaryAuthorID,
                authorName: card.primaryAuthor,
                domain: card.sourceDomain,
                avatarURL: card.authorAvatarURL,
                itemID: newItem.id
            )
        }
        rekeyAnnotations(
            fromItemID: "preview-\(card.id)",
            oldArticleID: newItem.articleID,
            toItemID: newItem.id,
            newArticleID: newItem.articleID,
            title: newItem.title,
            sourceDomain: newItem.sourceDomain
        )
        if let coverRaw = card.coverImageURL, let coverURL = URL(string: coverRaw) {
            PodcastArtworkCache.store(
                url: coverURL,
                itemID: newItem.id,
                canonicalURL: newItem.canonicalURL,
                title: newItem.title
            )
            artworkRevision &+= 1
        }
        if newItem.blocks.isEmpty && !signedPreview {
            let savedID = newItem.id
            Task { [weak self] in
                await self?.ensureExtractedIfPlaceholder(for: savedID)
            }
        }
        if !suppressBanner {
            bannerMessage = newItem.queueCaptureMessage
        }
        return newItem
    }

    // MARK: - 004 Highlights, Notes & Notebook

    /// Only a missing legacy item can use article identity for display,
    /// and only if exactly one unbound local record remains. Never rekey on read.
    internal func annotationOwner(_ ann: ReaderAnnotation) -> LibraryItemViewModel? {
        ensureItemsIndexUpToDate()
        if let index = itemIndexByID[ann.itemID] {
            guard items.indices.contains(index), isVisibleLibraryItem(items[index]),
                  items[index].articleID == ann.articleID else { return nil }
            return items[index]
        }
        guard localLibraryScope == .device, !ann.articleID.isEmpty, !ann.itemID.hasPrefix("preview-"),
              let ids = itemIDsByArticleID[ann.articleID], ids.count == 1,
              let index = itemIndexByID[ids[0]], items.indices.contains(index),
              items[index].readOwnerKey == nil, items[index].savedVia != .authorizedWeb,
              items[index].accessState != .authorizedFull, !Self.isEmailNewsletterItem(items[index]) else { return nil }
        return items[index]
    }

    internal func ensureAnnotationsIndexUpToDate() {
        let currentAnnotationsRevision = annotationsRevision
        let currentItemsRevision = itemsRevision
        guard indexedAnnotationsRevision != currentAnnotationsRevision
            || indexedAnnotationsItemsRevision != currentItemsRevision else {
            return
        }

        if annotations.isEmpty {
            if !annotationsByItemID.isEmpty {
                annotationsByItemID.removeAll(keepingCapacity: true)
            }
            if !annotationsByItemAndLocator.isEmpty {
                annotationsByItemAndLocator.removeAll(keepingCapacity: true)
            }
            indexedAnnotationsRevision = currentAnnotationsRevision
            indexedAnnotationsItemsRevision = currentItemsRevision
            return
        }

        ensureItemsIndexUpToDate()

        let sortedAnnotations = annotations.sorted { $0.createdAt > $1.createdAt }
        var byItemID: [String: [ReaderAnnotation]] = [:]
        var byItemAndLocator: [String: [String: [ReaderAnnotation]]] = [:]
        byItemID.reserveCapacity(sortedAnnotations.count)
        byItemAndLocator.reserveCapacity(sortedAnnotations.count)

        for ann in sortedAnnotations {
            let key = annotationOwner(ann)?.id ?? ann.itemID
            if let index = itemIndexByID[key], items[index].articleID != ann.articleID { continue }
            byItemID[key, default: []].append(ann)
            byItemAndLocator[key, default: [:]][ann.locatorID, default: []].append(ann)
        }

        annotationsByItemID = byItemID
        annotationsByItemAndLocator = byItemAndLocator
        indexedAnnotationsRevision = currentAnnotationsRevision
        indexedAnnotationsItemsRevision = currentItemsRevision
    }

    func annotations(for itemID: String) -> [ReaderAnnotation] {
        ensureAnnotationsIndexUpToDate()
        return annotationsByItemID[itemID] ?? []
    }

    func annotations(for itemID: String, locatorID: String) -> [ReaderAnnotation] {
        ensureAnnotationsIndexUpToDate()
        return annotationsByItemAndLocator[itemID]?[locatorID] ?? []
    }

    func annotation(for itemID: String, locatorID: String) -> ReaderAnnotation? {
        ensureAnnotationsIndexUpToDate()
        return annotationsByItemAndLocator[itemID]?[locatorID]?.first
    }

    func annotationCount(for itemID: String) -> Int {
        ensureAnnotationsIndexUpToDate()
        return annotationsByItemID[itemID]?.count ?? 0
    }

    func hasAnnotations(for itemID: String) -> Bool {
        ensureAnnotationsIndexUpToDate()
        return !(annotationsByItemID[itemID]?.isEmpty ?? true)
    }

    internal func rekeyAnnotations(
        fromItemID: String,
        oldArticleID: String,
        toItemID: String,
        newArticleID: String,
        title: String? = nil,
        sourceDomain: String? = nil
    ) {
        guard fromItemID != toItemID || oldArticleID != newArticleID else { return }
        var didChange = false
        let remapped = annotations.map { ann -> ReaderAnnotation in
            guard ann.itemID == fromItemID, ann.articleID == oldArticleID else {
                return ann
            }
            didChange = true
            return ann.boundToSave(id: toItemID, articleID: newArticleID, title: title, domain: sourceDomain)
        }
        if didChange {
            annotations = remapped
        }
    }

    private static func normalizedAnnotationQuote(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    @discardableResult
    func upsertAnnotation(
        item: LibraryItemViewModel,
        locatorID: String,
        quotedText: String,
        noteBody: String = "",
        color: HighlightColor = .yellow,
        viewLanguage: String = "en",
        allowEmptyNoteClear: Bool = false,
        utf16Start: Int? = nil,
        utf16Length: Int? = nil,
        prefixContext: String? = nil,
        suffixContext: String? = nil,
        track: HighlightTrack = .original,
        contentVersion: Int = 1,
        presentationStyle: HighlightPresentationStyle = .highlight
    ) -> ReaderAnnotation {
        let normalizedQuote = Self.normalizedAnnotationQuote(quotedText)
        let hasExplicitRange = (utf16Start != nil && (utf16Length ?? 0) > 0)
        let matchIndex: Int?
        if hasExplicitRange, let start = utf16Start, let length = utf16Length {
            matchIndex = annotations.firstIndex { existing in
                let sameItem = existing.itemID == item.id && existing.articleID == item.articleID
                guard sameItem, existing.locatorID == locatorID, existing.track == track else {
                    return false
                }
                if let existingStart = existing.utf16Start, let existingLength = existing.utf16Length {
                    return existingStart == start && existingLength == length
                }
                return false
            }
        } else if !normalizedQuote.isEmpty {
            matchIndex = annotations.firstIndex { existing in
                let sameItem = existing.itemID == item.id && existing.articleID == item.articleID
                return sameItem
                    && existing.locatorID == locatorID
                    && existing.track == track
                    && existing.utf16Start == nil
                    && Self.normalizedAnnotationQuote(existing.quotedText) == normalizedQuote
            }
        } else {
            matchIndex = annotations.firstIndex { existing in
                let sameItem = existing.itemID == item.id && existing.articleID == item.articleID
                return sameItem
                    && existing.locatorID == locatorID
                    && existing.track == track
                    && Self.normalizedAnnotationQuote(existing.quotedText).isEmpty
            }
        }
        if let idx = matchIndex {
            var updated = annotations[idx]
            if allowEmptyNoteClear || !noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.noteBody = noteBody
            }
            updated.color = color
            updated.presentationStyle = presentationStyle
            if updated != annotations[idx] {
                updated.updatedAt = Date()
                if recordLibraryAnchor(updated, replacing: annotations[idx]) { annotations[idx] = updated }
            }
            return annotations[idx]
        }
        let created = ReaderAnnotation(
            itemID: item.id,
            articleID: item.articleID,
            articleTitle: item.title,
            sourceDomain: item.sourceDomain,
            locatorID: locatorID,
            utf16Start: utf16Start,
            utf16Length: utf16Length,
            quotedText: quotedText,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: track,
            isLegacyTrackInferred: false,
            contentVersion: contentVersion,
            presentationStyle: presentationStyle,
            noteBody: noteBody,
            color: color,
            viewLanguage: viewLanguage
        )
        if recordLibraryAnchor(created, replacing: nil) { annotations.insert(created, at: 0) }
        return created
    }

    @discardableResult
    func upsertAnchoredAnnotation(
        item: LibraryItemViewModel,
        anchor: HighlightAnchor,
        noteBody: String = "",
        color: HighlightColor = .yellow,
        presentationStyle: HighlightPresentationStyle = .highlight
    ) -> ReaderAnnotation {
        upsertAnnotation(
            item: item,
            locatorID: anchor.locatorID,
            quotedText: anchor.quotedText,
            noteBody: noteBody,
            color: color,
            viewLanguage: anchor.viewLanguage,
            utf16Start: anchor.utf16Start,
            utf16Length: anchor.utf16Length,
            prefixContext: anchor.prefixContext,
            suffixContext: anchor.suffixContext,
            track: anchor.track,
            contentVersion: anchor.contentVersion,
            presentationStyle: presentationStyle
        )
    }

    func updateAnnotationNote(id: String, noteBody: String) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        var updated = annotations[idx]
        guard updated.noteBody != noteBody else { return }
        updated.noteBody = noteBody
        updated.updatedAt = Date()
        if recordLibraryAnchor(updated, replacing: annotations[idx]) { annotations[idx] = updated }
    }

    func updateAnnotationColor(id: String, color: HighlightColor) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        var updated = annotations[idx]
        guard updated.color != color else { return }
        updated.color = color
        updated.updatedAt = Date()
        if recordLibraryAnchor(updated, replacing: annotations[idx]) { annotations[idx] = updated }
    }

    func updateAnnotationStyle(id: String, style: HighlightPresentationStyle) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        var updated = annotations[idx]
        guard updated.presentationStyle != style else { return }
        updated.presentationStyle = style
        updated.updatedAt = Date()
        if recordLibraryAnchor(updated, replacing: annotations[idx]) { annotations[idx] = updated }
    }

    func deleteAnnotation(id: String) {
        guard let value = annotations.first(where: { $0.id == id }),
              recordLibraryAnchor(value, replacing: value, delete: true) else { return }
        annotations.removeAll { $0.id == id }
    }

    // MARK: - 005 Folio AI Assistant

    func folioMessages(for itemID: String) -> [FolioMessage] {
        folioThreads[itemID] ?? []
    }

    func sendFolioPrompt(
        _ prompt: String,
        for item: LibraryItemViewModel,
        selectedBlock: ContentBlock?,
        allowExternalContext: Bool
    ) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isOfflineMode else { return }

        var history = folioThreads[item.id] ?? []
        history.append(
            FolioMessage(
                isUser: true,
                text: trimmed,
                selectedQuote: selectedBlock.map { String($0.plainText.prefix(120)) }
            )
        )

        let response = FolioGroundingGate.generateGroundedResponse(
            prompt: trimmed,
            item: item,
            selectedBlock: selectedBlock,
            allowExternalContext: allowExternalContext,
            responseLanguage: languagePreferences.preferredReadLanguage
        )
        history.append(response)
        folioThreads[item.id] = history
    }

    func clearFolioThread(for itemID: String) {
        folioThreads[itemID] = []
    }

    // MARK: - 006 Data Portability & Account Erasure

    func exportPersonalDataJSON() -> String {
        let payload: [String: Any] = [
            "schema_version": 1,
            "exported_at": Date.now.formatted(.iso8601),
            "preferred_read_language": languagePreferences.preferredReadLanguage.rawValue,
            "library_items": items.map { item in
                [
                    "id": item.id,
                    "article_id": item.articleID,
                    "title": item.title,
                    "canonical_url": item.canonicalURL,
                    "state": item.state.rawValue,
                    "tags": item.tags,
                    "progress_locator_id": item.progressLocatorID ?? "",
                    "progress_ratio": item.progressRatio
                ] as [String: Any]
            },
            "annotations": annotations.map { ann in
                [
                    "id": ann.id,
                    "article_id": ann.articleID,
                    "article_title": ann.articleTitle,
                    "locator_id": ann.locatorID,
                    "color": ann.color.rawValue,
                    "quoted_text": ann.quotedText,
                    "note_body": ann.noteBody
                ] as [String: Any]
            },
            "subscriptions": subscriptions.map { sub in
                [
                    "title": sub.title,
                    "feed_url": sub.feedURL,
                    "status": sub.status.rawValue
                ]
            }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    func exportPersonalDataMarkdown() -> String {
        var lines: [String] = [
            "# ReaderPod Personal Data Export",
            "",
            "- Exported: \(Date().formatted(date: .abbreviated, time: .shortened))",
            "- Library Items: \(items.count)",
            "- Highlights & Notes: \(annotations.count)",
            "- RSS Subscriptions: \(subscriptions.count)",
            "",
            "## Highlights & Notes",
            ""
        ]

        if annotations.isEmpty {
            lines.append("_No highlights or notes recorded yet._")
        } else {
            for ann in annotations {
                lines.append("### \(ann.articleTitle)")
                lines.append("- Locator: `\(ann.locatorID)` · Color: `\(ann.color.label)`")
                lines.append("> \(ann.quotedText)")
                if !ann.noteBody.isEmpty {
                    lines.append("")
                    lines.append("**Note:** \(ann.noteBody)")
                }
                lines.append("")
            }
        }

        lines.append("## Library")
        lines.append("")
        for item in items {
            let tagLine = item.tags.isEmpty ? "" : " (\(item.tags.map { "#\($0)" }.joined(separator: " ")))"
            lines.append("- [\(item.title)](\(item.canonicalURL)) — `\(item.state.rawValue)`\(tagLine)")
        }

        return lines.joined(separator: "\n")
    }

    internal func clearLocalCachesAndNotifications() {
        resetDiscoverSession()
        LiveTranslationCache.shared.clearAll()
        ArticleDocumentProjectionCache.shared.clearAll()
        ArticleAISummaryCache.shared.clearAll()
        AuthorDirectory.clearCache()
        AuthorAvatarCache.clearMemoryCache()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()

        // Clear local disk & memory caches (Discover feed, LiveTranslationCache disk store,
        // folio summaries, author directory, remote image cache, and URLCache).
        let fileManager = FileManager.default
        if let discoverCacheURL = LiveDiscoverService.cacheFileURL {
            try? fileManager.removeItem(at: discoverCacheURL)
        }
        if let cachesBase = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let readerPodCacheDir = cachesBase.appendingPathComponent(ReaderPodLocalStorage.current.directoryName, isDirectory: true)
            let translationCacheURL = readerPodCacheDir.appendingPathComponent("translations_v1.json", isDirectory: false)
            try? fileManager.removeItem(at: translationCacheURL)
            if let contents = try? fileManager.contentsOfDirectory(
                at: readerPodCacheDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ) {
                for entryURL in contents {
                    let isDirectory = (try? entryURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    if isDirectory {
                        if let nested = try? fileManager.contentsOfDirectory(at: entryURL, includingPropertiesForKeys: nil) {
                            for child in nested {
                                try? fileManager.removeItem(at: child)
                            }
                        }
                    } else {
                        try? fileManager.removeItem(at: entryURL)
                    }
                }
            }
        }
        RemoteImageCache.shared.clearMemoryCache()
        URLCache.shared.removeAllCachedResponses()
        scheduleSpotlightCacheClear()
    }

    internal func deleteAccountAndWipeLocalData(owner: String) throws {
        // Caller verified the terminal receipt against the current lease.
        // Sign-out clears integration credentials and Spotlight separately.
        try eraseVerifiedAccountLibrary(owner: owner)
        LiveServicesManager.setTelemetryEnabled(false)
    }

    // MARK: - 007 P1 Newsletter & EPUB/PDF Import

    @discardableResult
    func ingestGmailNewsletters(_ newsletters: [GmailNewsletterDTO]) -> Int {
        guard !newsletters.isEmpty else { return 0 }

        var existingArticleIDs = Set(items.map(\.articleID))
        var existingURLs = Set(items.map(\.canonicalURL))
        var newlyCreated: [LibraryItemViewModel] = []

        for dto in newsletters {
            let trimmedID = dto.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { continue }

            let isForwarded = dto.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "forwarding"
            let idPrefix = isForwarded ? "fwd-" : "gmail-"
            let articleID = trimmedID.hasPrefix(idPrefix) ? trimmedID : "\(idPrefix)\(trimmedID)"
            let rawIDPart = trimmedID.hasPrefix(idPrefix) ? String(trimmedID.dropFirst(idPrefix.count)) : trimmedID
            let canonicalURL = isForwarded
                ? "readerpod-mail://forwarding/\(rawIDPart)"
                : "readerpod-mail://gmail/\(rawIDPart)"
            let legacyGmailURL = "https://mail.google.com/mail/u/0/#inbox/\(rawIDPart)"

            let structuredBlocks = Self.sanitizedNewsletterBlocks(dto.blocks)
            let blocks = structuredBlocks.isEmpty
                ? Self.gmailParagraphBlocks(plainText: dto.plainText, fallbackSnippet: dto.snippet)
                : structuredBlocks

            let owner = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
            if let existingIdx = items.firstIndex(where: {
                $0.readOwnerKey == owner && $0.articleID == articleID
                    && ($0.canonicalURL == canonicalURL || (!isForwarded && $0.canonicalURL == legacyGmailURL))
            }) {
                // Upgrade any legacy mail.google.com canonicalURL or raw plain-text item in place.
                var existing = items[existingIdx]
                var didUpgrade = false
                if existing.canonicalURL != canonicalURL {
                    existing.canonicalURL = canonicalURL
                    didUpgrade = true
                }
                if !structuredBlocks.isEmpty && (existing.blocks.count < structuredBlocks.count || !existing.blocks.contains(where: { $0.blockType != "paragraph" })) {
                    existing.blocks = structuredBlocks
                    didUpgrade = true
                }
                if let heroRaw = dto.heroImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let heroURL = URL(string: heroRaw),
                   let scheme = heroURL.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" {
                    PodcastArtworkCache.store(
                        url: heroURL,
                        itemID: existing.id,
                        canonicalURL: existing.canonicalURL,
                        title: existing.title
                    )
                    artworkRevision &+= 1
                }
                if didUpgrade {
                    items[existingIdx] = existing
                    persist(existing, includeContent: true)
                }
                continue
            }

            guard !existingArticleIDs.contains(articleID), !existingURLs.contains(canonicalURL) else {
                continue
            }

            let sourceDomain = Self.gmailSourceDomain(from: dto.senderEmail)
            let receivedDate = Self.parseGmailReceivedDate(dto.receivedAt)
            let cleanTitle = dto.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanSender = dto.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanSnippet = dto.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstParagraph = blocks.first(where: { $0.blockType == "paragraph" && !$0.plainText.isEmpty })?.plainText
            let summary = cleanSnippet.isEmpty ? (firstParagraph ?? blocks.first?.plainText ?? "") : cleanSnippet
            let resolvedTitle = cleanTitle.isEmpty ? "Untitled Newsletter" : cleanTitle
            let resolvedAuthor = cleanSender.isEmpty ? sourceDomain : cleanSender

            // Deduplication may prefer the authorized edition, but a heuristic
            // match is not authority to delete the original save or move its metadata.
            let existingDedupPool: [InboxDedupCandidate] = items.map { existing in
                InboxDedupCandidate(
                    id: existing.id,
                    title: existing.title,
                    sourceDomain: existing.sourceDomain,
                    authors: existing.authors,
                    publishedAt: existing.publishedAt ?? existing.savedAt,
                    isAuthorizedNewsletter: Self.isEmailNewsletterItem(existing),
                    isUnreadInboxOnly: existing.state == .inbox && existing.readingStatus == .unread && existing.note.isEmpty
                )
            }
            let incomingCandidate = InboxDedupCandidate(
                id: articleID,
                title: resolvedTitle,
                sourceDomain: sourceDomain,
                authors: [resolvedAuthor],
                publishedAt: receivedDate,
                isAuthorizedNewsletter: true,
                isUnreadInboxOnly: true
            )
            if case .skipAlreadyPresent = InboxNewsletterDeduplicator.resolveIncomingNewsletter(
                incomingCandidate, existingItems: existingDedupPool
            ) {
                continue
            }

            if let heroRaw = dto.heroImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               let heroURL = URL(string: heroRaw),
               let scheme = heroURL.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                PodcastArtworkCache.store(
                    url: heroURL,
                    itemID: articleID,
                    canonicalURL: canonicalURL,
                    title: resolvedTitle
                )
            }

            let item = LibraryItemViewModel(
                id: articleID,
                articleID: articleID,
                sourceType: .web,
                canonicalURL: canonicalURL,
                sourceDomain: sourceDomain,
                title: resolvedTitle,
                authors: [resolvedAuthor],
                summary: summary,
                state: .inbox,
                queueOrder: 0,
                isPinned: false,
                isFavorite: false,
                tags: ["Newsletter"],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "ready",
                estimatedMinutes: max(1, dto.estimatedReadMinutes),
                publishedAt: receivedDate,
                savedAt: receivedDate,
                progressLocatorID: nil,
                progressRatio: 0,
                readOwnerKey: ReadingProjection.ownerKey(LiveServicesManager.currentUserID),
                blocks: blocks,
                transcriptMetadata: nil,
                transcriptSegments: []
            )
            newlyCreated.append(item)
            existingArticleIDs.insert(articleID)
            existingURLs.insert(canonicalURL)
        }

        guard !newlyCreated.isEmpty else { return 0 }
        let sortedNewestFirst = newlyCreated.sorted { $0.savedAt > $1.savedAt }
        items.insert(contentsOf: sortedNewestFirst, at: 0)
        for item in sortedNewestFirst {
            persist(item, includeContent: true)
        }
        let added = sortedNewestFirst.count
        bannerMessage = "Synced \(added) new newsletter\(added == 1 ? "" : "s") to Inbox"
        return added
    }

    private static func sanitizedNewsletterBlocks(_ blocks: [ContentBlock]?) -> [ContentBlock] {
        guard let blocks, !blocks.isEmpty else { return [] }
        var normalized: [ContentBlock] = []
        for block in blocks {
            let rawType = block.blockType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let blockType = rawType == "quote" ? "blockquote" : (rawType.isEmpty ? "paragraph" : rawType)
            let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            let ref = block.mediaRef?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanRef = (ref?.isEmpty == false) ? ref : nil

            if blockType == "image" {
                guard cleanRef != nil else { continue }
            } else if blockType != "divider" {
                guard !text.isEmpty else { continue }
            }

            let position = normalized.count
            let locator = block.locatorID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? LocatorBuilder.blockLocator(position: position, plainText: text.isEmpty ? (cleanRef ?? blockType) : text)
                : block.locatorID
            normalized.append(
                ContentBlock(
                    locatorID: locator,
                    position: position,
                    blockType: blockType,
                    level: block.level,
                    plainText: text,
                    mediaRef: cleanRef
                )
            )
        }
        return normalized
    }

    private static func gmailParagraphBlocks(plainText: String, fallbackSnippet: String) -> [ContentBlock] {
        let normalized = plainText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var chunks: [String] = []
        if !normalized.isEmpty {
            let doubleLineChunks = normalized
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if doubleLineChunks.count > 1 {
                chunks = doubleLineChunks
            } else {
                let singleLineChunks = normalized
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                chunks = singleLineChunks.isEmpty ? doubleLineChunks : singleLineChunks
            }
        }

        if chunks.isEmpty {
            let trimmedSnippet = fallbackSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSnippet.isEmpty {
                chunks = [trimmedSnippet]
            }
        }

        return chunks.enumerated().map { index, paragraph in
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: index, plainText: paragraph),
                position: index,
                blockType: "paragraph",
                plainText: paragraph
            )
        }
    }

    private static func gmailSourceDomain(from senderEmail: String) -> String {
        let trimmed = senderEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let atIndex = trimmed.lastIndex(of: "@") {
            let domain = String(trimmed[trimmed.index(after: atIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !domain.isEmpty {
                return domain
            }
        }
        return "newsletter.readerpod.local"
    }

    private static func parseGmailReceivedDate(_ raw: String?) -> Date {
        guard let raw else { return Date() }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Date() }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed) {
            return date
        }
        return Date()
    }

    func rotateNewsletterAddress() {
        bannerMessage = "Email forwarding is unavailable."
    }

    @discardableResult
    func importP1Document(title: String, kind: P1DocumentKind, fileURL: URL? = nil) -> LibraryItemViewModel {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled \(kind.rawValue) Document"
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let articleID = "p1-\(kind.rawValue.lowercased())-\(UUID().uuidString.prefix(8))"
        let introText = kind == .epub
            ? "Imported EPUB into your private library."
            : "Imported PDF into your private library."
        let locatorPrefix = kind == .epub ? "epub_v1_00_0000" : "pdf_v1_p1_0000"
        let blocks = [
            ContentBlock(
                locatorID: "\(locatorPrefix)_head",
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: cleanTitle
            ),
            ContentBlock(
                locatorID: "\(locatorPrefix)_body",
                position: 1,
                blockType: "paragraph",
                plainText: introText
            )
        ]

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let newItem = LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: articleID,
            sourceType: .web,
            canonicalURL: fileURL?.absoluteString ?? "https://local.getreaderpod.app/\(articleID)",
            sourceDomain: kind == .epub ? "epub.local" : "pdf.local",
            title: cleanTitle,
            authors: ["Personal Import"],
            summary: introText,
            state: .queue,
            queueOrder: topOrder,
            isPinned: false,
            isFavorite: false,
            tags: [kind.rawValue.lowercased(), "p1-import"],
            note: "",
            accessState: .authorizedFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 15,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            readOwnerKey: ReadingProjection.ownerKey(LiveServicesManager.currentUserID),
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        items.insert(newItem, at: 0)
        bannerMessage = "Imported \(kind.rawValue) \"\(cleanTitle)\" to Queue."
        return newItem
    }
}

// MARK: - Truthful Editorial Discover & Annotation Fixtures

public extension ReaderPodAppStore {
    static let sampleAnnotations: [ReaderAnnotation] = [
        ReaderAnnotation(
            id: "ann-sample-1",
            itemID: "item-queue-1",
            articleID: "art-pg-great-work",
            articleTitle: "How to Do Great Work",
            sourceDomain: "paulgraham.com",
            locatorID: LocatorBuilder.blockLocator(
                position: 2,
                plainText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to."
            ),
            quotedText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.",
            noteBody: "Core heuristic for choosing long-horizon engineering projects.",
            color: .yellow,
            viewLanguage: "en",
            createdAt: Date().addingTimeInterval(-3_600 * 4),
            updatedAt: Date().addingTimeInterval(-3_600 * 4)
        )
    ]
}

// MARK: - LiveServicesManager Auth & Error Mapping Helpers

enum AccountErrorRecovery: Equatable, Sendable {
    case retry
    case signInAgain
    case editEmail
    case resendCode
}

struct AccountErrorPresentation: Equatable, Sendable {
    let title: String
    let message: String
    let recovery: AccountErrorRecovery
}

extension LiveServicesManager {
    public static var isSignedIn: Bool {
        currentUserID != nil
    }

    static func classifyAccountMutationError(_ error: Error, defaultTitle: String) -> AccountErrorPresentation {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return AccountErrorPresentation(
                    title: "You're Offline",
                    message: "Connect to the internet and try again.",
                    recovery: .retry
                )
            case .timedOut:
                return AccountErrorPresentation(
                    title: defaultTitle,
                    message: "The request timed out. Check your connection and try again.",
                    recovery: .retry
                )
            default:
                return AccountErrorPresentation(
                    title: defaultTitle,
                    message: "Couldn't reach ReaderPod right now. Check your connection and try again.",
                    recovery: .retry
                )
            }
        }
        if let accountError = error as? AccountActionError, accountError == .notSignedIn {
            return AccountErrorPresentation(
                title: "Sign In Required",
                message: "Your session has expired. Sign in again to continue.",
                recovery: .signInAgain
            )
        }
        if let deletionError = error as? AccountDeletionError {
            switch deletionError {
            case .missingAuthToken:
                return AccountErrorPresentation(
                    title: "Sign In Required",
                    message: deletionError.localizedDescription,
                    recovery: .signInAgain
                )
            case .erasureDidNotStart:
                return AccountErrorPresentation(
                    title: "Deletion Unavailable",
                    message: deletionError.localizedDescription,
                    recovery: .retry
                )
            case .serverErasureFailed:
                return AccountErrorPresentation(
                    title: defaultTitle,
                    message: deletionError.localizedDescription,
                    recovery: .retry
                )
            }
        }
        let raw = "\(String(describing: error)) \(error.localizedDescription)".lowercased()
        if raw.contains("reverification") || raw.contains("recent") || raw.contains("session_step_up")
            || raw.contains("unauthorized") || raw.contains("401") || raw.contains("signed out")
        {
            return AccountErrorPresentation(
                title: "Recent Sign-In Required",
                message: "For your security, please sign in again before making this account change.",
                recovery: .signInAgain
            )
        }
        if raw.contains("already") && (raw.contains("taken") || raw.contains("exists") || raw.contains("in use")) {
            return AccountErrorPresentation(
                title: "Email Already in Use",
                message: "That email address is already linked to another ReaderPod account. Try a different email.",
                recovery: .editEmail
            )
        }
        if raw.contains("invalid") && raw.contains("email") {
            return AccountErrorPresentation(
                title: "Invalid Email Address",
                message: "Please check the email format and try again.",
                recovery: .editEmail
            )
        }
        if raw.contains("expired") || raw.contains("verification_expired") {
            return AccountErrorPresentation(
                title: "Verification Code Expired",
                message: "That code has expired. Send a new verification code and try again.",
                recovery: .resendCode
            )
        }
        if raw.contains("incorrect") || raw.contains("invalid_code") || raw.contains("form_code_incorrect") {
            return AccountErrorPresentation(
                title: "Incorrect Code",
                message: "That verification code didn't match. Please double-check it and try again.",
                recovery: .retry
            )
        }
        return AccountErrorPresentation(
            title: defaultTitle,
            message: "We couldn't complete that request right now. Check your connection and try again.",
            recovery: .retry
        )
    }
}
