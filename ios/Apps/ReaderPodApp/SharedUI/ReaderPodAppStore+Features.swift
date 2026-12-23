import AuthenticationServices
import Foundation
import ReaderPodCore
import SwiftUI
import UserNotifications

// MARK: - 002–007 Feature Extensions on ReaderPodAppStore

@MainActor
public extension ReaderPodAppStore {
    // MARK: - 002 Discover Logic

    var visibleDiscoverSections: [DiscoverSectionModel] {
        discoverCatalog.compactMap { section in
            if section.key.isPersonalized && !personalizationEnabled {
                return nil
            }
            let filteredItems = section.items.filter { card in
                !isCardDismissed(card)
            }
            guard !filteredItems.isEmpty else { return nil }
            return DiscoverSectionModel(key: section.key, items: filteredItems)
        }
    }

    var visibleLiveDiscoverSections: [LiveDiscoverSectionModel] {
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
        return source.compactMap { section in
            if section.isPersonalized && !personalizationEnabled {
                return nil
            }
            let filteredItems = section.items.filter { !isCardDismissed($0) }
            guard !filteredItems.isEmpty else { return nil }
            return LiveDiscoverSectionModel(
                slug: section.slug,
                title: section.title,
                subtitle: section.subtitle,
                isPersonalized: section.isPersonalized,
                hasMore: section.hasMore,
                items: filteredItems
            )
        }
    }

    func localSimilarDiscoverCards(for seed: DiscoverCardItem, limit: Int = 6) -> [DiscoverCardItem] {
        var seen: Set<String> = []
        let pool = (liveDiscoverSections.flatMap(\.items) + discoverCatalog.flatMap(\.items))
            .filter { seen.insert($0.id).inserted }
        let seedTopics = Set(seed.topics.map { $0.lowercased() })
        let seedKey = Self.normalizedCanonicalURLKey(seed.canonicalURL)
        let scored = pool
            .filter { card in
                guard card.id != seed.id, !isCardDismissed(card) else { return false }
                if !seedKey.isEmpty && Self.normalizedCanonicalURLKey(card.canonicalURL) == seedKey {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                let lhsOverlap = Set(lhs.topics.map { $0.lowercased() }).intersection(seedTopics).count
                let rhsOverlap = Set(rhs.topics.map { $0.lowercased() }).intersection(seedTopics).count
                if lhsOverlap != rhsOverlap { return lhsOverlap > rhsOverlap }
                let lhsSameDomain = lhs.sourceDomain.caseInsensitiveCompare(seed.sourceDomain) == .orderedSame
                let rhsSameDomain = rhs.sourceDomain.caseInsensitiveCompare(seed.sourceDomain) == .orderedSame
                if lhsSameDomain != rhsSameDomain { return lhsSameDomain }
                return lhs.publishedAt > rhs.publishedAt
            }
        return Array(scored.prefix(max(1, limit)))
    }

    func localSimilarDiscoverCards(excluding item: LibraryItemViewModel, limit: Int = 12) -> [DiscoverCardItem] {
        var seen: Set<String> = []
        let itemKey = Self.normalizedCanonicalURLKey(item.canonicalURL)
        let candidates = visibleLiveDiscoverSections
            .flatMap(\.items)
            .filter { card in
                guard seen.insert(card.id).inserted else { return false }
                if !itemKey.isEmpty && Self.normalizedCanonicalURLKey(card.canonicalURL) == itemKey {
                    return false
                }
                return card.title.caseInsensitiveCompare(item.title) != .orderedSame
            }
        return Array(candidates.prefix(max(1, limit)))
    }

    func fetchRelatedDiscoverCards(for seed: DiscoverCardItem, limit: Int = 6) async -> [DiscoverCardItem] {
        let remote = await fetchRelatedDiscoverCards(
            url: seed.canonicalURL,
            title: seed.title,
            excludeID: seed.id,
            limit: limit
        )
        return remote.isEmpty ? localSimilarDiscoverCards(for: seed, limit: limit) : remote
    }

    func fetchRelatedDiscoverCards(
        url: String?,
        title: String,
        excludeID: String? = nil,
        limit: Int = 6
    ) async -> [DiscoverCardItem] {
        let remoteCards = await discoverService.fetchRelated(
            url: url ?? "",
            title: title,
            limit: limit
        )
        let seedKey = Self.normalizedCanonicalURLKey(url ?? "")
        var seen: Set<String> = []
        let mappedRemote = remoteCards.enumerated().compactMap { idx, card -> DiscoverCardItem? in
            let item = card.toDiscoverCardItem(index: idx, sectionKey: "related")
            if let excludeID, item.id == excludeID { return nil }
            guard !isCardDismissed(item) else { return nil }
            let key = Self.normalizedCanonicalURLKey(item.canonicalURL)
            if !seedKey.isEmpty && key == seedKey { return nil }
            let dedupeKey = key.isEmpty ? item.id : key
            guard seen.insert(dedupeKey).inserted else { return nil }
            return item
        }
        AuthorDirectory.hydrateDiscoverCards(mappedRemote)
        return Array(mappedRemote.prefix(max(1, limit)))
    }

    func isCardDismissed(_ card: DiscoverCardItem) -> Bool {
        for target in dismissedDiscoverTargets {
            switch target {
            case .article(let id):
                if card.id == id || card.articleID == id { return true }
            case .author(let author):
                if card.authors.contains(where: { $0.caseInsensitiveCompare(author) == .orderedSame }) {
                    return true
                }
            case .source(let domain):
                let lhs = AuthorIdentityMatcher.normalizedDomain(from: card.sourceDomain)
                let rhs = AuthorIdentityMatcher.normalizedDomain(from: domain)
                if !lhs.isEmpty && !rhs.isEmpty {
                    if lhs == rhs { return true }
                } else if card.sourceDomain.caseInsensitiveCompare(domain) == .orderedSame {
                    return true
                }
            case .topic(let topic):
                if card.topics.contains(where: { $0.caseInsensitiveCompare(topic) == .orderedSame }) {
                    return true
                }
            }
        }
        return false
    }

    static func normalizedCanonicalURLKey(_ raw: String) -> String {
        LiveDiscoverService.normalizedCanonicalURLKey(raw)
    }

    nonisolated static func matchesNotInterestedTarget(
        _ target: NotInterestedTarget,
        normalizedTargetURL: String,
        catalogItemID: String,
        articleID: String,
        canonicalURL: String,
        authors: [String],
        sourceDomain: String,
        topics: [String]
    ) -> Bool {
        switch target {
        case .article(let id):
            if catalogItemID == id || articleID == id {
                return true
            }
            if !normalizedTargetURL.isEmpty,
               LiveDiscoverService.normalizedCanonicalURLKey(canonicalURL) == normalizedTargetURL {
                return true
            }
            return false
        case .author(let author):
            return authors.contains { $0.caseInsensitiveCompare(author) == .orderedSame }
        case .source(let domain):
            let lhs = AuthorIdentityMatcher.normalizedDomain(from: sourceDomain)
            let rhs = AuthorIdentityMatcher.normalizedDomain(from: domain)
            if !lhs.isEmpty && !rhs.isEmpty {
                return lhs == rhs
            }
            return sourceDomain.caseInsensitiveCompare(domain) == .orderedSame
        case .topic(let topic):
            return topics.contains { $0.caseInsensitiveCompare(topic) == .orderedSame }
        }
    }

    internal func ensureItemsIndexUpToDate() {
        let currentRevision = itemsRevision
        guard indexedItemsRevision != currentRevision else { return }

        var newSavedCanonicalURLKeys = Set<String>()
        var newSavedItemIDs = Set<String>()
        var newSavedArticleIDs = Set<String>()
        var newIndexByID: [String: Int] = [:]
        var newIndexByCanonicalURLKey: [String: Int] = [:]
        var newIndexByArticleID: [String: Int] = [:]
        var newItemIDsByArticleID: [String: [String]] = [:]

        newSavedCanonicalURLKeys.reserveCapacity(items.count)
        newSavedItemIDs.reserveCapacity(items.count)
        newSavedArticleIDs.reserveCapacity(items.count)
        newIndexByID.reserveCapacity(items.count)
        newIndexByCanonicalURLKey.reserveCapacity(items.count)
        newIndexByArticleID.reserveCapacity(items.count)
        newItemIDsByArticleID.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            if newIndexByID[item.id] == nil {
                newIndexByID[item.id] = idx
                newItemIDsByArticleID[item.articleID, default: []].append(item.id)
            }
            if !item.articleID.isEmpty, newIndexByArticleID[item.articleID] == nil {
                newIndexByArticleID[item.articleID] = idx
            }
            let urlKey = Self.normalizedCanonicalURLKey(item.canonicalURL)
            if !urlKey.isEmpty, newIndexByCanonicalURLKey[urlKey] == nil {
                newIndexByCanonicalURLKey[urlKey] = idx
            }
            if item.state == .queue {
                newSavedItemIDs.insert(item.id)
                if !item.articleID.isEmpty {
                    newSavedArticleIDs.insert(item.articleID)
                }
                if !urlKey.isEmpty {
                    newSavedCanonicalURLKeys.insert(urlKey)
                }
            }
        }

        savedCanonicalURLKeys = newSavedCanonicalURLKeys
        savedItemIDs = newSavedItemIDs
        savedArticleIDs = newSavedArticleIDs
        itemIndexByID = newIndexByID
        itemIndexByCanonicalURLKey = newIndexByCanonicalURLKey
        itemIndexByArticleID = newIndexByArticleID
        itemIDsByArticleID = newItemIDsByArticleID
        indexedItemsRevision = currentRevision
    }

    private func matchingLibraryItemIndex(
        forCanonicalURL canonicalURL: String,
        articleID: String,
        id: String? = nil
    ) -> Int? {
        ensureItemsIndexUpToDate()
        if let id, let idx = itemIndexByID[id], items.indices.contains(idx) {
            return idx
        }
        let targetKey = Self.normalizedCanonicalURLKey(canonicalURL)
        let urlIdx = targetKey.isEmpty ? nil : itemIndexByCanonicalURLKey[targetKey]
        let articleIdx = articleID.isEmpty ? nil : itemIndexByArticleID[articleID]
        let resolvedIdx: Int?
        switch (urlIdx, articleIdx) {
        case let (u?, a?): resolvedIdx = min(u, a)
        case let (u?, nil): resolvedIdx = u
        case let (nil, a?): resolvedIdx = a
        case (nil, nil): resolvedIdx = nil
        }
        if let resolvedIdx, items.indices.contains(resolvedIdx) {
            return resolvedIdx
        }
        return nil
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
        ensureItemsIndexUpToDate()
        let key = Self.normalizedCanonicalURLKey(urlString)
        return !key.isEmpty && savedCanonicalURLKeys.contains(key)
    }

    internal func isArticleIDSaved(_ articleID: String) -> Bool {
        guard !articleID.isEmpty else { return false }
        ensureItemsIndexUpToDate()
        return savedArticleIDs.contains(articleID)
    }

    func isDiscoverCardSaved(_ card: DiscoverCardItem) -> Bool {
        ensureItemsIndexUpToDate()
        if savedItemIDs.contains(card.id) {
            return true
        }
        if !card.articleID.isEmpty, savedArticleIDs.contains(card.articleID) {
            return true
        }
        let targetKey = Self.normalizedCanonicalURLKey(card.canonicalURL)
        return !targetKey.isEmpty && savedCanonicalURLKeys.contains(targetKey)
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

    func resolvedLibraryItem(for item: LibraryItemViewModel) -> LibraryItemViewModel {
        guard var resolved = matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) else { return item }
        resolved.discoveryCoverURL = item.discoveryCoverURL ?? resolved.discoveryCoverURL
        return resolved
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
        let coverURL = card.coverImageURL.flatMap(AuthorDirectory.validHTTPURL)
        if var existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID) {
            if existing.authorID == nil { existing.authorID = card.primaryAuthorID }
            if existing.authorAvatarURL == nil { existing.authorAvatarURL = card.authorAvatarURL }
            existing.discoveryCoverURL = coverURL
            return existing
        }
        let isVerifiedFullCard = card.bodyCompleteness == .full && !card.blocks.isEmpty
        return LibraryItemViewModel(
            id: "preview-\(card.id)",
            articleID: card.articleID,
            sourceType: .web,
            canonicalURL: card.canonicalURL,
            sourceDomain: card.sourceDomain,
            title: card.title,
            authors: card.authors,
            summary: card.summary,
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: card.topics,
            note: "",
            accessState: isVerifiedFullCard ? .publicFull : .partialExtraction,
            fallbackReason: nil,
            importStatus: isVerifiedFullCard ? "ready" : "queued",
            estimatedMinutes: max(0, card.readingTimeMinutes),
            publishedAt: card.publishedAt == .distantPast ? nil : card.publishedAt,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: isVerifiedFullCard ? card.blocks : [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorID: card.primaryAuthorID,
            authorAvatarURL: card.authorAvatarURL,
            savedVia: card.id.hasPrefix("feed-") ? .rss : .manual,
            bodyCompleteness: card.bodyCompleteness,
            contentVersion: card.contentVersion,
            discoveryCoverURL: coverURL
        )
    }

    /// Single canonical Discover open handler across Discover Home, Similar Articles sheets,
    /// and Reader Next-Similar flows. Always fires `.open` and marks the local Discover cache stale.
    @discardableResult
    func openDiscoverCardPreview(
        _ card: DiscoverCardItem,
        section: String? = nil
    ) -> LibraryItemViewModel {
        let urlKey = Self.normalizedCanonicalURLKey(card.canonicalURL)
        if !urlKey.isEmpty {
            openedDiscoverCardMetadataByURLKey[urlKey] = (
                section: section,
                topics: card.topics,
                sourceDomain: card.sourceDomain
            )
        }
        recordDiscoverSignal(.open, card: card, section: section)
        return makePreviewItem(from: card)
    }

    private func discoverSignalContext(
        for item: LibraryItemViewModel
    ) -> (section: String?, topics: [String], sourceDomain: String)? {
        let urlKey = Self.normalizedCanonicalURLKey(item.canonicalURL)
        if !urlKey.isEmpty, let tracked = openedDiscoverCardMetadataByURLKey[urlKey] {
            return tracked
        }
        for section in liveDiscoverSections {
            if let match = section.items.first(where: { card in
                (!urlKey.isEmpty && Self.normalizedCanonicalURLKey(card.canonicalURL) == urlKey)
                    || (!item.articleID.isEmpty && card.articleID == item.articleID)
            }) {
                return (section: section.slug, topics: match.topics, sourceDomain: match.sourceDomain)
            }
        }
        for section in discoverCatalog {
            if let match = section.items.first(where: { card in
                (!urlKey.isEmpty && Self.normalizedCanonicalURLKey(card.canonicalURL) == urlKey)
                    || (!item.articleID.isEmpty && card.articleID == item.articleID)
            }) {
                return (section: section.key.rawValue, topics: match.topics, sourceDomain: match.sourceDomain)
            }
        }
        return nil
    }

    @discardableResult
    func toggleDiscoverCardInQueue(
        _ card: DiscoverCardItem,
        section: String? = nil,
        suppressBanner: Bool = false
    ) -> Bool {
        if let existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID),
           existing.state == .queue {
            deleteItem(existing.id)
            return false
        }
        _ = saveDiscoverCard(card, section: section, suppressBanner: suppressBanner)
        return true
    }

    @discardableResult
    func savePreviewItemToQueue(
        _ item: LibraryItemViewModel,
        suppressBanner: Bool = false
    ) -> LibraryItemViewModel {
        if let discoverContext = discoverSignalContext(for: item) {
            recordDiscoverSignal(
                .save,
                itemURL: item.canonicalURL,
                section: discoverContext.section,
                topics: discoverContext.topics,
                sourceDomain: discoverContext.sourceDomain
            )
        }
        if let existing = matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) {
            if existing.state != .queue {
                moveItem(existing.id, to: .queue)
            }
            if let existingIdx = items.firstIndex(where: { $0.id == existing.id }) {
                var mergedExisting = items[existingIdx]
                syncReadingStateAndProgress(from: item, into: &mergedExisting)
                items[existingIdx] = mergedExisting
                rekeyAnnotations(
                    fromItemID: item.id,
                    oldArticleID: item.articleID,
                    toItemID: mergedExisting.id,
                    newArticleID: mergedExisting.articleID,
                    title: mergedExisting.title,
                    sourceDomain: mergedExisting.sourceDomain
                )
                persist(mergedExisting, includeContent: false)
                return mergedExisting
            }
            return self.item(for: existing.id) ?? existing
        }

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        var newItem = LibraryItemViewModel(
            id: UUID().uuidString,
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
            estimatedMinutes: max(0, item.estimatedMinutes),
            publishedAt: item.publishedAt,
            savedAt: Date(),
            progressLocatorID: item.progressLocatorID,
            progressRatio: item.progressRatio,
            blocks: item.blocks,
            transcriptMetadata: item.transcriptMetadata,
            transcriptSegments: item.transcriptSegments,
            authorID: item.authorID,
            authorAvatarURL: item.authorAvatarURL,
            savedVia: item.savedVia,
            bodyCompleteness: item.bodyCompleteness,
            contentVersion: item.contentVersion
        )
        syncReadingStateAndProgress(from: item, into: &newItem)
        items.insert(newItem, at: 0)
        rekeyAnnotations(
            fromItemID: item.id,
            oldArticleID: item.articleID,
            toItemID: newItem.id,
            newArticleID: newItem.articleID,
            title: newItem.title,
            sourceDomain: newItem.sourceDomain
        )
        persist(newItem, includeContent: !newItem.blocks.isEmpty)
        if !suppressBanner {
            bannerMessage = String(localized: "Saved \"\(newItem.title)\" to Queue.")
        }
        return newItem
    }

    func extractPreviewItem(_ item: LibraryItemViewModel, forceRetry: Bool = false) async -> LibraryItemViewModel {
        if Self.isEmailNewsletterItem(item) {
            return item
        }
        if let existing = matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) {
            await ensureExtractedIfPlaceholder(for: existing.id, forceRetry: forceRetry)
            return resolvedLibraryItem(for: item)
        }

        let proseCount = item.blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.hasPrefix("Queued for extraction")
                && !$0.plainText.hasPrefix("Extraction failed")
        }.count
        let effectiveBodyCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: item.blocks,
            savedVia: item.savedVia.rawValue
        )
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: item.accessState,
            bodyCompleteness: effectiveBodyCompleteness,
            importStatus: item.importStatus,
            proseBlockCount: proseCount,
            isTranscriptOrMedia: item.isTranscriptItem,
            transcriptSegmentCount: item.transcriptSegments.count
        )
        if item.isTranscriptItem
            && TranscriptReusePolicy.hasCompletedTranscript(segmentCount: item.transcriptSegments.count) {
            return item
        }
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
        let shouldAttemptRetry = forceRetry && (
            (item.accessState != .publicFull && item.accessState != .authorizedFull)
                || effectiveBodyCompleteness != .full
                || !Self.hasReadableArticleBody(item)
        )
        guard openAction == .showSkeletonAndFetchFull || isLegacyPaywallNeedingHeal || shouldAttemptRetry,
              let url = targetURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return item
        }

        var updated = item
        switch await LiveWebArticleExtractor.fetchAndExtractResult(url: url) {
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
                currentCompleteness: effectiveBodyCompleteness,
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
            persistExtractedMarkdownDocument(articleID: updated.articleID, extracted: extracted)
            updated.accessState = isPaywall ? .paywallPreview : extracted.accessState
            updated.fallbackReason = extracted.fallbackReason ?? extracted.paywallPolicy
            updated.bodyCompleteness = decision.nextCompleteness
            updated.contentVersion = decision.nextContentVersion
            updated.importStatus = updated.accessState == .fetchFailed
                ? "failed"
                : (isPaywall || updated.accessState == .partialExtraction ? "fallback" : "ready")
            updated.estimatedMinutes = max(0, extracted.estimatedReadingMinutes)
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
            guard !Self.hasReadableArticleBody(updated) else {
                return updated
            }
            let hasReadableExcerpt = !Self.readableProseBlocks(in: updated.blocks).isEmpty
            updated.fallbackReason = "unreadable_content"
            updated.importStatus = "failed"
            if hasReadableExcerpt {
                updated.accessState = .partialExtraction
                updated.bodyCompleteness = (updated.bodyCompleteness == .partial) ? .partial : .summaryOnly
            } else {
                updated.accessState = .fetchFailed
                updated.bodyCompleteness = .empty
                updated.blocks = []
            }
        case .failure(let error):
            guard !Self.hasReadableArticleBody(updated) else {
                return updated
            }
            let hasReadableExcerpt = !Self.readableProseBlocks(in: updated.blocks).isEmpty
            updated.fallbackReason = error.localizedDescription
            updated.importStatus = "failed"
            if hasReadableExcerpt {
                updated.accessState = .partialExtraction
                updated.bodyCompleteness = (updated.bodyCompleteness == .partial) ? .partial : .summaryOnly
            } else {
                updated.accessState = .fetchFailed
                updated.bodyCompleteness = .empty
                updated.blocks = []
            }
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
        if recordSaveSignal {
            recordDiscoverSignal(.save, card: card, section: section)
        }
        if let existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID) {
            if existing.state != .queue {
                moveItem(existing.id, to: .queue)
            }
            if !suppressBanner {
                bannerMessage = String(localized: "Already in your Queue.")
            }
            return existing
        }

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let newItem = LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: card.articleID,
            sourceType: .web,
            canonicalURL: card.canonicalURL,
            sourceDomain: card.sourceDomain,
            title: card.title,
            authors: card.authors,
            summary: card.summary,
            state: .queue,
            queueOrder: topOrder,
            isPinned: false,
            isFavorite: false,
            tags: card.topics,
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: card.blocks.isEmpty ? "queued" : "ready",
            estimatedMinutes: card.readingTimeMinutes,
            publishedAt: card.publishedAt == .distantPast ? nil : card.publishedAt,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: card.blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorID: card.primaryAuthorID,
            authorAvatarURL: card.authorAvatarURL
        )
        items.insert(newItem, at: 0)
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
            oldArticleID: card.articleID,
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
        persist(newItem, includeContent: !newItem.blocks.isEmpty)
        if newItem.blocks.isEmpty {
            let savedID = newItem.id
            Task { [weak self] in
                await self?.ensureExtractedIfPlaceholder(for: savedID)
            }
        }
        if !suppressBanner {
            bannerMessage = String(localized: "Saved \"\(card.title)\" to Queue.")
        }
        return newItem
    }

    func markNotInterested(
        _ target: NotInterestedTarget,
        card: DiscoverCardItem? = nil,
        itemURL: String? = nil,
        section: String? = nil
    ) {
        let resolvedURL = card?.canonicalURL ?? itemURL
        let normalizedTargetURL = resolvedURL.map(Self.normalizedCanonicalURLKey) ?? ""

        let previousCachedResponse = discoverService.pruneCachedFeedImmediately { liveCard in
            Self.matchesNotInterestedTarget(
                target,
                normalizedTargetURL: normalizedTargetURL,
                catalogItemID: liveCard.catalogItemID,
                articleID: liveCard.articleID,
                canonicalURL: liveCard.canonicalURL,
                authors: liveCard.authors,
                sourceDomain: liveCard.sourceDomain,
                topics: liveCard.topics
            )
        }
        lastDismissedFeedBackup = (
            liveSections: liveDiscoverSections,
            catalog: discoverCatalog,
            cachedResponse: previousCachedResponse
        )

        if !dismissedDiscoverTargets.contains(target) {
            dismissedDiscoverTargets.append(target)
        }
        lastDismissedTarget = target
        lastDismissedItemURL = resolvedURL?.isEmpty == false ? resolvedURL : nil
        if let cardDomain = card?.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines), !cardDomain.isEmpty {
            lastDismissedSourceDomain = cardDomain
        } else if case .source(let domain) = target {
            lastDismissedSourceDomain = domain
        } else {
            lastDismissedSourceDomain = nil
        }

        let postPruneGeneration = discoverService.currentCacheGeneration()

        liveDiscoverSections = liveDiscoverSections.compactMap { liveSection in
            let remaining = liveSection.items.filter { item in
                !Self.matchesNotInterestedTarget(
                    target,
                    normalizedTargetURL: normalizedTargetURL,
                    catalogItemID: item.id,
                    articleID: item.articleID,
                    canonicalURL: item.canonicalURL,
                    authors: item.authors,
                    sourceDomain: item.sourceDomain,
                    topics: item.topics
                )
            }
            guard !remaining.isEmpty else { return nil }
            return LiveDiscoverSectionModel(
                slug: liveSection.slug,
                title: liveSection.title,
                subtitle: liveSection.subtitle,
                isPersonalized: liveSection.isPersonalized,
                hasMore: liveSection.hasMore,
                items: remaining
            )
        }
        discoverCatalog = discoverCatalog.compactMap { sectionModel in
            let remaining = sectionModel.items.filter { item in
                !Self.matchesNotInterestedTarget(
                    target,
                    normalizedTargetURL: normalizedTargetURL,
                    catalogItemID: item.id,
                    articleID: item.articleID,
                    canonicalURL: item.canonicalURL,
                    authors: item.authors,
                    sourceDomain: item.sourceDomain,
                    topics: item.topics
                )
            }
            guard !remaining.isEmpty else { return nil }
            return DiscoverSectionModel(key: sectionModel.key, items: remaining)
        }
        if visibleLiveDiscoverSections.isEmpty {
            discoverErrorMessage = nil
            discoverErrorCategory = nil
        }

        if let resolvedURL, !resolvedURL.isEmpty {
            let signal: DiscoverSignalKind = if case .article = target { .thumbsDown } else { .dismiss }
            recordDiscoverSignal(
                signal,
                itemURL: resolvedURL,
                section: section,
                topics: card?.topics ?? [],
                sourceDomain: card?.sourceDomain ?? lastDismissedSourceDomain,
                skipImmediateCacheMutation: true,
                expectedCacheGeneration: postPruneGeneration
            )
        } else {
            let service = discoverService
            trackPendingDiscoverSignal {
                await service.persistCurrentCacheEnvelope(expectedGeneration: postPruneGeneration)
            }
        }
    }

    func undoLastNotInterested() {
        guard let last = lastDismissedTarget else { return }
        let savedItemURL = lastDismissedItemURL
        let savedDomain = lastDismissedSourceDomain
        dismissedDiscoverTargets.removeAll { $0 == last }
        if let backup = lastDismissedFeedBackup {
            liveDiscoverSections = backup.liveSections
            discoverCatalog = backup.catalog
            if let restoredCache = backup.cachedResponse {
                discoverService.restoreCachedFeedImmediately(restoredCache)
                let restoredGeneration = discoverService.currentCacheGeneration()
                let service = discoverService
                trackPendingDiscoverSignal {
                    await service.persistCurrentCacheEnvelope(expectedGeneration: restoredGeneration)
                }
            }
        }

        let undoURL: String? = {
            if let savedItemURL, !savedItemURL.isEmpty { return savedItemURL }
            if case .source(let domain) = last {
                let normalized = AuthorIdentityMatcher.normalizedDomain(from: domain)
                return normalized.isEmpty ? nil : "https://\(normalized)"
            }
            return nil
        }()
        let undoTopics: [String] = if case .topic(let topic) = last { [topic] } else { [] }
        let undoDomain: String? = {
            if case .source(let domain) = last { return domain }
            return savedDomain
        }()
        if let undoURL, !undoURL.isEmpty {
            let restoredGeneration = discoverService.currentCacheGeneration()
            recordDiscoverSignal(
                .undoNotInterested,
                itemURL: undoURL,
                topics: undoTopics,
                sourceDomain: undoDomain,
                skipImmediateCacheMutation: true,
                expectedCacheGeneration: restoredGeneration
            )
        }
        lastDismissedTarget = nil
        lastDismissedItemURL = nil
        lastDismissedSourceDomain = nil
        lastDismissedFeedBackup = nil
    }

    func dismissNotInterestedToast() {
        lastDismissedTarget = nil
        lastDismissedItemURL = nil
        lastDismissedSourceDomain = nil
        lastDismissedFeedBackup = nil
    }

    func removeDismissedTarget(_ target: NotInterestedTarget) {
        dismissedDiscoverTargets.removeAll { $0 == target }
        if lastDismissedTarget == target {
            dismissNotInterestedToast()
        }
        discoverService.markFeedCacheStaleImmediately()
        if !isOfflineMode {
            Task { [weak self] in
                await self?.fetchDiscoverFromCloud(forceRefresh: true)
            }
        }
    }

    func resetPersonalization() {
        personalizationEnabled = true
        dismissedDiscoverTargets.removeAll()
        lastDismissedTarget = nil
        lastDismissedItemURL = nil
        lastDismissedSourceDomain = nil
        lastDismissedFeedBackup = nil
        discoverErrorMessage = nil
        discoverErrorCategory = nil
        discoverService.markFeedCacheStaleImmediately()
        bannerMessage = String(localized: "Personalization history and dismissals reset.")
    }

    // MARK: - 004 Highlights, Notes & Notebook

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
            var keys: [String] = [ann.itemID]
            if ann.articleID != ann.itemID {
                keys.append(ann.articleID)
            }
            if let linkedItemIDs = itemIDsByArticleID[ann.articleID] {
                for linkedID in linkedItemIDs where !keys.contains(linkedID) {
                    keys.append(linkedID)
                }
            }

            for key in keys {
                byItemID[key, default: []].append(ann)
                byItemAndLocator[key, default: [:]][ann.locatorID, default: []].append(ann)
            }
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
            guard ann.itemID == fromItemID || (!oldArticleID.isEmpty && ann.articleID == oldArticleID) else {
                return ann
            }
            didChange = true
            return ReaderAnnotation(
                id: ann.id,
                itemID: toItemID,
                articleID: newArticleID,
                articleTitle: title ?? ann.articleTitle,
                sourceDomain: sourceDomain ?? ann.sourceDomain,
                locatorID: ann.locatorID,
                utf16Start: ann.utf16Start,
                utf16Length: ann.utf16Length,
                quotedText: ann.quotedText,
                prefixContext: ann.prefixContext,
                suffixContext: ann.suffixContext,
                track: ann.track,
                isLegacyTrackInferred: ann.isLegacyTrackInferred,
                contentVersion: ann.contentVersion,
                presentationStyle: ann.presentationStyle,
                noteBody: ann.noteBody,
                color: ann.color,
                viewLanguage: ann.viewLanguage,
                createdAt: ann.createdAt,
                updatedAt: ann.updatedAt
            )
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
                let sameItem = existing.itemID == item.id || (!item.articleID.isEmpty && existing.articleID == item.articleID)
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
                let sameItem = existing.itemID == item.id || (!item.articleID.isEmpty && existing.articleID == item.articleID)
                return sameItem
                    && existing.locatorID == locatorID
                    && existing.track == track
                    && existing.utf16Start == nil
                    && Self.normalizedAnnotationQuote(existing.quotedText) == normalizedQuote
            }
        } else {
            matchIndex = annotations.firstIndex { existing in
                let sameItem = existing.itemID == item.id || (!item.articleID.isEmpty && existing.articleID == item.articleID)
                return sameItem
                    && existing.locatorID == locatorID
                    && existing.track == track
                    && Self.normalizedAnnotationQuote(existing.quotedText).isEmpty
            }
        }
        if let idx = matchIndex {
            if allowEmptyNoteClear || !noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                annotations[idx].noteBody = noteBody
            }
            annotations[idx].color = color
            annotations[idx].presentationStyle = presentationStyle
            annotations[idx].updatedAt = Date()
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
        annotations.insert(created, at: 0)
        growthCoordinator.recordHighlightCreated()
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
        annotations[idx].noteBody = noteBody
        annotations[idx].updatedAt = Date()
    }

    func updateAnnotationColor(id: String, color: HighlightColor) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[idx].color = color
        annotations[idx].updatedAt = Date()
    }

    func updateAnnotationStyle(id: String, style: HighlightPresentationStyle) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[idx].presentationStyle = style
        annotations[idx].updatedAt = Date()
    }

    func deleteAnnotation(id: String) {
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
        growthCoordinator.recordFolioAnswered()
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
        LiveTranslationCache.shared.clearAll()
        ArticleDocumentProjectionCache.shared.clearAll()
        ArticleAISummaryCache.shared.clearAll()
        AuthorDirectory.clearCache()
        AuthorAvatarCache.clearMemoryCache()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()

        // Clear local disk & memory caches (Discover feed, LiveTranslationCache disk store,
        // folio summaries, author directory, remote image cache, and URLCache).
        let fileManager = FileManager.default
        invalidateInFlightDiscoverFetches()
        discoverService.clearCachedFeed()
        if discoverService === LiveDiscoverService.shared,
           let discoverCacheURL = LiveDiscoverService.cacheFileURL {
            try? fileManager.removeItem(at: discoverCacheURL)
        }
        if let cachesBase = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let readerPodCacheDir = cachesBase.appendingPathComponent("ReaderPod", isDirectory: true)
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

    func deleteAccountAndWipeLocalData() {
        let previousAccountID = lastReconciledSpotlightAccountID ?? activeSpotlightAccountID
        audioPlayer.stop()
        dismissUndo()
        wipeAllPersistedLocalDataForAccountDeletion()
        scheduleSpotlightAccountDeletion(previousAccountID: previousAccountID)

        // Wipe all integration credentials stored in Keychain.
        let credentialKeys: [IntegrationCredentialKey] = [
            .gmailAccessToken,
            .gmailRefreshToken,
            .gmailAccountEmail,
            .gmailTokenExpiresAt,
            .notionAPIKey,
            .notionDatabaseID,
            .readwiseToken
        ]
        for key in credentialKeys {
            IntegrationCredentialStore.delete(key)
        }

        // Wipe all readerpod.* keys from standard and App Group UserDefaults
        // (includes AuthorAvatarCache, PodcastArtworkCache, and legacy translation cache keys)
        // while preserving the install sentinel so account deletion isn't misclassified as reinstall.
        let standardDefaults = UserDefaults.standard
        for key in standardDefaults.dictionaryRepresentation().keys
            where key.hasPrefix("readerpod.") && key != InstallSessionResetPolicy.installSentinelKey {
            standardDefaults.removeObject(forKey: key)
        }
        if let sharedDefaults = UserDefaults(suiteName: Self.appGroupIdentifier) {
            for key in sharedDefaults.dictionaryRepresentation().keys where key.hasPrefix("readerpod.") {
                sharedDefaults.removeObject(forKey: key)
            }
        }

        IntegrationsService.setGmailSessionExpired(false)
        IntegrationsService.setNotionAuthInvalid(false)
        IntegrationsService.setReadwiseAuthInvalid(false)
        IntegrationsService.setKindleVerified(false)
        LanguagePreferences.shared.followsSystemLanguage = true
        clearLocalCachesAndNotifications()

        // Never fabricate a local `reader-*` address after account erasure; wait for server provisioning.
        newsletterForwardingAddress = ""

        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.gmailAuthDidChange"),
            object: nil
        )
        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.authDidChange"),
            object: nil
        )

        bannerMessage = String(localized: "Account deletion scheduled and local data cleared.")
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

            if let existingIdx = items.firstIndex(where: {
                $0.articleID == articleID
                    || $0.canonicalURL == canonicalURL
                    || $0.canonicalURL == legacyGmailURL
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
            let resolvedTitle = cleanTitle.isEmpty ? String(localized: "Untitled Newsletter") : cleanTitle
            let resolvedAuthor = cleanSender.isEmpty ? sourceDomain : cleanSender

            // Zone B/C private dedup: authorized email newsletter takes precedence over an unread public RSS duplicate in Inbox,
            // while never overwriting user-curated Queue/Archive items.
            let existingDedupPool: [InboxDedupCandidate] = items.map { existing in
                InboxDedupCandidate(
                    id: existing.id,
                    title: existing.title,
                    sourceDomain: existing.sourceDomain,
                    authors: existing.authors,
                    publishedAt: existing.publishedAt ?? existing.savedAt,
                    isAuthorizedNewsletter: Self.isEmailNewsletterItem(existing),
                    isUnreadInboxOnly: existing.state == .inbox && existing.progressRatio == 0 && existing.note.isEmpty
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
            var inheritedTags: [String] = ["Newsletter"]
            var inheritedFavorite = false
            switch InboxNewsletterDeduplicator.resolveIncomingNewsletter(incomingCandidate, existingItems: existingDedupPool) {
            case .skipAlreadyPresent:
                continue
            case .supersedePublicInboxItem(let existingID):
                if let dupIdx = items.firstIndex(where: { $0.id == existingID }) {
                    let dupItem = items.remove(at: dupIdx)
                    inheritedFavorite = dupItem.isFavorite
                    for tag in dupItem.tags where !inheritedTags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                        inheritedTags.append(tag)
                    }
                    deletePersistedItem(id: dupItem.id)
                }
            case .insertFresh:
                break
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
                isFavorite: inheritedFavorite,
                tags: inheritedTags,
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "ready",
                estimatedMinutes: max(0, dto.estimatedReadMinutes),
                publishedAt: receivedDate,
                savedAt: receivedDate,
                progressLocatorID: nil,
                progressRatio: 0,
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
        bannerMessage = String(localized: "Synced \(added) new newsletters to Feeds")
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

    @discardableResult
    func importP1Document(title: String, kind: P1DocumentKind, fileURL: URL? = nil) -> LibraryItemViewModel {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(localized: "Untitled \(kind.rawValue) Document")
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let articleID = "p1-\(kind.rawValue.lowercased())-\(UUID().uuidString.prefix(8))"
        let introText = kind == .epub
            ? String(localized: "Imported EPUB into your private library.")
            : String(localized: "Imported PDF into your private library.")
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
            authors: [String(localized: "Personal Import")],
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
            estimatedMinutes: 0,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        items.insert(newItem, at: 0)
        bannerMessage = String(localized: "Imported \(kind.rawValue) \"\(cleanTitle)\" to Queue.")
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
                    title: String(localized: "You're Offline"),
                    message: String(localized: "Connect to the internet and try again."),
                    recovery: .retry
                )
            case .timedOut:
                return AccountErrorPresentation(
                    title: defaultTitle,
                    message: String(localized: "The request timed out. Check your connection and try again."),
                    recovery: .retry
                )
            default:
                return AccountErrorPresentation(
                    title: defaultTitle,
                    message: String(localized: "Couldn't reach ReaderPod right now. Check your connection and try again."),
                    recovery: .retry
                )
            }
        }
        if let accountError = error as? AccountActionError {
            switch accountError {
            case .notConfigured:
                return AccountErrorPresentation(
                    title: String(localized: "Sign-In Unavailable"),
                    message: accountError.localizedDescription,
                    recovery: .retry
                )
            case .notSignedIn:
                return AccountErrorPresentation(
                    title: String(localized: "Sign In Required"),
                    message: String(localized: "Your session has expired. Sign in again to continue."),
                    recovery: .signInAgain
                )
            }
        }
        if let authError = error as? AccountAuthError {
            switch authError {
            case .incompleteSignUp(let status, _, _, let provider):
                if status == "abandoned" {
                    return AccountErrorPresentation(
                        title: String(localized: "Sign-Up Expired"),
                        message: authError.localizedDescription,
                        recovery: provider == "Email" ? .resendCode : .retry
                    )
                }
                return AccountErrorPresentation(
                    title: String(localized: "Sign-Up Incomplete"),
                    message: authError.localizedDescription,
                    recovery: .retry
                )
            case .incompleteSignIn(let status, _):
                let title: String
                let recovery: AccountErrorRecovery
                switch status {
                case "needs_identifier":
                    title = String(localized: "Email Required")
                    recovery = .editEmail
                case "needs_second_factor":
                    title = String(localized: "Two-Factor Verification Required")
                    recovery = .retry
                case "needs_new_password":
                    title = String(localized: "Password Reset Required")
                    recovery = .retry
                default:
                    title = String(localized: "Additional Verification Required")
                    recovery = .retry
                }
                return AccountErrorPresentation(
                    title: title,
                    message: authError.localizedDescription,
                    recovery: recovery
                )
            case .sessionNotEstablished:
                return AccountErrorPresentation(
                    title: String(localized: "Session Not Activated"),
                    message: authError.localizedDescription,
                    recovery: .retry
                )
            case .sessionPendingTasks:
                return AccountErrorPresentation(
                    title: String(localized: "Additional Setup Required"),
                    message: authError.localizedDescription,
                    recovery: .retry
                )
            }
        }
        if let deletionError = error as? AccountDeletionError {
            switch deletionError {
            case .missingAuthToken:
                return AccountErrorPresentation(
                    title: String(localized: "Sign In Required"),
                    message: deletionError.localizedDescription,
                    recovery: .signInAgain
                )
            case .serverErasureFailed:
                return AccountErrorPresentation(
                    title: defaultTitle,
                    message: deletionError.localizedDescription,
                    recovery: .retry
                )
            }
        }
        if let appleAuthError = error as? ASAuthorizationError {
            switch appleAuthError.code {
            case .unknown:
                return AccountErrorPresentation(
                    title: String(localized: "Apple Sign-In Unavailable"),
                    message: String(localized: "Unable to sign in with Apple. Make sure you're signed in to your Apple Account in Settings, then try again."),
                    recovery: .retry
                )
            case .failed, .invalidResponse, .notHandled, .notInteractive:
                return AccountErrorPresentation(
                    title: String(localized: "Apple Sign-In Failed"),
                    message: String(localized: "Sign in with Apple couldn't be completed right now. Please try again or continue with Email."),
                    recovery: .retry
                )
            default:
                return AccountErrorPresentation(
                    title: String(localized: "Apple Sign-In Failed"),
                    message: String(localized: "Sign in with Apple couldn't be completed right now. Please try again."),
                    recovery: .retry
                )
            }
        }
        let raw = "\(String(describing: error)) \(error.localizedDescription)".lowercased()
        if raw.contains("missing_requirements") || raw.contains("form_param_nil") || raw.contains("form_param_missing") {
            return AccountErrorPresentation(
                title: String(localized: "Sign-Up Incomplete"),
                message: String(localized: "Account creation requires additional information that isn't available through this sign-in method. Please try signing in with Email."),
                recovery: .retry
            )
        }
        if raw.contains("sign_up_mode_restricted") || raw.contains("sign_up_restricted_waitlist") {
            return AccountErrorPresentation(
                title: String(localized: "Sign-Up Restricted"),
                message: String(localized: "New account sign-ups are currently restricted for this sign-in method. Please try again later."),
                recovery: .retry
            )
        }
        if raw.contains("external_account_exists") || raw.contains("oauth_account_already_connected") {
            return AccountErrorPresentation(
                title: String(localized: "Account Already Linked"),
                message: String(localized: "This account is already linked to another ReaderPod sign-in method. Try signing in with your original method."),
                recovery: .retry
            )
        }
        if raw.contains("too_many_requests") || raw.contains("rate_limit") || raw.contains("too many") {
            return AccountErrorPresentation(
                title: String(localized: "Too Many Attempts"),
                message: String(localized: "You've made too many attempts in a short time. Please wait a moment and try again."),
                recovery: .retry
            )
        }
        if raw.contains("reverification") || raw.contains("recent") || raw.contains("session_step_up")
            || raw.contains("unauthorized") || raw.contains("401") || raw.contains("signed out")
        {
            return AccountErrorPresentation(
                title: String(localized: "Recent Sign-In Required"),
                message: String(localized: "For your security, please sign in again before making this account change."),
                recovery: .signInAgain
            )
        }
        if raw.contains("already") && (raw.contains("taken") || raw.contains("exists") || raw.contains("in use")) {
            return AccountErrorPresentation(
                title: String(localized: "Email Already in Use"),
                message: String(localized: "That email address is already linked to another ReaderPod account. Try a different email."),
                recovery: .editEmail
            )
        }
        if raw.contains("invalid") && raw.contains("email") {
            return AccountErrorPresentation(
                title: String(localized: "Invalid Email Address"),
                message: String(localized: "Please check the email format and try again."),
                recovery: .editEmail
            )
        }
        if raw.contains("expired") || raw.contains("verification_expired") {
            return AccountErrorPresentation(
                title: String(localized: "Verification Code Expired"),
                message: String(localized: "That code has expired. Send a new verification code and try again."),
                recovery: .resendCode
            )
        }
        if raw.contains("incorrect") || raw.contains("invalid_code") || raw.contains("form_code_incorrect") {
            return AccountErrorPresentation(
                title: String(localized: "Incorrect Code"),
                message: String(localized: "That verification code didn't match. Please double-check it and try again."),
                recovery: .retry
            )
        }
        if raw.contains("apple") && (
            raw.contains("identity token") || raw.contains("apple id") || raw.contains("apple account")
                || raw.contains("id_token") || raw.contains("oauth_token_retrieval_error")
        ) {
            return AccountErrorPresentation(
                title: String(localized: "Apple Sign-In Failed"),
                message: String(localized: "Couldn't verify your Apple Account right now. Make sure you're signed in to your Apple Account in Settings, or continue with Email."),
                recovery: .retry
            )
        }
        return AccountErrorPresentation(
            title: defaultTitle,
            message: String(localized: "We couldn't complete that request right now. Check your connection and try again."),
            recovery: .retry
        )
    }
}
