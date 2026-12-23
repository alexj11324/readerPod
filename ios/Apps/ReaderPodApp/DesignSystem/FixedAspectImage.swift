import CryptoKit
#if canImport(ImageIO)
import ImageIO
#endif
import os
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
/// Lightweight disk-persisted `URL -> CGSize` pixel-dimension cache with bounded LRU eviction
/// (`~2,000` entries), synchronous lock-backed in-memory lookup for Frame-0 layout and pre-measurement,
/// and debounced off-MainActor atomic JSON persistence.
public final class ImageAspectRatioCache: Sendable {
    public static let shared = ImageAspectRatioCache()
    public static let defaultMaxEntries = 2_000

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "ImageAspectRatioCache")

    fileprivate struct Entry: Codable, Sendable, Equatable {
        var width: Double
        var height: Double
        var lastAccessTick: UInt64
    }

    fileprivate struct DiskEnvelope: Codable, Sendable {
        var schemaVersion: Int
        var nextTick: UInt64
        var entries: [String: Entry]
    }

    private struct State: Sendable {
        var entries: [String: Entry]
        var nextTick: UInt64
        var dirtyGeneration: UInt64
    }

    private actor PersistenceActor {
        private let fileURL: URL
        private let debounceDuration: Duration
        private var pendingEnvelope: DiskEnvelope?
        private var latestScheduledGeneration: UInt64 = 0
        private var writtenGeneration: UInt64 = 0
        private var debounceTask: Task<Void, Never>?
        private(set) var writeCount: Int = 0
        private(set) var lastWriteWasOffMainThread: Bool = false

        init(fileURL: URL, debounceDuration: Duration) {
            self.fileURL = fileURL
            self.debounceDuration = debounceDuration
        }

        func scheduleWrite(_ envelope: DiskEnvelope, generation: UInt64) {
            guard generation > writtenGeneration, generation >= latestScheduledGeneration else { return }
            latestScheduledGeneration = generation
            pendingEnvelope = envelope
            debounceTask?.cancel()
            let delay = debounceDuration
            debounceTask = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self.writePendingNow()
            }
        }

        func flushNow(_ latestEnvelope: DiskEnvelope?, generation: UInt64) {
            if let latestEnvelope, generation >= latestScheduledGeneration {
                latestScheduledGeneration = generation
                pendingEnvelope = latestEnvelope
            }
            debounceTask?.cancel()
            debounceTask = nil
            writePendingNow()
        }

        func clearDiskFile(generation: UInt64) {
            latestScheduledGeneration = generation
            writtenGeneration = generation
            pendingEnvelope = nil
            debounceTask?.cancel()
            debounceTask = nil
            try? FileManager.default.removeItem(at: fileURL)
        }

        func testingMetrics() -> (writes: Int, lastWriteOffMain: Bool) {
            (writeCount, lastWriteWasOffMainThread)
        }

        private func writePendingNow() {
            guard let envelope = pendingEnvelope else { return }
            pendingEnvelope = nil
            writtenGeneration = max(writtenGeneration, latestScheduledGeneration)
            lastWriteWasOffMainThread = (pthread_main_np() == 0)
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(envelope)
                try data.write(to: fileURL, options: .atomic)
                writeCount += 1
            } catch {
                ImageAspectRatioCache.logger.error(
                    "Failed to persist ImageAspectRatioCache: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private static var defaultFileURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("image_aspect_ratios_v1.json", isDirectory: false)
    }

    private let maxEntries: Int
    private let stateLock: OSAllocatedUnfairLock<State>
    private let persistenceActor: PersistenceActor

    public init(
        fileURL: URL? = nil,
        maxEntries: Int = ImageAspectRatioCache.defaultMaxEntries,
        debounceInterval: Duration = .milliseconds(750)
    ) {
        let resolvedURL = fileURL ?? Self.defaultFileURL
        let cap = max(1, maxEntries)
        self.maxEntries = cap
        self.persistenceActor = PersistenceActor(fileURL: resolvedURL, debounceDuration: debounceInterval)

        var initialEntries: [String: Entry] = [:]
        var initialTick: UInt64 = 0
        if let data = try? Data(contentsOf: resolvedURL),
           let decoded = try? JSONDecoder().decode(DiskEnvelope.self, from: data) {
            var valid = decoded.entries.filter {
                $0.value.width.isFinite && $0.value.height.isFinite && $0.value.width > 0 && $0.value.height > 0
            }
            if valid.count > cap {
                let kept = valid.sorted { $0.value.lastAccessTick > $1.value.lastAccessTick }.prefix(cap)
                valid = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
            }
            initialEntries = valid
            initialTick = max(decoded.nextTick, valid.values.map(\.lastAccessTick).max() ?? 0)
        }
        self.stateLock = OSAllocatedUnfairLock(
            initialState: State(entries: initialEntries, nextTick: initialTick, dirtyGeneration: 0)
        )
    }

    /// Synchronous O(1) in-memory lookup safe for `@MainActor` Frame-0 `View.body` and pre-measurement.
    public func pixelSize(for url: URL) -> CGSize? {
        let key = url.absoluteString
        guard !key.isEmpty else { return nil }
        return stateLock.withLock { state in
            guard var entry = state.entries[key], entry.width > 0, entry.height > 0 else {
                return nil
            }
            state.nextTick &+= 1
            entry.lastAccessTick = state.nextTick
            state.entries[key] = entry
            return CGSize(width: entry.width, height: entry.height)
        }
    }

    /// Returns cached `width / height` aspect ratio if dimensions are known.
    public func aspectRatio(for url: URL) -> CGFloat? {
        guard let size = pixelSize(for: url), size.height > 0 else { return nil }
        let ratio = size.width / size.height
        return (ratio.isFinite && ratio > 0) ? ratio : nil
    }

    /// Exact Frame-0 natural-fit height `min(maxHeight, contentWidth * h / w)` matching
    /// `NaturalFitRemoteImage`'s `.resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight:)`.
    public func fittedHeight(for url: URL, contentWidth: CGFloat, maxHeight: CGFloat) -> CGFloat? {
        guard contentWidth.isFinite, contentWidth > 0,
              maxHeight.isFinite, maxHeight > 0,
              let size = pixelSize(for: url),
              size.width > 0, size.height > 0 else {
            return nil
        }
        let naturalHeight = contentWidth * (size.height / size.width)
        guard naturalHeight.isFinite, naturalHeight > 0 else { return nil }
        return min(maxHeight, naturalHeight)
    }

    /// Records decoded pixel dimensions in memory immediately and schedules a debounced background disk write.
    public func record(pixelSize: CGSize, for url: URL) {
        let width = Double(pixelSize.width)
        let height = Double(pixelSize.height)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return }
        let key = url.absoluteString
        guard !key.isEmpty else { return }

        let scheduled: (envelope: DiskEnvelope, generation: UInt64)? = stateLock.withLock { state in
            state.nextTick &+= 1
            let tick = state.nextTick

            if var existing = state.entries[key], existing.width > 0, existing.height > 0 {
                let sameDimensions = abs(existing.width - width) < 0.5 && abs(existing.height - height) < 0.5
                let existingArea = existing.width * existing.height
                let incomingArea = width * height
                let existingRatio = existing.width / existing.height
                let incomingRatio = width / height
                let sameAspectWithinRounding = abs(existingRatio - incomingRatio) / max(existingRatio, 0.0001) < 0.02
                if sameDimensions || (existingArea >= incomingArea && sameAspectWithinRounding) {
                    existing.lastAccessTick = tick
                    state.entries[key] = existing
                    return nil
                }
            }

            state.entries[key] = Entry(width: width, height: height, lastAccessTick: tick)
            while state.entries.count > maxEntries {
                guard let oldest = state.entries.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick }) else {
                    break
                }
                state.entries.removeValue(forKey: oldest.key)
            }
            state.dirtyGeneration &+= 1
            return (
                DiskEnvelope(schemaVersion: 1, nextTick: state.nextTick, entries: state.entries),
                state.dirtyGeneration
            )
        }

        if let scheduled {
            let actor = persistenceActor
            Task {
                await actor.scheduleWrite(scheduled.envelope, generation: scheduled.generation)
            }
        }
    }

    /// Flushes any pending debounced disk write immediately off-MainActor.
    public func flushPendingPersistence() async {
        let snapshot: (envelope: DiskEnvelope?, generation: UInt64) = stateLock.withLock { state in
            guard state.dirtyGeneration > 0 else { return (nil, 0) }
            state.dirtyGeneration &+= 1
            return (
                DiskEnvelope(schemaVersion: 1, nextTick: state.nextTick, entries: state.entries),
                state.dirtyGeneration
            )
        }
        await persistenceActor.flushNow(snapshot.envelope, generation: snapshot.generation)
    }

    public func clearAll() async {
        let clearGen: UInt64 = stateLock.withLock { state in
            state.entries.removeAll()
            state.dirtyGeneration &+= 1
            return state.dirtyGeneration
        }
        await persistenceActor.clearDiskFile(generation: clearGen)
    }

    func persistedWriteMetricsForTesting() async -> (writes: Int, lastWriteOffMain: Bool) {
        await persistenceActor.testingMetrics()
    }
}

/// Descriptor for a single background image lookahead prefetch request.
public struct RemoteImagePrefetchRequest: Hashable, Sendable {
    public let url: URL
    public let refererURL: URL?
    public let maxPixelSize: Int

    public init(
        url: URL,
        refererURL: URL? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) {
        self.url = url
        self.refererURL = refererURL
        self.maxPixelSize = maxPixelSize
    }
}

/// Industry-standard two-tier (Memory `NSCache` + Persistent Disk) remote image cache with
/// strictly memory-only synchronous lookup for Frame-0 rendering, in-flight request deduplication,
/// and off-MainActor disk reads + ImageIO downsampling (`CGImageSourceCreateThumbnailAtIndex`).
public final class RemoteImageCache: @unchecked Sendable {
    public static let shared = RemoteImageCache()

    public struct ImageLoadOutcome: Sendable {
        public let image: UIImage?
        public let cacheSource: ReliabilityCacheHit
        public let errorCategory: ReliabilityErrorCategory?
        public let detailedErrorCategory: FeedRefreshErrorCategory?
        public let httpStatus: Int?
        public let usedArticleReferer: Bool
        public let retriedWithReferer: Bool

        public init(
            image: UIImage?,
            cacheSource: ReliabilityCacheHit,
            errorCategory: ReliabilityErrorCategory?,
            detailedErrorCategory: FeedRefreshErrorCategory? = nil,
            httpStatus: Int? = nil,
            usedArticleReferer: Bool = false,
            retriedWithReferer: Bool = false
        ) {
            self.image = image
            self.cacheSource = cacheSource
            self.errorCategory = errorCategory
            self.detailedErrorCategory = detailedErrorCategory
            self.httpStatus = httpStatus
            self.usedArticleReferer = usedArticleReferer
            self.retriedWithReferer = retriedWithReferer
        }
    }

    /// Swift-native reference key wrapper for `NSCache` (avoids legacy `NSString` ObjC bridging).
    private final class CacheKeyBox: NSObject {
        let rawValue: String

        init(_ rawValue: String) {
            self.rawValue = rawValue
        }

        override var hash: Int {
            rawValue.hashValue
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? CacheKeyBox else { return false }
            return rawValue == other.rawValue
        }
    }

    private struct InFlightEntry {
        let task: Task<ImageLoadOutcome, Never>
        var waiterCount: Int
    }

    private let maxMemoryCount = 150
    private let maxMemoryBytes = 80 * 1024 * 1024 // 80 MB
    private let maxDiskBytes: Int64 = 250 * 1024 * 1024 // 250 MB
    private let diskPruneTargetBytes: Int64 = 200 * 1024 * 1024 // 200 MB
    public static let defaultMaxPixelSize = 1600

    private let lock = OSAllocatedUnfairLock()
    private let diskMetaLock = OSAllocatedUnfairLock()
    private let memoryCache = NSCache<CacheKeyBox, UIImage>()
    private var inFlightTasks: [String: InFlightEntry] = [:]
    private var diskWriteCount: Int = 0
    private var didEnsureDiskDirectory: Bool = false

    private let diskDirectory: URL
    private let session: URLSession
    private var memoryWarningObserver: Any?

    init(diskDirectory: URL? = nil) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.diskDirectory = diskDirectory ?? caches
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("remote_images_v1", isDirectory: true)

        memoryCache.countLimit = maxMemoryCount
        memoryCache.totalCostLimit = maxMemoryBytes

        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: config)

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearMemoryCache()
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Evicts all in-memory images (e.g., on memory pressure) while preserving persistent disk cache.
    public func clearMemoryCache() {
        memoryCache.removeAllObjects()
    }

    /// Seeds the Tier-1 memory cache directly for instant Frame-0 rendering and deterministic tests.
    public func seedMemoryCache(
        _ image: UIImage,
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) {
        storeInMemory(image, forKey: memoryCacheKey(for: url, maxPixelSize: maxPixelSize))
        ImageAspectRatioCache.shared.record(pixelSize: Self.pixelDimensions(of: image), for: url)
    }

    static func pixelDimensions(of image: UIImage) -> CGSize {
        let scale = image.scale > 0 ? image.scale : 1
        let width = image.size.width * scale
        let height = image.size.height * scale
        if width > 0, height > 0 {
            return CGSize(width: width, height: height)
        }
        if let cgImage = image.cgImage, cgImage.width > 0, cgImage.height > 0 {
            return CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        }
        return .zero
    }

    /// Synchronous Tier-1 memory-only (`NSCache`) lookup for instant Frame-0 rendering.
    /// Never performs disk I/O or image decoding on the caller's thread.
    /// Sized keys prevent low-resolution card thumbnails from colliding with full-screen lightbox renders.
    public func memoryImage(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) -> UIImage? {
        guard !LiveServicesManager.isFirstPartyAPILocation(url) else { return nil }
        let exactKey = memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
        if let exact = memoryCache.object(forKey: CacheKeyBox(exactKey)) {
            return exact
        }
        // Smaller thumbnails may safely reuse an already-decoded default-resolution image,
        // whereas higher-resolution requests (e.g. 2400px lightbox) never fall back to smaller thumbnails.
        if maxPixelSize < Self.defaultMaxPixelSize {
            let defaultKey = memoryCacheKey(for: url, maxPixelSize: Self.defaultMaxPixelSize)
            return memoryCache.object(forKey: CacheKeyBox(defaultKey))
        }
        return nil
    }

    /// Synchronous Tier-1 memory lookup that also falls back to `defaultMaxPixelSize` for
    /// higher-resolution callers (e.g. 2400px lightbox reusing an already-decoded 1600px inline image
    /// on Frame 0 while the HD decode finishes in the background).
    public func bestAvailableMemoryImage(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) -> UIImage? {
        if let exact = memoryImage(for: url, maxPixelSize: maxPixelSize) {
            return exact
        }
        if maxPixelSize > Self.defaultMaxPixelSize {
            return memoryImage(for: url, maxPixelSize: Self.defaultMaxPixelSize)
        }
        return nil
    }

    /// Bounded, deduplicated lookahead prefetch that warms Tier-1 memory & Tier-2 disk cache
    /// before scrolling brings upcoming images into the viewport. Shares `inFlightTasks` with
    /// on-screen `CachedRemoteImage` views so zero duplicate network requests are issued.
    public func prefetch(
        _ requests: [RemoteImagePrefetchRequest],
        maxConcurrent: Int = 3
    ) async {
        guard !requests.isEmpty, !Task.isCancelled else { return }
        var seen: Set<RemoteImagePrefetchRequest> = []
        var pending: [RemoteImagePrefetchRequest] = []
        pending.reserveCapacity(requests.count)
        for request in requests where seen.insert(request).inserted {
            guard !LiveServicesManager.isFirstPartyAPILocation(request.url) else { continue }
            guard memoryImage(for: request.url, maxPixelSize: request.maxPixelSize) == nil else { continue }
            pending.append(request)
        }
        guard !pending.isEmpty else { return }

        let adaptiveLimit = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(maxConcurrent, 2) : maxConcurrent
        let concurrencyLimit = max(1, min(adaptiveLimit, pending.count))
        var nextIndex = 0

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<concurrencyLimit {
                let request = pending[nextIndex]
                nextIndex += 1
                group.addTask(priority: .utility) { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    _ = await self.loadImageOutcome(
                        for: request.url,
                        refererURL: request.refererURL,
                        maxPixelSize: request.maxPixelSize,
                        bypassCache: false
                    )
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled, nextIndex < pending.count else { continue }
                let request = pending[nextIndex]
                nextIndex += 1
                group.addTask(priority: .utility) { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    _ = await self.loadImageOutcome(
                        for: request.url,
                        refererURL: request.refererURL,
                        maxPixelSize: request.maxPixelSize,
                        bypassCache: false
                    )
                }
            }
        }
    }

    /// Strictly memory-only synchronous cache lookup (`NSCache`) safe for SwiftUI `init`/`body`.
    /// Disk reads and ImageIO downsampling are performed asynchronously off MainActor via `image(for:)`.
    public func cachedImage(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) -> UIImage? {
        memoryImage(for: url, maxPixelSize: maxPixelSize)
    }

    // Publisher icons have a separate logical key. A URL previously loaded by the general
    // image path (with different redirect/credential rules) cannot prime this cache.
    func cachedPublisherIcon(for domain: String) -> UIImage? {
        memoryCache.object(forKey: CacheKeyBox(cacheKey(for: "publisher-icon:" + domain)))
    }

    @concurrent
    func readPublisherIcon(for domain: String) async -> UIImage? {
        let key = cacheKey(for: "publisher-icon:" + domain)
        return cachedPublisherIcon(for: domain)
            ?? loadDiskImage(diskKey: key, memoryKey: key, maxPixelSize: 128)
    }

    @concurrent
    func storePublisherIcon(_ data: Data, for domain: String) async -> UIImage? {
        let key = cacheKey(for: "publisher-icon:" + domain)
        guard let image = Self.decodeDownsampledImage(from: data, maxPixelSize: 128) else { return nil }
        store(data, image: image, diskKey: key, memoryKey: key)
        return image
    }

    /// Loads an image through Memory -> Disk -> Network with waiter-aware cancellation,
    /// signal-driven article-origin `Referer`, and off-MainActor ImageIO downsampling.
    public func image(
        for url: URL,
        refererURL: URL? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize,
        bypassCache: Bool = false
    ) async -> UIImage? {
        await loadImageOutcome(
            for: url,
            refererURL: refererURL,
            maxPixelSize: maxPixelSize,
            bypassCache: bypassCache
        ).image
    }

    /// Loads an image and returns structured cache-tier / honest error-category metadata.
    public func loadImageOutcome(
        for url: URL,
        refererURL: URL? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize,
        bypassCache: Bool = false
    ) async -> ImageLoadOutcome {
        if LiveServicesManager.isFirstPartyAPILocation(url) {
            let signedOutcome = await loadSignedArtwork(url: url, maxPixelSize: maxPixelSize)
            if let img = signedOutcome.image {
                ImageAspectRatioCache.shared.record(pixelSize: Self.pixelDimensions(of: img), for: url)
            }
            return signedOutcome
        }
        if !bypassCache, let mem = memoryImage(for: url, maxPixelSize: maxPixelSize) {
            ImageAspectRatioCache.shared.record(pixelSize: Self.pixelDimensions(of: mem), for: url)
            return ImageLoadOutcome(image: mem, cacheSource: .memory, errorCategory: nil)
        }

        let diskKey = cacheKey(for: url)
        let memKey = memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
        let inFlightKey = bypassCache ? "\(memKey)#retry-\(UUID().uuidString)" : memKey
        let task = acquireInFlightTask(
            for: url,
            refererURL: refererURL,
            diskKey: diskKey,
            memoryKey: memKey,
            inFlightKey: inFlightKey,
            maxPixelSize: maxPixelSize,
            bypassCache: bypassCache
        )
        let releaseOnce = OSAllocatedUnfairLock<Bool>(initialState: false)
        return await withTaskCancellationHandler {
            defer {
                if releaseOnce.withLock({ released in
                    guard !released else { return false }
                    released = true
                    return true
                }) {
                    releaseWaiter(forKey: inFlightKey, cancelIfLast: false)
                }
            }
            return await task.value
        } onCancel: {
            if releaseOnce.withLock({ released in
                guard !released else { return false }
                released = true
                return true
            }) {
                releaseWaiter(forKey: inFlightKey, cancelIfLast: true)
            }
        }
    }

    private func acquireInFlightTask(
        for url: URL,
        refererURL: URL?,
        diskKey: String,
        memoryKey: String,
        inFlightKey: String,
        maxPixelSize: Int,
        bypassCache: Bool
    ) -> Task<ImageLoadOutcome, Never> {
        lock.lock()
        defer { lock.unlock() }
        if var existing = inFlightTasks[inFlightKey], !existing.task.isCancelled {
            existing.waiterCount += 1
            inFlightTasks[inFlightKey] = existing
            return existing.task
        }
        // detached-justification: offload disk cache read, network fetch, and ImageIO downsampling strictly off MainActor;
        // cooperative cancellation is driven by `releaseWaiter(forKey:cancelIfLast:)` when the final waiter cancels.
        let newTask = Task.detached(priority: .userInitiated) { [weak self] () -> ImageLoadOutcome in
            guard let self else {
                return ImageLoadOutcome(
                    image: nil,
                    cacheSource: .none,
                    errorCategory: .cancelled,
                    detailedErrorCategory: .cancelled
                )
            }
            defer { self.clearInFlightTask(forKey: inFlightKey) }
            return await self.loadFromDiskOrNetwork(
                url: url,
                refererURL: refererURL,
                diskKey: diskKey,
                memoryKey: memoryKey,
                maxPixelSize: maxPixelSize,
                bypassCache: bypassCache
            )
        }
        inFlightTasks[inFlightKey] = InFlightEntry(task: newTask, waiterCount: 1)
        return newTask
    }

    private func releaseWaiter(forKey key: String, cancelIfLast: Bool) {
        var taskToCancel: Task<ImageLoadOutcome, Never>?
        lock.lock()
        if var entry = inFlightTasks[key] {
            entry.waiterCount = max(0, entry.waiterCount - 1)
            if entry.waiterCount == 0 && cancelIfLast {
                taskToCancel = entry.task
                inFlightTasks.removeValue(forKey: key)
            } else {
                inFlightTasks[key] = entry
            }
        }
        lock.unlock()
        taskToCancel?.cancel()
    }

    private func clearInFlightTask(forKey key: String) {
        lock.lock()
        inFlightTasks.removeValue(forKey: key)
        lock.unlock()
    }

    private static let imageUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1 ReaderPod/1.0 (+https://getreaderpod.app)"

    private func makeImageRequest(
        fetchURL: URL,
        refererURL: URL?,
        bypassCache: Bool
    ) -> URLRequest {
        var request = URLRequest(
            url: fetchURL,
            cachePolicy: bypassCache ? .reloadIgnoringLocalCacheData : .returnCacheDataElseLoad,
            timeoutInterval: 15
        )
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue(Self.imageUserAgent, forHTTPHeaderField: "User-Agent")
        if let refererURL {
            request.setValue(refererURL.absoluteString, forHTTPHeaderField: "Referer")
        }
        return request
    }

    private func loadSignedArtwork(url: URL, maxPixelSize: Int) async -> ImageLoadOutcome {
        do {
            guard let lease = await LiveServicesManager.productReadLease else {
                throw URLError(.userAuthenticationRequired)
            }
            let request = makeImageRequest(fetchURL: url, refererURL: nil, bypassCache: true)
            let (data, response) = try await LiveServicesManager.dataForProductRead(request, purpose: .artwork)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  http.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("image/") == true,
                  let image = Self.decodeDownsampledImage(from: data, maxPixelSize: maxPixelSize),
                  await LiveServicesManager.productReadLease == lease, !Task.isCancelled else {
                throw URLError(.badServerResponse)
            }
            return .init(image: image, cacheSource: .network, errorCategory: nil, httpStatus: http.statusCode)
        } catch {
            return .init(image: nil, cacheSource: .network,
                         errorCategory: ReliabilityErrorCategory.classify(error),
                         detailedErrorCategory: FeedRefreshErrorCategory.classify(error))
        }
    }

    private func loadFromDiskOrNetwork(
        url: URL,
        refererURL: URL?,
        diskKey: String,
        memoryKey: String,
        maxPixelSize: Int,
        bypassCache: Bool
    ) async -> ImageLoadOutcome {
        if Task.isCancelled {
            return ImageLoadOutcome(image: nil, cacheSource: .none, errorCategory: .cancelled, detailedErrorCategory: .cancelled)
        }

        if !bypassCache, let image = loadDiskImage(diskKey: diskKey, memoryKey: memoryKey, maxPixelSize: maxPixelSize) {
            ImageAspectRatioCache.shared.record(pixelSize: Self.pixelDimensions(of: image), for: url)
            return ImageLoadOutcome(image: image, cacheSource: .disk, errorCategory: nil)
        }

        // Upgrade plain http:// image URLs to https:// defensively so iOS ATS never blocks legacy covers.
        let fetchURL: URL = {
            if url.scheme?.lowercased() == "http",
               var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                comps.scheme = "https"
                if let upgraded = comps.url {
                    return upgraded
                }
            }
            return url
        }()

        var activeReferer = refererURL
        var usedArticleReferer = (refererURL != nil)
        var retriedWithReferer = false
        var terminalDirectOutcome: ImageLoadOutcome?
        var shouldAttemptEdgeProxy = false

        for attempt in 0...1 {
            if Task.isCancelled {
                return ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: .cancelled,
                    detailedErrorCategory: .cancelled,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
            }
            let request = makeImageRequest(
                fetchURL: fetchURL,
                refererURL: activeReferer,
                bypassCache: bypassCache || attempt > 0
            )
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                let relCat = ReliabilityErrorCategory.classify(error)
                let detCat = FeedRefreshErrorCategory.classify(error)
                terminalDirectOutcome = ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: relCat,
                    detailedErrorCategory: detCat,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
                // Only rescue via Edge proxy on timeouts or upstream network/TLS drops — never when device is offline or cancelled.
                shouldAttemptEdgeProxy = (detCat != .offline && detCat != .cancelled)
                break
            }

            guard let http = response as? HTTPURLResponse else {
                terminalDirectOutcome = ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: .network,
                    detailedErrorCategory: .unknown,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
                shouldAttemptEdgeProxy = true
                break
            }

            if !(200...299).contains(http.statusCode) {
                // Signal-driven hotlink recovery (e.g. cdnfile.sspai.com 403 -> retry once with origin Referer).
                if attempt == 0,
                   let retryRef = ImageRefererPolicy.retryRefererCandidate(
                       httpStatus: http.statusCode,
                       imageURL: fetchURL,
                       articleReferer: refererURL,
                       alreadySentReferer: activeReferer
                   ) {
                    activeReferer = retryRef
                    usedArticleReferer = true
                    retriedWithReferer = true
                    continue
                }
                terminalDirectOutcome = ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: ReliabilityErrorCategory.fromHTTPStatus(http.statusCode),
                    detailedErrorCategory: FeedRefreshErrorCategory.fromHTTPStatus(http.statusCode),
                    httpStatus: http.statusCode,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
                shouldAttemptEdgeProxy = (http.statusCode == 403 || http.statusCode == 401)
                break
            }

            let contentType = http.value(forHTTPHeaderField: "Content-Type")
            guard ImageRefererPolicy.isAcceptableImageMIME(contentType) else {
                terminalDirectOutcome = ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: .invalidMIME,
                    detailedErrorCategory: .invalidMIME,
                    httpStatus: http.statusCode,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
                shouldAttemptEdgeProxy = true
                break
            }

            guard !Task.isCancelled else {
                return ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: .cancelled,
                    detailedErrorCategory: .cancelled,
                    httpStatus: http.statusCode,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
            }

            guard let image = Self.decodeDownsampledImage(from: data, maxPixelSize: maxPixelSize) else {
                return ImageLoadOutcome(
                    image: nil,
                    cacheSource: .network,
                    errorCategory: .decodeFailed,
                    detailedErrorCategory: .decodeFailed,
                    httpStatus: http.statusCode,
                    usedArticleReferer: usedArticleReferer,
                    retriedWithReferer: retriedWithReferer
                )
            }

            store(data, image: image, diskKey: diskKey, memoryKey: memoryKey)
            let decodedPixels = Self.pixelDimensions(of: image)
            ImageAspectRatioCache.shared.record(pixelSize: decodedPixels, for: url)
            if fetchURL != url {
                ImageAspectRatioCache.shared.record(pixelSize: decodedPixels, for: fetchURL)
            }
            return ImageLoadOutcome(
                image: image,
                cacheSource: .network,
                errorCategory: nil,
                detailedErrorCategory: nil,
                httpStatus: http.statusCode,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: retriedWithReferer
            )
        }

        // Defense-in-depth fallback: ONLY after direct fetch + Referer retry fail with 403/401/timeout/invalidMIME,
        // attempt a single authenticated Edge media proxy fetch (`GET /v1/media/image?url=...&ref=...`).
        if shouldAttemptEdgeProxy,
           !Task.isCancelled,
           let rescued = await loadViaEdgeMediaProxy(
               imageURL: fetchURL,
               refererURL: activeReferer ?? refererURL,
               diskKey: diskKey,
               memoryKey: memoryKey,
               maxPixelSize: maxPixelSize,
               usedArticleReferer: usedArticleReferer
           ) {
            if let img = rescued.image {
                let decodedPixels = Self.pixelDimensions(of: img)
                ImageAspectRatioCache.shared.record(pixelSize: decodedPixels, for: url)
                if fetchURL != url {
                    ImageAspectRatioCache.shared.record(pixelSize: decodedPixels, for: fetchURL)
                }
            }
            return rescued
        }

        return terminalDirectOutcome ?? ImageLoadOutcome(
            image: nil,
            cacheSource: .network,
            errorCategory: .unknown,
            detailedErrorCategory: .unknown,
            usedArticleReferer: usedArticleReferer,
            retriedWithReferer: retriedWithReferer
        )
    }

    /// Single-attempt authenticated Edge image proxy fallback (`GET /v1/media/image?url=<encoded>&ref=<encoded>`)
    /// routed through `LiveServicesManager.dataForProductRead(..., purpose: .artwork)` (AGENTS.md D6 compliant).
    private func loadViaEdgeMediaProxy(
        imageURL: URL,
        refererURL: URL?,
        diskKey: String,
        memoryKey: String,
        maxPixelSize: Int,
        usedArticleReferer: Bool
    ) async -> ImageLoadOutcome? {
        guard !Task.isCancelled,
              !LiveServicesManager.isFirstPartyAPILocation(imageURL),
              let lease = await LiveServicesManager.productReadLease else {
            return nil
        }
        guard let endpoint = LiveServicesManager.v1Endpoint("media/image"),
              var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var queryItems = [URLQueryItem(name: "url", value: imageURL.absoluteString)]
        if let ref = refererURL ?? ImageRefererPolicy.apexOriginFallback(forImageURL: imageURL) {
            queryItems.append(URLQueryItem(name: "ref", value: ref.absoluteString))
        }
        comps.queryItems = queryItems
        guard let proxyURL = comps.url else { return nil }

        var request = URLRequest(url: proxyURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 16)
        request.httpMethod = "GET"
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request,
                purpose: .artwork,
                expectedLease: lease
            )
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  ImageRefererPolicy.isAcceptableImageMIME(http.value(forHTTPHeaderField: "Content-Type")),
                  let image = Self.decodeDownsampledImage(from: data, maxPixelSize: maxPixelSize) else {
                return nil
            }
            store(data, image: image, diskKey: diskKey, memoryKey: memoryKey)
            ImageAspectRatioCache.shared.record(
                pixelSize: Self.pixelDimensions(of: image),
                for: imageURL
            )
            return ImageLoadOutcome(
                image: image,
                cacheSource: .network,
                errorCategory: nil,
                detailedErrorCategory: nil,
                httpStatus: http.statusCode,
                usedArticleReferer: usedArticleReferer || (refererURL != nil),
                retriedWithReferer: true
            )
        } catch {
            return nil
        }
    }

    /// Off-MainActor ImageIO downsampling & immediate pixel buffer decode so Core Animation
    /// never stalls the main thread decoding multi-megapixel images during scroll commits.
    private static func decodeDownsampledImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        #if canImport(ImageIO)
        let clampedCap = max(64, maxPixelSize)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let pixelW = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let pixelH = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
            let maxDimension = max(pixelW, pixelH)
            let targetPixelSize = maxDimension > 0 ? min(maxDimension, clampedCap) : clampedCap
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, targetPixelSize)
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        #endif
        return UIImage(data: data)
    }

    private func loadDiskImage(diskKey: String, memoryKey: String, maxPixelSize: Int) -> UIImage? {
        let fileURL = diskDirectory.appendingPathComponent(diskKey)
        guard let data = try? Data(contentsOf: fileURL),
              let image = Self.decodeDownsampledImage(from: data, maxPixelSize: maxPixelSize) else { return nil }
        storeInMemory(image, forKey: memoryKey)
        touchDiskFile(at: fileURL)
        return image
    }

    private func cacheKey(for url: URL) -> String {
        cacheKey(for: url.absoluteString)
    }

    private func cacheKey(for rawKey: String) -> String {
        let digest = SHA256.hash(data: Data(rawKey.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func memoryCacheKey(for url: URL, maxPixelSize: Int) -> String {
        "\(cacheKey(for: url))@\(max(64, maxPixelSize))"
    }

    private func estimatedCost(for image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let pixels = Int(image.size.width * image.scale * image.size.height * image.scale)
        return max(1, pixels * 4)
    }

    private func storeInMemory(_ image: UIImage, forKey key: String) {
        let cost = estimatedCost(for: image)
        memoryCache.setObject(image, forKey: CacheKeyBox(key), cost: cost)
    }

    private func ensureDiskDirectoryIfNeeded() {
        diskMetaLock.lock()
        let alreadyEnsured = didEnsureDiskDirectory
        if !alreadyEnsured {
            didEnsureDiskDirectory = true
        }
        diskMetaLock.unlock()
        if !alreadyEnsured {
            try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        }
    }

    private func store(_ data: Data, image: UIImage, diskKey: String, memoryKey: String) {
        storeInMemory(image, forKey: memoryKey)
        ensureDiskDirectoryIfNeeded()
        let fileURL = diskDirectory.appendingPathComponent(diskKey)
        try? data.write(to: fileURL, options: .atomic)

        diskMetaLock.lock()
        diskWriteCount += 1
        let shouldPrune = diskWriteCount.isMultiple(of: 25)
        diskMetaLock.unlock()

        if shouldPrune {
            let dir = diskDirectory
            let maxBytes = maxDiskBytes
            let targetBytes = diskPruneTargetBytes
            // detached-justification: Periodic disk cache pruning runs off-actor at utility QoS after releasing lock.
            Task.detached(priority: .utility) {
                Self.pruneDiskCache(directory: dir, maxBytes: maxBytes, targetBytes: targetBytes)
            }
        }
    }

    private func touchDiskFile(at fileURL: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: fileURL.path
        )
    }

    private static func pruneDiskCache(directory: URL, maxBytes: Int64, targetBytes: Int64) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct DiskItem {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var items: [DiskItem] = []
        var totalSize: Int64 = 0
        for fileURL in files {
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            items.append(DiskItem(url: fileURL, size: size, modified: modified))
            totalSize += size
        }

        guard totalSize > maxBytes else { return }
        items.sort { $0.modified < $1.modified }
        for item in items where totalSize > targetBytes {
            try? FileManager.default.removeItem(at: item.url)
            totalSize -= item.size
        }
    }
}

/// Pure, testable resolution & transition policy for `CachedRemoteImage` so synchronous memory hits,
/// cell recycling across URLs, redundant updates, and restrained async reveals share one contract.
public enum CachedRemoteImagePolicy {
    public struct LoadKey: Equatable, Hashable, Sendable {
        public let url: URL
        public let refererURL: URL?
        public let retryID: Int
        public let maxPixelSize: Int

        public init(url: URL, refererURL: URL?, retryID: Int, maxPixelSize: Int) {
            self.url = url
            self.refererURL = refererURL
            self.retryID = retryID
            self.maxPixelSize = maxPixelSize
        }
    }

    public struct FrameResolution {
        public let image: UIImage?
        public let isSynchronousMemoryHit: Bool
    }

    /// Resolves the Frame-0 image synchronously without resetting an already-loaded image for the same URL.
    public static func resolveFrameImage(
        url: URL,
        retryID: Int,
        maxPixelSize: Int,
        loadedImage: UIImage?,
        loadedURL: URL?,
        memoryLookup: (URL, Int) -> UIImage?
    ) -> FrameResolution {
        if loadedURL == url, let loadedImage {
            return FrameResolution(image: loadedImage, isSynchronousMemoryHit: false)
        }
        guard retryID == 0 else {
            return FrameResolution(image: nil, isSynchronousMemoryHit: false)
        }
        if let cached = memoryLookup(url, maxPixelSize) {
            return FrameResolution(image: cached, isSynchronousMemoryHit: true)
        }
        return FrameResolution(image: nil, isSynchronousMemoryHit: false)
    }

    /// Returns `true` when `.task(id:)` should keep the already-displayed image intact without resetting to `nil`.
    public static func shouldPreserveLoadedImage(
        for key: LoadKey,
        loadedURL: URL?,
        hasLoadedImage: Bool
    ) -> Bool {
        key.retryID == 0 && loadedURL == key.url && hasLoadedImage
    }

    /// Scopes failure presentation strictly to the active load key so recycled cells never flash a prior URL's error.
    public static func isFailureVisible(failedKey: LoadKey?, currentKey: LoadKey) -> Bool {
        failedKey == currentKey
    }
}

/// Zero-flicker SwiftUI remote image view backed by `RemoteImageCache`.
/// Synchronously resolves memory-only (`NSCache`) hits in `init` and `body`, scopes failure state to
/// the active URL/retry key, and performs disk reads + ImageIO downsampling strictly off MainActor
/// inside `.task(id:)` with a restrained, Reduce-Motion-respecting reveal over a theme-matched surface.
public struct CachedRemoteImage<Content: View, Placeholder: View, Failure: View>: View {
    private typealias LoadTaskID = CachedRemoteImagePolicy.LoadKey

    private let url: URL
    private let refererURL: URL?
    private let retryID: Int
    private let placeholderDelay: Duration?
    private let maxPixelSize: Int
    private let telemetrySurface: ReliabilityImageSurface?
    private let revealSurfaceColor: Color?
    private let revealCornerRadius: CGFloat
    private let keepsPlaceholderDuringReveal: Bool
    private let onFailure: (() -> Void)?
    private let onOutcome: ((RemoteImageCache.ImageLoadOutcome) -> Void)?
    private let content: (Image) -> Content
    private let placeholder: () -> Placeholder
    private let failure: () -> Failure

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: UIImage?
    @State private var loadedURL: URL?
    @State private var failedLoadKey: LoadTaskID?
    @State private var revealedLoadKey: LoadTaskID?
    @State private var completedRevealLoadKey: LoadTaskID?
    @State private var showDelayedPlaceholder: Bool

    public init(
        url: URL,
        refererURL: URL? = nil,
        retryID: Int = 0,
        placeholderDelay: Duration? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize,
        telemetrySurface: ReliabilityImageSurface? = nil,
        revealSurfaceColor: Color? = nil,
        revealCornerRadius: CGFloat = 0,
        keepsPlaceholderDuringReveal: Bool = false,
        onFailure: (() -> Void)? = nil,
        onOutcome: ((RemoteImageCache.ImageLoadOutcome) -> Void)? = nil,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.refererURL = refererURL
        self.retryID = retryID
        self.placeholderDelay = placeholderDelay
        self.maxPixelSize = maxPixelSize
        self.telemetrySurface = telemetrySurface
        self.revealSurfaceColor = revealSurfaceColor
        self.revealCornerRadius = revealCornerRadius
        self.keepsPlaceholderDuringReveal = keepsPlaceholderDuringReveal
        self.onFailure = onFailure
        self.onOutcome = onOutcome
        self.content = content
        self.placeholder = placeholder
        self.failure = failure
        // Strictly memory-only (NSCache) lookup — zero disk I/O or decode on MainActor.
        let initial = retryID == 0
            ? RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize)
            : nil
        let initialKey = LoadTaskID(url: url, refererURL: refererURL, retryID: retryID, maxPixelSize: maxPixelSize)
        self._loadedImage = State(initialValue: initial)
        self._loadedURL = State(initialValue: initial != nil ? url : nil)
        self._failedLoadKey = State(initialValue: nil)
        self._revealedLoadKey = State(initialValue: initial != nil ? initialKey : nil)
        self._completedRevealLoadKey = State(initialValue: initial != nil ? initialKey : nil)
        self._showDelayedPlaceholder = State(initialValue: placeholderDelay == nil)
    }

    private var currentTaskID: LoadTaskID {
        LoadTaskID(url: url, refererURL: refererURL, retryID: retryID, maxPixelSize: maxPixelSize)
    }

    private var frameResolution: CachedRemoteImagePolicy.FrameResolution {
        CachedRemoteImagePolicy.resolveFrameImage(
            url: url,
            retryID: retryID,
            maxPixelSize: maxPixelSize,
            loadedImage: loadedImage,
            loadedURL: loadedURL,
            memoryLookup: { targetURL, pixelSize in
                RemoteImageCache.shared.memoryImage(for: targetURL, maxPixelSize: pixelSize)
            }
        )
    }

    private var isFailedForCurrentLoad: Bool {
        CachedRemoteImagePolicy.isFailureVisible(failedKey: failedLoadKey, currentKey: currentTaskID)
    }

    public var body: some View {
        let taskID = currentTaskID
        let resolution = frameResolution
        Group {
            if let uiImage = resolution.image {
                let isRevealed = resolution.isSynchronousMemoryHit
                    || revealedLoadKey == taskID
                    || (loadedURL == url && revealedLoadKey?.url == url && retryID == 0)
                    || reduceMotion
                let showsRevealBacking = !resolution.isSynchronousMemoryHit
                    && !reduceMotion
                    && completedRevealLoadKey != taskID
                    && !(loadedURL == url && completedRevealLoadKey?.url == url && retryID == 0)
                content(Image(uiImage: uiImage))
                    .opacity(isRevealed ? 1 : 0)
                    .background {
                        if showsRevealBacking {
                            if keepsPlaceholderDuringReveal {
                                placeholder()
                            } else if let revealSurfaceColor {
                                RoundedRectangle(cornerRadius: revealCornerRadius, style: .continuous)
                                    .fill(revealSurfaceColor)
                            }
                        }
                    }
                    .animation((resolution.isSynchronousMemoryHit || reduceMotion) ? nil : .easeOut(duration: 0.16), value: isRevealed)
            } else if isFailedForCurrentLoad {
                failure()
            } else if showDelayedPlaceholder {
                placeholder()
            } else {
                Color.clear
            }
        }
        .task(id: taskID) {
            let isManualRetry = retryID > 0
            // Do not reset or re-emit telemetry on unchanged memory-cache hits during scroll/re-appearance.
            if CachedRemoteImagePolicy.shouldPreserveLoadedImage(
                for: taskID,
                loadedURL: loadedURL,
                hasLoadedImage: loadedImage != nil
            ) {
                failedLoadKey = nil
                revealedLoadKey = taskID
                completedRevealLoadKey = taskID
                return
            }
            if !isManualRetry,
               let cached = RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize) {
                loadedImage = cached
                loadedURL = url
                failedLoadKey = nil
                revealedLoadKey = taskID
                completedRevealLoadKey = taskID
                return
            }

            let timer = ReliabilityOperationTimer()
            if isManualRetry || loadedURL != url {
                loadedImage = nil
                loadedURL = nil
            }
            failedLoadKey = nil
            revealedLoadKey = nil
            completedRevealLoadKey = nil
            showDelayedPlaceholder = (placeholderDelay == nil)

            var delayTask: Task<Void, Never>?
            if let delay = placeholderDelay {
                delayTask = Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    if !Task.isCancelled, frameResolution.image == nil, !isFailedForCurrentLoad {
                        showDelayedPlaceholder = true
                    }
                }
            }

            let outcome = await RemoteImageCache.shared.loadImageOutcome(
                for: url,
                refererURL: refererURL,
                maxPixelSize: maxPixelSize,
                bypassCache: isManualRetry
            )
            delayTask?.cancel()
            guard !Task.isCancelled else { return }

            onOutcome?(outcome)
            let elapsedMS = timer.elapsedMilliseconds()
            let statusBucket = ReliabilityErrorCategory.httpStatusBucket(for: outcome.httpStatus)
            if let fetched = outcome.image {
                ImageAspectRatioCache.shared.record(
                    pixelSize: RemoteImageCache.pixelDimensions(of: fetched),
                    for: url
                )
                loadedImage = fetched
                loadedURL = url
                failedLoadKey = nil
                if let surface = telemetrySurface {
                    LiveServicesManager.reliabilityTelemetry.recordArticleImageLoad(
                        operationID: timer.operationID,
                        surface: surface,
                        result: .success,
                        cacheHit: outcome.cacheSource,
                        durationMS: elapsedMS,
                        networkState: .online,
                        httpStatusBucket: statusBucket,
                        usedArticleReferer: outcome.usedArticleReferer,
                        retriedWithReferer: outcome.retriedWithReferer,
                        isRetry: isManualRetry
                    )
                }
                if reduceMotion {
                    revealedLoadKey = taskID
                    completedRevealLoadKey = taskID
                } else {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    revealedLoadKey = taskID
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled, revealedLoadKey == taskID else { return }
                    completedRevealLoadKey = taskID
                }
            } else {
                failedLoadKey = taskID
                onFailure?()
                if let surface = telemetrySurface {
                    let errorCat = outcome.errorCategory ?? .unknown
                    let networkState: ReliabilityNetworkState = (errorCat == .offline) ? .offline : .online
                    LiveServicesManager.reliabilityTelemetry.recordArticleImageLoad(
                        operationID: timer.operationID,
                        surface: surface,
                        result: .failure,
                        cacheHit: outcome.cacheSource,
                        errorCategory: errorCat,
                        durationMS: elapsedMS,
                        networkState: networkState,
                        httpStatusBucket: statusBucket,
                        usedArticleReferer: outcome.usedArticleReferer,
                        retriedWithReferer: outcome.retriedWithReferer,
                        isRetry: isManualRetry
                    )
                }
            }
        }
    }
}
#endif

/// Layout-stable remote image primitive enforced by `scripts/ios-architecture-guard.sh`.
///
/// Guarantees zero layout shift during loading and prevents decoded images from overflowing
/// parent bounds by anchoring geometry to an explicit `height` or `aspectRatio` before
/// rendering `CachedRemoteImage` inside a clipped `Color.clear.overlay`.
public struct FixedAspectImage<Placeholder: View, Failure: View>: View {
    private let url: URL?
    private let refererURL: URL?
    private let fixedHeight: CGFloat?
    private let aspectRatioValue: CGFloat?
    private let cornerRadius: CGFloat
    private let contentMode: ContentMode
    private let enableFullScreenTap: Bool
    private let onOpenFullScreen: ((URL) -> Void)?
    private let onFailure: (() -> Void)?
    private let telemetrySurface: ReliabilityImageSurface
    private let placeholder: () -> Placeholder
    private let failure: () -> Failure

    @State private var isShowingFullScreen: Bool = false
    @Environment(\.readerMediaZoomNamespace) private var sharedZoomNamespace
    @Namespace private var imageZoomNamespace

    public init(
        url: URL?,
        refererURL: URL? = nil,
        height: CGFloat,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        enableFullScreenTap: Bool = false,
        onOpenFullScreen: ((URL) -> Void)? = nil,
        onFailure: (() -> Void)? = nil,
        telemetrySurface: ReliabilityImageSurface = .articleInline,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.refererURL = refererURL
        self.fixedHeight = height
        self.aspectRatioValue = nil
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.enableFullScreenTap = enableFullScreenTap
        self.onOpenFullScreen = onOpenFullScreen
        self.onFailure = onFailure
        self.telemetrySurface = telemetrySurface
        self.placeholder = placeholder
        self.failure = failure
    }

    public init(
        url: URL?,
        refererURL: URL? = nil,
        aspectRatio: CGFloat,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        enableFullScreenTap: Bool = false,
        onOpenFullScreen: ((URL) -> Void)? = nil,
        onFailure: (() -> Void)? = nil,
        telemetrySurface: ReliabilityImageSurface = .articleHero,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.refererURL = refererURL
        self.fixedHeight = nil
        self.aspectRatioValue = aspectRatio
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.enableFullScreenTap = enableFullScreenTap
        self.onOpenFullScreen = onOpenFullScreen
        self.onFailure = onFailure
        self.telemetrySurface = telemetrySurface
        self.placeholder = placeholder
        self.failure = failure
    }

    /// Fills a caller-provided fixed `.frame(...)` without allowing the decoded image's intrinsic
    /// size to expand or overflow parent bounds.
    public init(
        url: URL?,
        refererURL: URL? = nil,
        fillsParentFrame: Bool,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        enableFullScreenTap: Bool = false,
        onOpenFullScreen: ((URL) -> Void)? = nil,
        onFailure: (() -> Void)? = nil,
        telemetrySurface: ReliabilityImageSurface = .discoverCard,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.refererURL = refererURL
        self.fixedHeight = nil
        self.aspectRatioValue = nil
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.enableFullScreenTap = enableFullScreenTap
        self.onOpenFullScreen = onOpenFullScreen
        self.onFailure = onFailure
        self.telemetrySurface = telemetrySurface
        self.placeholder = placeholder
        self.failure = failure
    }

    private var targetMaxPixelSize: Int {
        if let fixedHeight {
            return min(RemoteImageCache.defaultMaxPixelSize, max(360, Int((fixedHeight * 3.0).rounded())))
        }
        return RemoteImageCache.defaultMaxPixelSize
    }

    public var body: some View {
        let baseImage = geometryContainer
            .overlay {
                if let url {
                    CachedRemoteImage(
                        url: url,
                        refererURL: refererURL,
                        maxPixelSize: targetMaxPixelSize,
                        telemetrySurface: telemetrySurface,
                        keepsPlaceholderDuringReveal: true,
                        onFailure: onFailure,
                        content: { image in
                            image
                                .resizable()
                                .aspectRatio(contentMode: contentMode)
                        },
                        placeholder: placeholder,
                        failure: failure
                    )
                } else {
                    failure()
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))

        if enableFullScreenTap, let url {
            if let onOpenFullScreen {
                if let sharedZoomNamespace {
                    baseImage
                        .matchedTransitionSource(id: "reader-img-\(url.absoluteString)", in: sharedZoomNamespace)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onOpenFullScreen(url)
                        }
                } else {
                    baseImage
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onOpenFullScreen(url)
                        }
                }
            } else {
                baseImage
                    .matchedTransitionSource(id: "zoom-\(url.absoluteString)", in: imageZoomNamespace)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isShowingFullScreen = true
                    }
                    .fullScreenCover(isPresented: $isShowingFullScreen) {
                        FullScreenImageViewer(
                            url: url,
                            refererURL: refererURL,
                            enableCustomSwipeToDismiss: false
                        )
                            .navigationTransition(.zoom(sourceID: "zoom-\(url.absoluteString)", in: imageZoomNamespace))
                    }
            }
        } else {
            baseImage
        }
    }

    @ViewBuilder
    private var geometryContainer: some View {
        if let fixedHeight {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: fixedHeight)
        } else if let aspectRatioValue {
            Color.clear
                .aspectRatio(aspectRatioValue, contentMode: .fit)
        } else {
            Color.clear
        }
    }
}
