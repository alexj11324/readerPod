import ReaderPodCore
import SwiftUI

// MARK: - ArticleReaderView Related Notebook Recall Integration

extension ArticleReaderView {
    var notebookRecallTaskKey: String {
        let current = liveItem
        let authorKey = current.authorID ?? current.authors.joined(separator: ",")
        let tagsKey = current.tags.joined(separator: ",")
        return "\(current.id)|\(current.articleID)|b\(displayBlocks.count)|a\(store.annotationsRevision)|t\(tagsKey)|au\(authorKey)|d\(isRelatedNotesDismissed)"
    }

    static func cleanRecallAuthorName(for item: LibraryItemViewModel) -> String? {
        let cleanAuthors = item.authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter {
                !$0.isEmpty
                    && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0)
                    && !LiveWebArticleExtractor.isAggregatorWrapperHost($0)
            }
        guard !cleanAuthors.isEmpty else { return nil }
        return cleanAuthors.joined(separator: ", ")
    }

    static func cleanRecallDomain(for item: LibraryItemViewModel) -> String {
        let publisherDomain = item.effectivePublisherDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        if !publisherDomain.isEmpty {
            return publisherDomain
        }
        return item.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func resetRelatedNotesState() {
        relatedNoteMatches = []
        isRelatedNotesDismissed = false
    }

    @ViewBuilder
    func relatedNotesFloatingOverlay(showBrandMasthead: Bool, isAwaitingExtraction: Bool) -> some View {
        if !relatedNoteMatches.isEmpty,
           !isRelatedNotesDismissed,
           !isAwaitingExtraction,
           !isScrolledPastMasthead,
           hnStore.readerMode == .article,
           !findController.isNavigatorVisible {
            // HN switcher is now a floating overlay (not a safeAreaInset), so avoid double +48pt offsets
            // and never hover over reading prose once the user has scrolled past the masthead.
            let topPadding: CGFloat = max(showBrandMasthead ? 74 : 8, hnStore.hasDiscussion ? 52 : 8)
            RelatedNotesPillView(
                matchCount: relatedNoteMatches.count,
                onOpen: { activeSheet = .relatedNotes },
                onDismiss: {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                        isRelatedNotesDismissed = true
                    }
                }
            )
            .padding(.top, topPadding)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: isScrolledPastMasthead)
            .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: hnStore.hasDiscussion)
            .transition(
                reduceMotion
                    ? .opacity
                    : .move(edge: .top).combined(with: .opacity)
            )
        }
    }

    @MainActor
    func runNotebookRecall() async {
        guard !isRelatedNotesDismissed,
              !store.annotations.isEmpty else {
            if !relatedNoteMatches.isEmpty {
                relatedNoteMatches = []
            }
            return
        }

        let current = liveItem
        let blocks = displayBlocks
        guard !blocks.isEmpty else { return }

        // Build ~6,000-char prose sample from the opened article on MainActor, then offload scoring to actor.
        var sample = ""
        sample.reserveCapacity(6_144)
        for block in blocks {
            guard block.blockType != "image" && block.blockType != "video" && block.blockType != "cover" else {
                continue
            }
            let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty,
                  !text.hasPrefix("Queued for extraction"),
                  !text.hasPrefix("Extraction failed") else {
                continue
            }
            if !sample.isEmpty {
                sample.append("\n")
            }
            sample.append(text)
            if sample.count >= 6_000 {
                break
            }
        }
        guard !sample.isEmpty else {
            relatedNoteMatches = []
            return
        }

        let currentDomain = Self.cleanRecallDomain(for: current)
        let context = NotebookRecallArticleContext(
            itemID: current.id,
            articleID: current.articleID,
            title: current.title,
            tags: current.tags,
            plainTextSample: String(sample.prefix(6_000)),
            authorName: Self.cleanRecallAuthorName(for: current),
            authorID: current.authorID,
            sourceDomain: currentDomain.isEmpty ? nil : currentDomain
        )

        struct RecallItemMetadata {
            let title: String
            let sourceDomain: String
            let authorName: String?
            let authorID: String?
            let tags: [String]
        }

        let itemMetadataByID = Dictionary(
            store.items.map { item in
                (
                    item.id,
                    RecallItemMetadata(
                        title: item.title,
                        sourceDomain: Self.cleanRecallDomain(for: item),
                        authorName: Self.cleanRecallAuthorName(for: item),
                        authorID: item.authorID,
                        tags: item.tags
                    )
                )
            },
            uniquingKeysWith: { first, _ in first }
        )
        let itemMetadataByArticleID = Dictionary(
            store.items.compactMap { item -> (String, RecallItemMetadata)? in
                guard !item.articleID.isEmpty else { return nil }
                return (
                    item.articleID,
                    RecallItemMetadata(
                        title: item.title,
                        sourceDomain: Self.cleanRecallDomain(for: item),
                        authorName: Self.cleanRecallAuthorName(for: item),
                        authorID: item.authorID,
                        tags: item.tags
                    )
                )
            },
            uniquingKeysWith: { first, _ in first }
        )

        let recallHighlights: [NotebookRecallHighlight] = store.annotations.map { ann in
            let sourceMeta = itemMetadataByID[ann.itemID] ?? itemMetadataByArticleID[ann.articleID]
            let title = ann.articleTitle.isEmpty ? (sourceMeta?.title ?? "") : ann.articleTitle
            let domain = ann.sourceDomain.isEmpty ? (sourceMeta?.sourceDomain ?? "") : ann.sourceDomain
            return NotebookRecallHighlight(
                annotationID: ann.id,
                itemID: ann.itemID,
                articleID: ann.articleID,
                articleTitle: title,
                sourceDomain: domain,
                locatorID: ann.locatorID,
                quote: ann.quotedText,
                note: ann.noteBody,
                highlightColor: ReaderPodCore.HighlightColor(rawValue: ann.color.rawValue) ?? .yellow,
                createdAt: ann.createdAt,
                authorName: sourceMeta?.authorName,
                authorID: sourceMeta?.authorID,
                tags: sourceMeta?.tags ?? []
            )
        }

        let matches = await NotebookRecallEngine.recall(for: context, in: recallHighlights)
        guard !Task.isCancelled else { return }

        if matches != relatedNoteMatches {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14)) {
                relatedNoteMatches = matches
            }
        }
    }

    func relatedNotesSheetContent() -> some View {
        RelatedNotesSheetView(
            currentArticleTitle: liveItem.title,
            matches: relatedNoteMatches,
            canJumpToMatch: { match in
                resolvedItem(for: match) != nil
            },
            onJumpToMatch: { match in
                jumpToRelatedNoteMatch(match)
            },
            onCompareInFolio: { match in
                compareRelatedNoteMatchInFolio(match)
            }
        )
    }

    private func resolvedItem(for match: NotebookRecallMatch) -> LibraryItemViewModel? {
        store.items.first { item in
            (!match.highlight.itemID.isEmpty && item.id == match.highlight.itemID)
                || (!match.highlight.articleID.isEmpty && item.articleID == match.highlight.articleID)
        }
    }

    private func jumpToRelatedNoteMatch(_ match: NotebookRecallMatch) {
        guard let targetItem = resolvedItem(for: match) else { return }
        store.pendingJumpLocatorID = match.highlight.locatorID
        pendingPushArticleAfterDismiss = targetItem
        activeSheet = nil
    }

    private func compareRelatedNoteMatchInFolio(_ match: NotebookRecallMatch) {
        let prompt = Self.buildRelatedNoteComparativePrompt(for: match)
        pendingSheetAfterDismiss = .folio(
            selectedBlock: nil,
            selectedQuote: nil,
            initialPrompt: prompt
        )
        activeSheet = nil
    }

    static func connectionPromptReason(for connection: NotebookRecallConnection?) -> String? {
        guard let connection else { return nil }
        switch connection {
        case .sameAuthor(let author):
            let clean = author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return String(localized: "Connection: both articles are by \(clean).")
        case .sharedConcept(let concept):
            let clean = concept.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return String(localized: "Connection: both discuss \(clean).")
        case .sharedTag(let tag):
            let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return String(localized: "Connection: both are tagged \(clean).")
        case .relatedPassage(let terms):
            let cleanTerms = terms
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !cleanTerms.isEmpty else { return nil }
            let joined = cleanTerms.prefix(3).joined(separator: ", ")
            return String(localized: "Connection: related ideas around \(joined).")
        }
    }

    static func buildRelatedNoteComparativePrompt(for match: NotebookRecallMatch) -> String {
        let sourceTitle = match.highlight.articleTitle.isEmpty
            ? String(localized: "an earlier article")
            : match.highlight.articleTitle
        let trimmedNote = match.highlight.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let connectionLine = connectionPromptReason(for: match.primaryConnection)

        if let connectionLine {
            if trimmedNote.isEmpty {
                return String(
                    localized: "Compare this current article with a highlight I saved earlier from \"\(sourceTitle)\":\n\"\(match.highlight.quote)\"\n\(connectionLine)\nWhere do the two ideas agree, contrast, or build on each other?"
                )
            }
            return String(
                localized: "Compare this current article with a highlight and note I saved earlier from \"\(sourceTitle)\":\n\"\(match.highlight.quote)\"\nMy note: \(trimmedNote)\n\(connectionLine)\nWhere do the two ideas agree, contrast, or build on each other?"
            )
        }

        if trimmedNote.isEmpty {
            return String(
                localized: "Compare this current article with a highlight I saved earlier from \"\(sourceTitle)\":\n\"\(match.highlight.quote)\"\nWhere do the two ideas agree, contrast, or build on each other?"
            )
        }
        return String(
            localized: "Compare this current article with a highlight and note I saved earlier from \"\(sourceTitle)\":\n\"\(match.highlight.quote)\"\nMy note: \(trimmedNote)\nWhere do the two ideas agree, contrast, or build on each other?"
        )
    }
}
