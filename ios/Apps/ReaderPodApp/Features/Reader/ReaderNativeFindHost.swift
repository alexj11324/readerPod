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
        hostView.isUserInteractionEnabled = false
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
            if uiView.window != nil {
                _ = uiView.becomeFirstResponder()
                interaction.presentFindNavigator(showingReplace: false)
            }
        }

        if context.coordinator.lastDismissToken != dismissRequestToken {
            context.coordinator.lastDismissToken = dismissRequestToken
            if interaction.isFindNavigatorVisible {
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
