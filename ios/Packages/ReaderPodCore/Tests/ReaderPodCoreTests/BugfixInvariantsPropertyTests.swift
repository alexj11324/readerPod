import Foundation
import os
import Testing
@testable import ReaderPodCore

private final class RecordingHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, URLResponse)

    private let handler: Handler
    private let capturedRequests = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        capturedRequests.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        capturedRequests.withLock { $0.append(request) }
        return try handler(request)
    }
}

// MARK: - Deterministic Seeded PRNG (SplitMix64, Zero Flakiness, TSan-Safe)

/// Deterministic SplitMix64 generator used across all ReaderPodCore property-based regression tests.
/// Fixed seed ensures 100% reproducible failures across CI, local runs, and `--sanitize=thread`.
private struct SeededGenerator: RandomNumberGenerator, Sendable {
    static let defaultSeed: UInt64 = 0x2026_1219

    private var state: UInt64

    init(seed: UInt64 = SeededGenerator.defaultSeed) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }

    mutating func pick<T>(from array: [T]) -> T {
        precondition(!array.isEmpty)
        return array[nextInt(in: 0...(array.count - 1))]
    }

    mutating func pickSubset<T>(from array: [T], minCount: Int, maxCount: Int) -> [T] {
        guard !array.isEmpty else { return [] }
        let clampedMin = max(0, min(minCount, array.count))
        let clampedMax = max(clampedMin, min(maxCount, array.count))
        let target = nextInt(in: clampedMin...clampedMax)
        var copy = array
        for i in stride(from: copy.count - 1, through: 1, by: -1) {
            let j = nextInt(in: 0...i)
            copy.swapAt(i, j)
        }
        return Array(copy.prefix(target))
    }

    mutating func randomASCII(alphabet: [Character], lengthRange: ClosedRange<Int>) -> String {
        let len = nextInt(in: lengthRange)
        var out = ""
        out.reserveCapacity(len)
        for _ in 0..<len {
            out.append(pick(from: alphabet))
        }
        return out
    }
}

private func normalizeDirectoryLanguage(_ raw: String) -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
    guard !cleaned.isEmpty else { return "und" }
    let lower = cleaned.lowercased()
    let parts = lower.split(separator: "-").map(String.init)
    guard let primary = parts.first else { return "und" }
    if primary == "zh" || primary == "cmn" {
        if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
            return "zh-Hant"
        }
        return "zh-Hans"
    }
    return primary
}

@Suite("iOS / ReaderPodCore Bugfix Invariants (Property-Based Regression Suite)")
struct BugfixInvariantsPropertyTests {
    private static let baseSeed: UInt64 = SeededGenerator.defaultSeed

    // MARK: - 1. Feed URL Validator & RSSHub Normalization (#685)

    @Test("FeedURLValidator ALWAYS rejects unsafe schemes, private/SSRF hosts, userinfo, and control characters")
    func feedURLValidatorRejectsUnsafeSchemesAndPrivateHosts() {
        let seed = Self.baseSeed ^ 0x0001
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let unsafeSchemes = [
            "javascript:", "JAVASCRIPT:", "file://", "FILE://", "data:", "DATA:",
            "mailto:", "ftp://", "ftps://", "tel:", "vbscript:", "blob:", "about:", "chrome://"
        ]
        let unsafeSuffixes = [
            "alert(1)", "/etc/passwd", "text/html,<script>x</script>", "user@example.com",
            "example.com/feed.xml", "127.0.0.1/rss"
        ]
        let internalSuffixes = [".localhost", ".local", ".internal", ".localdomain", ".home.arpa"]
        let alphaLower = Array("abcdefghijklmnopqrstuvwxyz0123456789")

        for trial in 0..<250 {
            let category = trial % 7
            let candidate: String
            switch category {
            case 0:
                // Malformed / unsafe schemes
                let scheme = rng.pick(from: unsafeSchemes)
                let body = rng.pick(from: unsafeSuffixes)
                let pad = rng.nextBool() ? "  " : ""
                candidate = "\(pad)\(scheme)\(body)\(pad)"
            case 1:
                // Private / loopback / link-local / CGNAT / multicast IPv4 literals (both with scheme and bare)
                let scheme = rng.pick(from: ["http://", "https://", ""])
                let host: String
                switch trial % 8 {
                case 0: host = "10.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                case 1: host = "127.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                case 2: host = "169.254.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                case 3: host = "192.168.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                case 4: host = "172.\(rng.nextInt(in: 16...31)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                case 5: host = "100.\(rng.nextInt(in: 64...127)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                case 6: host = "0.\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                default: host = "\(rng.nextInt(in: 224...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255))"
                }
                let port = rng.nextBool() ? ":\(rng.nextInt(in: 80...9000))" : ""
                candidate = "\(scheme)\(host)\(port)/feed.xml"
            case 2:
                // Shorthand / octal / hex IPv4 SSRF bypass attempts
                let shorthands = [
                    "http://127.1/rss",
                    "http://0177.0.0.1/rss",
                    "http://0x7f.0.0.1/rss",
                    "https://10.1/feed",
                    "http://192.168.1/rss",
                    "http://2130706433/rss",
                    "http://127.0.0.1.0/rss"
                ]
                candidate = rng.pick(from: shorthands)
            case 3:
                // IPv6 loopback / ULA / link-local / IPv4-mapped SSRF literals
                let v6Hosts = [
                    "[::1]",
                    "[::]",
                    "[fe80::1]",
                    "[fc00::1]",
                    "[fd12:3456::1]",
                    "[::ffff:127.0.0.1]",
                    "[::ffff:10.0.0.1]",
                    "[::ffff:169.254.169.254]",
                    "[::ffff:192.168.1.1]",
                    "[::ffff:172.16.0.1]"
                ]
                let scheme = rng.nextBool() ? "http://" : "https://"
                candidate = "\(scheme)\(rng.pick(from: v6Hosts))/feed"
            case 4:
                // Internal / local-only hostnames
                let label = rng.randomASCII(alphabet: alphaLower, lengthRange: 2...8)
                let suffix = rng.pick(from: internalSuffixes)
                let host = rng.nextBool() ? "localhost" : "\(label)\(suffix)"
                candidate = (rng.nextBool() ? "https://" : "") + "\(host)/rss.xml"
            case 5:
                // Embedded userinfo credentials (`user:pass@host`)
                let user = rng.randomASCII(alphabet: alphaLower, lengthRange: 2...6)
                let pass = rng.randomASCII(alphabet: alphaLower, lengthRange: 2...6)
                candidate = "https://\(user):\(pass)@example.com/feed.xml"
            default:
                // Embedded whitespace or ASCII control chars
                let controlChars = [" ", "\t", "\n", "\r", "\u{0000}", "\u{0007}", "\u{001F}", "\u{007F}"]
                let bad = rng.pick(from: controlChars)
                candidate = "https://example.com/feed\(bad)path.xml"
            }

            let strictResult = FeedURLValidator.normalizedFeedURL(candidate, allowBareDomain: false)
            let bareResult = FeedURLValidator.normalizedFeedURL(candidate, allowBareDomain: true)
            #expect(
                strictResult == nil,
                "seed=0x\(hexSeed) trial=\(trial) must reject unsafe/private URL (strict): \(candidate.debugDescription), got \(String(describing: strictResult))"
            )
            #expect(
                bareResult == nil,
                "seed=0x\(hexSeed) trial=\(trial) must reject unsafe/private URL (allowBareDomain): \(candidate.debugDescription), got \(String(describing: bareResult))"
            )
        }
    }

    @Test("FeedURLValidator ALWAYS rejects malformed, traversal, or internal rsshub:// routes")
    func feedURLValidatorRejectsUnsafeRssHubRoutes() {
        let seed = Self.baseSeed ^ 0x0002
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let blockedNamespaces = ["api", "__internal", "internal", "healthz", "metrics", "robots.txt", "favicon.ico"]
        let validNamespaces = ["github", "sspai", "youtube", "telegram", "reddit", "v2ex"]
        let traversalPayloads = ["..", ".", "%2e%2e", "%2E%2e", "%2e", "a/../../secret", "a//b", "__internal/debug"]
        let forbiddenChars = ["#", "<", ">", "\\", " ", "\t", "\n", "\u{0000}", "\u{000B}", "\u{007F}"]

        for trial in 0..<200 {
            let route: String
            switch trial % 6 {
            case 0:
                let ns = rng.pick(from: blockedNamespaces)
                let casedNS = rng.nextBool() ? ns.uppercased() : ns
                route = "rsshub://\(casedNS)/feed/path"
            case 1:
                let ns = rng.pick(from: validNamespaces)
                let payload = rng.pick(from: traversalPayloads)
                route = "rsshub://\(ns)/\(payload)"
            case 2:
                let ns = rng.pick(from: validNamespaces)
                let badChar = rng.pick(from: forbiddenChars)
                route = "rsshub://\(ns)/index\(badChar)x"
            case 3:
                // Invalid namespace starting with punctuation or missing path
                let badNS = rng.pick(from: ["", "-bad", "_bad", ".bad", "a.b", "ns:80", "user@github"])
                route = "rsshub://\(badNS)/path"
            case 4:
                // Empty query or empty path
                let ns = rng.pick(from: validNamespaces)
                route = rng.pick(from: ["rsshub://\(ns)", "rsshub://\(ns)/", "rsshub://\(ns)/index?", "rsshub://"])
            default:
                // Oversized path (> 512 chars)
                let ns = rng.pick(from: validNamespaces)
                let longSeg = String(repeating: "a", count: rng.nextInt(in: 513...600))
                route = "rsshub://\(ns)/\(longSeg)"
            }

            #expect(
                FeedURLValidator.parseRssHubRoute(route) == nil,
                "seed=0x\(hexSeed) trial=\(trial) parseRssHubRoute must reject \(route.debugDescription)"
            )
            #expect(
                FeedURLValidator.normalizedFeedURL(route, allowBareDomain: true) == nil,
                "seed=0x\(hexSeed) trial=\(trial) normalizedFeedURL must reject \(route.debugDescription)"
            )
        }
    }

    @Test("FeedURLValidator canonical normalization & route building are idempotent across randomized valid URLs")
    func feedURLValidatorNormalizationIsIdempotent() throws {
        let seed = Self.baseSeed ^ 0x0003
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let alpha = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let tlds = ["com", "org", "net", "io", "dev", "app", "co.uk", "jp"]
        let rssHubNamespaces = ["sspai", "github", "youtube", "telegram", "bilibili", "zhihu", "arxiv", "custom_blog"]
        let pathPieces = ["feed", "rss.xml", "atom.xml", "posts", "trending", "daily", "文章", "ニュース"]

        for trial in 0..<250 {
            if rng.nextBool() {
                // Valid HTTP(S) or bare public domain
                let sub = rng.nextBool() ? "\(rng.randomASCII(alphabet: alpha, lengthRange: 2...5))." : ""
                let domain = "\(rng.randomASCII(alphabet: alpha, lengthRange: 3...8)).\(rng.pick(from: tlds))"
                let casedDomain = rng.nextBool() ? domain.uppercased() : domain
                let seg1 = rng.pick(from: pathPieces)
                let seg2 = rng.nextBool() ? "/\(rng.randomASCII(alphabet: alpha, lengthRange: 2...6))" : ""
                let query = rng.nextBool() ? "?lang=en&page=\(rng.nextInt(in: 1...9))" : ""
                let allowBare = rng.nextBool()
                let schemePrefix: String
                if allowBare {
                    schemePrefix = rng.pick(from: ["", "https://", "HTTPS://", "http://"])
                } else {
                    schemePrefix = rng.pick(from: ["https://", "HTTPS://", "http://"])
                }
                let pad = rng.nextBool() ? " " : ""
                let raw = "\(pad)\(schemePrefix)\(sub)\(casedDomain)/\(seg1)\(seg2)\(query)\(pad)"

                let first = try #require(
                    FeedURLValidator.normalizedFeedURL(raw, allowBareDomain: allowBare),
                    "seed=0x\(hexSeed) trial=\(trial) expected valid normalization for \(raw.debugDescription)"
                )
                let secondStrict = FeedURLValidator.normalizedFeedURL(first, allowBareDomain: false)
                let secondBare = FeedURLValidator.normalizedFeedURL(first, allowBareDomain: true)

                #expect(
                    secondStrict == first,
                    "seed=0x\(hexSeed) trial=\(trial) normalization not idempotent (strict): first=\(first) second=\(String(describing: secondStrict))"
                )
                #expect(
                    secondBare == first,
                    "seed=0x\(hexSeed) trial=\(trial) normalization not idempotent (bare): first=\(first) second=\(String(describing: secondBare))"
                )
                #expect(FeedURLValidator.transport(forFeedURL: first) == .directRSS)
                #expect(FeedURLValidator.siteDomain(forFeedURL: first) != nil)
            } else {
                // Valid rsshub://<ns>/<path>
                let ns = rng.pick(from: rssHubNamespaces)
                let casedNS = rng.nextBool() ? ns.uppercased() : ns
                let scheme = rng.nextBool() ? "RSSHUB://" : "rsshub://"
                let segCount = rng.nextInt(in: 1...3)
                var segs: [String] = []
                for _ in 0..<segCount {
                    segs.append(rng.randomASCII(alphabet: alpha, lengthRange: 2...8))
                }
                let trailingSlashes = String(repeating: "/", count: rng.nextInt(in: 0...3))
                let query = rng.nextBool() ? "?limit=\(rng.nextInt(in: 5...50))" : ""
                let raw = "  \(scheme)\(casedNS)/\(segs.joined(separator: "/"))\(trailingSlashes)\(query)  "

                let parsed = try #require(
                    FeedURLValidator.parseRssHubRoute(raw),
                    "seed=0x\(hexSeed) trial=\(trial) expected valid rsshub route for \(raw.debugDescription)"
                )
                let norm1 = try #require(FeedURLValidator.normalizedFeedURL(raw, allowBareDomain: false))
                let norm2 = FeedURLValidator.normalizedFeedURL(norm1, allowBareDomain: false)
                let reparsed = FeedURLValidator.parseRssHubRoute(norm1)

                #expect(norm1 == parsed.canonicalURL, "seed=0x\(hexSeed) trial=\(trial)")
                #expect(norm2 == norm1, "seed=0x\(hexSeed) trial=\(trial) rsshub normalization not idempotent")
                #expect(reparsed == parsed, "seed=0x\(hexSeed) trial=\(trial) parseRssHubRoute not idempotent")
                #expect(
                    AuthorIdentityMatcher.normalizedFeedURL(raw) == AuthorIdentityMatcher.normalizedFeedURL(norm1),
                    "seed=0x\(hexSeed) trial=\(trial) AuthorIdentityMatcher drift on \(raw)"
                )
                #expect(
                    AuthorIdentityMatcher.canonicalFeedID(for: raw) == AuthorIdentityMatcher.canonicalFeedID(for: norm1),
                    "seed=0x\(hexSeed) trial=\(trial) canonicalFeedID drift on \(raw)"
                )
            }
        }
    }

    // MARK: - 2. EPUB / ZIP Path-Traversal, Symlink & Zip-Bomb Safety (#685, #689)

    @Test("EPUBImportSecurityPolicy ALWAYS rejects malicious ZIP paths, symlinks, encrypted entries, and ratio bombs")
    func epubAndZIPSecurityPolicyRejectsMaliciousEntries() {
        let seed = Self.baseSeed ^ 0x0004
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let alpha = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let limits = EPUBSecurityLimits(
            maxArchiveBytes: 2 * 1024 * 1024,
            maxEntryCount: 50,
            maxSingleEntryUncompressedBytes: 512 * 1024,
            maxTextEntryUncompressedBytes: 256 * 1024,
            maxTotalUncompressedBytes: 1024 * 1024,
            maxCompressionRatio: 50.0,
            compressionRatioThresholdBytes: 32 * 1024,
            maxPathBytes: 256,
            maxPathDepth: 8
        )

        for trial in 0..<250 {
            let token = rng.randomASCII(alphabet: alpha, lengthRange: 3...8)
            let maliciousPath: String
            switch trial % 9 {
            case 0: maliciousPath = "../\(token).csv"
            case 1: maliciousPath = "export/\(token)/../../evil.html"
            case 2: maliciousPath = "export/%2e%2e/\(token).json"
            case 3: maliciousPath = "export/%252e%252e/\(token).opml"
            case 4: maliciousPath = "/etc/\(token)"
            case 5: maliciousPath = "\\\\windows\\system32\\\(token)"
            case 6: maliciousPath = "C:\\Users\\\(token)\\secret.txt"
            case 7:
                let ctrl = UnicodeScalar(rng.pick(from: [0x00, 0x01, 0x07, 0x0A, 0x0D, 0x1B, 0x7F]))!
                maliciousPath = "export/\(token)\(Character(ctrl))file.txt"
            default:
                // Exceeds maxPathDepth or maxPathBytes or empty/dots-only
                if rng.nextBool() {
                    maliciousPath = (0...limits.maxPathDepth).map { "d\($0)" }.joined(separator: "/") + "/a.txt"
                } else {
                    maliciousPath = rng.pick(from: ["", ".", "./.", "file:///etc/passwd", String(repeating: "a", count: limits.maxPathBytes + 10)])
                }
            }

            var didThrowPathError = false
            do {
                _ = try EPUBImportSecurityPolicy.validateAndNormalizePath(maliciousPath, limits: limits)
            } catch is EPUBSecurityError {
                didThrowPathError = true
            } catch {
                didThrowPathError = false
            }
            #expect(
                didThrowPathError,
                "seed=0x\(hexSeed) trial=\(trial) must reject malicious ZIP path: \(maliciousPath.debugDescription)"
            )

            // Also verify validateArchiveInventory fails closed for symlinks, encrypted entries, and oversized ratios
            let badEntry: EPUBArchiveEntryDescriptor
            switch trial % 4 {
            case 0:
                badEntry = EPUBArchiveEntryDescriptor(rawPath: maliciousPath, kind: .file, compressedSize: 100, uncompressedSize: 200)
            case 1:
                badEntry = EPUBArchiveEntryDescriptor(rawPath: "safe/\(token).csv", kind: .symlink, compressedSize: 16, uncompressedSize: 16)
            case 2:
                badEntry = EPUBArchiveEntryDescriptor(rawPath: "safe/\(token).csv", kind: .file, compressedSize: 100, uncompressedSize: 200, isEncrypted: true)
            default:
                let uncompressed = UInt64(rng.nextInt(in: 64_000...200_000))
                let compressed = UInt64(rng.nextInt(in: 1...200)) // ratio >= 320 > maxCompressionRatio (50)
                badEntry = EPUBArchiveEntryDescriptor(rawPath: "safe/\(token).csv", kind: .file, compressedSize: compressed, uncompressedSize: uncompressed)
            }

            var didThrowInventoryError = false
            do {
                _ = try EPUBImportSecurityPolicy.validateArchiveInventory(
                    archiveBytes: 4096,
                    entries: [badEntry],
                    limits: limits
                )
            } catch is EPUBSecurityError {
                didThrowInventoryError = true
            } catch {
                didThrowInventoryError = false
            }
            #expect(
                didThrowInventoryError,
                "seed=0x\(hexSeed) trial=\(trial) validateArchiveInventory must fail closed for \(badEntry)"
            )
        }
    }

    @Test("EPUBImportSecurityPolicy normalizes valid relative paths idempotently and streaming inflation guard catches bombs")
    func epubValidPathsIdempotentAndStreamingGuardHaltsBombs() throws {
        let seed = Self.baseSeed ^ 0x0005
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let alpha = Array("abcdefghijklmnopqrstuvwxyz0123456789-_")

        for trial in 0..<150 {
            let depth = rng.nextInt(in: 1...6)
            var segs: [String] = []
            for _ in 0..<depth {
                segs.append(rng.randomASCII(alphabet: alpha, lengthRange: 2...10))
            }
            let sep = rng.nextBool() ? "/" : "\\"
            let raw = (rng.nextBool() ? "./" : "") + segs.joined(separator: sep) + ".xhtml"

            let normalized = try EPUBImportSecurityPolicy.validateAndNormalizePath(raw)
            let renormalized = try EPUBImportSecurityPolicy.validateAndNormalizePath(normalized)
            #expect(normalized == renormalized, "seed=0x\(hexSeed) trial=\(trial) path normalization not idempotent")
            #expect(!normalized.hasPrefix("/"), "seed=0x\(hexSeed) trial=\(trial) normalized path must be relative")
            #expect(!normalized.split(separator: "/").contains(".."), "seed=0x\(hexSeed) trial=\(trial)")

            // Streaming inflation guard must halt lying-header zip bombs
            let limits = EPUBSecurityLimits(
                maxArchiveBytes: 1024 * 1024,
                maxEntryCount: 100,
                maxSingleEntryUncompressedBytes: 200_000,
                maxTextEntryUncompressedBytes: 120_000,
                maxTotalUncompressedBytes: 200_000,
                maxCompressionRatio: 40.0,
                compressionRatioThresholdBytes: 16_384
            )
            var guardState = EPUBStreamingInflationGuard(limits: limits)
            let compressedSize = UInt64(rng.nextInt(in: 0...250)) // ratio at 16,384 bytes is >= 65.5 or infinity
            var tracker = guardState.makeEntryTracker(path: normalized, compressedSize: compressedSize, isTextEntry: true)
            var threw = false
            for _ in 0..<20 {
                do {
                    try guardState.recordChunk(byteCount: rng.nextInt(in: 2048...8192), tracker: &tracker)
                } catch is EPUBSecurityError {
                    threw = true
                    break
                }
            }
            #expect(threw, "seed=0x\(hexSeed) trial=\(trial) streaming guard failed to catch zip-bomb (compressed=\(compressedSize))")
        }
    }

    // MARK: - 3. Notebook Daily Review & Related Notes Engine (#690)

    @Test("NotebookRecallEngine strictly excludes same-article highlights and honors bounds/ordering across 0..400 mixed-language decks")
    func notebookRecallStrictSelfExclusionAndBounds() {
        let seed = Self.baseSeed ^ 0x0006
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let enSnippets = [
            "Distributed consensus algorithms require bounded network latency and quorum intersection.",
            "Local-first software keeps authoritative user annotations inside SQLite WAL storage.",
            "Swift concurrency isolation eliminates subtle thread sanitizer data races in production.",
            "Typography rhythm and optical spacing govern comfortable long-form reading comprehension."
        ]
        let zhSnippets = [
            "分布式一致性算法依赖法定人数交集与确定性状态机复制机制。",
            "本地优先知识库将用户高亮标注持久化在端侧关系数据库中。",
            "跨语言双语精读需要精确的段落锚点定位与低延迟排版渲染。"
        ]
        let jaSnippets = [
            "分散システムにおける合意形成と耐障害性の設計原則について詳しく解説する。",
            "ローカルファースト設計ではオフライン閲覧とハイライト同期が重要な鍵となる。"
        ]
        let allSnippets = enSnippets + zhSnippets + jaSnippets
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        for trial in 0..<150 {
            let currentItemID = "item-current-\(trial)"
            let currentArticleID = "article-current-\(trial)"
            let chosenSnippetA = rng.pick(from: allSnippets)
            let chosenSnippetB = rng.pick(from: allSnippets)
            let article = NotebookRecallArticleContext(
                itemID: currentItemID,
                articleID: currentArticleID,
                title: chosenSnippetA,
                tags: ["systems", "reading", "本地优先"],
                plainTextSample: "\(chosenSnippetA) \(chosenSnippetB) \(rng.pick(from: allSnippets))"
            )

            let deckSize = trial == 0 ? 0 : rng.nextInt(in: 1...400)
            var highlights: [NotebookRecallHighlight] = []
            highlights.reserveCapacity(deckSize)

            for idx in 0..<deckSize {
                let mode = rng.nextInt(in: 0...9)
                let hItemID: String
                let hArticleID: String
                if mode == 0 {
                    // Exact same itemID — MUST ALWAYS be excluded even with identical quote!
                    hItemID = currentItemID
                    hArticleID = "other-art-\(idx)"
                } else if mode == 1 {
                    // Exact same articleID — MUST ALWAYS be excluded even with different itemID!
                    hItemID = "other-item-\(idx)"
                    hArticleID = currentArticleID
                } else {
                    let bucket = rng.nextInt(in: 0...max(1, deckSize / 4))
                    hItemID = "item-\(bucket)"
                    hArticleID = "article-\(bucket)"
                }
                let quote = mode <= 3 ? chosenSnippetA : rng.pick(from: allSnippets)
                let note = rng.nextBool() ? chosenSnippetB : ""
                highlights.append(
                    NotebookRecallHighlight(
                        annotationID: "ann-\(trial)-\(idx)",
                        itemID: hItemID,
                        articleID: hArticleID,
                        articleTitle: "Source \(hArticleID)",
                        sourceDomain: "example.org",
                        locatorID: "p_\(idx)",
                        quote: quote,
                        note: note,
                        highlightColor: rng.pick(from: HighlightColor.allCases),
                        createdAt: baseDate.addingTimeInterval(-Double(rng.nextInt(in: 0...100)) * 86_400)
                    )
                )
            }

            let maxResults = rng.pick(from: [1, 2, 3, 5])
            let maxPerSource = rng.pick(from: [1, 2])
            let config = NotebookRecallConfiguration(
                maxResults: maxResults,
                minimumScore: 6.2,
                maxArticleSampleCharacters: 6_000,
                maxMatchesPerSourceArticle: maxPerSource
            )

            let matches = NotebookRecallEngine.findMatches(for: article, in: highlights, configuration: config)
            #expect(matches.count <= maxResults, "seed=0x\(hexSeed) trial=\(trial) exceeded maxResults")

            var seenAnnotationIDs: Set<String> = []
            var countBySource: [String: Int] = [:]
            var previousScore = Double.infinity

            for match in matches {
                #expect(
                    match.highlight.itemID != article.itemID,
                    "seed=0x\(hexSeed) trial=\(trial) self-exclusion violated on itemID=\(article.itemID)"
                )
                #expect(
                    match.highlight.articleID != article.articleID,
                    "seed=0x\(hexSeed) trial=\(trial) self-exclusion violated on articleID=\(article.articleID)"
                )
                #expect(
                    seenAnnotationIDs.insert(match.highlight.annotationID).inserted,
                    "seed=0x\(hexSeed) trial=\(trial) duplicate annotationID in recall matches"
                )
                #expect(match.score.isFinite && match.score >= config.minimumScore, "seed=0x\(hexSeed) trial=\(trial)")
                #expect(match.score <= previousScore + 0.000_001, "seed=0x\(hexSeed) trial=\(trial) scores not sorted descending")
                previousScore = match.score

                let sourceKey = !match.highlight.articleID.isEmpty ? match.highlight.articleID : match.highlight.itemID
                countBySource[sourceKey, default: 0] += 1
                #expect(
                    countBySource[sourceKey, default: 0] <= maxPerSource,
                    "seed=0x\(hexSeed) trial=\(trial) exceeded maxMatchesPerSourceArticle"
                )
            }
        }
    }

    @Test("NotebookRecallEngine produces ZERO false positives on disjoint-vocabulary EN/ZH-Hans/JA articles")
    func notebookRecallZeroFalsePositivesOnDisjointVocabularies() {
        let seed = Self.baseSeed ^ 0x0007
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        // Strictly disjoint domain vocabularies (plus common stopwords that MUST NOT cause matches)
        let topicBanks: [[String]] = [
            [
                "astrophysics", "magnetar", "exoplanet", "redshift", "interstellar", "nebula", "supernova", "pulsar",
                "天体物理", "脉冲星", "超新星", "星云观测", "超新星爆発", "太陽系外惑星"
            ],
            [
                "sourdough", "fermentation", "levain", "hydration", "autolyse", "crumb", "brioche", "baguette",
                "酸面团", "发酵工艺", "高水合度", "烘焙风味", "サワードウ", "天然酵母発酵"
            ],
            [
                "maritime", "billowing", "starboard", "keelhaul", "harbor", "lighthouse", "sextant", "archipelago",
                "航海罗盘", "灯塔信号", "深海航道", "群岛气象", "航海術", "灯台守"
            ],
            [
                "botanical", "chlorophyll", "mycelium", "rhizome", "orchid", "bryophyte", "pollinator", "canopy",
                "植物光合", "菌丝网络", "兰科生态", "林冠微气候", "植物分類学", "菌根共生"
            ]
        ]
        let stopwords = ["the", "and", "with", "from", "that", "this", "because", "however", "我们", "因为", "所以", "而且", "について"]
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        func makeSentence(from vocab: [String], rng: inout SeededGenerator) -> String {
            var words: [String] = []
            for _ in 0..<rng.nextInt(in: 5...10) {
                words.append(rng.pick(from: vocab))
                if rng.nextBool() {
                    words.append(rng.pick(from: stopwords))
                }
            }
            return words.joined(separator: " ")
        }

        for trial in 0..<150 {
            let articleTopicIndex = trial % topicBanks.count
            let articleVocab = topicBanks[articleTopicIndex]
            let otherTopicIndices = topicBanks.indices.filter { $0 != articleTopicIndex }

            let article = NotebookRecallArticleContext(
                itemID: "disjoint-art-item-\(trial)",
                articleID: "disjoint-art-\(trial)",
                title: makeSentence(from: articleVocab, rng: &rng),
                tags: Array(articleVocab.prefix(2)),
                plainTextSample: (0..<4).map { _ in makeSentence(from: articleVocab, rng: &rng) }.joined(separator: ". ")
            )

            let deckSize = rng.nextInt(in: 10...120)
            var highlights: [NotebookRecallHighlight] = []
            highlights.reserveCapacity(deckSize)
            for idx in 0..<deckSize {
                let vocab = topicBanks[rng.pick(from: otherTopicIndices)]
                highlights.append(
                    NotebookRecallHighlight(
                        annotationID: "disjoint-hl-\(trial)-\(idx)",
                        itemID: "other-item-\(idx)",
                        articleID: "other-art-\(idx)",
                        articleTitle: makeSentence(from: vocab, rng: &rng),
                        locatorID: "p_\(idx)",
                        quote: makeSentence(from: vocab, rng: &rng),
                        note: rng.nextBool() ? makeSentence(from: vocab, rng: &rng) : "",
                        createdAt: baseDate.addingTimeInterval(-Double(idx) * 3_600)
                    )
                )
            }

            let matches = NotebookRecallEngine.findMatches(for: article, in: highlights)
            #expect(
                matches.isEmpty,
                "seed=0x\(hexSeed) trial=\(trial) expected 0 false positives for disjoint vocabularies, got \(matches.count): \(matches.map(\.matchedTerms))"
            )
        }
    }

    @Test("HighlightReviewEngine dailyDeck and nextShuffledDeck maintain uniqueness, bounds, and determinism across 0..400 highlights")
    func highlightReviewEngineInvariants() {
        let seed = Self.baseSeed ^ 0x0008
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let quotes = [
            "Good design is as little design as possible.",
            "清晰的结构胜过冗长的解释，读完应当留下可复用的心智模型。",
            "良い設計は静かで誠実であり、読み手の思考を妨げない。",
            "Short quote",
            "   \n\t  ", // blank quote — must be filtered out
            ""
        ]
        let referenceDay = Date(timeIntervalSince1970: 1_765_000_000)

        for trial in 0..<200 {
            let count = trial == 0 ? 0 : rng.nextInt(in: 1...400)
            let maxCount = rng.pick(from: [0, 1, 3, 5, 7, 12, 25])
            var candidates: [HighlightReviewCandidate] = []
            candidates.reserveCapacity(count)

            var seenCandidateIDs: Set<String> = []
            var uniqueEligibleIDs: Set<String> = []
            for idx in 0..<count {
                // Deliberately inject occasional duplicate annotationIDs and empty IDs
                let annID: String
                if idx > 0 && rng.nextInt(in: 0...19) == 0 {
                    annID = "hl-\(trial)-\(idx - 1)"
                } else if rng.nextInt(in: 0...39) == 0 {
                    annID = ""
                } else {
                    annID = "hl-\(trial)-\(idx)"
                }

                let quote = rng.pick(from: quotes)
                let createdDaysAgo = rng.nextInt(in: 0...120)
                let createdAt = referenceDay.addingTimeInterval(-Double(createdDaysAgo) * 86_400)
                let lastReviewedAt: Date? = {
                    switch rng.nextInt(in: 0...4) {
                    case 0, 1: return nil
                    case 2: return referenceDay.addingTimeInterval(-Double(rng.nextInt(in: 1...12)) * 3_600)
                    default: return referenceDay.addingTimeInterval(-Double(rng.nextInt(in: 1...60)) * 86_400)
                    }
                }()
                let articleNum = rng.nextInt(in: 0...max(1, count / 5))
                let candidate = HighlightReviewCandidate(
                    annotationID: annID,
                    itemID: "item-\(articleNum)",
                    articleID: "art-\(articleNum)",
                    quote: quote,
                    note: rng.nextBool() ? "Personal margin reflection \(idx)" : "",
                    articleTitle: "Article \(articleNum)",
                    domain: "example.com",
                    locatorID: "p_\(idx)",
                    highlightColor: rng.pick(from: HighlightColor.allCases),
                    createdAt: createdAt,
                    lastReviewedAt: lastReviewedAt,
                    reviewCount: rng.nextInt(in: 0...10)
                )
                candidates.append(candidate)

                if !annID.isEmpty, seenCandidateIDs.insert(annID).inserted,
                   !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    uniqueEligibleIDs.insert(annID)
                }
            }

            let deck1 = HighlightReviewEngine.dailyDeck(from: candidates, date: referenceDay, calendar: calendar, limit: maxCount)
            let deck2 = HighlightReviewEngine.dailyDeck(from: candidates, date: referenceDay, calendar: calendar, limit: maxCount)

            #expect(deck1.map(\.annotationID) == deck2.map(\.annotationID), "seed=0x\(hexSeed) trial=\(trial) dailyDeck non-deterministic")
            #expect(deck1.count <= max(0, maxCount), "seed=0x\(hexSeed) trial=\(trial) dailyDeck exceeded maxCount=\(maxCount)")
            #expect(deck1.count <= uniqueEligibleIDs.count, "seed=0x\(hexSeed) trial=\(trial) dailyDeck exceeded eligible pool")

            let deckIDs = deck1.map(\.annotationID)
            #expect(Set(deckIDs).count == deckIDs.count, "seed=0x\(hexSeed) trial=\(trial) duplicate IDs in dailyDeck")
            for item in deck1 {
                #expect(!item.annotationID.isEmpty, "seed=0x\(hexSeed) trial=\(trial) empty annotationID leaked")
                #expect(!item.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "seed=0x\(hexSeed) trial=\(trial) blank quote leaked")
            }

            // Shuffled deck invariants (determinism, zero duplicates, exclusion honesty)
            let excluded = Set(deckIDs)
            let shuffleSeed = rng.next()
            let shuffled1 = HighlightReviewEngine.nextShuffledDeck(
                from: candidates,
                excluding: excluded,
                seed: shuffleSeed,
                date: referenceDay,
                calendar: calendar,
                limit: maxCount
            )
            let shuffled2 = HighlightReviewEngine.nextShuffledDeck(
                from: candidates,
                excluding: excluded,
                seed: shuffleSeed,
                date: referenceDay,
                calendar: calendar,
                limit: maxCount
            )
            #expect(shuffled1.map(\.annotationID) == shuffled2.map(\.annotationID), "seed=0x\(hexSeed) trial=\(trial) shuffled deck non-deterministic")
            #expect(shuffled1.count <= max(0, maxCount), "seed=0x\(hexSeed) trial=\(trial)")
            #expect(Set(shuffled1.map(\.annotationID)).count == shuffled1.count, "seed=0x\(hexSeed) trial=\(trial) duplicate IDs in shuffled deck")
            let unexcludedEligible = uniqueEligibleIDs.subtracting(excluded)
            if !unexcludedEligible.isEmpty {
                for item in shuffled1 {
                    #expect(!excluded.contains(item.annotationID), "seed=0x\(hexSeed) trial=\(trial) excluded ID returned when alternatives exist")
                }
            }
        }
    }

    // MARK: - 4. Feed Directory Strict Language Isolation & Starter Packs (#691, #696)

    @Test("FeedStarterPackDTO hydration handles dangling item_ids safely and availableItems enforces strict language & capability isolation")
    func feedDirectoryStrictLanguageIsolationAndStarterPacks() {
        let seed = Self.baseSeed ^ 0x0009
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let rawLangVariants = ["en", "en-US", "zh-Hans", "zh-CN", "zh-Hant", "zh-TW", "ja", "ja-JP", "ko", "fr", "es"]
        let canonicalLangs = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "fr", "es"]

        for trial in 0..<250 {
            let itemCount = rng.nextInt(in: 0...40)
            var items: [FeedDirectoryItemDTO] = []
            items.reserveCapacity(itemCount)
            var itemsByID: [String: FeedDirectoryItemDTO] = [:]

            for idx in 0..<itemCount {
                let id = "feed-\(trial)-\(idx)"
                let lang = rng.pick(from: rawLangVariants)
                let isRssHub = rng.nextBool()
                let hasFallback = rng.nextBool()
                let item = FeedDirectoryItemDTO(
                    id: id,
                    title: "Source \(idx) (\(lang))",
                    subtitle: "Subtitle \(idx)",
                    feedURL: isRssHub ? "rsshub://github/trending/daily/\(idx)" : "https://source\(idx).example.org/rss.xml",
                    fallbackFeedURL: (isRssHub && hasFallback) ? "https://fallback\(idx).example.org/rss.xml" : nil,
                    siteURL: "https://source\(idx).example.org",
                    siteDomain: "source\(idx).example.org",
                    language: lang,
                    categories: ["popular", rng.pick(from: ["ai-tech", "engineering", "podcasts", "writers"])],
                    sourceKind: rng.pick(from: ["feed", "writer", "podcast"]),
                    transport: isRssHub ? "rsshub" : "direct_rss",
                    featuredRank: rng.nextInt(in: 1...100),
                    rank: rng.nextInt(in: 1...50),
                    authorityScore: rng.nextBool() ? rng.nextDouble(in: 0...100) : nil
                )
                items.append(item)
                itemsByID[id] = item
            }

            // Build Starter Pack with mix of real IDs, duplicate IDs, and dangling IDs
            var requestedIDs: [String] = []
            let idSlotCount = rng.nextInt(in: 0...20)
            for slot in 0..<idSlotCount {
                let roll = rng.nextInt(in: 0...4)
                if roll == 0 || items.isEmpty {
                    requestedIDs.append("dangling-missing-id-\(trial)-\(slot)")
                } else if roll == 1 && !requestedIDs.isEmpty {
                    requestedIDs.append(rng.pick(from: requestedIDs)) // duplicate ID
                } else {
                    requestedIDs.append(rng.pick(from: items).id)
                }
            }

            let rawPack = FeedStarterPackDTO(
                id: "pack-\(trial)",
                slug: "pack-\(trial)",
                title: ["en": "Pack \(trial)", "zh-Hans": "合集 \(trial)"],
                subtitle: ["en": "Desc \(trial)"],
                icon: "cpu",
                accentToken: "indigo",
                languages: rng.pickSubset(from: canonicalLangs, minCount: 1, maxCount: 3),
                itemIDs: requestedIDs,
                items: []
            )

            let hydrated = rawPack.hydrated(using: itemsByID)
            let hydratedIDs = hydrated.items.map(\.id)
            #expect(Set(hydratedIDs).count == hydratedIDs.count, "seed=0x\(hexSeed) trial=\(trial) duplicate IDs after hydration")
            for item in hydrated.items {
                #expect(itemsByID[item.id] != nil, "seed=0x\(hexSeed) trial=\(trial) hydrated unknown item \(item.id)")
            }

            let selectedLangs = Set(rng.pickSubset(from: canonicalLangs, minCount: 1, maxCount: 3))
            let rsshubEnabled = rng.nextBool()
            let available = hydrated.availableItems(
                rsshubEnabled: rsshubEnabled,
                allowedLanguages: selectedLangs,
                normalizeLanguage: normalizeDirectoryLanguage
            )

            for item in available {
                let normLang = normalizeDirectoryLanguage(item.language)
                #expect(
                    selectedLangs.contains(normLang),
                    "seed=0x\(hexSeed) trial=\(trial) language leakage: item \(item.id) lang=\(item.language) (\(normLang)) not in \(selectedLangs)"
                )
                #expect(
                    item.isAvailable(rsshubEnabled: rsshubEnabled),
                    "seed=0x\(hexSeed) trial=\(trial) unavailable item leaked when rsshubEnabled=\(rsshubEnabled)"
                )
                if !rsshubEnabled && item.isRssHub {
                    #expect(
                        item.effectiveFeedURL(rsshubEnabled: false) == item.fallbackFeedURL,
                        "seed=0x\(hexSeed) trial=\(trial) failed to fall back from rsshub when disabled"
                    )
                }
            }

            // Simulate arbitrary already-followed subset and check bounded [0, totalCount] invariant
            let followedSet = Set(rng.pickSubset(from: items.map(\.id), minCount: 0, maxCount: items.count))
            let alreadyFollowedCount = available.reduce(0) { $0 + (followedSet.contains($1.id) ? 1 : 0) }
            #expect(
                alreadyFollowedCount >= 0 && alreadyFollowedCount <= available.count,
                "seed=0x\(hexSeed) trial=\(trial) alreadyFollowedCount out of bounds"
            )

            // Verify interleavedByLanguage is a strict permutation (never drops or duplicates items)
            let preferredOrder = Array(selectedLangs).sorted()
            let interleaved = FeedDirectoryItemDTO.interleavedByLanguage(
                items,
                preferredLanguages: preferredOrder,
                normalizeLanguage: normalizeDirectoryLanguage
            )
            #expect(interleaved.count == items.count, "seed=0x\(hexSeed) trial=\(trial) interleaving changed item count")
            #expect(Set(interleaved.map(\.id)) == Set(items.map(\.id)), "seed=0x\(hexSeed) trial=\(trial) interleaving lost/added items")
            if let firstPreferred = preferredOrder.first(where: { lang in
                items.contains { normalizeDirectoryLanguage($0.language) == lang }
            }), let firstOut = interleaved.first {
                #expect(
                    normalizeDirectoryLanguage(firstOut.language) == firstPreferred,
                    "seed=0x\(hexSeed) trial=\(trial) first interleaved item did not honor top preferred language"
                )
            }
        }
    }

    @Test("FeedStaleWhileRevalidateState preserves cached entries on failure and bounds backoff across random event traces")
    func feedSWRStateMachineInvariants() {
        let seed = Self.baseSeed ^ 0x000A
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

        for trial in 0..<150 {
            var state = FeedStaleWhileRevalidateState<String>()
            var lastGoodEntries: [String] = []
            for step in 0..<25 {
                let now = baseDate.addingTimeInterval(Double(step) * 60)
                switch rng.nextInt(in: 0...4) {
                case 0:
                    state.beginRefresh()
                    #expect(state.phase == .loading, "seed=0x\(hexSeed) trial=\(trial) step=\(step)")
                case 1:
                    let count = rng.nextInt(in: 0...5)
                    let nextEntries = (0..<count).map { "e-\(trial)-\(step)-\($0)" }
                    state.applySuccess(entries: nextEntries, etag: "etag-\(step)", lastModified: nil, requestID: "req-\(step)", now: now)
                    lastGoodEntries = nextEntries
                    #expect(state.lastError == nil && state.consecutiveFailures == 0, "seed=0x\(hexSeed) trial=\(trial)")
                    #expect(state.phase == (nextEntries.isEmpty ? .empty : .fresh), "seed=0x\(hexSeed) trial=\(trial)")
                case 2:
                    state.applyNotModified(etag: nil, lastModified: nil, requestID: "req-304-\(step)", now: now)
                    #expect(state.entries == lastGoodEntries, "seed=0x\(hexSeed) trial=\(trial) 304 altered entries")
                    #expect(state.lastError == nil && state.consecutiveFailures == 0, "seed=0x\(hexSeed) trial=\(trial)")
                case 3:
                    let priorFailures = state.consecutiveFailures
                    let priorError = state.lastError
                    state.applyFailure(category: .cancelled, now: now)
                    #expect(state.entries == lastGoodEntries, "seed=0x\(hexSeed) trial=\(trial) cancel wiped entries")
                    #expect(state.consecutiveFailures == priorFailures, "seed=0x\(hexSeed) trial=\(trial) cancel incremented failures")
                    #expect(state.lastError == priorError, "seed=0x\(hexSeed) trial=\(trial) cancel mutated lastError")
                default:
                    let cat = rng.pick(from: FeedRefreshErrorCategory.allCases.filter { $0 != .cancelled })
                    let retryAfter = rng.nextBool() ? rng.nextInt(in: -50...10_000) : nil
                    state.applyFailure(category: cat, retryAfterSeconds: retryAfter, now: now)
                    #expect(state.entries == lastGoodEntries, "seed=0x\(hexSeed) trial=\(trial) failure wiped last good entries")
                    #expect(state.phase == (lastGoodEntries.isEmpty ? .error : .stale), "seed=0x\(hexSeed) trial=\(trial)")
                    let backoff = FeedStaleWhileRevalidateState<String>.computeBackoffSeconds(
                        consecutiveFailures: state.consecutiveFailures,
                        retryAfterSeconds: retryAfter
                    )
                    #expect((1...3600).contains(backoff), "seed=0x\(hexSeed) trial=\(trial) backoff out of [1, 3600]: \(backoff)")
                }
            }
        }
    }

    // MARK: - 5. Subscription Tier & Dev SKU Isolation (#685, #686)

    @Test("ReaderPodSubscriptionCatalog maps canonical Prod SKUs deterministically and NEVER elevates unknown/mutated strings")
    func subscriptionTierAndDevSKUIsolation() {
        let seed = Self.baseSeed ^ 0x000B
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let prodExpected: [(String, SubscriptionTier)] = [
            (ReaderPodSubscriptionCatalog.plusMonthlyProductID, .plus),
            (ReaderPodSubscriptionCatalog.plusAnnualProductID, .plus),
            (ReaderPodSubscriptionCatalog.proMonthlyProductID, .pro),
            (ReaderPodSubscriptionCatalog.proAnnualProductID, .pro)
        ]
        let devSKUs: Set<String> = [
            "app.readerpod.ios.dev.plus.monthly",
            "app.readerpod.ios.dev.plus.annual",
            "app.readerpod.ios.dev.pro.monthly",
            "app.readerpod.ios.dev.pro.annual"
        ]
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._- $/")

        // Canonical Prod SKUs ALWAYS map deterministically across repeated checks
        for (sku, expectedTier) in prodExpected {
            #expect(ReaderPodSubscriptionCatalog.tier(forProductID: sku) == expectedTier)
            #expect(ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(sku))
        }

        // Dev SKU behavior must stay strictly isolated to `#if DEBUG`
        for devSKU in devSKUs {
            let mapped = ReaderPodSubscriptionCatalog.tier(forProductID: devSKU)
            #if DEBUG
            let expected: SubscriptionTier = devSKU.contains(".pro.") ? .pro : .plus
            #expect(mapped == expected, "seed=0x\(hexSeed) DEBUG build expected \(expected) for \(devSKU)")
            #else
            #expect(mapped == .free, "seed=0x\(hexSeed) RELEASE build MUST NEVER recognize dev SKU \(devSKU)")
            #endif
            #expect(!ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(devSKU), "Dev SKU must never leak into prod allKnownProductIDs")
        }

        // 250 randomized unknown / mutated / garbage strings NEVER map to .plus or .pro
        for trial in 0..<250 {
            let candidate: String
            switch trial % 5 {
            case 0:
                candidate = rng.pick(from: prodExpected).0.uppercased()
            case 1:
                let base = rng.pick(from: prodExpected).0
                candidate = rng.nextBool() ? " \(base)" : "\(base) "
            case 2:
                let base = rng.pick(from: prodExpected).0
                candidate = "\(base).\(rng.randomASCII(alphabet: Array("abc123"), lengthRange: 1...5))"
            case 3:
                let base = rng.pick(from: prodExpected).0
                candidate = "\(rng.randomASCII(alphabet: Array("xyz"), lengthRange: 1...4)).\(base)"
            default:
                candidate = rng.randomASCII(alphabet: alphabet, lengthRange: 0...40)
            }

            if ReaderPodSubscriptionCatalog.allKnownProductIDs.contains(candidate) || devSKUs.contains(candidate) {
                continue
            }
            let resolved = ReaderPodSubscriptionCatalog.tier(forProductID: candidate)
            #expect(
                resolved == .free,
                "seed=0x\(hexSeed) trial=\(trial) unknown/mutated product ID \(candidate.debugDescription) must map to .free, got \(resolved)"
            )
        }

        // Entitlement resolution invariants (dev entitlements NEVER elevate prod resolveTier)
        let entitlementPool = ["pro", "plus", "dev_pro", "dev_plus", "free", "trial", "PRO", "PLUS", "legacy_vip", ""]
        for trial in 0..<200 {
            let active = Set(rng.pickSubset(from: entitlementPool, minCount: 0, maxCount: 5))
            let tier = ReaderPodSubscriptionCatalog.resolveTier(activeEntitlementIDs: active)
            if active.contains("pro") {
                #expect(tier == .pro, "seed=0x\(hexSeed) trial=\(trial)")
            } else if active.contains("plus") {
                #expect(tier == .plus, "seed=0x\(hexSeed) trial=\(trial)")
            } else {
                #expect(tier == .free, "seed=0x\(hexSeed) trial=\(trial) non-canonical entitlements \(active) elevated tier to \(tier)")
            }
        }
    }

    @Test("AccountSubscriptionStatus isolates account switches, ignores stale checks, and fails closed on unresolved receipts")
    func accountSubscriptionStatusInvariants() {
        let seed = Self.baseSeed ^ 0x000C
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let accounts = ["acct-a", "acct-b", "acct-c"]
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

        for trial in 0..<200 {
            var status = AccountSubscriptionStatus<String>()
            var currentAccount: String? = nil
            var newestCheckedAt: Date? = nil

            for step in 0..<25 {
                let now = baseDate.addingTimeInterval(Double(step) * 300)
                switch rng.nextInt(in: 0...4) {
                case 0:
                    let nextAccount = rng.nextBool() ? rng.pick(from: accounts) : nil
                    let changed = (nextAccount != currentAccount)
                    status.switchAccount(to: nextAccount)
                    currentAccount = nextAccount
                    if changed {
                        newestCheckedAt = nil
                        #expect(status.verification(at: now) == nil, "seed=0x\(hexSeed) trial=\(trial) account switch leaked verification")
                        #expect(!status.isUnavailable, "seed=0x\(hexSeed) trial=\(trial) account switch leaked isUnavailable")
                        #expect(!status.canCheckOut(at: now), "seed=0x\(hexSeed) trial=\(trial)")
                    }
                case 1:
                    // Apply check for WRONG account -> must be completely ignored
                    let wrongAccount = "wrong-\(trial)-\(step)"
                    let snapshotTier = status.verification(at: now)?.tier
                    let snapshotUnavailable = status.isUnavailable
                    status.apply(.verified(.init(tier: .pro, checkedAt: now.addingTimeInterval(9999))), for: wrongAccount)
                    #expect(status.verification(at: now)?.tier == snapshotTier, "seed=0x\(hexSeed) trial=\(trial) wrong-account write mutated state")
                    #expect(status.isUnavailable == snapshotUnavailable, "seed=0x\(hexSeed) trial=\(trial)")
                case 2:
                    guard let active = currentAccount else { continue }
                    let tier = rng.pick(from: SubscriptionTier.allCases)
                    let checkedAt = now.addingTimeInterval(Double(rng.nextInt(in: -1000...1000)))
                    let unresolved = rng.nextBool()
                    let verification = AccountSubscriptionStatus<String>.Verification(
                        tier: tier,
                        checkedAt: checkedAt,
                        expiresAt: now.addingTimeInterval(3600)
                    )
                    let check = AccountSubscriptionStatus<String>.confirmed(verification, unresolvedStoreKitSubscription: unresolved)
                    if !tier.isPaid && unresolved {
                        #expect(check == .unresolvedReceipt(checkedAt: checkedAt), "seed=0x\(hexSeed) trial=\(trial) free+unresolved must not confirm free")
                    }
                    let priorVerification = status.verification(at: now)
                    status.apply(check, for: active)
                    if let prev = newestCheckedAt, checkedAt < prev {
                        // Stale timestamp MUST NOT overwrite newer verified state
                        #expect(status.verification(at: now) == priorVerification, "seed=0x\(hexSeed) trial=\(trial) stale check overwrote fresher state")
                    } else {
                        newestCheckedAt = checkedAt
                    }
                default:
                    guard let active = currentAccount else { continue }
                    status.apply(.unavailable, for: active)
                    #expect(status.isUnavailable, "seed=0x\(hexSeed) trial=\(trial)")
                    #expect(!status.canCheckOut(at: now), "seed=0x\(hexSeed) trial=\(trial) unavailable status must block checkout")
                }
            }
        }
    }

    // MARK: - 6. SpokenTextProgress, ReaderAudioFollowPolicy & HackerNewsURLDetector (#685, #688)

    @Test("SpokenTextProgress ranges stay in UTF-16 bounds, monotonic, and finite across edge durations/times")
    func spokenTextProgressInvariants() {
        let seed = Self.baseSeed ^ 0x000D
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let samples = [
            "Hello world! Reading https://example.com/essay takes $4.50 and 100% focus.",
            "这是一段包含中文、English words、123.45% 与 emoji 🎉🚀 的混合朗读测试文本。",
            "日本語の文章とカタカナ・漢字・English の混在テキストをテストします。",
            "한국어 문장과 English 42% 텍스트를 함께 테스트합니다.",
            "   ",
            "…!?—",
            ""
        ]

        for trial in 0..<150 {
            let text = rng.pick(from: samples)
            let progress = SpokenTextProgress(text: text)
            let utf16Len = text.utf16.count

            // Edge non-finite / negative / zero inputs MUST NEVER crash or return out-of-bounds ranges
            for badElapsed in [-10.0, 0.0, .nan, .infinity, -.infinity] {
                for badDuration in [-5.0, 0.0, 10.0, .nan, .infinity, -.infinity] {
                    if let res = progress.activeProgress(elapsed: badElapsed, duration: badDuration) {
                        #expect(res.spokenRange.location >= 0 && NSMaxRange(res.spokenRange) <= utf16Len, "seed=0x\(hexSeed) trial=\(trial)")
                        #expect(res.wordRange.location >= 0 && NSMaxRange(res.wordRange) <= utf16Len, "seed=0x\(hexSeed) trial=\(trial)")
                    }
                    let eff = SpokenTextProgress.effectiveDuration(
                        decodedDuration: badElapsed,
                        estimatedDuration: badDuration,
                        isStreaming: rng.nextBool()
                    )
                    #expect(eff.isFinite && eff >= 0.25, "seed=0x\(hexSeed) trial=\(trial) effectiveDuration invalid: \(eff)")
                }
            }

            // Monotonicity & bounds across ascending valid timestamps
            let duration = rng.nextDouble(in: 0.5...120.0)
            var lastSpokenEnd = 0
            for step in 1...12 {
                let elapsed = duration * (Double(step) / 10.0) // intentionally goes past 1.0x up to 1.2x
                if let res = progress.activeProgress(elapsed: elapsed, duration: duration) {
                    #expect(res.spokenRange.location == 0, "seed=0x\(hexSeed) trial=\(trial)")
                    #expect(NSMaxRange(res.spokenRange) <= utf16Len, "seed=0x\(hexSeed) trial=\(trial)")
                    #expect(res.wordRange.location >= 0 && NSMaxRange(res.wordRange) <= utf16Len, "seed=0x\(hexSeed) trial=\(trial)")
                    #expect(
                        res.spokenRange.length >= lastSpokenEnd,
                        "seed=0x\(hexSeed) trial=\(trial) spokenRange moved backward: \(res.spokenRange.length) < \(lastSpokenEnd)"
                    )
                    lastSpokenEnd = res.spokenRange.length
                }
            }
        }
    }

    @Test("ReaderAudioFollowPolicy & HackerNewsURLDetector maintain strict visibility, canonicalization, and tree-collapse invariants")
    func audioFollowAndHackerNewsInvariants() {
        let seed = Self.baseSeed ^ 0x000E
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

        for trial in 0..<150 {
            let blockCount = rng.nextInt(in: 1...30)
            let locatorIDs = (0..<blockCount).map { "p_\($0)" }
            let isAudioActive = rng.nextBool()
            let activeID = rng.nextBool() ? rng.pick(from: locatorIDs) : nil
            let visible = Set(rng.pickSubset(from: locatorIDs, minCount: 0, maxCount: min(6, blockCount)))
            let state = ReaderAudioFollowPolicy.evaluate(
                isAudioActiveOnArticle: isAudioActive,
                activeLocatorID: activeID,
                orderedLocatorIDs: locatorIDs,
                visibleLocatorIDs: visible,
                hasReportedVisibility: rng.nextBool(),
                centeredLocatorID: visible.first,
                followsAudioPlayback: rng.nextBool()
            )
            if !isAudioActive || activeID == nil {
                #expect(state == .hidden, "seed=0x\(hexSeed) trial=\(trial) inactive audio must stay hidden")
            } else if let activeID, visible.contains(activeID) {
                #expect(!state.isScrolledAway, "seed=0x\(hexSeed) trial=\(trial) visible active block reported as scrolled away")
            }

            // Canonical URL key idempotency & tracking-param invariance
            let slug = "post-\(trial)"
            let rawA = "HTTPS://WWW.Example.COM/blog/\(slug)/?utm_source=hn&ref=home#section"
            let rawB = "https://example.com/blog/\(slug)"
            let keyA = ReaderAudioArticleIdentity.normalizedCanonicalURLKey(rawA)
            let keyB = ReaderAudioArticleIdentity.normalizedCanonicalURLKey(rawB)
            #expect(keyA == keyB, "seed=0x\(hexSeed) trial=\(trial) canonical key mismatch: \(keyA) vs \(keyB)")
            #expect(ReaderAudioArticleIdentity.normalizedCanonicalURLKey(keyA) == keyA, "seed=0x\(hexSeed) trial=\(trial)")

            // HackerNewsURLDetector private/IP rejection + comment tree collapse subset invariant
            let ipHost = "http://\(rng.nextInt(in: 1...223)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))/post"
            #expect(!HackerNewsURLDetector.isLookupEligibleURL(ipHost), "seed=0x\(hexSeed) trial=\(trial) must reject IP literal")
            #expect(!HackerNewsURLDetector.isLookupEligibleURL("http://localhost:\(rng.nextInt(in: 80...9000))/x"), "seed=0x\(hexSeed) trial=\(trial)")

            let commentCount = rng.nextInt(in: 0...40)
            var comments: [HNCommentDTO] = []
            comments.reserveCapacity(commentCount)
            var prevDepth = 0
            for idx in 0..<commentCount {
                let depth = idx == 0 ? 0 : rng.nextInt(in: 0...min(prevDepth + 1, 5))
                prevDepth = depth
                comments.append(
                    HNCommentDTO(
                        id: idx + 1,
                        parentID: depth == 0 ? nil : max(1, idx),
                        author: "user\(idx)",
                        text: "Comment \(idx)",
                        createdAt: baseDate.addingTimeInterval(Double(idx) * 60),
                        depth: depth,
                        childrenCount: 0
                    )
                )
            }
            let collapsed = Set(rng.pickSubset(from: comments.map(\.id), minCount: 0, maxCount: min(5, comments.count)))
            let visibleComments = HackerNewsURLDetector.visibleComments(from: comments, collapsedIDs: collapsed)
            #expect(visibleComments.count <= comments.count, "seed=0x\(hexSeed) trial=\(trial)")
            // Strict order-preserving subsequence check
            var scanIndex = 0
            for vc in visibleComments {
                while scanIndex < comments.count && comments[scanIndex].id != vc.id {
                    scanIndex += 1
                }
                #expect(scanIndex < comments.count, "seed=0x\(hexSeed) trial=\(trial) visibleComments broke input order")
                scanIndex += 1
            }
        }
    }

    // MARK: - 7. ResilientHTTPClient, AppNetworkErrorCategory & EdgeQuotaError 503 (#701)

    @Test("AppNetworkErrorCategory NEVER presents .cancelled and NEVER classifies HTTP 400..599, .timedOut, or DecodingError as .offline")
    func appNetworkErrorCategoryExhaustiveHTTPAndURLErrorMatrix() {
        let seed = Self.baseSeed ^ 0x000F
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        // 1. Exhaustive HTTP 400..599 across both isDeviceOffline ∈ {false, true} and all error wrappers
        for statusCode in 400...599 {
            let direct = AppNetworkErrorCategory.fromHTTPStatus(statusCode)
            #expect(direct != .offline, "seed=0x\(hexSeed) HTTP \(statusCode) classified as .offline via fromHTTPStatus")
            #expect(direct != .cancelled, "seed=0x\(hexSeed) HTTP \(statusCode) classified as .cancelled")
            #expect(direct.systemImage != "wifi.slash", "seed=0x\(hexSeed) HTTP \(statusCode) used wifi.slash")

            let wrappers: [any Error] = [
                ResilientHTTPClientError.httpStatus(statusCode: statusCode, body: #"{"error":"err_\#(statusCode)"}"#),
                ReaderPodAPIError.unexpectedStatusCode(statusCode: statusCode, body: "body"),
                StreamingMP3Error.httpStatus(statusCode)
            ]
            for isOffline in [false, true] {
                for err in wrappers {
                    let cat = AppNetworkErrorCategory.classify(err, isDeviceOffline: isOffline)
                    #expect(
                        cat != .offline,
                        "seed=0x\(hexSeed) HTTP \(statusCode) (isDeviceOffline=\(isOffline)) misclassified as .offline for \(err)"
                    )
                    #expect(cat.shouldPresentToUser, "seed=0x\(hexSeed) HTTP \(statusCode) must be user-presentable")
                    #expect(cat.systemImage != "wifi.slash", "seed=0x\(hexSeed) HTTP \(statusCode) must never display wifi.slash")
                }
            }
        }

        // 2. Cancellation matrix NEVER sets shouldPresentToUser == true across ALL contexts and isDeviceOffline ∈ {false, true}
        let cancellationErrors: [any Error] = [
            CancellationError(),
            URLError(.cancelled),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
            AppNetworkErrorCategory.cancelled
        ]
        for isOffline in [false, true] {
            for cancelErr in cancellationErrors {
                let cat = AppNetworkErrorCategory.classify(cancelErr, isDeviceOffline: isOffline)
                #expect(cat == .cancelled, "seed=0x\(hexSeed) expected .cancelled for \(cancelErr)")
                #expect(!cat.shouldPresentToUser, "seed=0x\(hexSeed) .cancelled MUST NEVER set shouldPresentToUser == true")
                for context in AppNetworkErrorContext.allCases {
                    #expect(!cat.presentation(context: context).shouldPresent, "seed=0x\(hexSeed) .cancelled presented in \(context)")
                }
            }
        }

        // 3. URLError.Code matrix & DecodingError matrix across isDeviceOffline ∈ {false, true}
        let urlErrorCodes: [URLError.Code] = [
            .cancelled, .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff,
            .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
            .dnsLookupFailed, .resourceUnavailable, .badServerResponse, .badURL,
            .unsupportedURL, .zeroByteResource, .cannotDecodeRawData, .cannotDecodeContentData,
            .cannotParseResponse, .userAuthenticationRequired, .userCancelledAuthentication,
            .secureConnectionFailed, .serverCertificateUntrusted, .callIsActive
        ]
        let strictlyNonOfflineCodes: Set<URLError.Code> = [
            .cancelled, .timedOut, .badServerResponse, .badURL, .unsupportedURL,
            .zeroByteResource, .cannotDecodeRawData, .cannotDecodeContentData,
            .cannotParseResponse, .userAuthenticationRequired, .userCancelledAuthentication
        ]
        let strictlyOfflineCodes: Set<URLError.Code> = [
            .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff
        ]

        for code in urlErrorCodes {
            for isOffline in [false, true] {
                let cat = AppNetworkErrorCategory.classify(URLError(code), isDeviceOffline: isOffline)
                if code == .cancelled {
                    #expect(cat == .cancelled && !cat.shouldPresentToUser, "seed=0x\(hexSeed)")
                } else if strictlyOfflineCodes.contains(code) {
                    #expect(cat == .offline && cat.systemImage == "wifi.slash", "seed=0x\(hexSeed) code=\(code)")
                } else if strictlyNonOfflineCodes.contains(code) {
                    #expect(cat != .offline, "seed=0x\(hexSeed) code=\(code) must NEVER classify as .offline (isDeviceOffline=\(isOffline))")
                    #expect(cat.systemImage != "wifi.slash", "seed=0x\(hexSeed) code=\(code)")
                } else if !isOffline {
                    // Online transport drop (e.g. -1005 networkConnectionLost) MUST NEVER say .offline!
                    #expect(cat == .connectionInterrupted, "seed=0x\(hexSeed) online \(code) misclassified as \(cat)")
                    #expect(cat.systemImage != "wifi.slash", "seed=0x\(hexSeed)")
                }
            }
        }

        let decodingErrors: [any Error] = [
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupt")),
            DecodingError.valueNotFound(String.self, .init(codingPath: [], debugDescription: "missing")),
            DecodingError.typeMismatch(Int.self, .init(codingPath: [], debugDescription: "mismatch")),
            ResilientHTTPClientError.decodingFailed("bad json"),
            ReaderPodAPIError.decodingFailed("bad json"),
            QuotaStatusFetchError.decodingFailed
        ]
        for err in decodingErrors {
            for isOffline in [false, true] {
                let cat = AppNetworkErrorCategory.classify(err, isDeviceOffline: isOffline)
                #expect(cat == .decodeFailed, "seed=0x\(hexSeed) DecodingError misclassified as \(cat) when isDeviceOffline=\(isOffline)")
                #expect(cat != .offline && cat.systemImage != "wifi.slash", "seed=0x\(hexSeed)")
            }
        }

        // 4. Randomized context presentation honesty check (wifi.slash ONLY on .offline)
        let nonOfflineSamples: [AppNetworkErrorCategory] = [
            .timedOut, .unauthorized, .membershipUnavailable(serverMessage: nil),
            .rateLimited(retryAfter: 15), .serverUnavailable(statusCode: 502),
            .decodeFailed, .connectionInterrupted
        ]
        for trial in 0..<150 {
            let ctx = rng.pick(from: AppNetworkErrorContext.allCases)
            let cat = rng.pick(from: nonOfflineSamples)
            let pres = cat.presentation(context: ctx)
            #expect(pres.shouldPresent, "seed=0x\(hexSeed) trial=\(trial)")
            #expect(pres.systemImage != "wifi.slash", "seed=0x\(hexSeed) trial=\(trial) non-offline \(cat) used wifi.slash")
        }
    }

    @Test("ResilientHTTPClient bounds default 60s timeout and NEVER retries or trips circuit breaker on offline errors")
    func resilientHTTPClientTimeoutAndOfflineCircuitBreakerInvariants() async throws {
        let seed = Self.baseSeed ^ 0x0010
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)
        let offlineCodes: [URLError.Code] = [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff]

        for trial in 0..<100 {
            let configuredTimeout = TimeInterval(rng.nextInt(in: 3...30))
            let explicitCustomTimeout = TimeInterval(rng.nextInt(in: 5...45))
            let threshold = rng.nextInt(in: 1...3)
            let maxRetries = rng.nextInt(in: 1...3)
            let host = "prop-\(trial).readerpod.test"
            let url = try #require(URL(string: "https://\(host)/v1/library/items"))

            let sleepCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
            let failOffline = OSAllocatedUnfairLock<Bool>(initialState: false)
            let offlineCode = rng.pick(from: offlineCodes)

            let transport = RecordingHTTPTransport { req in
                if failOffline.withLock({ $0 }) {
                    throw URLError(offlineCode)
                }
                let http = HTTPURLResponse(url: req.url ?? url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"ok":true}"#.utf8), http)
            }

            let client = ResilientHTTPClient(
                configuration: ResilientHTTPClientConfiguration(
                    defaultTimeout: configuredTimeout,
                    maxRetries: maxRetries,
                    baseBackoffSeconds: 0.01,
                    maxBackoffSeconds: 0.05,
                    jitterFactor: 0,
                    circuitBreakerFailureThreshold: threshold,
                    circuitBreakerCooldownSeconds: 60
                ),
                transport: transport,
                sleeper: { _ in sleepCalls.withLock { $0 += 1 } }
            )

            // 1. Default Foundation URLRequest (60s) MUST be overridden to configuredTimeout
            let defaultRequest = URLRequest(url: url)
            #expect(defaultRequest.timeoutInterval == 60.0)
            _ = try await client.data(for: defaultRequest)
            let seenDefaultTimeout = try #require(transport.requests.last?.timeoutInterval)
            #expect(
                seenDefaultTimeout == configuredTimeout,
                "seed=0x\(hexSeed) trial=\(trial) default 60s timeout was not bounded to \(configuredTimeout), got \(seenDefaultTimeout)"
            )

            // 2. Explicit custom timeout (not 60s) MUST be preserved
            if explicitCustomTimeout != 60.0 {
                var customRequest = URLRequest(url: url)
                customRequest.timeoutInterval = explicitCustomTimeout
                _ = try await client.data(for: customRequest)
                let seenCustom = try #require(transport.requests.last?.timeoutInterval)
                #expect(
                    seenCustom == explicitCustomTimeout,
                    "seed=0x\(hexSeed) trial=\(trial) explicit timeout \(explicitCustomTimeout) overwritten with \(seenCustom)"
                )
            }

            // 3. Offline errors exceeding circuitBreakerFailureThreshold MUST NEVER retry and MUST NEVER open the breaker
            failOffline.withLock { $0 = true }
            let attemptsBeforeOffline = transport.requests.count
            let offlineBurst = threshold + 3
            for burstIdx in 1...offlineBurst {
                do {
                    _ = try await client.data(for: URLRequest(url: url))
                    Issue.record("seed=0x\(hexSeed) trial=\(trial) expected offline URLError(\(offlineCode))")
                } catch let urlErr as URLError {
                    #expect(urlErr.code == offlineCode, "seed=0x\(hexSeed) trial=\(trial)")
                }
                #expect(
                    transport.requests.count == attemptsBeforeOffline + burstIdx,
                    "seed=0x\(hexSeed) trial=\(trial) offline error retried unexpectedly!"
                )
            }
            #expect(sleepCalls.withLock { $0 } == 0, "seed=0x\(hexSeed) trial=\(trial) offline error slept for backoff!")

            // 4. Immediate reconnect MUST succeed (circuit breaker failure count remained 0!)
            failOffline.withLock { $0 = false }
            let (_, reconnectResponse) = try await client.data(for: URLRequest(url: url))
            let http = try #require(reconnectResponse as? HTTPURLResponse)
            #expect(http.statusCode == 200, "seed=0x\(hexSeed) trial=\(trial) reconnect blocked by circuit breaker")
        }
    }

    @Test("EdgeQuotaError 503 MEMBERSHIP_UNAVAILABLE ALWAYS parses cleanly, sanitizes raw payloads, and never poisons circuit breaker")
    func edgeQuotaError503MembershipUnavailableInvariants() async throws {
        let seed = Self.baseSeed ^ 0x0011
        var rng = SeededGenerator(seed: seed)
        let hexSeed = String(seed, radix: 16)

        let codeVariants = [
            "MEMBERSHIP_UNAVAILABLE",
            "membership_unavailable",
            "  Membership_Unavailable  "
        ]
        let safeMessages = [
            "Membership verification is temporarily unavailable.",
            "Please try again in a moment.",
            ""
        ]
        let unsafeRawMessages = [
            "<html><body>503 Bad Gateway</body></html>",
            #"{"internal_stack":"secret"}"#,
            "Traceback (most recent call last): fail"
        ]

        for trial in 0..<150 {
            let rawCode = rng.pick(from: codeVariants)
            let useUnsafeMessage = rng.nextBool()
            let rawMessage = useUnsafeMessage ? rng.pick(from: unsafeRawMessages) : rng.pick(from: safeMessages)

            let jsonObject: [String: Any]
            switch trial % 3 {
            case 0:
                jsonObject = ["code": rawCode, "message": rawMessage]
            case 1:
                jsonObject = ["error_code": rawCode, "detail": rawMessage]
            default:
                jsonObject = ["error": ["code": rawCode, "message": rawMessage]]
            }
            let bodyData = try JSONSerialization.data(withJSONObject: jsonObject)
            let bodyString = String(decoding: bodyData, as: UTF8.self)

            let parsed = EdgeQuotaError.parse(statusCode: 503, data: bodyData)
            guard case .membershipUnavailable(let sanitizedMsg) = parsed else {
                Issue.record("seed=0x\(hexSeed) trial=\(trial) 503 MEMBERSHIP_UNAVAILABLE failed to parse as .membershipUnavailable: got \(String(describing: parsed))")
                continue
            }

            #expect(parsed?.errorCode == "MEMBERSHIP_UNAVAILABLE", "seed=0x\(hexSeed) trial=\(trial)")
            #expect(parsed?.upgradeTier == nil, "seed=0x\(hexSeed) trial=\(trial) 503 must not prompt fake upgrade")
            if useUnsafeMessage {
                #expect(sanitizedMsg == nil, "seed=0x\(hexSeed) trial=\(trial) unsafe raw payload leaked into serverMessage: \(String(describing: sanitizedMsg))")
            }

            // AppNetworkErrorCategory classification of 503 MEMBERSHIP_UNAVAILABLE across all wrappers
            let wrappers: [any Error] = [
                EdgeQuotaError.membershipUnavailable(serverMessage: sanitizedMsg),
                ResilientHTTPClientError.httpStatus(statusCode: 503, body: bodyString),
                ReaderPodAPIError.unexpectedStatusCode(statusCode: 503, body: bodyString)
            ]
            for isOffline in [false, true] {
                for err in wrappers {
                    let cat = AppNetworkErrorCategory.classify(err, isDeviceOffline: isOffline)
                    guard case .membershipUnavailable = cat else {
                        Issue.record("seed=0x\(hexSeed) trial=\(trial) expected .membershipUnavailable for \(err), got \(cat)")
                        continue
                    }
                    #expect(cat != .offline && cat.systemImage != "wifi.slash", "seed=0x\(hexSeed) trial=\(trial)")
                }
            }

            // Non-MEMBERSHIP_UNAVAILABLE 503 OR non-503 status MUST NOT falsely parse as .membershipUnavailable
            let otherStatus = rng.pick(from: [200, 400, 401, 403, 404, 500, 502, 504])
            if case .membershipUnavailable = EdgeQuotaError.parse(statusCode: otherStatus, data: bodyData) {
                Issue.record("seed=0x\(hexSeed) trial=\(trial) non-503 status \(otherStatus) falsely parsed as .membershipUnavailable")
            }
            let generic503 = Data(#"{"code":"UPSTREAM_DOWN","message":"retry"}"#.utf8)
            if case .membershipUnavailable = EdgeQuotaError.parse(statusCode: 503, data: generic503) {
                Issue.record("seed=0x\(hexSeed) trial=\(trial) generic 503 falsely parsed as .membershipUnavailable")
            }
        }

        // ResilientHTTPClient MUST NOT retry or poison circuit breaker on 503 MEMBERSHIP_UNAVAILABLE
        let url = try #require(URL(string: "https://membership-prop.readerpod.test/v1/reader-audio/audio/synthesize"))
        let return503 = OSAllocatedUnfairLock<Bool>(initialState: true)
        let transport = RecordingHTTPTransport { req in
            if return503.withLock({ $0 }) {
                let http = HTTPURLResponse(url: req.url ?? url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"code":"MEMBERSHIP_UNAVAILABLE","message":"Unavailable"}"#.utf8), http)
            }
            let http = HTTPURLResponse(url: req.url ?? url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data("ok".utf8), http)
        }
        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 10,
                maxRetries: 2,
                circuitBreakerFailureThreshold: 2,
                circuitBreakerCooldownSeconds: 60
            ),
            transport: transport,
            sleeper: { _ in }
        )
        for expectedAttempts in 1...5 {
            let (_, resp) = try await client.data(for: URLRequest(url: url))
            #expect((resp as? HTTPURLResponse)?.statusCode == 503)
            #expect(transport.requests.count == expectedAttempts, "503 MEMBERSHIP_UNAVAILABLE must not retry")
        }
        return503.withLock { $0 = false }
        let (_, recovered) = try await client.data(for: URLRequest(url: url))
        #expect((recovered as? HTTPURLResponse)?.statusCode == 200, "503 MEMBERSHIP_UNAVAILABLE must never trip circuit breaker")
    }
}

extension BugfixInvariantsPropertyTests {
    @Test("Directory icons and safe titles survive wire round trips (#709)")
    func directoryDisplayProperties() throws {
        var rng = SeededGenerator(seed: Self.baseSeed ^ 709)
        for trial in 0..<160 {
            let host = "writer\(rng.nextInt(in: 1...999999)).example"
            let scheme = rng.pick(from: ["https", "http", "ftp", "file"])
            let icon = "\(scheme)://\(host)/image-\(trial).png"
            let human = "作者 \(trial)"
            let title = rng.pick(from: [human, "  HTTPS://\(host)", "Unknown author (\(host))"])
            var payload = [
                "id": "feed-\(trial)", "title": title, "site_domain": host,
                "feed_url": "https://\(host)/feed.xml"
            ]
            if trial % 5 != 0 { payload["icon_url"] = "  \(icon)  " }
            let data = try JSONEncoder().encode(payload)
            let item = try JSONDecoder().decode(FeedDirectoryItemDTO.self, from: data)
            let encoded = try JSONEncoder().encode(item)
            let restored = try JSONDecoder().decode(FeedDirectoryItemDTO.self, from: encoded)
            for value in [item, restored] {
                #expect(value.iconURL == payload["icon_url"])
                let expected = scheme == "https" && payload["icon_url"] != nil ? icon : nil
                #expect(value.resolvedIconURL?.absoluteString == expected)
                for enabled in [true, false] {
                    #expect(value.safeDisplayTitle(rsshubEnabled: enabled) == (title == human ? human : host))
                }
            }
        }
    }

    @Test("Shared platforms and X authors respect host boundaries (#709, #420)")
    func authorHostProperties() {
        var rng = SeededGenerator(seed: Self.baseSeed ^ 420)
        for _ in 0..<128 {
            let handle = "Writer_\(rng.nextInt(in: 1...999999))"
            let platform = rng.pick(from: ["medium.com", "substack.com", "wordpress.com", "x.com"])
            #expect(AuthorIdentityMatcher.isMultiTenantPlatformHost("\(handle).\(platform)"))
            #expect(!AuthorIdentityMatcher.isMultiTenantPlatformHost("\(platform).\(handle).example"))
            let host = rng.pick(from: ["x.com", "twitter.com", "mobile.twitter.com"])
            let path = "/\(handle)/status/\(rng.next())"
            #expect(AuthorIdentityMatcher.extractXHandle(from: "https://\(host)\(path)") == handle.lowercased())
            #expect(AuthorIdentityMatcher.extractXHandle(from: "https://\(host).example\(path)") == nil)
        }
    }

    @Test("Completed transcripts remain read-only across all reader actions (#87, #423, #465)")
    func transcriptReuseProperties() {
        var rng = SeededGenerator(seed: Self.baseSeed ^ 465)
        let actions: [ReaderOpenAction] = [
            .renderCachedFull, .renderVerifiedFullFeed, .showSkeletonAndFetchFull,
            .showPaywallHandoff, .showHonestError
        ]
        for count in [0, 1, Int.max] + (0..<64).map({ _ in rng.nextInt(in: 2...100000) }) {
            #expect(TranscriptReusePolicy.shouldPreserveExistingTranscript(existingSegmentCount: count) == (count > 0))
            #expect(TranscriptReusePolicy.shouldShowRetranscribeControl(existingSegmentCount: count) == (count == 0))
            for busy in [false, true] {
                let allowed = TranscriptReusePolicy.canStartTranscription(
                    existingSegmentCount: count, isTranscribing: busy
                )
                #expect(allowed == (count == 0 && !busy))
            }
            for action in actions {
                for substantial in [false, true] {
                    let fetch = TranscriptReusePolicy.shouldRefetchOriginOnOpen(
                        isMediaOrTranscript: true, existingSegmentCount: count,
                        openAction: action, hasSubstantialContent: substantial
                    )
                    #expect(fetch == (count == 0 && (!substantial || action == .showSkeletonAndFetchFull)))
                }
            }
        }
    }
}

extension BugfixInvariantsPropertyTests {
    @Test("A partial refresh cannot replace a complete local article or mark a preview read")
    func readerRefreshProperties() {
        var rng = SeededGenerator(seed: Self.baseSeed ^ 141)
        for _ in 0..<100 {
            let length = rng.nextInt(in: 200...100000)
            let version = rng.nextInt(in: 1...1000)
            for kind in BodyCompleteness.allCases {
                let update = BodyCompletenessPolicy.evaluateUpdate(
                    currentCompleteness: .full, currentBlockCount: 10,
                    currentCharCount: length, currentContentVersion: version,
                    hasRenderedNonPlaceholderBody: true, incomingCompleteness: kind,
                    incomingBlockCount: 4, incomingCharCount: kind == .full ? length / 2 : length * 2,
                    incomingIsPaywall: false
                )
                #expect(!update.shouldPublish)
                #expect(update.nextContentVersion == version)
                #expect(update.nextCompleteness == .full)
                for access in AccessState.allCases {
                    let eligible = BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
                        bodyCompleteness: kind, accessState: access, isTranscriptItem: false
                    )
                    let fullAccess = access == .publicFull || access == .authorizedFull
                    #expect(eligible == (fullAccess && kind == .full))
                }
            }
        }
    }

    @Test("Spotlight identifiers and deep links round trip without crossing account domains (#141)")
    func spotlightIdentityProperties() throws {
        typealias Policy = CoreSpotlightIndexingPolicy
        var rng = SeededGenerator(seed: Self.baseSeed ^ 51)
        for _ in 0..<128 {
            let id = "article-\(rng.next())"
            let identifier = try #require(Policy.itemIdentifier(for: id))
            let url = try #require(Policy.deepLinkURL(forArticleID: id))
            #expect(Policy.canonicalArticleID(fromSpotlightIdentifier: identifier) == id)
            #expect(Policy.articleID(fromDeepLinkURL: url) == id)
            #expect(Policy.articleID(fromDeepLinkURL: url.appendingPathComponent("nested")) == nil)
            let account = "reader-\(rng.next())@example.com"
            let domain = try #require(Policy.domainIdentifier(forAccountID: account))
            #expect(!domain.contains(account))
            #expect(domain != Policy.domainIdentifier(forAccountID: "other-\(account)"))
        }
    }
}
