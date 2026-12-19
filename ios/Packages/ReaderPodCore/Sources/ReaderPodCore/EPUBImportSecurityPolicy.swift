import Foundation

// MARK: - EPUB / ZIP Security Limits & Error Taxonomy

/// Explicit, bounded resource and safety limits enforced before and during EPUB archive reading.
public struct EPUBSecurityLimits: Equatable, Hashable, Sendable {
    public let maxArchiveBytes: Int64
    public let maxEntryCount: Int
    public let maxSingleEntryUncompressedBytes: Int64
    public let maxTextEntryUncompressedBytes: Int64
    public let maxTotalUncompressedBytes: Int64
    public let maxCompressionRatio: Double
    public let compressionRatioThresholdBytes: Int64
    public let maxPathBytes: Int
    public let maxPathDepth: Int
    public let maxChapters: Int
    public let maxBlocks: Int

    public init(
        maxArchiveBytes: Int64 = 100 * 1024 * 1024,
        maxEntryCount: Int = 4_000,
        maxSingleEntryUncompressedBytes: Int64 = 32 * 1024 * 1024,
        maxTextEntryUncompressedBytes: Int64 = 16 * 1024 * 1024,
        maxTotalUncompressedBytes: Int64 = 128 * 1024 * 1024,
        maxCompressionRatio: Double = 100.0,
        compressionRatioThresholdBytes: Int64 = 1 * 1024 * 1024,
        maxPathBytes: Int = 1_024,
        maxPathDepth: Int = 32,
        maxChapters: Int = 250,
        maxBlocks: Int = 1_500
    ) {
        self.maxArchiveBytes = max(1, maxArchiveBytes)
        self.maxEntryCount = max(1, maxEntryCount)
        self.maxSingleEntryUncompressedBytes = max(1, maxSingleEntryUncompressedBytes)
        self.maxTextEntryUncompressedBytes = max(1, min(maxTextEntryUncompressedBytes, maxSingleEntryUncompressedBytes))
        self.maxTotalUncompressedBytes = max(self.maxSingleEntryUncompressedBytes, maxTotalUncompressedBytes)
        self.maxCompressionRatio = max(1.0, maxCompressionRatio)
        self.compressionRatioThresholdBytes = max(1, compressionRatioThresholdBytes)
        self.maxPathBytes = max(32, maxPathBytes)
        self.maxPathDepth = max(2, maxPathDepth)
        self.maxChapters = max(1, maxChapters)
        self.maxBlocks = max(1, maxBlocks)
    }

    public static let `default` = EPUBSecurityLimits()
}

/// Fail-closed security and structural errors raised when validating or reading an EPUB archive.
public enum EPUBSecurityError: Error, LocalizedError, Equatable, Hashable, Sendable {
    case emptyArchive
    case archiveTooLarge(actualBytes: Int64, maxBytes: Int64)
    case corruptArchive(reason: String)
    case tooManyEntries(count: Int, maxCount: Int)
    case symlinkEntryForbidden(path: String)
    case pathTraversalDetected(rawPath: String)
    case invalidEntryPath(rawPath: String, reason: String)
    case duplicateNormalizedPath(path: String)
    case entryTooLarge(path: String, actualBytes: Int64, maxBytes: Int64)
    case totalUncompressedSizeExceeded(actualBytes: Int64, maxBytes: Int64)
    case suspiciousCompressionRatio(path: String, ratio: Double, maxRatio: Double)
    case encryptedEntryForbidden(path: String)
    case drmProtected(reason: String)
    case missingContainerManifest
    case invalidContainerManifest(reason: String)
    case invalidOPFPackage(reason: String)
    case emptySpineOrContent

    public var errorDescription: String? {
        switch self {
        case .emptyArchive:
            return String(localized: "This EPUB archive is empty.", bundle: .module, comment: "EPUB import error for an empty archive")
        case .archiveTooLarge(_, let maxBytes):
            let maxMB = max(1, maxBytes / (1024 * 1024))
            return String(localized: "This EPUB file exceeds the maximum supported size (\(maxMB) MB).", bundle: .module, comment: "EPUB import error when file exceeds maximum size in MB")
        case .corruptArchive:
            return String(localized: "This file is not a valid or readable EPUB archive.", bundle: .module, comment: "EPUB import error for corrupt archive")
        case .tooManyEntries(_, let maxCount):
            return String(localized: "This EPUB archive contains too many entries (limit \(maxCount)) and was rejected for safety.", bundle: .module, comment: "EPUB import error when archive has too many entries")
        case .symlinkEntryForbidden:
            return String(localized: "This EPUB archive contains an unsafe symbolic link entry and was rejected.", bundle: .module, comment: "EPUB import security error for symlink entry")
        case .pathTraversalDetected:
            return String(localized: "This EPUB archive contains an unsafe path traversal entry and was rejected.", bundle: .module, comment: "EPUB import security error for path traversal entry")
        case .invalidEntryPath(_, let reason):
            return String(localized: "This EPUB archive contains an invalid entry path (\(reason)) and was rejected.", bundle: .module, comment: "EPUB import security error for invalid entry path")
        case .duplicateNormalizedPath:
            return String(localized: "This EPUB archive contains colliding duplicate entry paths and was rejected.", bundle: .module, comment: "EPUB import security error for colliding paths")
        case .entryTooLarge:
            return String(localized: "An entry inside this EPUB archive exceeds the safe decompression size limit.", bundle: .module, comment: "EPUB import security error for oversized entry")
        case .totalUncompressedSizeExceeded:
            return String(localized: "This EPUB archive exceeds the total safe uncompressed size limit.", bundle: .module, comment: "EPUB import security error for total uncompressed size")
        case .suspiciousCompressionRatio:
            return String(localized: "This EPUB archive exhibits an unsafe compression ratio and was rejected.", bundle: .module, comment: "EPUB import security error for zip-bomb ratio")
        case .encryptedEntryForbidden, .drmProtected:
            return String(localized: "This EPUB is DRM-protected or encrypted and cannot be imported. Use a DRM-free EPUB instead.", bundle: .module, comment: "EPUB import error for DRM-protected files")
        case .missingContainerManifest, .invalidContainerManifest:
            return String(localized: "This EPUB archive is missing a valid META-INF/container.xml manifest.", bundle: .module, comment: "EPUB import error for missing container.xml")
        case .invalidOPFPackage:
            return String(localized: "This EPUB archive does not contain a valid OPF package document.", bundle: .module, comment: "EPUB import error for invalid OPF package")
        case .emptySpineOrContent:
            return String(localized: "No readable chapters were found inside this EPUB archive.", bundle: .module, comment: "EPUB import error when archive has no readable chapters")
        }
    }
}

// MARK: - Archive Inventory & Streaming Guard Models

public enum EPUBArchiveEntryKind: String, Equatable, Hashable, Sendable {
    case file
    case directory
    case symlink
}

/// Library-agnostic descriptor for a ZIP archive entry (populated from `ZIPFoundation.Entry` or test fixtures).
public struct EPUBArchiveEntryDescriptor: Equatable, Hashable, Sendable {
    public let rawPath: String
    public let kind: EPUBArchiveEntryKind
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64
    public let isEncrypted: Bool

    public init(
        rawPath: String,
        kind: EPUBArchiveEntryKind = .file,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        isEncrypted: Bool = false
    ) {
        self.rawPath = rawPath
        self.kind = kind
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
        self.isEncrypted = isEncrypted
    }
}

public struct EPUBValidatedEntry: Equatable, Hashable, Sendable {
    public let normalizedPath: String
    public let rawPath: String
    public let kind: EPUBArchiveEntryKind
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64

    public init(
        normalizedPath: String,
        rawPath: String,
        kind: EPUBArchiveEntryKind,
        compressedSize: UInt64,
        uncompressedSize: UInt64
    ) {
        self.normalizedPath = normalizedPath
        self.rawPath = rawPath
        self.kind = kind
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
    }
}

public struct EPUBArchiveValidationReport: Equatable, Hashable, Sendable {
    public let validatedEntries: [EPUBValidatedEntry]
    public let entriesByLowerPath: [String: EPUBValidatedEntry]
    public let totalDeclaredUncompressedBytes: Int64
    public let hasEncryptionManifest: Bool

    public init(
        validatedEntries: [EPUBValidatedEntry],
        entriesByLowerPath: [String: EPUBValidatedEntry],
        totalDeclaredUncompressedBytes: Int64,
        hasEncryptionManifest: Bool
    ) {
        self.validatedEntries = validatedEntries
        self.entriesByLowerPath = entriesByLowerPath
        self.totalDeclaredUncompressedBytes = totalDeclaredUncompressedBytes
        self.hasEncryptionManifest = hasEncryptionManifest
    }

    public func entry(forNormalizedPath path: String) -> EPUBValidatedEntry? {
        entriesByLowerPath[path.lowercased()]
    }
}

/// Streaming byte accumulator used inside `ZIPFoundation`'s `extract(entry, consumer:)` closure
/// to defeat lying central-directory headers (zip-bombs that claim tiny sizes in headers).
public struct EPUBStreamingInflationGuard: Equatable, Sendable {
    public let limits: EPUBSecurityLimits
    public private(set) var archiveAccumulatedBytes: Int64 = 0

    public init(limits: EPUBSecurityLimits = .default) {
        self.limits = limits
    }

    public mutating func makeEntryTracker(
        path: String,
        compressedSize: UInt64,
        isTextEntry: Bool = true
    ) -> EntryTracker {
        EntryTracker(
            path: path,
            compressedSize: compressedSize,
            maxEntryBytes: isTextEntry ? limits.maxTextEntryUncompressedBytes : limits.maxSingleEntryUncompressedBytes
        )
    }

    public struct EntryTracker: Equatable, Sendable {
        public let path: String
        public let compressedSize: UInt64
        public let maxEntryBytes: Int64
        public private(set) var entryAccumulatedBytes: Int64 = 0

        public init(path: String, compressedSize: UInt64, maxEntryBytes: Int64) {
            self.path = path
            self.compressedSize = compressedSize
            self.maxEntryBytes = maxEntryBytes
        }

        mutating func add(_ chunkBytes: Int64) -> Int64 {
            let (next, overflow) = entryAccumulatedBytes.addingReportingOverflow(chunkBytes)
            entryAccumulatedBytes = overflow ? Int64.max : next
            return entryAccumulatedBytes
        }
    }

    /// Records a decompressed chunk and throws immediately if per-entry, cumulative archive,
    /// or actual compression-ratio caps are violated.
    public mutating func recordChunk(
        byteCount: Int,
        tracker: inout EntryTracker
    ) throws {
        guard byteCount >= 0 else {
            throw EPUBSecurityError.corruptArchive(reason: "Negative decompressed chunk size")
        }
        let delta = Int64(byteCount)
        let entryTotal = tracker.add(delta)
        if entryTotal > tracker.maxEntryBytes {
            throw EPUBSecurityError.entryTooLarge(
                path: tracker.path,
                actualBytes: entryTotal,
                maxBytes: tracker.maxEntryBytes
            )
        }

        let (nextArchiveTotal, archiveOverflow) = archiveAccumulatedBytes.addingReportingOverflow(delta)
        archiveAccumulatedBytes = archiveOverflow ? Int64.max : nextArchiveTotal
        if archiveAccumulatedBytes > limits.maxTotalUncompressedBytes {
            throw EPUBSecurityError.totalUncompressedSizeExceeded(
                actualBytes: archiveAccumulatedBytes,
                maxBytes: limits.maxTotalUncompressedBytes
            )
        }

        if entryTotal >= limits.compressionRatioThresholdBytes {
            if tracker.compressedSize == 0 {
                throw EPUBSecurityError.suspiciousCompressionRatio(
                    path: tracker.path,
                    ratio: .infinity,
                    maxRatio: limits.maxCompressionRatio
                )
            }
            let ratio = Double(entryTotal) / Double(tracker.compressedSize)
            if ratio > limits.maxCompressionRatio {
                throw EPUBSecurityError.suspiciousCompressionRatio(
                    path: tracker.path,
                    ratio: ratio,
                    maxRatio: limits.maxCompressionRatio
                )
            }
        }
    }
}

// MARK: - EPUB Structure, TOC & Canonical Markdown Projection Models

public struct EPUBManifestItem: Equatable, Hashable, Sendable {
    public let id: String
    public let normalizedPath: String
    public let mediaType: String
    public let properties: Set<String>

    public init(id: String, normalizedPath: String, mediaType: String, properties: Set<String> = []) {
        self.id = id
        self.normalizedPath = normalizedPath
        self.mediaType = mediaType
        self.properties = properties
    }

    public var isTextDocument: Bool {
        let lowerType = mediaType.lowercased()
        let lowerPath = normalizedPath.lowercased()
        return lowerType.contains("xhtml")
            || lowerType.contains("html")
            || lowerPath.hasSuffix(".xhtml")
            || lowerPath.hasSuffix(".html")
            || lowerPath.hasSuffix(".htm")
    }
}

public struct EPUBSpineItem: Equatable, Hashable, Sendable {
    public let spineIndex: Int
    public let idref: String
    public let normalizedPath: String
    public let mediaType: String
    public let isLinear: Bool

    public init(
        spineIndex: Int,
        idref: String,
        normalizedPath: String,
        mediaType: String,
        isLinear: Bool
    ) {
        self.spineIndex = spineIndex
        self.idref = idref
        self.normalizedPath = normalizedPath
        self.mediaType = mediaType
        self.isLinear = isLinear
    }
}

public struct EPUBPackageStructure: Equatable, Hashable, Sendable {
    public let opfPath: String
    public let title: String?
    public let authors: [String]
    public let language: String?
    public let identifier: String?
    public let manifest: [String: EPUBManifestItem]
    public let spineItems: [EPUBSpineItem]
    public let tocNavPath: String?
    public let tocNCXPath: String?

    public init(
        opfPath: String,
        title: String?,
        authors: [String],
        language: String?,
        identifier: String?,
        manifest: [String: EPUBManifestItem],
        spineItems: [EPUBSpineItem],
        tocNavPath: String?,
        tocNCXPath: String?
    ) {
        self.opfPath = opfPath
        self.title = title
        self.authors = authors
        self.language = language
        self.identifier = identifier
        self.manifest = manifest
        self.spineItems = spineItems
        self.tocNavPath = tocNavPath
        self.tocNCXPath = tocNCXPath
    }

    public var orderedReadableSpineItems: [EPUBSpineItem] {
        let linear = spineItems.filter(\.isLinear)
        return linear.isEmpty ? spineItems : linear
    }
}

public struct EPUBTOCEntry: Equatable, Hashable, Sendable {
    public let title: String
    public let normalizedPath: String
    public let fragment: String?

    public init(title: String, normalizedPath: String, fragment: String? = nil) {
        self.title = title
        self.normalizedPath = normalizedPath
        self.fragment = fragment
    }
}

public struct EPUBChapterInput: Equatable, Hashable, Sendable {
    public let spineIndex: Int
    public let normalizedPath: String
    public let tocTitle: String?
    public let xhtmlData: Data
    public let markdownOverride: String?

    public init(
        spineIndex: Int,
        normalizedPath: String,
        tocTitle: String? = nil,
        xhtmlData: Data = Data(),
        markdownOverride: String? = nil
    ) {
        self.spineIndex = spineIndex
        self.normalizedPath = normalizedPath
        self.tocTitle = tocTitle
        self.xhtmlData = xhtmlData
        self.markdownOverride = markdownOverride
    }
}

/// Canonical Markdown-first (`markdown_v1`) + `EPUBLocatorBridge` projection of a validated EPUB.
public struct EPUBCanonicalProjection: Equatable, Sendable {
    public let title: String
    public let author: String?
    public let language: String?
    public let contentFormat: String
    public let markdownBody: String
    public let blocks: [ContentBlock]
    public let tocEntries: [EPUBTOCEntry]
    public let locatorBridge: EPUBLocatorBridge
    public let blockLocatorToEPUBLocator: [String: String]

    public init(
        title: String,
        author: String?,
        language: String?,
        contentFormat: String = "markdown_v1",
        markdownBody: String,
        blocks: [ContentBlock],
        tocEntries: [EPUBTOCEntry],
        locatorBridge: EPUBLocatorBridge,
        blockLocatorToEPUBLocator: [String: String]
    ) {
        self.title = title
        self.author = author
        self.language = language
        self.contentFormat = contentFormat
        self.markdownBody = markdownBody
        self.blocks = blocks
        self.tocEntries = tocEntries
        self.locatorBridge = locatorBridge
        self.blockLocatorToEPUBLocator = blockLocatorToEPUBLocator
    }
}

// MARK: - EPUB Import Security Policy & XML Validator

/// Fail-closed security validator and native-XML (`Foundation.XMLParser`) manifest/TOC/chapter
/// projector for DRM-free EPUB archives.
public enum EPUBImportSecurityPolicy: Sendable {
    private static let allowedFontObfuscationAlgorithms: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#rc"
    ]

    private static let fontFileExtensions: Set<String> = [
        "ttf", "otf", "woff", "woff2", "eot"
    ]

    private static let textEntryExtensions: Set<String> = [
        "xml", "opf", "ncx", "xhtml", "html", "htm", "css", "svg", "txt", "json", "smil", "js"
    ]

    // MARK: - 1. Archive Size & Path Validation (Fail-Closed Zip-Slip Guard)

    public static func validateArchiveSize(
        _ archiveBytes: Int64,
        limits: EPUBSecurityLimits = .default
    ) throws {
        guard archiveBytes > 0 else {
            throw EPUBSecurityError.emptyArchive
        }
        guard archiveBytes <= limits.maxArchiveBytes else {
            throw EPUBSecurityError.archiveTooLarge(
                actualBytes: archiveBytes,
                maxBytes: limits.maxArchiveBytes
            )
        }
    }

    /// Validates and canonicalizes a raw ZIP entry path.
    ///
    /// Strictly fails closed on:
    /// - NUL bytes or ASCII control characters (`0x00...0x1F`, `0x7F`)
    /// - Absolute POSIX/Windows paths (`/`, `\`, `//`, `C:\`) or URI schemes (`file:`, `http:`)
    /// - Traversal segments (`..`), including up to 2 passes of percent-decoding (`%2e%2e`, `%252e%252e`)
    /// - Excessive byte length or nesting depth
    public static func validateAndNormalizePath(
        _ rawPath: String,
        limits: EPUBSecurityLimits = .default
    ) throws -> String {
        guard !rawPath.isEmpty else {
            throw EPUBSecurityError.invalidEntryPath(rawPath: rawPath, reason: "empty path")
        }
        guard rawPath.utf8.count <= limits.maxPathBytes else {
            throw EPUBSecurityError.invalidEntryPath(
                rawPath: String(rawPath.prefix(64)),
                reason: "path exceeds \(limits.maxPathBytes) bytes"
            )
        }

        // Inspect raw path and up to 2 percent-decoded layers to defeat encoded zip-slip payloads.
        var candidate = rawPath
        for pass in 0...2 {
            try assertNoControlCharactersOrAbsolutePrefix(candidate, originalRawPath: rawPath)
            let slashNormalized = candidate.replacingOccurrences(of: "\\", with: "/")
            let segments = slashNormalized.split(separator: "/", omittingEmptySubsequences: false)
            for segment in segments {
                if segment == ".." {
                    throw EPUBSecurityError.pathTraversalDetected(rawPath: rawPath)
                }
            }
            if pass < 2, let decoded = candidate.removingPercentEncoding, decoded != candidate {
                candidate = decoded
            } else {
                break
            }
        }

        let slashNormalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        let rawSegments = slashNormalized.split(separator: "/", omittingEmptySubsequences: true)
        var cleanedSegments: [String] = []
        cleanedSegments.reserveCapacity(rawSegments.count)

        for segment in rawSegments {
            if segment == "." {
                continue
            }
            if segment == ".." {
                throw EPUBSecurityError.pathTraversalDetected(rawPath: rawPath)
            }
            cleanedSegments.append(String(segment))
        }

        guard !cleanedSegments.isEmpty else {
            throw EPUBSecurityError.invalidEntryPath(rawPath: rawPath, reason: "no path segments")
        }
        guard cleanedSegments.count <= limits.maxPathDepth else {
            throw EPUBSecurityError.invalidEntryPath(
                rawPath: rawPath,
                reason: "path depth exceeds \(limits.maxPathDepth)"
            )
        }

        return cleanedSegments.joined(separator: "/")
    }

    /// Resolves an OPF or TOC `href` relative to a base directory inside the EPUB container.
    ///
    /// Permits intra-container relative references (e.g. `../Text/ch1.xhtml` from `OEBPS/OPF/`
    /// resolving to `OEBPS/Text/ch1.xhtml`), while **failing closed** if any `..` step attempts
    /// to escape above the container root or introduces forbidden characters/schemes.
    public static func resolveRelativePath(
        _ rawHref: String,
        relativeToBaseDirectory baseDirectory: String,
        limits: EPUBSecurityLimits = .default
    ) throws -> (normalizedPath: String, fragment: String?) {
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EPUBSecurityError.invalidEntryPath(rawPath: rawHref, reason: "empty href")
        }

        // Strip #fragment and ?query BEFORE percent-decoding so `%23` in filenames is preserved.
        let fragmentSplit = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let beforeFragment = String(fragmentSplit[0])
        let fragment = fragmentSplit.count > 1 ? String(fragmentSplit[1]) : nil
        let beforeQuery = String(beforeFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])

        let decodedOnce = beforeQuery.removingPercentEncoding ?? beforeQuery
        try assertNoControlCharactersOrAbsolutePrefix(decodedOnce, originalRawPath: rawHref, allowLeadingSlash: true)

        // Check a second decode pass for double-encoded control bytes, drive prefixes, or `..` traversal tricks.
        if let decodedTwice = decodedOnce.removingPercentEncoding, decodedTwice != decodedOnce {
            try assertNoControlCharactersOrAbsolutePrefix(decodedTwice, originalRawPath: rawHref, allowLeadingSlash: true)
            let twiceSlashFixed = decodedTwice.replacingOccurrences(of: "\\", with: "/")
            for segment in twiceSlashFixed.split(separator: "/", omittingEmptySubsequences: false) where segment == ".." {
                throw EPUBSecurityError.pathTraversalDetected(rawPath: rawHref)
            }
        }

        let slashFixed = decodedOnce.replacingOccurrences(of: "\\", with: "/")
        var stack: [String] = []
        if !slashFixed.hasPrefix("/") {
            let normalizedBase = baseDirectory.replacingOccurrences(of: "\\", with: "/")
            for seg in normalizedBase.split(separator: "/", omittingEmptySubsequences: true) where seg != "." {
                stack.append(String(seg))
            }
        }

        for segment in slashFixed.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." {
                continue
            } else if segment == ".." {
                guard !stack.isEmpty else {
                    throw EPUBSecurityError.pathTraversalDetected(rawPath: rawHref)
                }
                stack.removeLast()
            } else {
                stack.append(String(segment))
            }
        }

        guard !stack.isEmpty else {
            throw EPUBSecurityError.invalidEntryPath(rawPath: rawHref, reason: "empty resolved href")
        }
        guard stack.count <= limits.maxPathDepth else {
            throw EPUBSecurityError.invalidEntryPath(
                rawPath: rawHref,
                reason: "resolved href exceeds max depth \(limits.maxPathDepth)"
            )
        }

        let joined = stack.joined(separator: "/")
        guard joined.utf8.count <= limits.maxPathBytes else {
            throw EPUBSecurityError.invalidEntryPath(
                rawPath: rawHref,
                reason: "resolved href exceeds max path bytes"
            )
        }

        return (joined, fragment)
    }

    // MARK: - 1b. Pre-Flight ZIP Central Directory Encryption & Completeness Audit

    /// Audits PKWARE Central Directory flags strictly to detect ZIP-level encryption (GPBF bit 0 or
    /// WinZip AES method 99) and silent iterator truncation (`ZIPFoundation`'s `Archive.makeIterator()`
    /// terminates early without throwing when `Entry.init?` returns `nil` on an encrypted entry).
    ///
    /// Does NOT decompress or parse file payloads; all archive reading remains owned by `ZIPFoundation`.
    public static func assertNoZIPEncryptedOrTruncatedEntries(
        in data: Data,
        enumeratedEntryCount: Int,
        limits: EPUBSecurityLimits = .default
    ) throws {
        let bytes = data.startIndex == 0 ? data : Data(data)
        guard bytes.count >= 22 else {
            throw EPUBSecurityError.corruptArchive(reason: "Archive shorter than ZIP EOCD header")
        }

        // Locate End of Central Directory (PK\x05\x06) within the trailing 64 KiB + 22 bytes.
        let minOffset = max(0, bytes.count - 65_557)
        var eocdOffset: Int?
        var pos = bytes.count - 22
        while pos >= minOffset {
            if bytes[pos] == 0x50 && bytes[pos + 1] == 0x4B && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06 {
                let commentLen = Int(readLittleEndianUInt16(bytes, at: pos + 20))
                if pos + 22 + commentLen <= bytes.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else {
            throw EPUBSecurityError.corruptArchive(reason: "Missing ZIP End of Central Directory record")
        }

        var expectedEntries = UInt64(readLittleEndianUInt16(bytes, at: eocd + 10))
        var cdSize = UInt64(readLittleEndianUInt32(bytes, at: eocd + 12))
        var cdOffset = UInt64(readLittleEndianUInt32(bytes, at: eocd + 16))

        // Resolve ZIP64 EOCD Locator (PK\x06\x07) & Record (PK\x06\x06) when 32-bit fields are saturated.
        if expectedEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            let locatorOffset = eocd - 20
            guard locatorOffset >= 0,
                  bytes[locatorOffset] == 0x50, bytes[locatorOffset + 1] == 0x4B,
                  bytes[locatorOffset + 2] == 0x06, bytes[locatorOffset + 3] == 0x07 else {
                throw EPUBSecurityError.corruptArchive(reason: "Missing ZIP64 EOCD locator")
            }
            let zip64Offset64 = readLittleEndianUInt64(bytes, at: locatorOffset + 8)
            guard bytes.count >= 56,
                  zip64Offset64 <= UInt64(bytes.count - 56) else {
                throw EPUBSecurityError.corruptArchive(reason: "Out-of-bounds ZIP64 EOCD record")
            }
            let z64 = Int(zip64Offset64)
            guard bytes[z64] == 0x50, bytes[z64 + 1] == 0x4B,
                  bytes[z64 + 2] == 0x06, bytes[z64 + 3] == 0x06 else {
                throw EPUBSecurityError.corruptArchive(reason: "Invalid ZIP64 EOCD signature")
            }
            expectedEntries = readLittleEndianUInt64(bytes, at: z64 + 32)
            cdSize = readLittleEndianUInt64(bytes, at: z64 + 40)
            cdOffset = readLittleEndianUInt64(bytes, at: z64 + 48)
        }

        if expectedEntries > UInt64(limits.maxEntryCount) {
            throw EPUBSecurityError.tooManyEntries(
                count: Int(min(expectedEntries, UInt64(Int.max))),
                maxCount: limits.maxEntryCount
            )
        }
        guard cdOffset <= UInt64(bytes.count),
              cdSize <= UInt64(bytes.count) - cdOffset else {
            throw EPUBSecurityError.corruptArchive(reason: "Central Directory bounds exceed archive size")
        }

        var cursor = Int(cdOffset)
        let cdEnd = cursor + Int(cdSize)
        var scannedCount = 0

        while cursor + 46 <= cdEnd {
            guard bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else {
                throw EPUBSecurityError.corruptArchive(reason: "Corrupt Central Directory header signature")
            }

            let gpbf = readLittleEndianUInt16(bytes, at: cursor + 8)
            let compressionMethod = readLittleEndianUInt16(bytes, at: cursor + 10)
            let nameLen = Int(readLittleEndianUInt16(bytes, at: cursor + 28))
            let extraLen = Int(readLittleEndianUInt16(bytes, at: cursor + 30))
            let commentLen = Int(readLittleEndianUInt16(bytes, at: cursor + 32))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            let nextCursor = nameEnd + extraLen + commentLen
            guard nextCursor <= cdEnd else {
                throw EPUBSecurityError.corruptArchive(reason: "Truncated Central Directory entry record")
            }

            let nameData = bytes.subdata(in: nameStart..<nameEnd)
            let rawName = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? "<unnamed>"

            // Fail closed on ZIP general-purpose bit 0 (encrypted) or WinZip AES (method 99).
            if (gpbf & 0x0001) != 0 || compressionMethod == 99 {
                throw EPUBSecurityError.encryptedEntryForbidden(path: rawName)
            }

            scannedCount += 1
            if scannedCount > limits.maxEntryCount {
                throw EPUBSecurityError.tooManyEntries(count: scannedCount, maxCount: limits.maxEntryCount)
            }
            cursor = nextCursor
        }

        if UInt64(scannedCount) != expectedEntries {
            throw EPUBSecurityError.corruptArchive(
                reason: "Central Directory entry count mismatch (\(scannedCount) != \(expectedEntries))"
            )
        }
        if enumeratedEntryCount != scannedCount {
            throw EPUBSecurityError.corruptArchive(
                reason: "Archive iteration stopped early (\(enumeratedEntryCount) of \(scannedCount) entries)"
            )
        }
    }

    private static func readLittleEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readLittleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readLittleEndianUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let low = UInt64(readLittleEndianUInt32(data, at: offset))
        let high = UInt64(readLittleEndianUInt32(data, at: offset + 4))
        return low | (high << 32)
    }

    // MARK: - 2. Full Archive Inventory Validation (Zip-Slip, Zip-Bomb, Symlinks, DRM Indicators)

    public static func validateArchiveInventory(
        archiveBytes: Int64,
        entries: [EPUBArchiveEntryDescriptor],
        limits: EPUBSecurityLimits = .default
    ) throws -> EPUBArchiveValidationReport {
        try validateArchiveSize(archiveBytes, limits: limits)

        guard !entries.isEmpty else {
            throw EPUBSecurityError.corruptArchive(reason: "Archive contains zero entries")
        }
        guard entries.count <= limits.maxEntryCount else {
            throw EPUBSecurityError.tooManyEntries(count: entries.count, maxCount: limits.maxEntryCount)
        }

        var validated: [EPUBValidatedEntry] = []
        validated.reserveCapacity(entries.count)
        var byLowerPath: [String: EPUBValidatedEntry] = [:]
        byLowerPath.reserveCapacity(entries.count)
        var totalDeclaredUncompressed: Int64 = 0
        var hasEncryptionManifest = false

        for entry in entries {
            if entry.kind == .symlink {
                throw EPUBSecurityError.symlinkEntryForbidden(path: entry.rawPath)
            }

            // Directory entries still undergo path traversal validation, then are skipped from file map.
            let isDirectoryPath = entry.kind == .directory || entry.rawPath.hasSuffix("/") || entry.rawPath.hasSuffix("\\")
            let normalized = try validateAndNormalizePath(entry.rawPath, limits: limits)

            if entry.isEncrypted {
                throw EPUBSecurityError.encryptedEntryForbidden(path: normalized)
            }

            if isDirectoryPath {
                continue
            }

            let lowerPath = normalized.lowercased()
            if byLowerPath[lowerPath] != nil {
                throw EPUBSecurityError.duplicateNormalizedPath(path: normalized)
            }

            // Immediate fail-closed check on known DRM license/rights files.
            if lowerPath == "meta-inf/rights.xml" {
                throw EPUBSecurityError.drmProtected(reason: "META-INF/rights.xml DRM rights descriptor detected")
            }
            if lowerPath == "meta-inf/license.lcpl" || lowerPath.hasSuffix(".lcpl") {
                throw EPUBSecurityError.drmProtected(reason: "Readium LCP DRM license file detected")
            }
            if lowerPath == "meta-inf/sinf.xml" {
                throw EPUBSecurityError.drmProtected(reason: "Apple FairPlay DRM sinf.xml detected")
            }
            if lowerPath == "meta-inf/encryption.xml" {
                hasEncryptionManifest = true
            }

            let declaredUncompressed = entry.uncompressedSize > UInt64(Int64.max)
                ? Int64.max
                : Int64(entry.uncompressedSize)

            let maxAllowedForEntry = isTextEntry(path: lowerPath)
                ? limits.maxTextEntryUncompressedBytes
                : limits.maxSingleEntryUncompressedBytes
            if declaredUncompressed > maxAllowedForEntry {
                throw EPUBSecurityError.entryTooLarge(
                    path: normalized,
                    actualBytes: declaredUncompressed,
                    maxBytes: maxAllowedForEntry
                )
            }

            let (nextTotal, overflow) = totalDeclaredUncompressed.addingReportingOverflow(declaredUncompressed)
            totalDeclaredUncompressed = overflow ? Int64.max : nextTotal
            if totalDeclaredUncompressed > limits.maxTotalUncompressedBytes {
                throw EPUBSecurityError.totalUncompressedSizeExceeded(
                    actualBytes: totalDeclaredUncompressed,
                    maxBytes: limits.maxTotalUncompressedBytes
                )
            }

            if declaredUncompressed > 0 && entry.compressedSize == 0 {
                throw EPUBSecurityError.suspiciousCompressionRatio(
                    path: normalized,
                    ratio: .infinity,
                    maxRatio: limits.maxCompressionRatio
                )
            }

            if declaredUncompressed >= limits.compressionRatioThresholdBytes, entry.compressedSize > 0 {
                let ratio = Double(declaredUncompressed) / Double(entry.compressedSize)
                if ratio > limits.maxCompressionRatio {
                    throw EPUBSecurityError.suspiciousCompressionRatio(
                        path: normalized,
                        ratio: ratio,
                        maxRatio: limits.maxCompressionRatio
                    )
                }
            }

            let item = EPUBValidatedEntry(
                normalizedPath: normalized,
                rawPath: entry.rawPath,
                kind: entry.kind,
                compressedSize: entry.compressedSize,
                uncompressedSize: entry.uncompressedSize
            )
            validated.append(item)
            byLowerPath[lowerPath] = item
        }

        guard !validated.isEmpty else {
            throw EPUBSecurityError.corruptArchive(reason: "Archive contains no readable file entries")
        }

        return EPUBArchiveValidationReport(
            validatedEntries: validated,
            entriesByLowerPath: byLowerPath,
            totalDeclaredUncompressedBytes: totalDeclaredUncompressed,
            hasEncryptionManifest: hasEncryptionManifest
        )
    }

    public static func isTextEntry(path: String) -> Bool {
        let lower = path.lowercased()
        guard let dotIndex = lower.lastIndex(of: ".") else { return false }
        let ext = String(lower[lower.index(after: dotIndex)...])
        return textEntryExtensions.contains(ext)
    }

    // MARK: - 3. Fail-Closed DRM Inspection (`META-INF/encryption.xml`)

    /// Inspects `META-INF/encryption.xml` using `Foundation.XMLParser` (XXE disabled).
    ///
    /// Permits ONLY standard IDPF/Adobe font obfuscation applied strictly to font resources.
    /// Fails closed on malformed XML, unknown ciphers, Adobe ADEPT, Readium LCP, FairPlay,
    /// AES content encryption, or font obfuscation misapplied to non-font resources.
    public static func verifyEncryptionXMLHasNoContentDRM(_ encryptionXMLData: Data) throws {
        guard !encryptionXMLData.isEmpty else {
            throw EPUBSecurityError.drmProtected(reason: "Empty META-INF/encryption.xml")
        }

        let delegate = EncryptionXMLDelegate()
        let parser = XMLParser(data: encryptionXMLData)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false

        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "Malformed XML"
            throw EPUBSecurityError.drmProtected(reason: "Unreadable META-INF/encryption.xml (\(reason))")
        }

        for record in delegate.records {
            let algorithm = (record.algorithm ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let uri = (record.cipherURI ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            guard allowedFontObfuscationAlgorithms.contains(algorithm) else {
                throw EPUBSecurityError.drmProtected(
                    reason: "Unsupported or content-DRM encryption algorithm: \(algorithm.isEmpty ? "unspecified" : algorithm)"
                )
            }

            // Require an explicit font file extension so font-obfuscation URI cannot mask encrypted XHTML.
            let cleanURI = uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri
            let ext = cleanURI.split(separator: ".").last.map(String.init) ?? ""
            guard !ext.isEmpty && fontFileExtensions.contains(ext) else {
                throw EPUBSecurityError.drmProtected(
                    reason: "Encryption target '\(record.cipherURI ?? "<missing>")' is not an obfuscated font resource"
                )
            }
        }
    }

    // MARK: - 4. `META-INF/container.xml` & OPF Package Parsing

    public static func parseContainerRootfilePath(
        _ containerXMLData: Data,
        limits: EPUBSecurityLimits = .default
    ) throws -> String {
        guard !containerXMLData.isEmpty else {
            throw EPUBSecurityError.missingContainerManifest
        }
        let delegate = ContainerXMLDelegate()
        let parser = XMLParser(data: containerXMLData)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false

        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "Malformed XML"
            throw EPUBSecurityError.invalidContainerManifest(reason: reason)
        }

        guard let rawFullPath = delegate.preferredRootfilePath ?? delegate.firstRootfilePath,
              !rawFullPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EPUBSecurityError.invalidContainerManifest(reason: "No rootfile full-path found")
        }

        return try validateAndNormalizePath(
            rawFullPath.trimmingCharacters(in: .whitespacesAndNewlines),
            limits: limits
        )
    }

    public static func parseOPFPackage(
        _ opfXMLData: Data,
        opfPath: String,
        limits: EPUBSecurityLimits = .default
    ) throws -> EPUBPackageStructure {
        guard !opfXMLData.isEmpty else {
            throw EPUBSecurityError.invalidOPFPackage(reason: "OPF document is empty")
        }

        let normalizedOPFPath = try validateAndNormalizePath(opfPath, limits: limits)
        let baseDir = parentDirectory(of: normalizedOPFPath)

        let delegate = OPFPackageXMLDelegate()
        let parser = XMLParser(data: opfXMLData)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false

        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "Malformed OPF XML"
            throw EPUBSecurityError.invalidOPFPackage(reason: reason)
        }

        var manifest: [String: EPUBManifestItem] = [:]
        manifest.reserveCapacity(delegate.rawManifestItems.count)
        var tocNavPath: String?
        var fallbackNCXPath: String?

        for rawItem in delegate.rawManifestItems {
            let resolved = try resolveRelativePath(rawItem.href, relativeToBaseDirectory: baseDir, limits: limits)
            let properties = Set(
                rawItem.properties
                    .split(whereSeparator: \.isWhitespace)
                    .map { $0.lowercased() }
            )
            let item = EPUBManifestItem(
                id: rawItem.id,
                normalizedPath: resolved.normalizedPath,
                mediaType: rawItem.mediaType,
                properties: properties
            )
            manifest[item.id] = item
            if properties.contains("nav"), tocNavPath == nil {
                tocNavPath = item.normalizedPath
            }
            if rawItem.mediaType.lowercased() == "application/x-dtbncx+xml", fallbackNCXPath == nil {
                fallbackNCXPath = item.normalizedPath
            }
        }

        var tocNCXPath: String?
        if let spineTOCID = delegate.spineTOCID, let ncxItem = manifest[spineTOCID] {
            tocNCXPath = ncxItem.normalizedPath
        } else {
            tocNCXPath = fallbackNCXPath
        }

        var spineItems: [EPUBSpineItem] = []
        var seenPaths = Set<String>()
        var spineOrdinal = 0
        for rawSpine in delegate.rawSpineRefs {
            guard let item = manifest[rawSpine.idref], item.isTextDocument else { continue }
            if seenPaths.insert(item.normalizedPath.lowercased()).inserted {
                spineItems.append(
                    EPUBSpineItem(
                        spineIndex: spineOrdinal,
                        idref: rawSpine.idref,
                        normalizedPath: item.normalizedPath,
                        mediaType: item.mediaType,
                        isLinear: rawSpine.isLinear
                    )
                )
                spineOrdinal += 1
            }
        }

        let cleanedAuthors = delegate.authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return EPUBPackageStructure(
            opfPath: normalizedOPFPath,
            title: delegate.title?.trimmingCharacters(in: .whitespacesAndNewlines),
            authors: cleanedAuthors,
            language: delegate.language?.trimmingCharacters(in: .whitespacesAndNewlines),
            identifier: delegate.identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
            manifest: manifest,
            spineItems: spineItems,
            tocNavPath: tocNavPath,
            tocNCXPath: tocNCXPath
        )
    }

    // MARK: - 5. EPUB 3 Nav & EPUB 2 NCX Table of Contents Parsing

    public static func parseEPUB3NavTOC(
        _ navXHTMLData: Data,
        navPath: String,
        limits: EPUBSecurityLimits = .default
    ) -> [EPUBTOCEntry] {
        guard !navXHTMLData.isEmpty else { return [] }
        let baseDir = parentDirectory(of: navPath)
        let delegate = EPUB3NavTOCDelegate()
        let parser = XMLParser(data: navXHTMLData)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        guard parser.parse() else { return [] }

        var entries: [EPUBTOCEntry] = []
        for raw in delegate.rawEntries {
            guard let resolved = try? resolveRelativePath(
                raw.href,
                relativeToBaseDirectory: baseDir,
                limits: limits
            ) else { continue }
            let cleanTitle = raw.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !cleanTitle.isEmpty else { continue }
            entries.append(
                EPUBTOCEntry(
                    title: cleanTitle,
                    normalizedPath: resolved.normalizedPath,
                    fragment: resolved.fragment
                )
            )
        }
        return entries
    }

    public static func parseEPUB2NCXTOC(
        _ ncxXMLData: Data,
        ncxPath: String,
        limits: EPUBSecurityLimits = .default
    ) -> [EPUBTOCEntry] {
        guard !ncxXMLData.isEmpty else { return [] }
        let baseDir = parentDirectory(of: ncxPath)
        let delegate = EPUB2NCXTOCDelegate()
        let parser = XMLParser(data: ncxXMLData)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        guard parser.parse() else { return [] }

        var entries: [EPUBTOCEntry] = []
        for raw in delegate.rawEntries {
            guard let resolved = try? resolveRelativePath(
                raw.src,
                relativeToBaseDirectory: baseDir,
                limits: limits
            ) else { continue }
            let cleanTitle = raw.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !cleanTitle.isEmpty else { continue }
            entries.append(
                EPUBTOCEntry(
                    title: cleanTitle,
                    normalizedPath: resolved.normalizedPath,
                    fragment: resolved.fragment
                )
            )
        }
        return entries
    }

    // MARK: - 6. Canonical Markdown-First (`markdown_v1`) + `EPUBLocatorBridge` Projection

    /// Projects validated EPUB chapters into a single canonical Markdown (`markdown_v1`) body,
    /// deterministic `ContentBlock`s (`blk_v1_*` via `MarkdownBlockProjector` / `swift-markdown`),
    /// and a bidirectional `EPUBLocatorBridge` (`epub_v1_s###_####_*` ↔ `epubcfi(...)`).
    public static func projectChaptersToCanonicalMarkdown(
        packageTitle: String?,
        authors: [String],
        language: String?,
        fallbackTitle: String,
        tocEntries: [EPUBTOCEntry],
        chapters: [EPUBChapterInput],
        limits: EPUBSecurityLimits = .default
    ) throws -> EPUBCanonicalProjection {
        let tocByLowerPath = Dictionary(
            tocEntries.map { ($0.normalizedPath.lowercased(), $0.title) },
            uniquingKeysWith: { first, _ in first }
        )

        var chapterMarkdownSections: [String] = []
        var blocks: [ContentBlock] = []
        var locatorEntries: [EPUBLocatorEntry] = []
        var blockToEPUB: [String: String] = [:]

        for chapter in chapters.prefix(limits.maxChapters) {
            guard blocks.count < limits.maxBlocks else { break }
            let tocTitle = chapter.tocTitle ?? tocByLowerPath[chapter.normalizedPath.lowercased()]
            let chapterMarkdown: String
            if let override = chapter.markdownOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                chapterMarkdown = override
            } else if let conversion = try? LocalHTMLMarkdownConverter.convertXHTMLToMarkdown(
                chapter.xhtmlData,
                fallbackHeadingTitle: tocTitle
            ), !conversion.markdown.isEmpty {
                chapterMarkdown = conversion.markdown
            } else {
                continue
            }

            let projected = MarkdownBlockProjector.project(markdown: chapterMarkdown)
            let remaining = limits.maxBlocks - blocks.count
            let sectionBlocks = Array(projected.blocks.prefix(remaining))
            guard !sectionBlocks.isEmpty else { continue }

            chapterMarkdownSections.append(chapterMarkdown)

            for (localIndex, rawBlock) in sectionBlocks.enumerated() {
                let globalPosition = blocks.count
                let seed = !rawBlock.plainText.isEmpty
                    ? rawBlock.plainText
                    : (rawBlock.mediaRef ?? rawBlock.blockType)
                let globalLocator = LocatorBuilder.blockLocator(position: globalPosition, plainText: seed)
                let reindexedBlock = ContentBlock(
                    locatorID: globalLocator,
                    position: globalPosition,
                    blockType: rawBlock.blockType,
                    level: rawBlock.level,
                    plainText: rawBlock.plainText,
                    mediaRef: rawBlock.mediaRef,
                    richSpans: rawBlock.richSpans
                )
                blocks.append(reindexedBlock)

                let epubLocatorID = EPUBLocatorBridge.makeEPUBLocatorID(
                    spineIndex: chapter.spineIndex,
                    blockPosition: localIndex,
                    plainText: seed
                )
                let spineStep = (chapter.spineIndex + 1) * 2
                let domStep = (localIndex + 1) * 2
                let cfi = "epubcfi(/6/\(spineStep)!/4/\(domStep)/1:0)"
                locatorEntries.append(
                    EPUBLocatorEntry(
                        locatorID: epubLocatorID,
                        spineIndex: chapter.spineIndex,
                        href: chapter.normalizedPath,
                        cfi: cfi
                    )
                )
                blockToEPUB[globalLocator] = epubLocatorID
            }
        }

        guard !blocks.isEmpty else {
            throw EPUBSecurityError.emptySpineOrContent
        }

        let resolvedTitle = (packageTitle?.isEmpty == false)
            ? (packageTitle ?? fallbackTitle)
            : fallbackTitle
        let resolvedAuthor = authors.isEmpty ? nil : authors.joined(separator: ", ")

        return EPUBCanonicalProjection(
            title: resolvedTitle,
            author: resolvedAuthor,
            language: language,
            contentFormat: LocalHTMLMarkdownConverter.canonicalContentFormat,
            markdownBody: chapterMarkdownSections.joined(separator: "\n\n"),
            blocks: blocks,
            tocEntries: tocEntries,
            locatorBridge: EPUBLocatorBridge(entries: locatorEntries),
            blockLocatorToEPUBLocator: blockToEPUB
        )
    }

    // MARK: - Private Security & Helper Utilities

    private static func assertNoControlCharactersOrAbsolutePrefix(
        _ candidate: String,
        originalRawPath: String,
        allowLeadingSlash: Bool = false
    ) throws {
        for scalar in candidate.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F {
                throw EPUBSecurityError.invalidEntryPath(
                    rawPath: originalRawPath,
                    reason: "control character or NUL byte detected"
                )
            }
        }

        if !allowLeadingSlash && (candidate.hasPrefix("/") || candidate.hasPrefix("\\")) {
            throw EPUBSecurityError.pathTraversalDetected(rawPath: originalRawPath)
        }
        if candidate.hasPrefix("//") || candidate.hasPrefix("\\\\") {
            throw EPUBSecurityError.pathTraversalDetected(rawPath: originalRawPath)
        }

        // Reject Windows drive letter prefix (e.g. "C:\..." or "D:/...") and URI schemes ("file:", "http:").
        if let colonIndex = candidate.firstIndex(of: ":") {
            let prefix = candidate[..<colonIndex]
            if prefix.count == 1 && prefix.first?.isLetter == true {
                throw EPUBSecurityError.pathTraversalDetected(rawPath: originalRawPath)
            }
            if !prefix.isEmpty && !prefix.contains("/") && !prefix.contains("\\") {
                let lowerScheme = prefix.lowercased()
                if lowerScheme == "file" || lowerScheme == "http" || lowerScheme == "https" || lowerScheme == "javascript" {
                    throw EPUBSecurityError.pathTraversalDetected(rawPath: originalRawPath)
                }
            }
        }
    }

    private static func parentDirectory(of normalizedPath: String) -> String {
        let fixed = normalizedPath.replacingOccurrences(of: "\\", with: "/")
        guard let lastSlash = fixed.lastIndex(of: "/") else { return "" }
        return String(fixed[..<lastSlash])
    }

    // MARK: - Private Confined `XMLParserDelegate`s

    private static func localElementName(_ raw: String) -> String {
        if let idx = raw.lastIndex(of: ":") {
            return String(raw[raw.index(after: idx)...]).lowercased()
        }
        return raw.lowercased()
    }

    private final class EncryptionXMLDelegate: NSObject, XMLParserDelegate {
        struct Record {
            var algorithm: String?
            var cipherURI: String?
        }

        var records: [Record] = []
        private var currentRecord: Record?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
            switch local {
            case "encrypteddata":
                currentRecord = Record()
            case "encryptionmethod":
                currentRecord?.algorithm = attrs["algorithm"]
            case "cipherreference":
                currentRecord?.cipherURI = attrs["uri"]
            default:
                break
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if EPUBImportSecurityPolicy.localElementName(elementName) == "encrypteddata",
               let record = currentRecord {
                records.append(record)
                currentRecord = nil
            }
        }
    }

    private final class ContainerXMLDelegate: NSObject, XMLParserDelegate {
        var preferredRootfilePath: String?
        var firstRootfilePath: String?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard EPUBImportSecurityPolicy.localElementName(elementName) == "rootfile" else { return }
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) },
                uniquingKeysWith: { first, _ in first }
            )
            guard let fullPath = attrs["full-path"], !fullPath.isEmpty else { return }
            if firstRootfilePath == nil {
                firstRootfilePath = fullPath
            }
            if attrs["media-type"]?.lowercased() == "application/oebps-package+xml",
               preferredRootfilePath == nil {
                preferredRootfilePath = fullPath
            }
        }
    }

    private final class OPFPackageXMLDelegate: NSObject, XMLParserDelegate {
        struct RawManifestItem {
            let id: String
            let href: String
            let mediaType: String
            let properties: String
        }

        struct RawSpineRef {
            let idref: String
            let isLinear: Bool
        }

        var title: String?
        var authors: [String] = []
        var language: String?
        var identifier: String?
        var spineTOCID: String?
        var rawManifestItems: [RawManifestItem] = []
        var rawSpineRefs: [RawSpineRef] = []

        private var activeMetadataTag: String?
        private var textBuffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) },
                uniquingKeysWith: { first, _ in first }
            )
            switch local {
            case "title", "creator", "language", "identifier":
                activeMetadataTag = local
                textBuffer = ""
            case "item":
                if let id = attrs["id"], !id.isEmpty,
                   let href = attrs["href"], !href.isEmpty {
                    rawManifestItems.append(
                        RawManifestItem(
                            id: id,
                            href: href,
                            mediaType: attrs["media-type"] ?? "",
                            properties: attrs["properties"] ?? ""
                        )
                    )
                }
            case "spine":
                if let toc = attrs["toc"], !toc.isEmpty {
                    spineTOCID = toc
                }
            case "itemref":
                if let idref = attrs["idref"], !idref.isEmpty {
                    let isLinear = attrs["linear"]?.lowercased() != "no"
                    rawSpineRefs.append(RawSpineRef(idref: idref, isLinear: isLinear))
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if activeMetadataTag != nil {
                textBuffer.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            guard activeMetadataTag == local else { return }
            let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                switch local {
                case "title":
                    if title == nil { title = value }
                case "creator":
                    if !authors.contains(value) { authors.append(value) }
                case "language":
                    if language == nil { language = value }
                case "identifier":
                    if identifier == nil { identifier = value }
                default:
                    break
                }
            }
            activeMetadataTag = nil
            textBuffer = ""
        }
    }

    private final class EPUB3NavTOCDelegate: NSObject, XMLParserDelegate {
        struct RawEntry {
            let title: String
            let href: String
        }

        var rawEntries: [RawEntry] = []
        private var navTOCDepth = 0
        private var currentHref: String?
        private var currentText = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) },
                uniquingKeysWith: { first, _ in first }
            )
            if local == "nav" {
                let epubType = (attrs["epub:type"] ?? attrs["type"] ?? "").lowercased()
                let role = (attrs["role"] ?? "").lowercased()
                if navTOCDepth > 0 || epubType.split(whereSeparator: \.isWhitespace).contains("toc") || role == "doc-toc" {
                    navTOCDepth += 1
                }
            } else if navTOCDepth > 0 && local == "a", let href = attrs["href"], !href.isEmpty {
                currentHref = href
                currentText = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentHref != nil {
                currentText.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            if local == "a", let href = currentHref {
                let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    rawEntries.append(RawEntry(title: trimmed, href: href))
                }
                currentHref = nil
                currentText = ""
            } else if local == "nav", navTOCDepth > 0 {
                navTOCDepth -= 1
            }
        }
    }

    private final class EPUB2NCXTOCDelegate: NSObject, XMLParserDelegate {
        struct RawEntry {
            let title: String
            let src: String
        }

        var rawEntries: [RawEntry] = []
        private var titleStack: [String] = []
        private var srcStack: [String?] = []
        private var inNavLabel = false
        private var inText = false
        private var textBuffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            let attrs = Dictionary(
                attributeDict.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) },
                uniquingKeysWith: { first, _ in first }
            )
            switch local {
            case "navpoint":
                titleStack.append("")
                srcStack.append(nil)
            case "navlabel":
                inNavLabel = true
            case "text":
                if inNavLabel {
                    inText = true
                    textBuffer = ""
                }
            case "content":
                if !srcStack.isEmpty, let src = attrs["src"], !src.isEmpty {
                    srcStack[srcStack.count - 1] = src
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inText {
                textBuffer.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = EPUBImportSecurityPolicy.localElementName(elementName)
            switch local {
            case "text":
                if inText {
                    let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !titleStack.isEmpty {
                        titleStack[titleStack.count - 1] = trimmed
                    }
                    inText = false
                    textBuffer = ""
                }
            case "navlabel":
                inNavLabel = false
            case "navpoint":
                let poppedTitle = titleStack.popLast() ?? ""
                let poppedSrc = srcStack.popLast().flatMap { $0 }
                if !poppedTitle.isEmpty, let src = poppedSrc, !src.isEmpty {
                    rawEntries.append(RawEntry(title: poppedTitle, src: src))
                }
            default:
                break
            }
        }
    }
}
