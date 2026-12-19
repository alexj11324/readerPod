import Foundation

/// Pure-Swift canonical identity and locator resolution between the active audio session and the
/// reader's current article blocks. Prevents preview-vs-saved ID drift and re-extraction locator
/// drift (such as X tweet rehydration) from detaching word highlights or "Jump to Playing".
public enum ReaderAudioArticleIdentity {
    public static func matches(
        activeID: String,
        activeArticleID: String,
        activeCanonicalURL: String,
        currentID: String,
        currentArticleID: String,
        currentCanonicalURL: String
    ) -> Bool {
        if !activeID.isEmpty, activeID == currentID {
            return true
        }
        let cleanActiveArticle = activeArticleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCurrentArticle = currentArticleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanActiveArticle.isEmpty, cleanActiveArticle == cleanCurrentArticle {
            return true
        }
        let activeURLKey = normalizedCanonicalURLKey(activeCanonicalURL)
        let currentURLKey = normalizedCanonicalURLKey(currentCanonicalURL)
        return !activeURLKey.isEmpty && activeURLKey == currentURLKey
    }

    public static func normalizedCanonicalURLKey(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased()
        }
        components.scheme = components.scheme?.lowercased()
        if let host = components.host?.lowercased() {
            components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        components.fragment = nil
        if let items = components.queryItems {
            let kept = items.filter { item in
                let lower = item.name.lowercased()
                return !lower.hasPrefix("utm_") && lower != "s" && lower != "t" && lower != "ref" && lower != "ref_src"
            }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        if components.path.count > 1 && components.path.hasSuffix("/") {
            components.path = String(components.path.dropLast())
        }
        return (components.string ?? trimmed).lowercased()
    }

    /// Resolves the audio player's `activeLocatorID` into a locator present in the reader's current
    /// `orderedBlocks` via direct match -> projection alias -> unique/first exact spoken-text match.
    public static func resolveActiveLocatorID(
        rawLocatorID: String?,
        spokenText: String?,
        orderedBlocks: [(locatorID: String, plainText: String)],
        locatorAliases: [String: String] = [:]
    ) -> String? {
        guard !orderedBlocks.isEmpty else { return nil }
        if let rawLocatorID, !rawLocatorID.isEmpty {
            if orderedBlocks.contains(where: { $0.locatorID == rawLocatorID }) {
                return rawLocatorID
            }
            let aliased = LocatorBuilder.resolveLocator(rawLocatorID, aliases: locatorAliases)
            if orderedBlocks.contains(where: { $0.locatorID == aliased }) {
                return aliased
            }
        }
        if let spoken = spokenText?.trimmingCharacters(in: .whitespacesAndNewlines), !spoken.isEmpty {
            if let exact = orderedBlocks.first(where: {
                $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines) == spoken
            }) {
                return exact.locatorID
            }
        }
        return nil
    }
}

/// Snapshot describing whether the Reader should present the floating "Jump to Playing" pill
/// and which direction (`↑` vs `↓`) points back to the active narration paragraph.
public struct ReaderAudioViewportState: Equatable, Sendable {
    public let isScrolledAway: Bool
    public let shouldShowJumpToPlaying: Bool
    public let isActiveBlockAboveViewport: Bool

    public static let hidden = ReaderAudioViewportState(
        isScrolledAway: false,
        shouldShowJumpToPlaying: false,
        isActiveBlockAboveViewport: true
    )

    public init(
        isScrolledAway: Bool,
        shouldShowJumpToPlaying: Bool,
        isActiveBlockAboveViewport: Bool
    ) {
        self.isScrolledAway = isScrolledAway
        self.shouldShowJumpToPlaying = shouldShowJumpToPlaying
        self.isActiveBlockAboveViewport = isActiveBlockAboveViewport
    }
}

/// Pure, deterministic viewport visibility & Jump-to-Playing policy decoupled from UIKit/SwiftUI
/// so scroll-away detection works even before `viewportHeight` settles or when audio is paused.
public enum ReaderAudioFollowPolicy {
    public static func evaluate(
        isAudioActiveOnArticle: Bool,
        activeLocatorID: String?,
        orderedLocatorIDs: [String],
        visibleLocatorIDs: Set<String>,
        hasReportedVisibility: Bool,
        centeredLocatorID: String?,
        followsAudioPlayback: Bool
    ) -> ReaderAudioViewportState {
        guard isAudioActiveOnArticle,
              let activeID = activeLocatorID,
              let activeIdx = orderedLocatorIDs.firstIndex(of: activeID) else {
            return .hidden
        }

        let visibleIndices: [Int] = visibleLocatorIDs.isEmpty
            ? []
            : orderedLocatorIDs.enumerated().compactMap { idx, id in
                visibleLocatorIDs.contains(id) ? idx : nil
            }

        let isScrolledAway: Bool
        if !visibleIndices.isEmpty {
            isScrolledAway = !visibleLocatorIDs.contains(activeID)
        } else if hasReportedVisibility {
            // User scrolled into the masthead/hero area above all body blocks.
            isScrolledAway = activeIdx > 0
        } else {
            isScrolledAway = false
        }

        let shouldShow = isScrolledAway || !followsAudioPlayback

        let isAbove: Bool
        if let firstVisible = visibleIndices.first, let lastVisible = visibleIndices.last {
            if activeIdx < firstVisible {
                isAbove = true
            } else if activeIdx > lastVisible {
                isAbove = false
            } else if let centeredLocatorID,
                      let centeredIdx = orderedLocatorIDs.firstIndex(of: centeredLocatorID) {
                isAbove = activeIdx < centeredIdx
            } else {
                isAbove = true
            }
        } else if hasReportedVisibility && visibleIndices.isEmpty {
            // Viewing the top masthead/hero: the active paragraph is below the viewport.
            isAbove = false
        } else if let centeredLocatorID,
                  let centeredIdx = orderedLocatorIDs.firstIndex(of: centeredLocatorID) {
            isAbove = activeIdx < centeredIdx
        } else {
            isAbove = true
        }

        return ReaderAudioViewportState(
            isScrolledAway: isScrolledAway,
            shouldShowJumpToPlaying: shouldShow,
            isActiveBlockAboveViewport: isAbove
        )
    }
}
