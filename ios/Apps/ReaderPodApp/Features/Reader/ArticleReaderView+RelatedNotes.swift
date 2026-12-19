import ReaderPodCore
import SwiftUI

// MARK: - ArticleReaderView Related Notebook Recall Integration

extension ArticleReaderView {
    var notebookRecallTaskKey: String {
        let current = liveItem
        return "\(current.id)|\(current.articleID)|b\(displayBlocks.count)|a\(store.annotationsRevision)|d\(isRelatedNotesDismissed)"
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
           hnStore.readerMode == .article,
           !findController.isNavigatorVisible {
            let baseTopPadding: CGFloat = showBrandMasthead && !isScrolledPastMasthead ? 74 : 8
            let topPadding: CGFloat = baseTopPadding + (hnStore.hasDiscussion ? 48 : 0)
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

        let context = NotebookRecallArticleContext(
            itemID: current.id,
            articleID: current.articleID,
            title: current.title,
            tags: current.tags,
            plainTextSample: String(sample.prefix(6_000))
        )

        let itemMetadataByID = Dictionary(
            store.items.map { ($0.id, ($0.title, $0.sourceDomain)) },
            uniquingKeysWith: { first, _ in first }
        )
        let itemMetadataByArticleID = Dictionary(
            store.items.compactMap { item -> (String, (String, String))? in
                guard !item.articleID.isEmpty else { return nil }
                return (item.articleID, (item.title, item.sourceDomain))
            },
            uniquingKeysWith: { first, _ in first }
        )

        let recallHighlights: [NotebookRecallHighlight] = store.annotations.map { ann in
            let fallbackMeta = itemMetadataByID[ann.itemID] ?? itemMetadataByArticleID[ann.articleID]
            let title = ann.articleTitle.isEmpty ? (fallbackMeta?.0 ?? "") : ann.articleTitle
            let domain = ann.sourceDomain.isEmpty ? (fallbackMeta?.1 ?? "") : ann.sourceDomain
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
                createdAt: ann.createdAt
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
        activeSheet = nil
        pushedReaderArticle = targetItem
    }

    private func compareRelatedNoteMatchInFolio(_ match: NotebookRecallMatch) {
        let prompt = buildRelatedNoteComparativePrompt(for: match)
        pendingSheetAfterDismiss = .folio(
            selectedBlock: nil,
            selectedQuote: nil,
            initialPrompt: prompt
        )
        activeSheet = nil
    }

    private func buildRelatedNoteComparativePrompt(for match: NotebookRecallMatch) -> String {
        let sourceTitle = match.highlight.articleTitle.isEmpty
            ? String(localized: "an earlier article")
            : match.highlight.articleTitle
        let trimmedNote = match.highlight.note.trimmingCharacters(in: .whitespacesAndNewlines)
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
