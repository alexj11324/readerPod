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
        let remoteCards = await LiveDiscoverService.shared.fetchRelated(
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
                if card.sourceDomain.caseInsensitiveCompare(domain) == .orderedSame {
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

    private func matchingLibraryItem(
        forCanonicalURL canonicalURL: String,
        articleID: String,
        id: String? = nil
    ) -> LibraryItemViewModel? {
        if let id, let byID = items.first(where: { $0.id == id }) {
            return byID
        }
        let targetKey = Self.normalizedCanonicalURLKey(canonicalURL)
        return items.first { item in
            if !targetKey.isEmpty, Self.normalizedCanonicalURLKey(item.canonicalURL) == targetKey {
                return true
            }
            return !articleID.isEmpty && item.articleID == articleID
        }
    }

    func isDiscoverCardSaved(_ card: DiscoverCardItem) -> Bool {
        matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID)?.state == .queue
    }

    func isItemSavedInQueue(_ item: LibraryItemViewModel) -> Bool {
        matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        )?.state == .queue
    }

    func resolvedLibraryItem(for item: LibraryItemViewModel) -> LibraryItemViewModel {
        matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) ?? item
    }

    func makePreviewItem(from card: DiscoverCardItem) -> LibraryItemViewModel {
        if let existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID) {
            return existing
        }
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
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: card.blocks.isEmpty ? "queued" : "ready",
            estimatedMinutes: max(1, card.readingTimeMinutes),
            publishedAt: card.publishedAt == .distantPast ? nil : card.publishedAt,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: card.blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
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
        let newItem = LibraryItemViewModel(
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
            estimatedMinutes: max(1, item.estimatedMinutes),
            publishedAt: item.publishedAt,
            savedAt: Date(),
            progressLocatorID: item.progressLocatorID,
            progressRatio: item.progressRatio,
            blocks: item.blocks,
            transcriptMetadata: item.transcriptMetadata,
            transcriptSegments: item.transcriptSegments
        )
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
            bannerMessage = "Saved \"\(newItem.title)\" to Queue."
        }
        return newItem
    }

    func extractPreviewItem(_ item: LibraryItemViewModel) async -> LibraryItemViewModel {
        if Self.isEmailNewsletterItem(item) {
            return item
        }
        if let existing = matchingLibraryItem(
            forCanonicalURL: item.canonicalURL,
            articleID: item.articleID,
            id: item.id
        ) {
            await ensureExtractedIfPlaceholder(for: existing.id)
            return self.item(for: existing.id) ?? existing
        }

        let totalTextLength = item.blocks.reduce(0) { $0 + $1.plainText.count }
        let hasSubstantialContent = item.blocks.count > 3 && totalTextLength >= 600
        let isReadyPaywallHandoff = item.accessState == .paywallPreview && item.importStatus == "ready"
        let needsExtraction = !isReadyPaywallHandoff && !hasSubstantialContent && (
            item.importStatus == "queued"
                || item.blocks.isEmpty
                || item.blocks.count <= 1
                || totalTextLength < 180
        )
        guard needsExtraction,
              let url = URL(string: item.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return item
        }

        var updated = item
        switch await LiveWebArticleExtractor.fetchAndExtractResult(url: url) {
        case .success(let extracted) where !extracted.blocks.isEmpty || extracted.accessState == .paywallPreview:
            if !extracted.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.title = extracted.title
            }
            if !extracted.authors.isEmpty {
                updated.authors = extracted.authors
            }
            if !extracted.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated.summary = extracted.summary
            }
            updated.blocks = extracted.blocks
            updated.accessState = extracted.accessState
            updated.fallbackReason = extracted.paywallPolicy
            updated.importStatus = "ready"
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
            if let avatarURL = extracted.authorAvatarURL {
                AuthorAvatarCache.store(
                    url: avatarURL,
                    itemID: updated.id,
                    authorName: updated.authorsDisplay
                )
            }
        case .success, .failure:
            updated.importStatus = "ready"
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
            sendDiscoverSignal(itemURL: card.canonicalURL, signal: "save", section: section)
        }
        if let existing = matchingLibraryItem(forCanonicalURL: card.canonicalURL, articleID: card.articleID) {
            if existing.state != .queue {
                moveItem(existing.id, to: .queue)
            }
            if !suppressBanner {
                bannerMessage = "Already in your Queue."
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
            transcriptSegments: []
        )
        items.insert(newItem, at: 0)
        rekeyAnnotations(
            fromItemID: "preview-\(card.id)",
            oldArticleID: card.articleID,
            toItemID: newItem.id,
            newArticleID: newItem.articleID,
            title: newItem.title,
            sourceDomain: newItem.sourceDomain
        )
        persist(newItem, includeContent: !newItem.blocks.isEmpty)
        if !suppressBanner {
            bannerMessage = "Saved \"\(card.title)\" to Queue."
        }
        return newItem
    }

    func markNotInterested(_ target: NotInterestedTarget, itemURL: String? = nil, section: String? = nil) {
        if !dismissedDiscoverTargets.contains(target) {
            dismissedDiscoverTargets.append(target)
        }
        lastDismissedTarget = target
        if let itemURL, !itemURL.isEmpty {
            let signal = if case .article = target { "thumbs_down" } else { "dismiss" }
            sendDiscoverSignal(itemURL: itemURL, signal: signal, section: section)
        }
    }

    func undoLastNotInterested() {
        guard let last = lastDismissedTarget else { return }
        dismissedDiscoverTargets.removeAll { $0 == last }
        lastDismissedTarget = nil
    }

    func dismissNotInterestedToast() {
        lastDismissedTarget = nil
    }

    func resetPersonalization() {
        dismissedDiscoverTargets.removeAll()
        lastDismissedTarget = nil
        bannerMessage = "Personalization history and dismissals reset."
    }

    // MARK: - 004 Highlights, Notes & Notebook

    func annotations(for itemID: String) -> [ReaderAnnotation] {
        let matchingArticleID = items.first(where: { $0.id == itemID })?.articleID
        return annotations
            .filter { ann in
                ann.itemID == itemID
                    || ann.articleID == itemID
                    || (matchingArticleID != nil && ann.articleID == matchingArticleID)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func annotation(for itemID: String, locatorID: String) -> ReaderAnnotation? {
        let matchingArticleID = items.first(where: { $0.id == itemID })?.articleID
        return annotations.first { ann in
            ann.locatorID == locatorID && (
                ann.itemID == itemID
                    || ann.articleID == itemID
                    || (matchingArticleID != nil && ann.articleID == matchingArticleID)
            )
        }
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
                quotedText: ann.quotedText,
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
        allowEmptyNoteClear: Bool = false
    ) -> ReaderAnnotation {
        let normalizedQuote = Self.normalizedAnnotationQuote(quotedText)
        let matchIndex: Int?
        if !normalizedQuote.isEmpty {
            matchIndex = annotations.firstIndex {
                ($0.itemID == item.id || (!item.articleID.isEmpty && $0.articleID == item.articleID))
                    && $0.locatorID == locatorID
                    && Self.normalizedAnnotationQuote($0.quotedText) == normalizedQuote
            }
        } else {
            matchIndex = annotations.firstIndex {
                ($0.itemID == item.id || (!item.articleID.isEmpty && $0.articleID == item.articleID))
                    && $0.locatorID == locatorID
                    && Self.normalizedAnnotationQuote($0.quotedText).isEmpty
            }
        }
        if let idx = matchIndex {
            if allowEmptyNoteClear || !noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                annotations[idx].noteBody = noteBody
            }
            annotations[idx].color = color
            annotations[idx].updatedAt = Date()
            return annotations[idx]
        }
        let created = ReaderAnnotation(
            itemID: item.id,
            articleID: item.articleID,
            articleTitle: item.title,
            sourceDomain: item.sourceDomain,
            locatorID: locatorID,
            quotedText: quotedText,
            noteBody: noteBody,
            color: color,
            viewLanguage: viewLanguage
        )
        annotations.insert(created, at: 0)
        return created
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
        ArticleAISummaryCache.shared.clearAll()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()

        // Clear local disk & memory caches (Discover feed, LiveTranslationCache disk store,
        // folio summaries, author directory, remote image cache, and URLCache).
        let fileManager = FileManager.default
        if let discoverCacheURL = LiveDiscoverService.cacheFileURL {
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
    }

    func deleteAccountAndWipeLocalData() {
        audioPlayer.stop()
        dismissUndo()
        wipeAllPersistedLocalDataForAccountDeletion()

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
        // (includes AuthorAvatarCache, PodcastArtworkCache, and legacy translation cache keys).
        let standardDefaults = UserDefaults.standard
        for key in standardDefaults.dictionaryRepresentation().keys where key.hasPrefix("readerpod.") {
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

        // Re-mint AFTER sweeping readerpod.* defaults so memory and UserDefaults never desync.
        newsletterForwardingAddress = Self.loadOrCreateForwardingAddress()

        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.gmailAuthDidChange"),
            object: nil
        )
        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.authDidChange"),
            object: nil
        )

        bannerMessage = "Account deletion scheduled and local data cleared."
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
            let resolvedTitle = cleanTitle.isEmpty ? "Untitled Newsletter" : cleanTitle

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
                authors: [cleanSender.isEmpty ? sourceDomain : cleanSender],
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
        let alias = Self.generateForwardingAlias()
        UserDefaults.standard.set(alias, forKey: Self.forwardingAliasDefaultsKey)
        newsletterForwardingAddress = "reader-\(alias)@mail.getreaderpod.app"
        bannerMessage = "Newsletter forwarding address rotated."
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

    private static func makeBlocks(_ title: String, _ paragraphs: [String]) -> [ContentBlock] {
        var result: [ContentBlock] = [
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: title),
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: title
            )
        ]
        for (idx, text) in paragraphs.enumerated() {
            let pos = idx + 1
            result.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: text),
                    position: pos,
                    blockType: idx == 1 ? "blockquote" : "paragraph",
                    plainText: text
                )
            )
        }
        return result
    }

    static let sampleDiscoverSections: [DiscoverSectionModel] = [
        DiscoverSectionModel(
            key: .topPicks,
            items: [
                DiscoverCardItem(
                    id: "disc-top-1",
                    articleID: "art-local-first",
                    canonicalURL: "https://inkandswitch.com/local-first-calm-focus",
                    sourceName: "Ink & Switch",
                    sourceDomain: "inkandswitch.com",
                    authors: ["Martin Kleppmann", "Peter van Hardenberg"],
                    title: "Designing Local-First Software for Calm Focus",
                    summary: "How local SQLite databases and deterministic sync engines keep reading apps fast on flights and subways.",
                    detectedLanguage: "en",
                    translatedTitle: "为专注而设计的本地优先软件",
                    translatedSummary: "探索本地 SQLite 数据库与确定性同步引擎如何让阅读应用在航班与地铁中依然流畅可用。",
                    readingTimeMinutes: 14,
                    coverImageURL: nil,
                    editorialTone: .slate,
                    topics: ["local-first", "systems"],
                    reasonKind: .editorialPick,
                    reasonLabel: "Editorial Pick",
                    publishedAt: Date().addingTimeInterval(-86_400 * 3),
                    blocks: makeBlocks("Designing Local-First Software for Calm Focus", [
                        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync.",
                        "When every paragraph carries a deterministic locator ID, highlights, translations, and audio playback remain permanently aligned.",
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-top-2",
                    articleID: "art-typography-thinking",
                    canonicalURL: "https://practicaltypography.com/thinking-deeply",
                    sourceName: "Practical Typography",
                    sourceDomain: "practicaltypography.com",
                    authors: ["Matthew Butterick"],
                    title: "Why Typography Shapes How Deeply We Think",
                    summary: "Line length, leading, and serif rhythm quietly determine whether a long-form essay holds our attention.",
                    detectedLanguage: "en",
                    translatedTitle: "为什么排版会影响我们思考的深度",
                    translatedSummary: "行宽、行距与衬线节奏悄然决定了一篇长文能否真正留住读者的深度注意力。",
                    readingTimeMinutes: 10,
                    coverImageURL: nil,
                    editorialTone: .warmPaper,
                    topics: ["design", "typography"],
                    reasonKind: .editorialPick,
                    reasonLabel: "Editorial Pick",
                    publishedAt: Date().addingTimeInterval(-86_400 * 5),
                    blocks: makeBlocks("Why Typography Shapes How Deeply We Think", [
                        "Good typography disappears so the author's argument can take center stage without visual fatigue.",
                        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-top-3",
                    articleID: "art-durable-knowledge",
                    canonicalURL: "https://notes.andymatuschak.org/durable-knowledge",
                    sourceName: "Evergreen Notes",
                    sourceDomain: "notes.andymatuschak.org",
                    authors: ["Andy Matuschak"],
                    title: "The Architecture of Durable Personal Knowledge",
                    summary: "Why open export formats and verifiable passage citations outlast every proprietary note-taking trend.",
                    detectedLanguage: "en",
                    translatedTitle: "持久个人知识库的架构设计",
                    translatedSummary: "为何开放的导出格式与可验证的段落引用能够超越一切封闭笔记工具的周期。",
                    readingTimeMinutes: 12,
                    coverImageURL: nil,
                    editorialTone: .sage,
                    topics: ["knowledge", "craft"],
                    reasonKind: .editorialPick,
                    reasonLabel: "Editorial Pick",
                    publishedAt: Date().addingTimeInterval(-86_400 * 7),
                    blocks: makeBlocks("The Architecture of Durable Personal Knowledge", [
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.",
                        "When every paragraph carries a deterministic locator ID, highlights, translations, and audio playback remain permanently aligned."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .forYou,
            items: [
                DiscoverCardItem(
                    id: "disc-foryou-1",
                    articleID: "art-distributed-queues",
                    canonicalURL: "https://blog.cloudflare.com/reliable-distributed-queues",
                    sourceName: "Cloudflare Engineering",
                    sourceDomain: "blog.cloudflare.com",
                    authors: ["Systems Team"],
                    title: "Notes on Building Reliable Distributed Queues",
                    summary: "Practical lessons on idempotency keys, dead-letter queues, and edge workflows without always-on daemons.",
                    detectedLanguage: "en",
                    translatedTitle: "构建可靠分布式队列的工程笔记",
                    translatedSummary: "关于幂等键、死信队列与边缘工作流的实战经验，无需常驻轮询进程。",
                    readingTimeMinutes: 11,
                    coverImageURL: nil,
                    editorialTone: .navy,
                    topics: ["systems", "cloudflare"],
                    reasonKind: .topicMatch,
                    reasonLabel: "Topics: #systems, #craft",
                    publishedAt: Date().addingTimeInterval(-86_400 * 2),
                    blocks: makeBlocks("Notes on Building Reliable Distributed Queues", [
                        "Idempotency keys and monotonic cursors eliminate duplicate writes when mobile clients reconnect after hours offline.",
                        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-foryou-2",
                    articleID: "art-editorial-trust",
                    canonicalURL: "https://stratechery.com/independent-newsletters-trust",
                    sourceName: "Stratechery",
                    sourceDomain: "stratechery.com",
                    authors: ["Ben Thompson"],
                    title: "How Independent Newsletters Rebuilt Editorial Trust",
                    summary: "Direct reader relationships and transparent sourcing are replacing opaque social-feed engagement bait.",
                    detectedLanguage: "en",
                    translatedTitle: "独立通讯如何重建编辑信任",
                    translatedSummary: "直接的读者关系与透明的信息溯源，正在取代不透明的社交信息流流量诱饵。",
                    readingTimeMinutes: 9,
                    coverImageURL: nil,
                    editorialTone: .deepInk,
                    topics: ["strategy", "media"],
                    reasonKind: .topicMatch,
                    reasonLabel: "Topics: #strategy",
                    publishedAt: Date().addingTimeInterval(-86_400 * 4),
                    blocks: makeBlocks("How Independent Newsletters Rebuilt Editorial Trust", [
                        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity.",
                        "Readers increasingly prefer quiet vertical queues over algorithmic feeds."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .becauseYouRead,
            items: [
                DiscoverCardItem(
                    id: "disc-byr-1",
                    articleID: "art-technical-essays",
                    canonicalURL: "https://paulgraham.com/useful-essays.html",
                    sourceName: "Paul Graham Essays",
                    sourceDomain: "paulgraham.com",
                    authors: ["Paul Graham"],
                    title: "The Craft of Writing Technical Essays That Age Well",
                    summary: "Writing for clarity forces you to discover which ideas actually hold up ten years later.",
                    detectedLanguage: "en",
                    translatedTitle: "撰写经久不衰的技术长文之工艺",
                    translatedSummary: "为了清晰表达而写作，会迫使你发现哪些思想在十年后依然站得住脚。",
                    readingTimeMinutes: 13,
                    coverImageURL: nil,
                    editorialTone: .terracotta,
                    topics: ["essays", "craft"],
                    reasonKind: .becauseYouRead,
                    reasonLabel: "Because you read How to Do Great Work",
                    publishedAt: Date().addingTimeInterval(-86_400 * 10),
                    blocks: makeBlocks("The Craft of Writing Technical Essays That Age Well", [
                        "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.",
                        "Good typography disappears so the author's argument can take center stage without visual fatigue."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-byr-2",
                    articleID: "art-reading-twice",
                    canonicalURL: "https://fs.blog/reading-books-twice",
                    sourceName: "Farnam Street",
                    sourceDomain: "fs.blog",
                    authors: ["Shane Parrish"],
                    title: "On Reading Books Twice and Keeping Margin Notes",
                    summary: "Why returning to the same passage years later with your original margin notes compounds comprehension.",
                    detectedLanguage: "en",
                    translatedTitle: "关于重读经典与保留批注笔记",
                    translatedSummary: "为何多年后带着当年的批注笔记重读同一段落，能让理解力产生复利效应。",
                    readingTimeMinutes: 8,
                    coverImageURL: nil,
                    editorialTone: .warmPaper,
                    topics: ["essays", "reading"],
                    reasonKind: .becauseYouRead,
                    reasonLabel: "Because you read How to Do Great Work",
                    publishedAt: Date().addingTimeInterval(-86_400 * 12),
                    blocks: makeBlocks("On Reading Books Twice and Keeping Margin Notes", [
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.",
                        "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .trending,
            items: [
                DiscoverCardItem(
                    id: "disc-trend-1",
                    articleID: "art-hn-sqlite-wal",
                    canonicalURL: "https://sqlite.org/wal-notes-external",
                    sourceName: "Hacker News",
                    sourceDomain: "sqlite.org",
                    authors: ["D. Richard Hipp"],
                    title: "Write-Ahead Logging in SQLite",
                    summary: "External Hacker News discussion on SQLite WAL concurrency for mobile extensions and offline-first sync.",
                    detectedLanguage: "en",
                    translatedTitle: "SQLite 预写式日志（WAL）机制",
                    translatedSummary: "Hacker News 热门讨论：SQLite WAL 并发机制在移动端扩展与离线优先同步中的实践。",
                    readingTimeMinutes: 14,
                    coverImageURL: nil,
                    editorialTone: .deepInk,
                    topics: ["systems", "sqlite"],
                    reasonKind: .externalTrending,
                    reasonLabel: "External Trending · Hacker News",
                    publishedAt: Date().addingTimeInterval(-3_600 * 8),
                    blocks: makeBlocks("Write-Ahead Logging in SQLite", [
                        "Idempotency keys and monotonic cursors eliminate duplicate writes when mobile clients reconnect after hours offline.",
                        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-trend-2",
                    articleID: "art-hn-calm-reader",
                    canonicalURL: "https://news.ycombinator.com/calm-reading-software",
                    sourceName: "Hacker News",
                    sourceDomain: "stratechery.com",
                    authors: ["Ben Thompson"],
                    title: "Aggregation, Distribution, and Calm Reading Software",
                    summary: "Why vertical queues and transparent provenance are winning back serious readers from social feeds.",
                    detectedLanguage: "en",
                    translatedTitle: "聚合、分发与克制的阅读软件",
                    translatedSummary: "为何纵向阅读队列与透明的内容溯源正在将深度读者从社交信息流中重新赢回。",
                    readingTimeMinutes: 11,
                    coverImageURL: nil,
                    editorialTone: .slate,
                    topics: ["strategy", "media"],
                    reasonKind: .externalTrending,
                    reasonLabel: "External Trending · Hacker News",
                    publishedAt: Date().addingTimeInterval(-3_600 * 14),
                    blocks: makeBlocks("Aggregation, Distribution, and Calm Reading Software", [
                        "Readers increasingly prefer quiet vertical queues over algorithmic feeds.",
                        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .favoriteAuthors,
            items: [
                DiscoverCardItem(
                    id: "disc-author-1",
                    articleID: "art-pg-great-work-disc",
                    canonicalURL: "https://paulgraham.com/greatwork.html",
                    sourceName: "Paul Graham Essays",
                    sourceDomain: "paulgraham.com",
                    authors: ["Paul Graham"],
                    title: "How to Do Great Work",
                    summary: "A field guide to choosing what to work on, building taste, and compounding curiosity over years.",
                    detectedLanguage: "en",
                    translatedTitle: "如何做出伟大的工作",
                    translatedSummary: "一本关于选择事业方向、培养品味并在多年间让好奇心复利增长的实践指南。",
                    readingTimeMinutes: 18,
                    coverImageURL: nil,
                    editorialTone: .navy,
                    topics: ["essays", "craft"],
                    reasonKind: .favoriteAuthor,
                    reasonLabel: "New from Paul Graham",
                    publishedAt: Date().addingTimeInterval(-86_400 * 14),
                    blocks: makeBlocks("How to Do Great Work", [
                        "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones.",
                        "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.",
                        "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .timelessClassics,
            items: [
                DiscoverCardItem(
                    id: "disc-classic-1",
                    articleID: "art-classic-bush",
                    canonicalURL: "https://www.theatlantic.com/magazine/archive/1945/07/as-we-may-think/303881/",
                    sourceName: "The Atlantic Archive",
                    sourceDomain: "theatlantic.com",
                    authors: ["Vannevar Bush"],
                    title: "As We May Think",
                    summary: "An enduring meditation on associative trails, personal libraries, and how tools extend human memory.",
                    detectedLanguage: "en",
                    translatedTitle: "诚如所思",
                    translatedSummary: "一篇关于联想路径、个人藏书馆以及工具如何延展人类记忆的经典沉思。",
                    readingTimeMinutes: 16,
                    coverImageURL: nil,
                    editorialTone: .sage,
                    topics: ["classics", "history"],
                    reasonKind: .timelessClassic,
                    reasonLabel: "Timeless Classic",
                    publishedAt: Date().addingTimeInterval(-86_400 * 365),
                    blocks: makeBlocks("As We May Think", [
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.",
                        "Good typography disappears so the author's argument can take center stage without visual fatigue."
                    ])
                )
            ]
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
            case .serverErasureFailed, .tokenRevocationFailed:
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
