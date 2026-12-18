import Foundation
import Observation
import ReaderPodCore

/// Private, device-local visit history. No taps, feed impressions, or personalization signals.
@MainActor @Observable
final class RecentlyReadHistory {
    private let database: ReaderPodDatabase?
    private let accountID: @MainActor () -> String?
    private(set) var scope: String
    // A sign-in callback may arrive after auth changed but before the next reconciliation.
    // Do not render or export a stale account’s private rows in that interval.
    var entries: [LocalRecentRead] { isCurrentOwner ? loadedEntries : [] }

    private var loadedEntries: [LocalRecentRead] = [] {
        didSet {
            keys = Set(loadedEntries.map(\.id))
            articleIDs = Set(loadedEntries.map(\.articleID).filter { !$0.isEmpty })
        }
    }
    private var keys: Set<String> = []
    private var articleIDs: Set<String> = []
    private(set) var errorMessage: String?

    init(database: ReaderPodDatabase?, accountID: @escaping @MainActor () -> String?) {
        self.database = database
        self.accountID = accountID
        self.scope = LocalRecentRead.scope(accountID: accountID())
        reload()
    }

    var isCurrentOwner: Bool { !scope.isEmpty && scope == LocalRecentRead.scope(accountID: accountID()) }

    func reconcileAccount() {
        let next = LocalRecentRead.scope(accountID: accountID())
        guard next != scope else { return }
        loadedEntries = []
        scope = next
        reload()
    }

    func invalidate() {
        loadedEntries = []
        scope = ""
        errorMessage = nil
    }

    func reload() {
        guard !scope.isEmpty else { return }
        do {
            loadedEntries = try database?.recentReads(scope: scope) ?? []
            errorMessage = nil
        } catch {
            errorMessage = "Couldn’t load reading history on this device."
        }
    }

    func contains(_ card: DiscoverCardItem) -> Bool {
        guard !keys.isEmpty else { return false }
        if articleIDs.contains(card.articleID) { return true }
        return keys.contains(LocalRecentRead.key(canonicalURL: card.canonicalURL, articleID: card.articleID))
    }

    func matching(_ items: [LibraryItemViewModel]) -> [LocalRecentRead] {
        let ids = Set(items.map { LocalRecentRead.key(canonicalURL: $0.canonicalURL, articleID: $0.articleID) })
        let articles = Set(items.map(\.articleID).filter { !$0.isEmpty })
        return entries.filter { ids.contains($0.id) || articles.contains($0.articleID) }
    }

    @discardableResult
    func record(_ items: [LibraryItemViewModel], at date: Date = .now) -> Bool {
        let visits = items.compactMap { item -> LocalRecentRead? in
            guard !item.isTranscriptItem, !item.articleID.isEmpty || !item.canonicalURL.isEmpty else { return nil }
            let url = URL(string: item.canonicalURL)
            let reusableURL = ["http", "https"].contains(url?.scheme?.lowercased())
                && url?.host != nil && url?.user == nil && url?.password == nil
            let libraryOnly = !reusableURL || item.accessState == .authorizedFull || ReaderPodAppStore.isEmailNewsletterItem(item)
            guard !libraryOnly || !item.articleID.isEmpty else { return nil }
            return LocalRecentRead(
                scope: scope, articleID: item.articleID, canonicalURL: libraryOnly ? "" : item.canonicalURL,
                title: item.title, sourceDomain: item.sourceDomain, authors: item.authors, estimatedMinutes: item.estimatedMinutes,
                requiresLibrary: libraryOnly, readAt: date.timeIntervalSince1970
            )
        }
        guard !visits.isEmpty else { return false }
        return replace([], with: visits)
    }

    @discardableResult
    func replace(_ removed: [LocalRecentRead], with visits: [LocalRecentRead] = []) -> Bool {
        guard isCurrentOwner,
              (removed + visits).allSatisfy({ $0.scope == scope }) else { return false }
        if removed.isEmpty && visits.isEmpty { return true }
        do {
            let ids = Set(removed.map(\.id))
            try database?.recordReads(visits, scope: scope, removing: ids)
            // Apply only the affected rows. Scrolling and feed rendering never touch SQLite.
            var retained = loadedEntries.filter { !ids.contains($0.id) }
            for visit in visits {
                let matching: (LocalRecentRead) -> Bool = { $0.matches(id: visit.id, articleID: visit.articleID) }
                if retained.contains(where: { matching($0) && $0.readAt > visit.readAt }) { continue }
                retained.removeAll(where: matching)
                retained.append(visit)
            }
            loadedEntries = retained.sorted { $0.readAt == $1.readAt ? $0.id < $1.id : $0.readAt > $1.readAt }
            errorMessage = nil
            return true
        } catch {
            errorMessage = "Couldn’t update reading history on this device."
            return false
        }
    }

    func clear() {
        guard isCurrentOwner else { return }
        do {
            try database?.deleteRecentReads(scope: scope)
            loadedEntries = []
            errorMessage = nil
        } catch {
            errorMessage = "Couldn’t clear reading history on this device."
        }
    }
}

@MainActor
extension ReaderPodAppStore {
    /// Called only with actual body blocks reported visible by the reader, never for a card.
    @discardableResult
    func recordVisibleArticle(
        _ item: LibraryItemViewModel, visibleBlocks: [ContentBlock], readerScope: String, at date: Date = .now
    ) -> Bool {
        guard readerScope == readHistory.scope, !item.isTranscriptItem,
              item.importStatus != "queued", item.importStatus != "failed",
              item.accessState == .publicFull || item.accessState == .authorizedFull,
              BodyCompletenessPolicy.resolveEffectiveCompleteness(
                stored: item.bodyCompleteness, accessState: item.accessState, importStatus: item.importStatus,
                blocks: item.blocks, savedVia: item.savedVia.rawValue
              ) == .full,
              visibleBlocks.contains(where: { block in
                  let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                  return !["cover", "image", "video", "divider", "heading"].contains(block.blockType)
                    && block.locatorID != "blk_0001_summary" && !text.isEmpty
                    && !text.hasPrefix("Queued for extraction") && !text.hasPrefix("Extraction failed")
                    && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(text)
              }) else { return false }
        return readHistory.record([item], at: date)
    }

    /// A library item wins, including when a preview has since been saved. Never save on replay.
    func itemForRecentRead(_ visit: LocalRecentRead) -> LibraryItemViewModel? {
        guard visit.scope == readHistory.scope, readHistory.isCurrentOwner else { return nil }
        if let saved = matchingLibraryItem(forCanonicalURL: visit.canonicalURL, articleID: visit.articleID) {
            return saved
        }
        guard !visit.requiresLibrary else { return nil }
        if let card = (liveDiscoverSections.flatMap(\.items) + discoverCatalog.flatMap(\.items)).first(where: {
            visit.matches(id: LocalRecentRead.key(canonicalURL: $0.canonicalURL, articleID: $0.articleID), articleID: $0.articleID)
        }) {
            return makePreviewItem(from: card)
        }
        // The article can outlive the daily catalog. Re-run the normal public extraction path.
        return LibraryItemViewModel(
            id: "preview-recent-\(visit.articleID)", articleID: visit.articleID, sourceType: .web,
            canonicalURL: visit.canonicalURL, sourceDomain: visit.sourceDomain, title: visit.title,
            authors: visit.authors, summary: "", state: .inbox, queueOrder: 0, isPinned: false,
            isFavorite: false, tags: [], note: "", accessState: .partialExtraction, fallbackReason: nil,
            importStatus: "queued", estimatedMinutes: max(1, visit.estimatedMinutes), publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: visit.readAt), progressLocatorID: nil, progressRatio: 0,
            blocks: [], transcriptMetadata: nil, transcriptSegments: [], bodyCompleteness: .empty
        )
    }
}
