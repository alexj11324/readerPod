import Darwin
import Foundation
import XCTest

/// Hermetic loopback HTTP/1.1 test stub serving dynamic `/v1/feeds/directory` and `/v1/feeds/resolve`
/// JSON fixtures strictly inside `ReaderPodUITests` so `ReaderPodApp` ships ZERO hardcoded static
/// publication catalogs while UI acceptance tests exercise the real HTTP decode + disk cache path.
final class FeedDirectoryTestHTTPStub: @unchecked Sendable {
    static let sampleWriterAuthorID = "11111111-2222-5333-8444-555555555555"
    static let sampleWriterName = "Ada Example"

    private let listenFD: Int32
    private let queue = DispatchQueue(label: "app.readerpod.uitests.directory-stub")
    private var acceptSource: (any DispatchSourceRead)?
    private let isolationID = UUID().uuidString

    let port: UInt16

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "FeedDirectoryTestHTTPStub", code: 1)
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len)
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 16) == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "FeedDirectoryTestHTTPStub", code: 2)
        }

        let nameResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        let boundPort = UInt16(bigEndian: addr.sin_port)
        guard nameResult == 0, boundPort > 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "FeedDirectoryTestHTTPStub", code: 3)
        }

        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        self.listenFD = fd
        self.port = boundPort

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            _ = Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()
    }

    @MainActor
    func configure(app: XCUIApplication) {
        app.launchEnvironment["READERPOD_TEST_DIRECTORY_PORT"] = String(port)
        app.launchEnvironment["READERPOD_TEST_DIRECTORY_CACHE_ISOLATION"] = isolationID
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
    }

    private func acceptPendingConnections() {
        while true {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                break
            }
            handleConnection(clientFD)
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        defer { _ = Darwin.close(clientFD) }
        // Darwin `accept()` inherits `O_NONBLOCK` from the listening socket; restore blocking I/O
        // with bounded socket timeouts so `recv` waits for the HTTP request instead of returning EAGAIN.
        let clientFlags = fcntl(clientFD, F_GETFL)
        if clientFlags >= 0 {
            _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerTerminator = Data("\r\n\r\n".utf8)
        while received.count < 16_384 {
            let bytesRead = chunk.withUnsafeMutableBytes { raw in
                Darwin.recv(clientFD, raw.baseAddress, raw.count, 0)
            }
            if bytesRead <= 0 {
                break
            }
            received.append(contentsOf: chunk.prefix(bytesRead))
            if received.range(of: headerTerminator) != nil {
                break
            }
        }
        guard !received.isEmpty else { return }

        let requestText = String(decoding: received, as: UTF8.self)
        let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        let targetPath = parts.count >= 2 ? String(parts[1]) : "/"

        let bodyData: Data
        if targetPath.hasPrefix("/v1/feeds/resolve") {
            bodyData = Data(Self.resolveJSON.utf8)
        } else {
            let requestedLangs = Self.extractLangs(from: targetPath)
            bodyData = Data(Self.directoryJSON(langs: requestedLangs).utf8)
        }

        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var responseBytes = Data(header.utf8)
        responseBytes.append(bodyData)

        responseBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var totalSent = 0
            while totalSent < responseBytes.count {
                let sent = Darwin.send(clientFD, base.advanced(by: totalSent), responseBytes.count - totalSent, 0)
                if sent <= 0 { break }
                totalSent += sent
            }
        }
    }

    private static func extractLangs(from targetPath: String) -> Set<String>? {
        guard let comps = URLComponents(string: "http://127.0.0.1\(targetPath)"),
              let raw = comps.queryItems?.first(where: { $0.name == "langs" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.lowercased() != "all" else {
            return nil
        }
        return Set(raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) })
    }

    private static let resolveJSON = """
    {
      "contract_version": 1,
      "query_kind": "keyword",
      "candidates": [],
      "route_builders": []
    }
    """

    private static func directoryJSON(langs: Set<String>?) -> String {
        let includeEN = langs == nil || langs?.contains("en") == true
        let includeZH = langs == nil || langs?.contains("zh-Hans") == true

        var itemsJSON: [String] = []
        var writersJSON: [String] = []
        var packsJSON: [String] = []

        if includeEN {
            itemsJSON.append(contentsOf: [
                """
                {
                  "id": "stub-systems-weekly",
                  "title": "Systems Weekly",
                  "subtitle": "Production engineering essays",
                  "feed_url": "https://systems-weekly.example.org/feed.xml",
                  "fallback_feed_url": null,
                  "site_url": "https://systems-weekly.example.org",
                  "site_domain": "systems-weekly.example.org",
                  "language": "en",
                  "categories": ["popular", "engineering", "ai-tech"],
                  "source_kind": "feed",
                  "transport": "direct_rss",
                  "rank": 1,
                  "authority_score": 96.0,
                  "source_badge": "HN Top",
                  "recent_posts_7d": 4,
                  "subscriber_count": null
                }
                """,
                """
                {
                  "id": "stub-frontier-ai",
                  "title": "Frontier AI Notes",
                  "subtitle": "Open-weight model evaluations",
                  "feed_url": "https://frontier-ai.example.org/rss.xml",
                  "fallback_feed_url": null,
                  "site_url": "https://frontier-ai.example.org",
                  "site_domain": "frontier-ai.example.org",
                  "language": "en",
                  "categories": ["popular", "ai-tech", "science"],
                  "source_kind": "feed",
                  "transport": "direct_rss",
                  "rank": 2,
                  "authority_score": 93.0,
                  "source_badge": "Discover Verified",
                  "recent_posts_7d": 3,
                  "subscriber_count": null
                }
                """,
                """
                {
                  "id": "stub-science-pod",
                  "title": "Deep Science Podcast",
                  "subtitle": "Conversations with researchers",
                  "feed_url": "https://science-pod.example.org/podcast.rss",
                  "fallback_feed_url": null,
                  "site_url": "https://science-pod.example.org",
                  "site_domain": "science-pod.example.org",
                  "language": "en",
                  "categories": ["popular", "podcasts", "science"],
                  "source_kind": "podcast",
                  "transport": "direct_rss",
                  "rank": 3,
                  "authority_score": 90.0,
                  "source_badge": "Apple Podcasts #1",
                  "recent_posts_7d": 2,
                  "subscriber_count": null
                }
                """
            ])

            writersJSON.append(contentsOf: [
                """
                {
                  "id": "stub-writer-ada",
                  "title": "\(sampleWriterName)",
                  "subtitle": "Essays on distributed systems and computing history",
                  "feed_url": "https://ada.example.org/atom.xml",
                  "fallback_feed_url": null,
                  "site_url": "https://ada.example.org",
                  "site_domain": "ada.example.org",
                  "language": "en",
                  "categories": ["writers", "engineering", "ai-tech"],
                  "source_kind": "writer",
                  "transport": "direct_rss",
                  "author_id": "\(sampleWriterAuthorID)",
                  "rank": 1,
                  "authority_score": 94.0,
                  "source_badge": "Discover Verified",
                  "recent_posts_7d": 2,
                  "subscriber_count": null
                }
                """,
                """
                {
                  "id": "stub-writer-grace",
                  "title": "Grace Example",
                  "subtitle": "Compilers and software architecture",
                  "feed_url": "https://grace.example.org/feed.xml",
                  "fallback_feed_url": null,
                  "site_url": "https://grace.example.org",
                  "site_domain": "grace.example.org",
                  "language": "en",
                  "categories": ["writers", "engineering"],
                  "source_kind": "writer",
                  "transport": "direct_rss",
                  "author_id": "22222222-3333-5444-8555-666666666666",
                  "rank": 2,
                  "authority_score": 89.0,
                  "source_badge": "HN Top",
                  "recent_posts_7d": 1,
                  "subscriber_count": null
                }
                """,
                """
                {
                  "id": "stub-writer-alan",
                  "title": "Alan Example",
                  "subtitle": "Machine intelligence and math",
                  "feed_url": "https://alan.example.org/rss.xml",
                  "fallback_feed_url": null,
                  "site_url": "https://alan.example.org",
                  "site_domain": "alan.example.org",
                  "language": "en",
                  "categories": ["writers", "ai-tech", "science"],
                  "source_kind": "writer",
                  "transport": "direct_rss",
                  "author_id": "33333333-4444-5555-8666-777777777777",
                  "rank": 3,
                  "authority_score": 87.0,
                  "source_badge": "Discover Verified",
                  "recent_posts_7d": 1,
                  "subscriber_count": null
                }
                """
            ])

            packsJSON.append(
                """
                {
                  "id": "ai-frontier",
                  "slug": "ai-frontier",
                  "title": {
                    "en": "AI & Frontier Tech",
                    "zh-Hans": "AI 与前沿科技",
                    "zh-Hant": "AI 與前沿科技",
                    "fr": "IA et technologies de pointe",
                    "ja": "AI・先端テクノロジー",
                    "es": "IA y tecnología de frontera",
                    "ko": "AI와 프런티어 테크"
                  },
                  "subtitle": {
                    "en": "Research labs and practical LLM engineering",
                    "zh-Hans": "前沿实验室与大模型工程笔记"
                  },
                  "icon": "cpu",
                  "accent_token": "indigo",
                  "languages": ["en"],
                  "item_ids": ["stub-systems-weekly", "stub-frontier-ai", "stub-science-pod"],
                  "generated_at": "2026-12-20T00:00:00Z"
                }
                """
            )
        }

        if includeZH {
            itemsJSON.append(
                """
                {
                  "id": "stub-zh-engineering",
                  "title": "系统架构周刊",
                  "subtitle": "中文工程与基础设施笔记",
                  "feed_url": "https://zh-systems.example.cn/feed.xml",
                  "fallback_feed_url": null,
                  "site_url": "https://zh-systems.example.cn",
                  "site_domain": "zh-systems.example.cn",
                  "language": "zh-Hans",
                  "categories": ["popular", "engineering"],
                  "source_kind": "feed",
                  "transport": "direct_rss",
                  "rank": 1,
                  "authority_score": 91.0,
                  "source_badge": "Discover Verified",
                  "recent_posts_7d": 3,
                  "subscriber_count": null
                }
                """
            )
        }

        return """
        {
          "contract_version": 1,
          "generated_at": "2026-12-20T00:00:00Z",
          "capabilities": { "rsshub_enabled": false },
          "available_languages": [
            { "code": "en", "count": 3 },
            { "code": "zh-Hans", "count": 1 }
          ],
          "available_categories": ["popular", "writers", "ai-tech", "engineering", "science", "podcasts"],
          "items": [\(itemsJSON.joined(separator: ","))],
          "writers": [\(writersJSON.joined(separator: ","))],
          "route_builders": [
            {
              "id": "github-releases",
              "platform": "GitHub Releases",
              "icon": "chevron.left.forwardslash.chevron.right",
              "placeholder": "owner/repo",
              "example": "owner/repo",
              "hint": "Repository owner/repo",
              "route_template": "https://github.com/{input}/releases.atom",
              "site_domain": "github.com",
              "languages": ["en", "zh-Hans"]
            }
          ],
          "starter_packs": [\(packsJSON.joined(separator: ","))]
        }
        """
    }
}
