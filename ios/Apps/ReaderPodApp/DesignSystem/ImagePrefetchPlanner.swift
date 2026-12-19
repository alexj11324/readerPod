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
/// Deduplicates requests already warm in `RemoteImageCache` and never invalidates SwiftUI view bodies.
@MainActor
public final class ImagePrefetchCoordinator {
    private var activeTask: Task<Void, Never>?
    private var lastSignature: String = ""

    public init() {}

    public func schedule(requests: [RemoteImagePrefetchRequest], maxConcurrent: Int = 3) {
        let pending = requests.filter {
            !LiveServicesManager.isFirstPartyAPILocation($0.url)
                && RemoteImageCache.shared.memoryImage(for: $0.url, maxPixelSize: $0.maxPixelSize) == nil
        }
        guard !pending.isEmpty else { return }
        let signature = pending.map { "\($0.url.absoluteString)@\($0.maxPixelSize)" }.joined(separator: "|")
        guard signature != lastSignature else { return }
        lastSignature = signature
        activeTask?.cancel()
        activeTask = Task(priority: .utility) {
            await RemoteImageCache.shared.prefetch(pending, maxConcurrent: maxConcurrent)
        }
    }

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
        activeTask?.cancel()
        activeTask = nil
        lastSignature = ""
    }
}
