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
/// Synchronous first-frame thumbnails live only in NSCache. URLSession owns
/// revalidation and disk eviction, and ImageIO downsamples off the main actor.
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

    private final class Thumbnail {
        let image: UIImage
        let expires: ContinuousClock.Instant?
        init(image: UIImage, lifetime: Int?) {
            self.image = image
            expires = lifetime.map { .now.advanced(by: .seconds($0)) }
        }
        var current: UIImage? {
            if let expires, expires <= .now { return nil }
            return image
        }
    }

    private struct InFlightEntry {
        let id: UUID
        let task: Task<ImageLoadOutcome, Never>
        var waiterCount: Int
    }

    private let maxMemoryCount = 150
    private let maxMemoryBytes = 80 * 1024 * 1024 // 80 MB
    public static let defaultMaxPixelSize = 1600

    private let lock = OSAllocatedUnfairLock()
    private let memoryCache = NSCache<CacheKeyBox, Thumbnail>()
    private var inFlightTasks: [String: InFlightEntry] = [:]
    private let session: URLSession
    private var memoryWarningObserver: Any?

    #if DEBUG && targetEnvironment(simulator)
    init(isolatedArtworkSession: URLSession) {
        session = isolatedArtworkSession
    }
    #endif

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let diskDirectory = caches
            .appendingPathComponent(ReaderPodLocalStorage.current.directoryName, isDirectory: true)
            .appendingPathComponent("remote_http_images_v2", isDirectory: true)

        memoryCache.countLimit = maxMemoryCount
        memoryCache.totalCostLimit = maxMemoryBytes

        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--isolated-reader-qa"),
           ProcessInfo.processInfo.arguments.contains("--reader-images-qa")
            || ProcessInfo.processInfo.arguments.contains("--reader-preview-qa")
            || ProcessInfo.processInfo.arguments.contains("--reader-media-qa") {
            session = ReaderImageFixtureProtocol.session()
            return
        }
        #endif
        let cache = PublicArtworkCache(memoryCapacity: 0, diskCapacity: 250 * 1024 * 1024, directory: diskDirectory)
        session = ArtworkTransfer.session(cache: cache)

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
        if let exact = memoryCache.object(forKey: CacheKeyBox(exactKey))?.current {
            return exact
        }
        // Smaller thumbnails may safely reuse an already-decoded default-resolution image,
        // whereas higher-resolution requests (e.g. 2400px lightbox) never fall back to smaller thumbnails.
        if maxPixelSize < Self.defaultMaxPixelSize {
            let defaultKey = memoryCacheKey(for: url, maxPixelSize: Self.defaultMaxPixelSize)
            return memoryCache.object(forKey: CacheKeyBox(defaultKey))?.current
        }
        return nil
    }

    /// Strictly memory-only synchronous cache lookup (`NSCache`) safe for SwiftUI `init`/`body`.
    /// Disk reads and ImageIO downsampling are performed asynchronously off MainActor via `image(for:)`.
    public func cachedImage(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) -> UIImage? {
        memoryImage(for: url, maxPixelSize: maxPixelSize)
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
            return await loadSignedArtwork(url: url, maxPixelSize: maxPixelSize)
        }
        if !bypassCache, let mem = memoryImage(for: url, maxPixelSize: maxPixelSize) {
            return ImageLoadOutcome(image: mem, cacheSource: .memory, errorCategory: nil)
        }

        let memKey = memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
        let inFlightKey = bypassCache ? "\(memKey)#retry-\(UUID().uuidString)" : memKey
        let (id, task) = acquireInFlightTask(
            for: url,
            refererURL: refererURL,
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
                    releaseWaiter(forKey: inFlightKey, id: id, cancelIfLast: false)
                }
            }
            return await task.value
        } onCancel: {
            if releaseOnce.withLock({ released in
                guard !released else { return false }
                released = true
                return true
            }) {
                releaseWaiter(forKey: inFlightKey, id: id, cancelIfLast: true)
            }
        }
    }

    private func acquireInFlightTask(
        for url: URL,
        refererURL: URL?,
        memoryKey: String,
        inFlightKey: String,
        maxPixelSize: Int,
        bypassCache: Bool
    ) -> (UUID, Task<ImageLoadOutcome, Never>) {
        lock.lock()
        defer { lock.unlock() }
        if var existing = inFlightTasks[inFlightKey], !existing.task.isCancelled {
            existing.waiterCount += 1
            inFlightTasks[inFlightKey] = existing
            return (existing.id, existing.task)
        }
        let id = UUID()
        // detached-justification: share one HTTP transfer and off-main ImageIO decode across independent callers. releaseWaiter cancels it when its final caller leaves.
        let newTask = Task.detached(priority: .userInitiated) { [weak self] () -> ImageLoadOutcome in
            guard let self else {
                return ImageLoadOutcome(
                    image: nil,
                    cacheSource: .none,
                    errorCategory: .cancelled,
                    detailedErrorCategory: .cancelled
                )
            }
            defer { self.clearInFlightTask(forKey: inFlightKey, id: id) }
            return await self.loadFromDiskOrNetwork(
                url: url,
                refererURL: refererURL,
                memoryKey: memoryKey,
                maxPixelSize: maxPixelSize,
                bypassCache: bypassCache
            )
        }
        inFlightTasks[inFlightKey] = InFlightEntry(id: id, task: newTask, waiterCount: 1)
        return (id, newTask)
    }

    private func releaseWaiter(forKey key: String, id: UUID, cancelIfLast: Bool) {
        var taskToCancel: Task<ImageLoadOutcome, Never>?
        lock.lock()
        if var entry = inFlightTasks[key], entry.id == id {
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

    private func clearInFlightTask(forKey key: String, id: UUID) {
        lock.withLock {
            if inFlightTasks[key]?.id == id { inFlightTasks.removeValue(forKey: key) }
        }
    }

    func makeImageRequest(
        fetchURL: URL,
        refererURL: URL?,
        bypassCache: Bool
    ) -> URLRequest {
        var request = URLRequest(
            url: fetchURL,
            cachePolicy: bypassCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy,
            timeoutInterval: 15
        )
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        request.setValue("ReaderPod/1.0 (https://getreaderpod.app; ios)", forHTTPHeaderField: "User-Agent")
        if let origin = ImageRefererPolicy.originReferer(forArticleURL: refererURL) {
            request.setValue(origin.absoluteString, forHTTPHeaderField: "Referer")
        }
        return request
    }

    private func loadSignedArtwork(url: URL, maxPixelSize: Int) async -> ImageLoadOutcome {
        do {
            let original = makeImageRequest(fetchURL: url, refererURL: nil, bypassCache: true)
            let (request, account) = try await LiveServicesManager.signedProductRead(original, purpose: .artwork)
            // The protected session has no URLCache, cookies, or permissible
            // redirects. Neither a token nor a protected response enters the
            // public image/dedup/thumbnail pipeline.
            let (bytes, response) = try await ReaderPodURLSessions.api.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == url else {
                throw URLError(.badServerResponse)
            }
            if await LiveServicesManager.fenceRejectedProductRequest(account, request: request, data: bytes, response: http) {
                throw URLError(.userAuthenticationRequired)
            }
            guard (200...299).contains(http.statusCode) else {
                return .init(image: nil, cacheSource: .network,
                    errorCategory: ReliabilityErrorCategory.fromHTTPStatus(http.statusCode),
                    detailedErrorCategory: FeedRefreshErrorCategory.fromHTTPStatus(http.statusCode),
                    httpStatus: http.statusCode)
            }
            guard ImageRefererPolicy.isAcceptableImageMIME(http.value(forHTTPHeaderField: "Content-Type")) else {
                return .init(image: nil, cacheSource: .network,
                    errorCategory: .invalidMIME, detailedErrorCategory: .invalidMIME, httpStatus: http.statusCode)
            }
            let image = Self.decodeDownsampledImage(from: bytes, maxPixelSize: maxPixelSize)
            guard await LiveServicesManager.productAccount == account, !Task.isCancelled else { throw CancellationError() }
            if let image { return .init(image: image, cacheSource: .network, errorCategory: nil, httpStatus: http.statusCode) }
            return .init(image: nil, cacheSource: .network, errorCategory: .decodeFailed,
                detailedErrorCategory: .decodeFailed, httpStatus: http.statusCode)
        } catch {
            return .init(image: nil, cacheSource: .network,
                errorCategory: ReliabilityErrorCategory.classify(error),
                detailedErrorCategory: FeedRefreshErrorCategory.classify(error))
        }
    }

    private func loadFromDiskOrNetwork(
        url: URL,
        refererURL: URL?,
        memoryKey: String,
        maxPixelSize: Int,
        bypassCache: Bool
    ) async -> ImageLoadOutcome {
        if Task.isCancelled {
            return ImageLoadOutcome(image: nil, cacheSource: .none, errorCategory: .cancelled, detailedErrorCategory: .cancelled)
        }

        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil else {
            return ImageLoadOutcome(image: nil, cacheSource: .none, errorCategory: .invalidInput, detailedErrorCategory: .invalidURL)
        }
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

        // Denial is terminal. Do not alter the request and try again.
        let activeReferer = ImageRefererPolicy.originReferer(forArticleURL: refererURL)
        let usedArticleReferer = activeReferer != nil
        if Task.isCancelled {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: .cancelled,
                detailedErrorCategory: .cancelled,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: false
            )
        }
        let request = makeImageRequest(
            fetchURL: fetchURL,
            refererURL: activeReferer,
            bypassCache: bypassCache
        )
        let data: Data
        let response: URLResponse
        let transfer = ArtworkTransfer()
        do {
            (data, response) = try await session.data(for: request, delegate: transfer)
        } catch {
            let relCat = ReliabilityErrorCategory.classify(error)
            let detCat = FeedRefreshErrorCategory.classify(error)
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: relCat,
                detailedErrorCategory: detCat,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: false
            )
        }

        guard let http = response as? HTTPURLResponse else {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: .network,
                detailedErrorCategory: .unknown,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: false
            )
        }

        if !(200...299).contains(http.statusCode) {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: ReliabilityErrorCategory.fromHTTPStatus(http.statusCode),
                detailedErrorCategory: FeedRefreshErrorCategory.fromHTTPStatus(http.statusCode),
                httpStatus: http.statusCode,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: false
            )
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        guard ImageRefererPolicy.isAcceptableImageMIME(contentType) else {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: .invalidMIME,
                detailedErrorCategory: .invalidMIME,
                httpStatus: http.statusCode,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: false
            )
        }

        guard !Task.isCancelled else {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: .cancelled,
                detailedErrorCategory: .cancelled,
                httpStatus: http.statusCode,
                usedArticleReferer: usedArticleReferer,
                retriedWithReferer: false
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
                retriedWithReferer: false
            )
        }

        if let budget = transfer.thumbnailLifetime(request: request, response: http), !Task.isCancelled {
            storeInMemory(image, forKey: memoryKey, lifetime: budget)
        }
        return ImageLoadOutcome(
            image: image,
            cacheSource: transfer.isCacheHit ? .disk : .network,
            errorCategory: nil,
            detailedErrorCategory: nil,
            httpStatus: http.statusCode,
            usedArticleReferer: usedArticleReferer,
            retriedWithReferer: false
        )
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

    private func cacheKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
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

    private func storeInMemory(_ image: UIImage, forKey key: String, lifetime: Int? = nil) {
        memoryCache.setObject(Thumbnail(image: image, lifetime: lifetime), forKey: CacheKeyBox(key), cost: estimatedCost(for: image))
    }
}

public struct CachedRemoteImage<Content: View, Placeholder: View, Failure: View>: View {
    private struct LoadTaskID: Equatable {
        let url: URL
        let retryID: Int
    }

    private let url: URL
    private let refererURL: URL?
    private let retryID: Int
    private let placeholderDelay: Duration?
    private let maxPixelSize: Int
    private let telemetrySurface: ReliabilityImageSurface?
    private let onFailure: (() -> Void)?
    private let onOutcome: ((RemoteImageCache.ImageLoadOutcome) -> Void)?
    private let content: (Image) -> Content
    private let placeholder: () -> Placeholder
    private let failure: (FeedRefreshErrorCategory) -> Failure

    @State private var loadedImage: UIImage?
    @State private var loadedURL: URL?
    @State private var settledInlineAttempt: LoadTaskID?
    @State private var failureReason: FeedRefreshErrorCategory?
    private var didFail: Bool { failureReason != nil }
    @State private var showDelayedPlaceholder: Bool

    public init(
        url: URL,
        refererURL: URL? = nil,
        retryID: Int = 0,
        placeholderDelay: Duration? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize,
        telemetrySurface: ReliabilityImageSurface? = nil,
        onFailure: (() -> Void)? = nil,
        onOutcome: ((RemoteImageCache.ImageLoadOutcome) -> Void)? = nil,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.init(
            url: url, refererURL: refererURL, retryID: retryID, placeholderDelay: placeholderDelay,
            maxPixelSize: maxPixelSize, telemetrySurface: telemetrySurface,
            onFailure: onFailure, onOutcome: onOutcome, content: content, placeholder: placeholder,
            classifiedFailure: { _ in failure() }
        )
    }

    init(
        url: URL,
        refererURL: URL? = nil,
        retryID: Int = 0,
        placeholderDelay: Duration? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize,
        telemetrySurface: ReliabilityImageSurface? = nil,
        onFailure: (() -> Void)? = nil,
        onOutcome: ((RemoteImageCache.ImageLoadOutcome) -> Void)? = nil,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder classifiedFailure failure: @escaping (FeedRefreshErrorCategory) -> Failure
    ) {
        self.url = url
        self.refererURL = refererURL
        self.retryID = retryID
        self.placeholderDelay = placeholderDelay
        self.maxPixelSize = maxPixelSize
        self.telemetrySurface = telemetrySurface
        self.onFailure = onFailure
        self.onOutcome = onOutcome
        self.content = content
        self.placeholder = placeholder
        self.failure = failure
        // Strictly memory-only (NSCache) lookup — zero disk I/O or decode on MainActor.
        let initial = retryID == 0
            ? RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize)
            : nil
        self._loadedImage = State(initialValue: initial)
        self._loadedURL = State(initialValue: initial != nil ? url : nil)
        self._showDelayedPlaceholder = State(initialValue: placeholderDelay == nil)
    }

    private var resolvedImage: UIImage? {
        if loadedURL == url, let loadedImage {
            return loadedImage
        }
        guard retryID == 0 else { return nil }
        return RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize)
    }

    public var body: some View {
        Group {
            if let uiImage = resolvedImage {
                content(Image(uiImage: uiImage))
            } else if let failureReason, telemetrySurface != .articleInline ||
                settledInlineAttempt == LoadTaskID(url: url, retryID: retryID) {
                failure(failureReason)
            } else if showDelayedPlaceholder {
                placeholder()
            } else {
                Color.clear
            }
        }
        .task(id: LoadTaskID(url: url, retryID: retryID)) {
            let attempt = LoadTaskID(url: url, retryID: retryID)
            // SwiftUI restarts tasks on reappearance. A completed tap is not
            // permission to repeat that transfer after scrolling.
            if telemetrySurface == .articleInline, settledInlineAttempt == attempt { return }
            let isManualRetry = retryID > 0 && settledInlineAttempt?.url == url
            // Do not re-emit telemetry on unchanged memory-cache hits during scroll/re-appearance.
            if !isManualRetry && loadedURL == url && loadedImage != nil {
                failureReason = nil
                return
            }
            if !isManualRetry,
               let cached = RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize) {
                loadedImage = cached
                loadedURL = url
                failureReason = nil
                return
            }

            let timer = ReliabilityOperationTimer()
            loadedImage = nil
            loadedURL = nil
            failureReason = nil
            showDelayedPlaceholder = (placeholderDelay == nil)

            var delayTask: Task<Void, Never>?
            if let delay = placeholderDelay {
                delayTask = Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    if !Task.isCancelled, resolvedImage == nil, !didFail {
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

            if telemetrySurface == .articleInline, outcome.detailedErrorCategory != .cancelled {
                settledInlineAttempt = attempt
            }
            onOutcome?(outcome)
            let elapsedMS = timer.elapsedMilliseconds()
            let statusBucket = ReliabilityErrorCategory.httpStatusBucket(for: outcome.httpStatus)
            if let fetched = outcome.image {
                loadedImage = fetched
                loadedURL = url
                failureReason = nil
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
            } else {
                failureReason = outcome.detailedErrorCategory ?? .unknown
                onFailure?()
                if let surface = telemetrySurface {
                    let errorCat = outcome.errorCategory ?? .unknown
                    let networkState: ReliabilityNetworkState = errorCat == .offline
                        ? .offline : (outcome.httpStatus == nil ? .unknown : .online)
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
                baseImage
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onOpenFullScreen(url)
                    }
            } else {
                baseImage
                    .matchedTransitionSource(id: "zoom-\(url.absoluteString)", in: imageZoomNamespace)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isShowingFullScreen = true
                    }
                    .fullScreenCover(isPresented: $isShowingFullScreen) {
                        FullScreenImageViewer(url: url, refererURL: refererURL)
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
