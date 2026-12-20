import ReaderPodCore
import SwiftUI

/// Serene editorial card-deck experience for Notebook Daily Review.
///
/// Supports paging smoothly across up to 7 resurfaced highlights, opening the exact passage
/// in its source article/transcript, reflecting with Folio, recording spaced-review timestamps
/// on-device, and loading another fresh batch upon completion.
public struct NotebookDailyReviewSheetView: View {
    @Bindable var store: ReaderPodAppStore
    let initialDeck: [HighlightReviewCandidate]
    let allCandidates: [HighlightReviewCandidate]
    let onOpenSource: (HighlightReviewCandidate) -> Void
    let onJumpToArticleLocator: (LibraryItemViewModel, String) -> Void
    let onReviewRecorded: (String, HighlightReviewRecord) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var deck: [HighlightReviewCandidate]
    @State private var selectedIndex: Int = 0
    @State private var isCompleted: Bool = false
    @State private var reviewedThisSession: Set<String> = []
    @State private var seenAcrossDecks: Set<String>
    @State private var reviewHapticTrigger: Int = 0
    @State private var activeFolioTarget: ReviewFolioTarget? = nil

    private struct ReviewFolioTarget: Identifiable {
        let id: String
        let item: LibraryItemViewModel
        let selectedBlock: ContentBlock
        let initialPrompt: String
    }

    public init(
        store: ReaderPodAppStore,
        initialDeck: [HighlightReviewCandidate],
        allCandidates: [HighlightReviewCandidate],
        onOpenSource: @escaping (HighlightReviewCandidate) -> Void,
        onJumpToArticleLocator: @escaping (LibraryItemViewModel, String) -> Void,
        onReviewRecorded: @escaping (String, HighlightReviewRecord) -> Void
    ) {
        self.store = store
        self.initialDeck = initialDeck
        self.allCandidates = allCandidates
        self.onOpenSource = onOpenSource
        self.onJumpToArticleLocator = onJumpToArticleLocator
        self.onReviewRecorded = onReviewRecorded
        self._deck = State(initialValue: initialDeck)
        self._seenAcrossDecks = State(initialValue: Set(initialDeck.map(\.annotationID)))
        self._isCompleted = State(initialValue: initialDeck.isEmpty)
    }

    private var currentCandidate: HighlightReviewCandidate? {
        guard !isCompleted, deck.indices.contains(selectedIndex) else { return nil }
        return deck[selectedIndex]
    }

    private var isLastCard: Bool {
        !deck.isEmpty && selectedIndex >= deck.count - 1
    }

    public var body: some View {
        NavigationStack {
            Group {
                if isCompleted || deck.isEmpty {
                    completionStateView
                } else {
                    reviewDeckBody
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.Colors.canvas(for: colorScheme).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("notebook.dailyReview.close")
                }

                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Daily Review")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)

                        if !isCompleted && !deck.isEmpty {
                            let step = min(selectedIndex + 1, deck.count)
                            Text(verbatim: "\(step) / \(deck.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .contentTransition(.numericText())
                                .accessibilityLabel("\(step) of \(deck.count)")
                                .accessibilityIdentifier("notebook.dailyReview.progress")
                        }
                    }
                }

                if allCandidates.count > 1 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            loadNextBatch()
                        } label: {
                            Image(systemName: "arrow.trianglehead.2.counterclockwise")
                        }
                        .accessibilityLabel("Load More Highlights")
                        .accessibilityIdentifier("notebook.dailyReview.shuffle")
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: reviewHapticTrigger)
            .sheet(item: $activeFolioTarget) { target in
                FolioSheetView(
                    item: target.item,
                    store: store,
                    selectedBlock: target.selectedBlock,
                    initialPrompt: target.initialPrompt,
                    onJumpToLocator: { locatorID in
                        activeFolioTarget = nil
                        dismiss()
                        onJumpToArticleLocator(target.item, locatorID)
                    }
                )
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Active Deck Body

    private var reviewDeckBody: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            progressBar
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.top, DesignTokens.Spacing.sm)

            TabView(selection: $selectedIndex) {
                ForEach(Array(deck.enumerated()), id: \.element.id) { index, candidate in
                    NotebookReviewCardView(candidate: candidate)
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14), value: selectedIndex)

            if let candidate = currentCandidate {
                actionDock(for: candidate)
                    .padding(.horizontal, DesignTokens.Spacing.xl)
                    .padding(.bottom, DesignTokens.Spacing.lg)
            }
        }
    }

    private var progressBar: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(Array(deck.enumerated()), id: \.element.id) { index, _ in
                Capsule()
                    .fill(
                        index <= selectedIndex
                            ? DesignTokens.Colors.textPrimary.opacity(index == selectedIndex ? 0.85 : 0.42)
                            : DesignTokens.Colors.textPrimary.opacity(0.12)
                    )
                    .frame(height: 3)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: selectedIndex)
        .accessibilityHidden(true)
    }

    private func actionDock(for candidate: HighlightReviewCandidate) -> some View {
        let sourceItem = resolvedSourceItem(for: candidate)
        let hasSourceItem = sourceItem != nil

        return VStack(spacing: DesignTokens.Spacing.md) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    openSourceButton(for: candidate, enabled: hasSourceItem)
                    askFolioButton(for: candidate, sourceItem: sourceItem)
                }
                VStack(spacing: DesignTokens.Spacing.sm) {
                    openSourceButton(for: candidate, enabled: hasSourceItem)
                    askFolioButton(for: candidate, sourceItem: sourceItem)
                }
            }

            Button {
                keepAndAdvance(candidate)
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text(isLastCard ? String(localized: "Finish Review") : String(localized: "Keep & Next"))
                        .font(DesignTokens.Typography.subheadlineSemibold)
                    Image(systemName: isLastCard ? "checkmark" : "arrow.right")
                        .font(.caption.weight(.bold))
                }
                .foregroundStyle(DesignTokens.Colors.systemBackground)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(DesignTokens.Colors.textPrimary, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("notebook.dailyReview.keepNext")
        }
    }

    private func openSourceButton(for candidate: HighlightReviewCandidate, enabled: Bool) -> some View {
        Button {
            recordReview(for: candidate)
            dismiss()
            onOpenSource(candidate)
        } label: {
            Label("Open Source", systemImage: "arrow.up.right.square")
                .font(DesignTokens.Typography.subheadlineMedium)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, minHeight: 46)
                .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.pill)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.45)
        .accessibilityIdentifier("notebook.dailyReview.openSource")
    }

    private func askFolioButton(for candidate: HighlightReviewCandidate, sourceItem: LibraryItemViewModel?) -> some View {
        Button {
            guard let sourceItem else { return }
            recordReview(for: candidate)
            openFolio(for: candidate, in: sourceItem)
        } label: {
            Label("Ask Folio", systemImage: "bubble.left.and.text.bubble.right")
                .font(DesignTokens.Typography.subheadlineMedium)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, minHeight: 46)
                .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.pill)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(sourceItem == nil)
        .opacity(sourceItem == nil ? 0.45 : 1.0)
        .accessibilityIdentifier("notebook.dailyReview.askFolio")
    }

    // MARK: - Completion State

    private var completionStateView: some View {
        let revisitedCount = max(reviewedThisSession.count, deck.count)

        return VStack(spacing: DesignTokens.Spacing.xl) {
            Spacer(minLength: DesignTokens.Spacing.lg)

            VStack(spacing: DesignTokens.Spacing.md) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(DesignTokens.Colors.success)
                    .accessibilityHidden(true)

                Text("All caught up for today")
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                Text("You revisited \(revisitedCount) highlights from your library.")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
            .padding(.horizontal, DesignTokens.Spacing.xl)

            Spacer(minLength: DesignTokens.Spacing.lg)

            VStack(spacing: DesignTokens.Spacing.md) {
                if !allCandidates.isEmpty {
                    Button {
                        loadNextBatch()
                    } label: {
                        Label("Review More", systemImage: "arrow.trianglehead.2.counterclockwise")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(DesignTokens.Colors.textPrimary, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("notebook.dailyReview.reviewMore")
                }

                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.pill)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, DesignTokens.Spacing.xl)
            .padding(.bottom, DesignTokens.Spacing.lg)
        }
        .accessibilityIdentifier("notebook.dailyReview.completed")
    }

    // MARK: - Actions

    private func resolvedSourceItem(for candidate: HighlightReviewCandidate) -> LibraryItemViewModel? {
        store.items.first { item in
            (!candidate.itemID.isEmpty && item.id == candidate.itemID)
                || (!candidate.articleID.isEmpty && item.articleID == candidate.articleID)
        }
    }

    private func recordReview(for candidate: HighlightReviewCandidate) {
        reviewedThisSession.insert(candidate.annotationID)
        let annotationID = candidate.annotationID
        Task {
            let record = await HighlightReviewStore.shared.markReviewed(annotationID: annotationID)
            onReviewRecorded(annotationID, record)
        }
    }

    private func keepAndAdvance(_ candidate: HighlightReviewCandidate) {
        recordReview(for: candidate)
        reviewHapticTrigger += 1
        if isLastCard {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
                isCompleted = true
            }
        } else {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14)) {
                selectedIndex += 1
            }
        }
    }

    private func loadNextBatch() {
        let next = HighlightReviewEngine.nextShuffledDeck(
            from: allCandidates,
            excluding: seenAcrossDecks,
            limit: HighlightReviewEngine.defaultDeckLimit
        )
        guard !next.isEmpty else { return }
        reviewHapticTrigger += 1
        for candidate in next {
            seenAcrossDecks.insert(candidate.annotationID)
        }
        if seenAcrossDecks.count >= allCandidates.count {
            seenAcrossDecks = Set(next.map(\.annotationID))
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
            deck = next
            selectedIndex = 0
            isCompleted = false
        }
    }

    private func openFolio(for candidate: HighlightReviewCandidate, in sourceItem: LibraryItemViewModel) {
        let matchedBlock = sourceItem.blocks.first(where: { $0.locatorID == candidate.locatorID })
        let block = ContentBlock(
            locatorID: matchedBlock?.locatorID ?? candidate.locatorID,
            position: matchedBlock?.position ?? 0,
            blockType: matchedBlock?.blockType ?? "paragraph",
            plainText: candidate.quote,
            mediaRef: matchedBlock?.mediaRef
        )
        let trimmedNote = candidate.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if trimmedNote.isEmpty {
            prompt = String(
                localized: "Help me revisit this highlight from the article, explain why it matters, and suggest one follow-up idea to explore:\n\"\(candidate.quote)\""
            )
        } else {
            prompt = String(
                localized: "Help me revisit this highlight and my note, sharpen the core insight, and suggest one follow-up idea to explore:\n\"\(candidate.quote)\"\nMy note: \(trimmedNote)"
            )
        }
        activeFolioTarget = ReviewFolioTarget(
            id: "\(candidate.annotationID)-\(UUID().uuidString)",
            item: sourceItem,
            selectedBlock: block,
            initialPrompt: prompt
        )
    }
}

// MARK: - Editorial Review Card

private struct NotebookReviewCardView: View {
    let candidate: HighlightReviewCandidate

    private var trimmedNote: String {
        candidate.note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
                // Quote Header Mark + Capture Time
                HStack(alignment: .center) {
                    Image(systemName: "quote.opening")
                        .font(.title3)
                        .foregroundStyle(candidate.highlightColor.swiftUITintColor)
                        .accessibilityHidden(true)

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    Text(candidate.createdAt.formatted(.relative(presentation: .named)))
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }

                // Editorial Serif Highlight Quote
                HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(candidate.highlightColor.swiftUITintColor)
                        .frame(width: 3.5)

                    Text(candidate.quote)
                        .font(DesignTokens.Typography.editorialBody(size: 20))
                        .lineSpacing(6)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // User Margin Note (When Present)
                if !trimmedNote.isEmpty {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Label("Your Note", systemImage: "note.text")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)

                        Text(trimmedNote)
                            .font(DesignTokens.Typography.body)
                            .lineSpacing(3)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(DesignTokens.Spacing.md)
                    .background(
                        DesignTokens.Colors.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    )
                }

                Divider()

                // Source Article Attribution
                HStack(spacing: DesignTokens.Spacing.md) {
                    SourceFaviconView(
                        domain: candidate.domain,
                        fallbackTitle: candidate.articleTitle,
                        size: 28,
                        cornerRadius: 7
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.articleTitle.isEmpty ? String(localized: "Untitled Article") : candidate.articleTitle)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(2)

                        if !candidate.domain.isEmpty {
                            Text(candidate.domain)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)
                }
            }
            .padding(DesignTokens.Spacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.xl)
        .accessibilityElement(children: .contain)
    }
}
