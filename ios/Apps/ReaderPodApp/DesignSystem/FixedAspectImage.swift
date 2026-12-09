import CryptoKit
#if canImport(ImageIO)
import ImageIO
#endif
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
/// Industry-standard two-tier (Memory `NSCache` + Persistent Disk) remote image cache with
/// strictly memory-only synchronous lookup for Frame-0 rendering, in-flight request deduplication,
/// and off-MainActor disk reads + ImageIO downsampling (`CGImageSourceCreateThumbnailAtIndex`).
public final class RemoteImageCache: @unchecked Sendable {
    public static let shared = RemoteImageCache()

    public struct ImageLoadOutcome: Sendable {
        public let image: UIImage?
        public let cacheSource: ReliabilityCacheHit
        public let errorCategory: ReliabilityErrorCategory?

        public init(
            image: UIImage?,
            cacheSource: ReliabilityCacheHit,
            errorCategory: ReliabilityErrorCategory?
        ) {
            self.image = image
            self.cacheSource = cacheSource
            self.errorCategory = errorCategory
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

    private let maxMemoryCount = 150
    private let maxMemoryBytes = 80 * 1024 * 1024 // 80 MB
    private let maxDiskBytes: Int64 = 250 * 1024 * 1024 // 250 MB
    private let diskPruneTargetBytes: Int64 = 200 * 1024 * 1024 // 200 MB
    public static let defaultMaxPixelSize = 1600

    private let lock = NSLock()
    private let memoryCache = NSCache<CacheKeyBox, UIImage>()
    private var inFlightTasks: [String: Task<ImageLoadOutcome, Never>] = [:]
    private var diskWriteCount: Int = 0
    private var didEnsureDiskDirectory: Bool = false

    private let diskDirectory: URL
    private let session: URLSession
    private var memoryWarningObserver: Any?

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        diskDirectory = caches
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
    }

    /// Synchronous Tier-1 memory-only (`NSCache`) lookup for instant Frame-0 rendering.
    /// Never performs disk I/O or image decoding on the caller's thread.
    /// Sized keys prevent low-resolution card thumbnails from colliding with full-screen lightbox renders.
    public func memoryImage(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) -> UIImage? {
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

    /// Strictly memory-only synchronous cache lookup (`NSCache`) safe for SwiftUI `init`/`body`.
    /// Disk reads and ImageIO downsampling are performed asynchronously off MainActor via `image(for:)`.
    public func cachedImage(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) -> UIImage? {
        memoryImage(for: url, maxPixelSize: maxPixelSize)
    }

    /// Loads an image through Memory -> Disk -> Network with in-flight request deduplication
    /// and off-MainActor ImageIO downsampling.
    public func image(for url: URL, maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize) async -> UIImage? {
        await loadImageOutcome(for: url, maxPixelSize: maxPixelSize).image
    }

    /// Loads an image and returns structured cache-tier / error-category telemetry metadata.
    public func loadImageOutcome(
        for url: URL,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize
    ) async -> ImageLoadOutcome {
        if let mem = memoryImage(for: url, maxPixelSize: maxPixelSize) {
            return ImageLoadOutcome(image: mem, cacheSource: .memory, errorCategory: nil)
        }

        let diskKey = cacheKey(for: url)
        let memKey = memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
        let task = deduplicatedTask(for: url, diskKey: diskKey, memoryKey: memKey, maxPixelSize: maxPixelSize)
        return await task.value
    }

    private func deduplicatedTask(
        for url: URL,
        diskKey: String,
        memoryKey: String,
        maxPixelSize: Int
    ) -> Task<ImageLoadOutcome, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let existing = inFlightTasks[memoryKey] {
            return existing
        }
        // detached-justification: offload disk cache read, network fetch, and ImageIO downsampling strictly off MainActor.
        let newTask = Task.detached(priority: .userInitiated) { [weak self] () -> ImageLoadOutcome in
            guard let self else {
                return ImageLoadOutcome(image: nil, cacheSource: .none, errorCategory: .cancelled)
            }
            defer { self.clearInFlightTask(forKey: memoryKey) }
            return await self.loadFromDiskOrNetwork(
                url: url,
                diskKey: diskKey,
                memoryKey: memoryKey,
                maxPixelSize: maxPixelSize
            )
        }
        inFlightTasks[memoryKey] = newTask
        return newTask
    }

    private func clearInFlightTask(forKey key: String) {
        lock.lock()
        inFlightTasks.removeValue(forKey: key)
        lock.unlock()
    }

    private func loadFromDiskOrNetwork(
        url: URL,
        diskKey: String,
        memoryKey: String,
        maxPixelSize: Int
    ) async -> ImageLoadOutcome {
        let lowerHost = url.host?.lowercased() ?? ""

        let fileURL = diskDirectory.appendingPathComponent(diskKey)
        if let data = try? Data(contentsOf: fileURL),
           let image = Self.decodeDownsampledImage(from: data, maxPixelSize: maxPixelSize) {
            storeInMemory(image, forKey: memoryKey)
            touchDiskFile(at: fileURL)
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

        var request = URLRequest(
            url: fetchURL,
            cachePolicy: .returnCacheDataElseLoad,
            timeoutInterval: 15
        )
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        if lowerHost.contains("wikimedia.org") || lowerHost.contains("wikipedia.org") {
            request.setValue(
                "ReaderPod/1.0 (https://readerpod.app; ios)",
                forHTTPHeaderField: "User-Agent"
            )
        } else {
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
                forHTTPHeaderField: "User-Agent"
            )
        }
        if lowerHost.contains("mmbiz.qpic.cn") || lowerHost.contains("qpic.cn") {
            request.setValue("https://mp.weixin.qq.com/", forHTTPHeaderField: "Referer")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: ReliabilityErrorCategory.classify(error)
            )
        }

        guard let http = response as? HTTPURLResponse else {
            return ImageLoadOutcome(image: nil, cacheSource: .network, errorCategory: .network)
        }
        guard (200...299).contains(http.statusCode) else {
            return ImageLoadOutcome(
                image: nil,
                cacheSource: .network,
                errorCategory: ReliabilityErrorCategory.fromHTTPStatus(http.statusCode)
            )
        }
        guard let image = Self.decodeDownsampledImage(from: data, maxPixelSize: maxPixelSize) else {
            return ImageLoadOutcome(image: nil, cacheSource: .network, errorCategory: .decodeFailed)
        }

        store(data, image: image, diskKey: diskKey, memoryKey: memoryKey)
        return ImageLoadOutcome(image: image, cacheSource: .network, errorCategory: nil)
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

    private func storeInMemory(_ image: UIImage, forKey key: String) {
        let cost = estimatedCost(for: image)
        memoryCache.setObject(image, forKey: CacheKeyBox(key), cost: cost)
    }

    private func ensureDiskDirectoryIfNeeded() {
        lock.lock()
        let alreadyEnsured = didEnsureDiskDirectory
        if !alreadyEnsured {
            didEnsureDiskDirectory = true
        }
        lock.unlock()
        if !alreadyEnsured {
            try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        }
    }

    private func store(_ data: Data, image: UIImage, diskKey: String, memoryKey: String) {
        storeInMemory(image, forKey: memoryKey)
        ensureDiskDirectoryIfNeeded()
        let fileURL = diskDirectory.appendingPathComponent(diskKey)
        try? data.write(to: fileURL, options: .atomic)

        lock.lock()
        diskWriteCount += 1
        let shouldPrune = diskWriteCount.isMultiple(of: 25)
        lock.unlock()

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

/// Zero-flicker SwiftUI remote image view backed by `RemoteImageCache`.
/// Synchronously resolves memory-only (`NSCache`) hits in `init` and performs disk reads +
/// ImageIO downsampling strictly off MainActor inside `.task(id:)`.
public struct CachedRemoteImage<Content: View, Placeholder: View, Failure: View>: View {
    private let url: URL
    private let placeholderDelay: Duration?
    private let maxPixelSize: Int
    private let telemetrySurface: ReliabilityImageSurface?
    private let onFailure: (() -> Void)?
    private let content: (Image) -> Content
    private let placeholder: () -> Placeholder
    private let failure: () -> Failure

    @State private var loadedImage: UIImage?
    @State private var loadedURL: URL?
    @State private var didFail: Bool = false
    @State private var showDelayedPlaceholder: Bool

    public init(
        url: URL,
        placeholderDelay: Duration? = nil,
        maxPixelSize: Int = RemoteImageCache.defaultMaxPixelSize,
        telemetrySurface: ReliabilityImageSurface? = nil,
        onFailure: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.placeholderDelay = placeholderDelay
        self.maxPixelSize = maxPixelSize
        self.telemetrySurface = telemetrySurface
        self.onFailure = onFailure
        self.content = content
        self.placeholder = placeholder
        self.failure = failure
        // Strictly memory-only (NSCache) lookup — zero disk I/O or decode on MainActor.
        let initial = RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize)
        self._loadedImage = State(initialValue: initial)
        self._loadedURL = State(initialValue: initial != nil ? url : nil)
        self._showDelayedPlaceholder = State(initialValue: placeholderDelay == nil)
    }

    private var resolvedImage: UIImage? {
        if loadedURL == url, let loadedImage {
            return loadedImage
        }
        return RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize)
    }

    public var body: some View {
        Group {
            if let uiImage = resolvedImage {
                content(Image(uiImage: uiImage))
            } else if didFail {
                failure()
            } else if showDelayedPlaceholder {
                placeholder()
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            // Do not re-emit telemetry on unchanged memory-cache hits during scroll/re-appearance.
            if loadedURL == url && loadedImage != nil {
                didFail = false
                return
            }
            if let cached = RemoteImageCache.shared.memoryImage(for: url, maxPixelSize: maxPixelSize) {
                loadedImage = cached
                loadedURL = url
                didFail = false
                return
            }

            let timer = ReliabilityOperationTimer()
            loadedImage = nil
            loadedURL = nil
            didFail = false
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
                maxPixelSize: maxPixelSize
            )
            delayTask?.cancel()
            guard !Task.isCancelled else { return }

            let elapsedMS = timer.elapsedMilliseconds()
            if let fetched = outcome.image {
                loadedImage = fetched
                loadedURL = url
                didFail = false
                if let surface = telemetrySurface {
                    LiveServicesManager.reliabilityTelemetry.recordArticleImageLoad(
                        operationID: timer.operationID,
                        surface: surface,
                        result: .success,
                        cacheHit: outcome.cacheSource,
                        durationMS: elapsedMS,
                        networkState: .online
                    )
                }
            } else {
                didFail = true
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
                        networkState: networkState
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
                        FullScreenImageViewer(url: url)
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

/// Uncropped natural-aspect remote image for editorial charts, diagrams, and embedded tweet photos.
/// Preserves 100% of the image without cropping top/bottom labels and opens `FullScreenImageViewer` on tap.
public struct NaturalFitRemoteImage: View {
    public let url: URL
    public var cornerRadius: CGFloat = 10
    public var maxHeight: CGFloat = 440
    public var surfaceColor: Color = Color.secondary.opacity(0.12)
    public var onOpenFullScreen: ((URL) -> Void)? = nil

    @State private var isShowingFullScreen: Bool = false
    @Namespace private var naturalZoomNamespace

    public init(
        url: URL,
        cornerRadius: CGFloat = 10,
        maxHeight: CGFloat = 440,
        surfaceColor: Color = Color.secondary.opacity(0.12),
        onOpenFullScreen: ((URL) -> Void)? = nil
    ) {
        self.url = url
        self.cornerRadius = cornerRadius
        self.maxHeight = maxHeight
        self.surfaceColor = surfaceColor
        self.onOpenFullScreen = onOpenFullScreen
    }

    public var body: some View {
        let remoteImage = CachedRemoteImage(
            url: url,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize,
            telemetrySurface: .articleInline,
            content: { image in
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let onOpenFullScreen {
                            onOpenFullScreen(url)
                        } else {
                            isShowingFullScreen = true
                        }
                    }
            },
            placeholder: {
                ZStack {
                    surfaceColor
                    DelayedProgressIndicator()
                }
                .frame(maxWidth: .infinity)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            },
            failure: {
                ZStack {
                    surfaceColor
                    Label("Image unavailable offline", systemImage: "photo")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        )

        if onOpenFullScreen != nil {
            remoteImage
        } else {
            remoteImage
                .matchedTransitionSource(id: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace)
                .fullScreenCover(isPresented: $isShowingFullScreen) {
                    FullScreenImageViewer(url: url)
                        .navigationTransition(.zoom(sourceID: "natural-zoom-\(url.absoluteString)", in: naturalZoomNamespace))
                }
        }
    }
}

private struct DelayedProgressIndicator: View {
    @State private var isVisible = false

    var body: some View {
        Group {
            if isVisible {
                ProgressView()
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled {
                isVisible = true
            }
        }
    }
}

/// Native full-screen zoomable lightbox viewer for article banners, inline diagrams, and tweet media.
public struct FullScreenImageViewer: View {
    public let url: URL

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0

    public init(url: URL) {
        self.url = url
    }

    public var body: some View {
        ZStack {
            CachedRemoteImage(
                url: url,
                placeholderDelay: .milliseconds(150),
                maxPixelSize: 2400,
                telemetrySurface: .fullScreen,
                content: { image in
                    image
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(x: offset.width, y: offset.height + dismissDragY)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    let proposed = lastScale * value.magnification
                                    scale = min(max(proposed, 1.0), 4.5)
                                }
                                .onEnded { _ in
                                    if scale <= 1.02 {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            scale = 1.0
                                            lastScale = 1.0
                                            offset = .zero
                                            lastOffset = .zero
                                        }
                                    } else {
                                        lastScale = scale
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 12)
                                .onChanged { value in
                                    if scale > 1.05 {
                                        offset = CGSize(
                                            width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height
                                        )
                                    } else if abs(value.translation.height) > abs(value.translation.width) {
                                        dismissDragY = value.translation.height
                                    }
                                }
                                .onEnded { value in
                                    if scale > 1.05 {
                                        lastOffset = offset
                                    } else if abs(value.translation.height) > 110 {
                                        dismiss()
                                    } else {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            dismissDragY = 0
                                        }
                                    }
                                }
                        )
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy(duration: 0.24)) {
                                if scale > 1.1 {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 2.5
                                    lastScale = 2.5
                                }
                            }
                        }
                },
                placeholder: {
                    ProgressView()
                        .tint(.white)
                },
                failure: {
                    VStack(spacing: 10) {
                        Image(systemName: "photo")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.6))
                        Text("Image unavailable")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .readerPodGlassCircle(interactive: true)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Share image")

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .readerPodGlassCircle(interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close image viewer")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .background {
            Color.black
                .opacity(max(0.35, 1.0 - abs(dismissDragY) / 360.0))
                .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
    }
}
