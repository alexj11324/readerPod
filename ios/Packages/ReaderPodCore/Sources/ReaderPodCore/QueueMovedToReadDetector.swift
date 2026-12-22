import Foundation

/// Tracks a Queue item opened from the `Unread` segment so returning to Queue can
/// detect when the article crossed the read threshold (`>= 0.95`) and moved to `Read`.
public struct QueueOpenedArticleSession: Equatable, Hashable, Sendable {
    public let itemID: String
    public let openedFromUnreadSegment: Bool
    public let initialProgressRatio: Double

    public init(
        itemID: String,
        openedFromUnreadSegment: Bool,
        initialProgressRatio: Double
    ) {
        self.itemID = itemID
        self.openedFromUnreadSegment = openedFromUnreadSegment
        self.initialProgressRatio = initialProgressRatio
    }
}

/// Pure, deterministic detector for Queue Option A's `"Moved to Read · View"` toast.
public enum QueueMovedToReadDetector: Sendable {
    public static let readProgressThreshold: Double = 0.95

    /// Begins tracking an opened Queue item ONLY when opened from the `Unread` segment
    /// while still unread (`initialProgressRatio < 0.95`). Returns `nil` otherwise.
    public static func beginSession(
        itemID: String,
        openedFromUnreadSegment: Bool,
        initialProgressRatio: Double
    ) -> QueueOpenedArticleSession? {
        guard openedFromUnreadSegment,
              initialProgressRatio.isFinite,
              initialProgressRatio < readProgressThreshold else {
            return nil
        }
        return QueueOpenedArticleSession(
            itemID: itemID,
            openedFromUnreadSegment: openedFromUnreadSegment,
            initialProgressRatio: initialProgressRatio
        )
    }

    /// Evaluates whether returning to Queue (or completing an article in iPad split view)
    /// should present the `"Moved to Read · View"` toast.
    ///
    /// Triggers ONLY when:
    /// 1. The article was opened from `Unread` with `initialProgressRatio < 0.95`.
    /// 2. The user is still viewing the `Unread` segment.
    /// 3. The item still exists in `.queue` (not archived, moved to inbox, or deleted).
    /// 4. The item's latest `progressRatio` is finite and `>= 0.95`.
    public static func shouldShowMovedToReadToast(
        session: QueueOpenedArticleSession?,
        currentSegmentIsUnread: Bool,
        latestState: LibraryState?,
        latestProgressRatio: Double?
    ) -> Bool {
        guard let session,
              session.openedFromUnreadSegment,
              session.initialProgressRatio.isFinite,
              session.initialProgressRatio < readProgressThreshold,
              currentSegmentIsUnread,
              latestState == .queue,
              let latestProgressRatio,
              latestProgressRatio.isFinite,
              latestProgressRatio >= readProgressThreshold else {
            return false
        }
        return true
    }
}
