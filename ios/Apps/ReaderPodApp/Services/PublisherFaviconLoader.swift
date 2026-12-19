import Darwin
import Foundation
import ReaderPodCore
import SwiftSoup
import UIKit

/// Resolves a single saved source without a registry fill or third-party icon service.
/// Reads a known public ReaderPod asset, or the publisher's own public HTTPS origin.
actor PublisherFaviconLoader {
    static let shared = PublisherFaviconLoader()

    private let session: URLSession
    private let cache: RemoteImageCache
    private let isPublicHost: @Sendable (String) async -> Bool
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var retryAfter: [String: ContinuousClock.Instant] = [:]

    init(
        session: URLSession = ReaderPodURLSessions.publisherIcons,
        cache: RemoteImageCache = .shared,
        isPublicHost: @escaping @Sendable (String) async -> Bool = PublisherFaviconLoader.resolvesPublicly
    ) {
        self.session = session
        self.cache = cache
        self.isPublicHost = isPublicHost
    }

    func image(for domain: String) async -> UIImage? {
        guard let origin = Self.origin(for: domain) else { return nil }
        if let image = cache.cachedPublisherIcon(for: domain) { return image }
        if let pending = inFlight[domain] { return await pending.value }

        let now = ContinuousClock.now
        retryAfter = retryAfter.filter { $0.value > now }
        guard retryAfter[domain] == nil else { return nil }

        let pending = Task { await resolve(domain: domain, origin: origin) }
        inFlight[domain] = pending
        let image = await pending.value
        inFlight.removeValue(forKey: domain)
        if image == nil { retryAfter[domain] = .now.advanced(by: .seconds(300)) }
        return image
    }

    private func resolve(domain: String, origin: URL) async -> UIImage? {
        if let cached = await cache.readPublisherIcon(for: domain) { return cached }
        if let asset = EditorialBrandMetadataCache.iconURL(for: domain),
           Self.isKnownPublisherAsset(asset),
           let icon = await loadIcon(at: asset, for: domain) {
            return icon
        }
        guard await isPublicHost(domain) else { return nil }

        let (page, redirected) = await fetch(origin, kind: .homepage)
        let site: URL
        let html: Data?
        // The ordinary bare-host -> www homepage redirect is allowed only for the
        // exact alias of this publication. Never follow the returned path or query.
        if let redirected, redirected.scheme == "https", redirected.host == "www." + domain,
           let alias = Self.origin(for: "www." + domain), await isPublicHost("www." + domain) {
            site = alias
            (html, _) = await fetch(alias, kind: .homepage)
        } else {
            site = origin
            html = page
        }

        let conventional = site.appendingPathComponent("favicon.ico")
        let advertised = html.map { Self.advertisedIcons(in: $0, relativeTo: site) } ?? []
        var seen = Set<URL>()
        for candidate in Array(advertised.prefix(2)) + [conventional] where seen.insert(candidate).inserted {
            if let image = await loadIcon(at: candidate, for: domain) { return image }
        }
        return nil
    }

    private static func isKnownPublisherAsset(_ url: URL) -> Bool {
        let policy = ReaderPodProductRequest(baseURL: LiveServicesManager.apiBaseURL)
        return url.query == nil
            && url.pathComponents.dropLast().suffix(2).elementsEqual(["publishers", "asset"])
            && policy.permits(URLRequest(url: url), purpose: .artwork)
    }

    private func loadIcon(at url: URL, for domain: String) async -> UIImage? {
        let (data, _) = await fetch(url, kind: .image)
        guard let data else { return nil }
        return await cache.storePublisherIcon(data, for: domain)
    }

    private enum Resource {
        case homepage, image

        var limit: Int { 256 * 1024 }

        func accepts(_ mime: String) -> Bool {
            switch self {
            case .homepage: mime == "text/html" || mime == "application/xhtml+xml"
            case .image: mime.hasPrefix("image/") && mime != "image/svg+xml"
            }
        }
    }

    /// Reads at most a small HTML prefix, or a fully received bounded raster image.
    /// No cookies, credentials, redirects, custom ATS policy, or request referrer.
    private func fetch(_ url: URL, kind: Resource) async -> (Data?, URL?) {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(kind == .homepage ? "text/html" : "image/*", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let response = response as? HTTPURLResponse else { return (nil, nil) }
            if kind == .homepage, (300..<400).contains(response.statusCode),
               let location = response.value(forHTTPHeaderField: "Location") {
                return (nil, URL(string: location, relativeTo: url)?.absoluteURL)
            }
            guard (200..<300).contains(response.statusCode), let mime = response.mimeType,
                  kind.accepts(mime.lowercased()),
                  kind == .homepage || response.expectedContentLength <= kind.limit else { return (nil, nil) }
            var data = Data()
            for try await byte in bytes {
                if data.count == kind.limit { return (kind == .homepage ? data : nil, nil) }
                data.append(byte)
            }
            return (data, nil)
        } catch {
            return (nil, nil)
        }
    }

    private static func advertisedIcons(in data: Data, relativeTo origin: URL) -> [URL] {
        let html = String(decoding: data, as: UTF8.self)
        guard let links = try? SwiftSoup.parseHTML(html).select("head link[rel][href]") else { return [] }
        return links.compactMap { link -> (URL, Bool)? in
            guard let rel = try? link.attr("rel").lowercased().split(whereSeparator: \.isWhitespace) else { return nil }
            let isTouchIcon = rel.contains("apple-touch-icon") || rel.contains("apple-touch-icon-precomposed")
            guard isTouchIcon || rel.contains("icon"),
                  let href = try? link.attr("href").trimmingCharacters(in: .whitespacesAndNewlines),
                  !href.isEmpty,
                  let url = URL(string: href, relativeTo: origin)?.absoluteURL,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.scheme == "https", components.host == origin.host,
                  components.port == nil || components.port == 443,
                  components.user == nil, components.password == nil,
                  url.pathExtension.lowercased() != "svg",
                  (try? link.attr("type").lowercased()) != "image/svg+xml" else { return nil }
            return (url, isTouchIcon)
        }
        .sorted { $0.1 && !$1.1 }
        .map(\.0)
    }

    /// DNS names only: never accept literals, non-default ports, or special-use suffixes.
    static func origin(for domain: String) -> URL? {
        let parts = domain.split(separator: ".", omittingEmptySubsequences: false)
        let reserved = ["arpa", "example", "home", "internal", "invalid", "lan", "local", "localhost", "onion", "test"]
        guard domain.utf8.count <= 253, parts.count > 1, let suffix = parts.last,
              suffix.utf8.contains(where: { (97...122).contains($0) }),
              !reserved.contains(String(suffix)),
              parts.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                  && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return URL(string: "https://\(domain)/")
    }

    /// Skip split-DNS names whose system resolution points to private/special addresses.
    /// TLS trust and all connection handling remain with Foundation/ATS.
    @concurrent
    private static func resolvesPublicly(_ host: String) async -> Bool {
        var result: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return false }
        defer { freeaddrinfo(result) }
        return sequence(first: result, next: { $0.pointee.ai_next }).allSatisfy { node in
            guard let address = node.pointee.ai_addr else { return false }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let octets = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                return isPublicIPv4(octets)
            case AF_INET6:
                let ipv6 = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                return withUnsafeBytes(of: ipv6) { bytes in
                    // Global unicast, excluding embedded transition and documentation ranges.
                    (0x20...0x3f).contains(bytes[0])
                        && !(bytes[0] == 0x20 && bytes[1] == 2)
                        && !(bytes[0] == 0x20 && bytes[1] == 1 && (bytes[2] < 2 || (bytes[2] == 0x0d && bytes[3] == 0xb8)))
                        && !(bytes[0] == 0x3f && bytes[1] == 0xff)
                }
            default:
                return false
            }
        }
    }

    private static func isPublicIPv4(_ address: UInt32) -> Bool {
        let a = address >> 24
        let b = (address >> 16) & 255
        let c = (address >> 8) & 255
        return ![0, 10, 127].contains(a) && a < 224
            && !(a == 100 && (64...127).contains(b))
            && !(a == 169 && b == 254)
            && !(a == 172 && (16...31).contains(b))
            && !(a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2))))
            && !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)))
            && !(a == 203 && b == 0 && c == 113)
    }
}
