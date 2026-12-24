import Foundation
import ReaderPodCore

/// Pure lookahead planner that computes ordered remote-image prefetch batches for articles and lists
/// so images are warm in `RemoteImageCache` before scrolling reaches them.
public enum ImagePrefetchPlanner {
    /// Extracts all distinct image URLs referenced by an article's hero media and body blocks in reading order.
    public static func articleImageEntries(
        blocks: [ContentBlock],
        heroBannerURL: URL? = nil,
        heroVideoPosterURL: URL? = nil,
        canonicalURL: String
    ) -> [(locatorID: String?, request: RemoteImagePrefetchRequest)] {
        let refererURL = ImageRefererPolicy.originReferer(forArticleURLString: canonicalURL)
        var entries: [(locatorID: String?, request: RemoteImagePrefetchRequest)] = []
        var seenURLs: Set<URL> = []

        func appendURL(_ url: URL?, locatorID: String?) {
            guard let url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  seenURLs.insert(url).inserted else {
                return
            }
            entries.append((
                locatorID: locatorID,
                request: RemoteImagePrefetchRequest(
                    url: url,
                    refererURL: refererURL,
                    maxPixelSize: RemoteImageCache.defaultMaxPixelSize
                )
            ))
        }

        appendURL(heroBannerURL, locatorID: nil)
        appendURL(heroVideoPosterURL, locatorID: nil)

        for block in blocks {
            switch block.blockType {
            case "image":
                if let mediaRef = block.mediaRef {
                    appendURL(URL(string: mediaRef), locatorID: block.locatorID)
                }
            case "video":
                if let poster = HeroVideoBlockMetadata.decode(from: block.plainText)?.posterURL {
                    appendURL(URL(string: poster), locatorID: block.locatorID)
                } else {
                    appendURL(URL(string: block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)), locatorID: block.locatorID)
                }
            case "tweet":
                if let payload = EmbeddedTweetPayload.decode(from: block.mediaRef) {
                    if let avatar = payload.avatarURL {
                        appendURL(URL(string: avatar), locatorID: block.locatorID)
                    }
                    for mediaURL in payload.imageURLs {
                        appendURL(URL(string: mediaURL), locatorID: block.locatorID)
                    }
                    if let videoPoster = payload.videoPosterURL {
                        appendURL(URL(string: videoPoster), locatorID: block.locatorID)
                    }
                    if let quoted = payload.quotedTweet {
                        if let quotedAvatar = quoted.avatarURL {
                            appendURL(URL(string: quotedAvatar), locatorID: block.locatorID)
                        }
                        if let quotedCover = quoted.articleCoverURL {
                            appendURL(URL(string: quotedCover), locatorID: block.locatorID)
                        }
                        for quotedMedia in quoted.imageURLs {
                            appendURL(URL(string: quotedMedia), locatorID: block.locatorID)
                        }
                        if let quotedPoster = quoted.videoPosterURL {
                            appendURL(URL(string: quotedPoster), locatorID: block.locatorID)
                        }
                    }
                }
            default:
                break
            }
        }
        return entries
    }

    /// Computes the next batch of article images to warm around the user's current scroll position.
    public static func articleLookaheadRequests(
        blocks: [ContentBlock],
        heroBannerURL: URL? = nil,
        heroVideoPosterURL: URL? = nil,
        canonicalURL: String,
        visibleLocatorIDs: Set<String>,
        aheadCount: Int = 6,
        behindCount: Int = 1
    ) -> [RemoteImagePrefetchRequest] {
        let entries = articleImageEntries(
            blocks: blocks,
            heroBannerURL: heroBannerURL,
            heroVideoPosterURL: heroVideoPosterURL,
            canonicalURL: canonicalURL
        )
        guard !entries.isEmpty else { return [] }

        // On initial open (before visibility reports), warm the hero + first `aheadCount` images immediately.
        guard !visibleLocatorIDs.isEmpty else {
            return Array(entries.prefix(max(1, aheadCount)).map(\.request))
        }

        let blockIndexByLocator: [String: Int] = Dictionary(
            blocks.enumerated().map { ($0.element.locatorID, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let visibleBlockIndices = visibleLocatorIDs.compactMap { blockIndexByLocator[$0] }
        guard let minVisibleBlock = visibleBlockIndices.min(),
              let maxVisibleBlock = visibleBlockIndices.max() else {
            return Array(entries.prefix(max(1, aheadCount)).map(\.request))
        }

        // Partition article images into: currently visible, upcoming ahead, and immediate trailing behind.
        var visibleOrAhead: [RemoteImagePrefetchRequest] = []
        var behind: [RemoteImagePrefetchRequest] = []

        for entry in entries {
            guard let locatorID = entry.locatorID,
                  let blockIdx = blockIndexByLocator[locatorID] else {
                // Hero media sits before block 0.
                if minVisibleBlock <= 2 {
                    visibleOrAhead.append(entry.request)
                }
                continue
            }
            if blockIdx >= minVisibleBlock {
                visibleOrAhead.append(entry.request)
            } else {
                behind.append(entry.request)
            }
        }

        // Keep every currently visible image plus up to `aheadCount` upcoming images beyond the viewport,
        // and up to `behindCount` images just scrolled past so quick back-scrolls never flicker.
        let visibleImageCount = entries.reduce(into: 0) { count, entry in
            if let locatorID = entry.locatorID,
               let idx = blockIndexByLocator[locatorID],
               idx >= minVisibleBlock && idx <= maxVisibleBlock {
                count += 1
            }
        }
        let forwardBudget = max(1, visibleImageCount + max(0, aheadCount))
        var result = Array(visibleOrAhead.prefix(forwardBudget))
        if behindCount > 0 && !behind.isEmpty {
            result.append(contentsOf: behind.suffix(behindCount))
        }
        return result
    }

    /// Computes lookahead cover/thumbnail requests for Feeds & Queue `LibraryItemViewModel` lists.
    public static func libraryListLookaheadRequests(
        items: [LibraryItemViewModel],
        startingAt index: Int,
        lookaheadCount: Int = 10
    ) -> [RemoteImagePrefetchRequest] {
        guard !items.isEmpty, lookaheadCount > 0 else { return [] }
        let start = max(0, min(index, items.count))
        let end = min(items.count, start + lookaheadCount)
        guard start < end else { return [] }

        var requests: [RemoteImagePrefetchRequest] = []
        requests.reserveCapacity(end - start)
        for item in items[start..<end] {
            let referer = ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL)
            switch ArticleEditorialMetadata.rowImageDescriptor(for: item) {
            case .articleArtwork(let url):
                requests.append(RemoteImagePrefetchRequest(url: url, refererURL: referer))
            case .writerPortrait(_, _, _, let avatarURL):
                if let avatarURL {
                    requests.append(RemoteImagePrefetchRequest(url: avatarURL, refererURL: referer))
                }
            case .newsletterSender(_, _, let iconURL):
                if let iconURL {
                    requests.append(RemoteImagePrefetchRequest(url: iconURL, refererURL: referer))
                }
            case .publisherLogo:
                break
            }
        }
        return requests
    }

    /// Computes lookahead cover image requests for Discover cards.
    public static func discoverCardLookaheadRequests(
        cards: [DiscoverCardItem],
        startingAt index: Int,
        lookaheadCount: Int = 10
    ) -> [RemoteImagePrefetchRequest] {
        guard !cards.isEmpty, lookaheadCount > 0 else { return [] }
        let start = max(0, min(index, cards.count))
        let end = min(cards.count, start + lookaheadCount)
        guard start < end else { return [] }

        return cards[start..<end].compactMap { card in
            guard let raw = card.coverImageURL, let url = URL(string: raw) else { return nil }
            return RemoteImagePrefetchRequest(
                url: url,
                refererURL: ImageRefererPolicy.originReferer(forArticleURLString: card.canonicalURL)
            )
        }
    }
}

/// Non-observable, cancellation-aware lookahead prefetch scheduler.
/// Preserves in-flight tasks whose URLs stay inside the sliding lookahead window (preventing
/// scroll ticks from repeatedly cancelling and restarting downloads) and cancels only requests
/// that have moved out of window. Never invalidates SwiftUI view bodies.
@MainActor
public final class ImagePrefetchCoordinator {
    public typealias PrefetchExecutor = @Sendable (RemoteImagePrefetchRequest) async -> Void

    private struct InFlightEntry {
        let token: UInt64
        let task: Task<Void, Never>
    }

    private var inFlightByKey: [String: InFlightEntry] = [:]
    private var nextToken: UInt64 = 0
    private var queuedRequests: [RemoteImagePrefetchRequest] = []
    private var activeMaxConcurrent: Int = 3
    private let executor: PrefetchExecutor

    public init(executor: PrefetchExecutor? = nil) {
        self.executor = executor ?? { request in
            _ = await RemoteImageCache.shared.loadImageOutcome(
                for: request.url,
                refererURL: request.refererURL,
                maxPixelSize: request.maxPixelSize,
                bypassCache: false
            )
        }
    }

    private static func requestKey(for request: RemoteImagePrefetchRequest) -> String {
        "\(request.url.absoluteString)@\(request.maxPixelSize)"
    }

    public func schedule(requests: [RemoteImagePrefetchRequest], maxConcurrent: Int = 3) {
        let adaptiveLimit = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(maxConcurrent, 2) : maxConcurrent
        activeMaxConcurrent = max(1, adaptiveLimit)

        var seenKeys: Set<String> = []
        var desired: [RemoteImagePrefetchRequest] = []
        desired.reserveCapacity(requests.count)
        for request in requests {
            guard !LiveServicesManager.isFirstPartyAPILocation(request.url) else { continue }
            guard RemoteImageCache.shared.memoryImage(for: request.url, maxPixelSize: request.maxPixelSize) == nil else {
                continue
            }
            let key = Self.requestKey(for: request)
            if seenKeys.insert(key).inserted {
                desired.append(request)
            }
        }

        // Cancel only in-flight requests that have fallen outside the active lookahead window.
        for (key, entry) in inFlightByKey where !seenKeys.contains(key) {
            entry.task.cancel()
            inFlightByKey.removeValue(forKey: key)
        }

        // Queue newly entered requests while leaving already in-flight requests undisturbed.
        queuedRequests = desired.filter { inFlightByKey[Self.requestKey(for: $0)] == nil }
        drainQueueIfNeeded()
    }

    private func drainQueueIfNeeded() {
        while inFlightByKey.count < activeMaxConcurrent, !queuedRequests.isEmpty {
            let next = queuedRequests.removeFirst()
            let key = Self.requestKey(for: next)
            guard inFlightByKey[key] == nil else { continue }
            if RemoteImageCache.shared.memoryImage(for: next.url, maxPixelSize: next.maxPixelSize) != nil {
                continue
            }
            nextToken &+= 1
            let token = nextToken
            let runRequest = executor
            let task = Task(priority: .utility) { [weak self] in
                await runRequest(next)
                await MainActor.run { [weak self] in
                    self?.completeInFlight(key: key, token: token)
                }
            }
            inFlightByKey[key] = InFlightEntry(token: token, task: task)
        }
    }

    private func completeInFlight(key: String, token: UInt64) {
        completedTaskCountForTesting += 1
        guard inFlightByKey[key]?.token == token else { return }
        inFlightByKey.removeValue(forKey: key)
        drainQueueIfNeeded()
    }

    var inFlightKeysForTesting: Set<String> {
        Set(inFlightByKey.keys)
    }

    private(set) var completedTaskCountForTesting: Int = 0

    public func scheduleLibraryLookahead(
        items: [LibraryItemViewModel],
        currentItemID: String? = nil,
        lookaheadCount: Int = 10
    ) {
        let startIndex: Int
        if let currentItemID, let idx = items.firstIndex(where: { $0.id == currentItemID }) {
            startIndex = idx + 1
        } else {
            startIndex = 0
        }
        let requests = ImagePrefetchPlanner.libraryListLookaheadRequests(
            items: items,
            startingAt: startIndex,
            lookaheadCount: lookaheadCount
        )
        schedule(requests: requests)
    }

    public func scheduleDiscoverLookahead(
        cards: [DiscoverCardItem],
        currentCardID: String? = nil,
        lookaheadCount: Int = 10
    ) {
        let startIndex: Int
        if let currentCardID, let idx = cards.firstIndex(where: { $0.id == currentCardID }) {
            startIndex = idx + 1
        } else {
            startIndex = 0
        }
        let requests = ImagePrefetchPlanner.discoverCardLookaheadRequests(
            cards: cards,
            startingAt: startIndex,
            lookaheadCount: lookaheadCount
        )
        schedule(requests: requests)
    }

    public func reset() {
        for entry in inFlightByKey.values {
            entry.task.cancel()
        }
        inFlightByKey.removeAll()
        queuedRequests.removeAll()
    }
}
