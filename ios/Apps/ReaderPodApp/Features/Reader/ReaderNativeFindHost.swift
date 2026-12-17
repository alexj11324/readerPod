import Foundation
import Observation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Observable MainActor controller bridging `ReaderDocumentFindEngine` (`ReaderPodCore`)
/// with Apple's native UIKit `UIFindInteraction` + custom `ReaderFindSession`.
///
/// Design invariants (ADR-0047):
/// - Document snapshots are built strictly outside SwiftUI `body` and cached by `documentSignature`.
/// - Counts and steps across **every exact occurrence** (e.g., 3 + 2 = 5 hits) across original,
///   full-translation, and bilingual tracks rather than counting matching blocks.
/// - Zero custom find bar UI duplication on iOS 18+; drives the system find navigator and supports
///   iPad hardware keyboard shortcuts (`Cmd+F`, `Cmd+G`, `Shift+Cmd+G`, `Esc`).
@Observable
@MainActor
public final class ReaderDocumentFindController {
    public private(set) var isNavigatorVisible: Bool = false
    public private(set) var currentQuery: String = ""
    public private(set) var currentOptions: ReaderFindSearchOptions = ReaderFindSearchOptions()
    public private(set) var result: ReaderDocumentFindResult = .empty
    public private(set) var highlightedMatchIndex: Int? = nil

    /// Monotonic counters observed by `ReaderNativeFindHost` to trigger UIKit navigator
    /// presentation/dismissal without imperative view-tree coupling.
    public private(set) var presentRequestToken: Int = 0
    public private(set) var dismissRequestToken: Int = 0

    @ObservationIgnored
    private var snapshot: ReaderDocumentFindSnapshot = ReaderDocumentFindSnapshot(
        documentSignature: "",
        segments: []
    )

    @ObservationIgnored
    public var preferredStartLocatorProvider: (() -> String?)?

    @ObservationIgnored
    public var onNavigateToMatch: ((ReaderFindMatch) -> Void)?

    public init() {}

    public var matchCount: Int { result.totalCount }

    public var activeMatch: ReaderFindMatch? {
        guard let idx = highlightedMatchIndex, result.matches.indices.contains(idx) else {
            return nil
        }
        return result.matches[idx]
    }

    public var currentDocumentSignature: String { snapshot.documentSignature }

    /// Replaces the indexed document snapshot when the article, `contentVersion`, display mode,
    /// or translation revision changes. Re-runs active search automatically when visible.
    public func updateSnapshot(_ newSnapshot: ReaderDocumentFindSnapshot) {
        guard newSnapshot.documentSignature != snapshot.documentSignature else { return }
        let previousMatch = activeMatch
        snapshot = newSnapshot
        if isNavigatorVisible, !currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let nextResult = ReaderDocumentFindEngine.search(
                query: currentQuery,
                in: snapshot,
                options: currentOptions
            )
            result = nextResult
            if let prev = previousMatch,
               let preservedIdx = nextResult.matches.firstIndex(where: {
                   $0.locatorID == prev.locatorID
                       && $0.track == prev.track
                       && $0.occurrenceIndexInSegment == prev.occurrenceIndexInSegment
               }) {
                highlightedMatchIndex = preservedIdx
            } else {
                highlightedMatchIndex = nextResult.initialMatchIndex(
                    preferredLocatorID: preferredStartLocatorProvider?(),
                    segmentOrder: snapshot.locatorOrder
                )
            }
        }
    }

    /// Builds and applies a cached `ReaderDocumentFindSnapshot` for an article's displayed blocks.
    public func updateArticleSnapshot(
        signature: String,
        blocks: [ContentBlock],
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage
    ) {
        guard signature != snapshot.documentSignature else { return }
        let displayMode: ReadingDisplayMode
        switch languageMode {
        case .original: displayMode = .original
        case .fullTranslation: displayMode = .fullTranslation
        case .bilingual: displayMode = .bilingual
        }
        let nextSnapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: signature,
            blocks: blocks,
            displayMode: displayMode,
            translatedTextForBlock: { block in
                LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage)
                    ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
            }
        )
        updateSnapshot(nextSnapshot)
    }

    public func requestPresentFindNavigator() {
        presentRequestToken &+= 1
    }

    public func requestDismissFindNavigator() {
        dismissRequestToken &+= 1
    }

    public func performSearch(
        query: String,
        options: ReaderFindSearchOptions = ReaderFindSearchOptions()
    ) {
        currentQuery = query
        currentOptions = options
        let nextResult = ReaderDocumentFindEngine.search(
            query: query,
            in: snapshot,
            options: options
        )
        result = nextResult
        let initialIdx = nextResult.initialMatchIndex(
            preferredLocatorID: preferredStartLocatorProvider?(),
            segmentOrder: snapshot.locatorOrder
        )
        highlightedMatchIndex = initialIdx
        if let initialIdx, nextResult.matches.indices.contains(initialIdx) {
            onNavigateToMatch?(nextResult.matches[initialIdx])
        }
    }

    public func stepMatch(forward: Bool) {
        guard let nextIdx = result.steppedIndex(from: highlightedMatchIndex, forward: forward) else {
            highlightedMatchIndex = nil
            return
        }
        highlightedMatchIndex = nextIdx
        onNavigateToMatch?(result.matches[nextIdx])
    }

    public func clearResults() {
        currentQuery = ""
        result = .empty
        highlightedMatchIndex = nil
    }

    public func setNavigatorVisible(_ visible: Bool) {
        isNavigatorVisible = visible
        if !visible {
            clearResults()
        }
    }

    /// O(1) lookup of all UTF-16 match ranges belonging to `(locatorID, track)`.
    public func matchRanges(for locatorID: String, track: HighlightTrack) -> [NSRange] {
        guard isNavigatorVisible, !result.isEmpty else { return [] }
        return result.matches(for: locatorID, track: track).map(\.utf16Range.nsRange)
    }

    /// O(1) lookup of the currently focused occurrence range for `(locatorID, track)`, if any.
    public func activeMatchRange(for locatorID: String, track: HighlightTrack) -> NSRange? {
        guard isNavigatorVisible,
              let match = activeMatch,
              match.locatorID == locatorID,
              match.track == track else {
            return nil
        }
        return match.utf16Range.nsRange
    }
}

#if canImport(UIKit)
extension ReaderFindSearchOptions {
    /// Converts UIKit's `UITextSearchOptions` into `ReaderPodCore`'s platform-independent search options.
    @MainActor
    public init(uiTextSearchOptions options: UITextSearchOptions?) {
        guard let options else {
            self.init()
            return
        }
        let compare = options.stringCompareOptions
        let caseSensitive = !compare.contains(.caseInsensitive)
        let diacriticInsensitive = compare.contains(.diacriticInsensitive)
        let wordMode: WordMatchMode
        switch options.wordMatchMethod {
        case .contains:
            wordMode = .contains
        case .startsWith:
            wordMode = .startsWith
        case .fullWord:
            wordMode = .fullWord
        @unknown default:
            wordMode = .contains
        }
        self.init(
            caseSensitive: caseSensitive,
            diacriticInsensitive: diacriticInsensitive,
            wordMatchMode: wordMode
        )
    }
}

/// Custom `UIFindSession` subclass bridging ReaderPod's lazy SwiftUI + TextKit 2 article reader
/// directly into Apple's native iOS/iPadOS system find panel (`UIFindInteraction`).
@MainActor
public final class ReaderFindSession: UIFindSession {
    public let controller: ReaderDocumentFindController
    public weak var findInteraction: UIFindInteraction?

    public init(controller: ReaderDocumentFindController, findInteraction: UIFindInteraction? = nil) {
        self.controller = controller
        self.findInteraction = findInteraction
        super.init()
        self.searchResultDisplayStyle = .currentAndTotal
    }

    public override var supportsReplacement: Bool { false }

    public override var allowsReplacementForCurrentlyHighlightedResult: Bool { false }

    public override var resultCount: Int {
        controller.matchCount
    }

    public override var highlightedResultIndex: Int {
        controller.highlightedMatchIndex ?? NSNotFound
    }

    public override func performSearch(query: String, options: UITextSearchOptions?) {
        let converted = ReaderFindSearchOptions(uiTextSearchOptions: options)
        controller.performSearch(query: query, options: converted)
        findInteraction?.updateResultCount()
    }

    public override func highlightNextResult(in direction: UITextStorageDirection) {
        let forward: Bool
        switch direction {
        case .forward:
            forward = true
        case .backward:
            forward = false
        @unknown default:
            forward = true
        }
        controller.stepMatch(forward: forward)
        findInteraction?.updateResultCount()
    }

    public override func invalidateFoundResults() {
        controller.clearResults()
        findInteraction?.updateResultCount()
    }
}

/// Zero-footprint UIKit host view that owns `UIFindInteraction` and responds to iPadOS/iOS
/// hardware keyboard Find shortcuts (`Cmd+F`, `Cmd+G`, `Shift+Cmd+G`, `Esc`).
@MainActor
public final class ReaderFindHostView: UIView {
    public var findInteraction: UIFindInteraction?

    public override var canBecomeFirstResponder: Bool { true }

    /// Pass all pointer/touch events through while keeping `isUserInteractionEnabled == true`
    /// so `becomeFirstResponder()` and `UIFindInteraction` succeed on UIKit.
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    public override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = [
            UIKeyCommand(
                title: "Find in Article",
                action: #selector(handlePresentFindCommand),
                input: "f",
                modifierFlags: .command
            ),
            UIKeyCommand(
                title: "Find Next",
                action: #selector(handleFindNextCommand),
                input: "g",
                modifierFlags: .command
            ),
            UIKeyCommand(
                title: "Find Previous",
                action: #selector(handleFindPreviousCommand),
                input: "g",
                modifierFlags: [.command, .shift]
            )
        ]
        if findInteraction?.isFindNavigatorVisible == true {
            commands.append(
                UIKeyCommand(
                    title: "Dismiss Find",
                    action: #selector(handleDismissFindCommand),
                    input: UIKeyCommand.inputEscape,
                    modifierFlags: []
                )
            )
        }
        return commands
    }

    @objc private func handlePresentFindCommand() {
        findInteraction?.presentFindNavigator(showingReplace: false)
    }

    @objc private func handleFindNextCommand() {
        guard let interaction = findInteraction else { return }
        if interaction.isFindNavigatorVisible {
            interaction.findNext()
        } else {
            interaction.presentFindNavigator(showingReplace: false)
        }
    }

    @objc private func handleFindPreviousCommand() {
        guard let interaction = findInteraction else { return }
        if interaction.isFindNavigatorVisible {
            interaction.findPrevious()
        } else {
            interaction.presentFindNavigator(showingReplace: false)
        }
    }

    @objc private func handleDismissFindCommand() {
        findInteraction?.dismissFindNavigator()
    }
}

/// SwiftUI bridge mounting `ReaderFindHostView` + `UIFindInteraction` inside `ArticleReaderView`.
struct ReaderNativeFindHost: UIViewRepresentable {
    let controller: ReaderDocumentFindController
    let presentRequestToken: Int
    let dismissRequestToken: Int
    let documentSignature: String

    @MainActor
    final class Coordinator: NSObject, UIFindInteractionDelegate {
        var controller: ReaderDocumentFindController
        weak var hostView: ReaderFindHostView?
        var findInteraction: UIFindInteraction?
        var lastPresentToken: Int = 0
        var lastDismissToken: Int = 0
        var lastDocumentSignature: String = ""

        init(controller: ReaderDocumentFindController) {
            self.controller = controller
        }

        func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
            ReaderFindSession(controller: controller, findInteraction: interaction)
        }

        func findInteraction(_ interaction: UIFindInteraction, didBegin session: UIFindSession) {
            controller.setNavigatorVisible(true)
        }

        func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
            controller.setNavigatorVisible(false)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> ReaderFindHostView {
        let hostView = ReaderFindHostView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        hostView.backgroundColor = .clear
        hostView.isUserInteractionEnabled = true
        hostView.isAccessibilityElement = false
        let interaction = UIFindInteraction(sessionDelegate: context.coordinator)
        hostView.addInteraction(interaction)
        hostView.findInteraction = interaction
        context.coordinator.hostView = hostView
        context.coordinator.findInteraction = interaction
        context.coordinator.lastPresentToken = presentRequestToken
        context.coordinator.lastDismissToken = dismissRequestToken
        context.coordinator.lastDocumentSignature = documentSignature
        return hostView
    }

    func updateUIView(_ uiView: ReaderFindHostView, context: Context) {
        context.coordinator.controller = controller
        guard let interaction = context.coordinator.findInteraction else { return }

        if context.coordinator.lastDocumentSignature != documentSignature {
            context.coordinator.lastDocumentSignature = documentSignature
            if interaction.isFindNavigatorVisible {
                interaction.updateResultCount()
            }
        }

        if context.coordinator.lastPresentToken != presentRequestToken {
            context.coordinator.lastPresentToken = presentRequestToken
            Task { @MainActor [weak uiView, weak interaction] in
                guard let uiView, let interaction, uiView.window != nil else { return }
                _ = uiView.becomeFirstResponder()
                interaction.presentFindNavigator(showingReplace: false)
            }
        }

        if context.coordinator.lastDismissToken != dismissRequestToken {
            context.coordinator.lastDismissToken = dismissRequestToken
            Task { @MainActor [weak uiView, weak interaction] in
                guard uiView != nil, let interaction, interaction.isFindNavigatorVisible else { return }
                interaction.dismissFindNavigator()
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ReaderFindHostView,
        context: Context
    ) -> CGSize? {
        CGSize(width: 1, height: 1)
    }
}
#endif

public extension Notification.Name {
    static let readerPodPresentNativeFind = Notification.Name("readerpod.reader.presentNativeFind")
}

extension View {
    @ViewBuilder
    func readerNativeFindHost(controller: ReaderDocumentFindController) -> some View {
        #if canImport(UIKit)
        self.background {
            ReaderNativeFindHost(
                controller: controller,
                presentRequestToken: controller.presentRequestToken,
                dismissRequestToken: controller.dismissRequestToken,
                documentSignature: controller.currentDocumentSignature
            )
            .frame(width: 1, height: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerPodPresentNativeFind)) { _ in
            controller.requestPresentFindNavigator()
        }
        #else
        self
        #endif
    }
}

#if DEBUG
@MainActor
enum ReaderNativeAcceptanceSeed {
    static let itemID = "item-acceptance-native-reader-47"
    static let articleID = "art-acceptance-native-reader-47"

    /// Pure, side-effect-free fixture builder safe to call inside SwiftUI `body`.
    static func makeSeedItem(forViewport: Bool = false) -> LibraryItemViewModel {
        let p1 = "A river flows steadily past every reader; every river carries ideas worth keeping; watch the river move without trying to store the ocean."
        let p2 = "Return to the river tomorrow and drink from the river with fresh curiosity."
        let p3 = "把待读清单当作一条河流，你只需掬起打动你的那一瓢水，不必喝光整条河流。"

        let blk1 = ContentBlock(locatorID: "blk_v1_0001_47000001", position: 0, blockType: "paragraph", plainText: p1)
        let blk2 = ContentBlock(locatorID: "blk_v1_0002_47000002", position: 1, blockType: "paragraph", plainText: p2)
        let blk3 = ContentBlock(locatorID: "blk_v1_0003_47000003", position: 2, blockType: "paragraph", plainText: p3)

        let extraParagraphs = forViewport ? (4...30).map { ordinal in
            ContentBlock(
                locatorID: "viewport_paragraph_\(ordinal)",
                position: ordinal - 1,
                blockType: "paragraph",
                plainText: "Reading notebook, passage \(ordinal). A useful reading habit is to leave room for doubt. "
                    + "Pause at a claim, look at the words around it, and notice which details change your mind."
            )
        } : []
        return LibraryItemViewModel(
            id: forViewport ? "item-acceptance-reader-viewport" : itemID,
            articleID: forViewport ? "art-acceptance-reader-viewport" : articleID,
            sourceType: .web,
            canonicalURL: forViewport
                ? "https://readerpod.app/articles/viewport-acceptance"
                : "https://readerpod.app/articles/native-reader-acceptance",
            sourceDomain: "readerpod.app",
            title: "Treat Your Reading List Like a River",
            authors: ["ReaderPod Editorial"],
            summary: "Deterministic fixture for native TextKit 2 highlights and UIFindInteraction occurrence stepping.",
            state: .queue,
            queueOrder: 1,
            isPinned: false,
            isFavorite: false,
            tags: ["reading"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: Date(timeIntervalSince1970: 1_760_000_000),
            savedAt: Date(timeIntervalSince1970: 1_760_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [blk1, blk2, blk3] + extraParagraphs,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    }

    @discardableResult
    static func prepareItem(in store: ReaderPodAppStore) -> LibraryItemViewModel {
        let item = makeSeedItem()
        if !store.items.contains(where: { $0.id == itemID }) {
            store.items.insert(item, at: 0)
        }
        guard store.annotations(for: itemID).count < 4 else {
            return store.items.first(where: { $0.id == itemID }) ?? item
        }

        let blk1 = item.blocks[0]
        let blk2 = item.blocks[1]
        // Seed 4-color highlights + explicit underline + note on distinct exact UTF-16 offsets.
        let seeds: [(ContentBlock, Int, Int, HighlightColor, HighlightPresentationStyle, String)] = [
            (blk1, 2, 5, .yellow, .highlight, ""),
            (blk1, 48, 5, .blue, .highlight, ""),
            (blk1, 62, 19, .green, .highlight, "Core metaphor worth revisiting"),
            (blk2, 14, 5, .pink, .underline, "")
        ]
        for (blk, start, length, color, style, note) in seeds {
            if let anchor = HighlightAnchorResolver.makeAnchor(
                locatorID: blk.locatorID,
                in: blk.plainText,
                selectedUTF16Range: UTF16TextRange(location: start, length: length),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            ) {
                _ = store.upsertAnchoredAnnotation(
                    item: item,
                    anchor: anchor,
                    noteBody: note,
                    color: color,
                    presentationStyle: style
                )
            }
        }
        return item
    }
}
#endif

