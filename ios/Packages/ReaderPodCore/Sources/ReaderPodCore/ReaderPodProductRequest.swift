import Foundation

/// The app's protected first-party routes. Never authorizes a publisher URL.
public struct ReaderPodProductRequest: Sendable {
    public enum Purpose: Sendable {
        case author, publisher, artwork, voices, feed, extract, synthesis, document, documentLibrary, onboarding

        fileprivate func permits(_ method: String, _ path: [String]) -> Bool {
            switch self {
            case .onboarding: return (method == "GET" || method == "POST") && path == ["users", "me", "onboarding"]
            case .documentLibrary:
                guard method == "GET", path.prefix(2).elementsEqual(["library", "items"]) else { return false }
                return path.count == 2 || (path.count == 4 && UUID(uuidString: path[2]) != nil && path[3] == "content")
            case .document:
                guard path.prefix(2).elementsEqual(["extended", "documents"]) else { return false }
                if method == "POST", path == ["extended", "documents", "uploads"] { return true }
                guard path.count >= 3, UUID(uuidString: path[2]) != nil else { return false }
                if method == "GET" {
                    return path.count == 3 || (path.count == 4 && path[3] == "download")
                }
                return method == "POST" && path.count == 4 && path[3] == "complete"
            case .feed:
                if method == "POST" {
                    return path == ["feeds", "fetch"] || path == ["feeds", "resolve"]
                }
                return method == "GET" && path == ["feeds", "directory"]
            case .extract: return method == "POST" && path == ["extract"]
            case .synthesis: return method == "POST" && path == ["reader-audio", "audio", "synthesize"]
            case .publisher: return method == "GET" && path == ["publishers", "brand"]
            case .voices: return method == "GET" && path == ["reader-audio", "audio", "voices"]
            case .author:
                if method == "POST" { return path == ["authors", "batch"] }
                guard method == "GET", path.count >= 2, path[0] == "authors",
                      !["batch", "cold-start", "enrich", "upsert", "avatar"].contains(path[1]) else { return false }
                return path.count == 2 || (path.count == 3 && path[2] == "articles")
            case .artwork:
                guard method == "GET" else { return false }
                if path == ["media", "image"] { return true }
                guard path.count == 3 else { return false }
                return Array(path.prefix(2)) == ["authors", "avatar"] || Array(path.prefix(2)) == ["publishers", "asset"]
            }
        }
    }

    private let baseURL: URL

    public init(baseURL: URL) { self.baseURL = baseURL }

    public func isAPILocation(_ endpoint: URL) -> Bool {
        guard let base = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let target = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              base.scheme == "https", target.scheme == base.scheme,
              base.host != nil, target.host?.lowercased() == base.host?.lowercased(),
              target.port == base.port else { return false }
        let prefix = base.percentEncodedPath.hasSuffix("/") ? base.percentEncodedPath : base.percentEncodedPath + "/"
        return target.percentEncodedPath.hasPrefix(prefix)
    }

    public func permits(_ request: URLRequest, purpose: Purpose) -> Bool {
        guard let endpoint = request.url, isAPILocation(endpoint),
              let root = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let target = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              target.user == nil, target.password == nil, target.fragment == nil,
              root.user == nil, root.password == nil,
              request.value(forHTTPHeaderField: "Authorization") == nil else { return false }
        let prefix = root.percentEncodedPath.hasSuffix("/") ? root.percentEncodedPath : root.percentEncodedPath + "/"
        let segments = target.percentEncodedPath.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty, segments.allSatisfy({ segment in
            !segment.isEmpty && segment != "." && segment != ".." && segment.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95
            }
        }) else { return false }
        return purpose.permits(request.httpMethod ?? "GET", segments.map(String.init))
    }

    public static func admissionUnavailable(_ response: HTTPURLResponse, data: Data) -> Bool {
        if response.statusCode == 401 { return true }
        struct Denial: Decodable { let code: String }
        guard response.statusCode == 503, data.count <= 1_024,
              let denial = try? JSONDecoder().decode(Denial.self, from: data) else { return false }
        return ["account_access_unavailable", "account_initialization_unavailable"].contains(denial.code)
    }

    /// Direct publisher fallback is never an alternate product login path.
    public static func withCurrentAdmission<Result: Sendable>(
        _ isAdmitted: @Sendable () async -> Bool,
        perform: @Sendable () async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        guard await isAdmitted() else { throw URLError(.userAuthenticationRequired) }
        try Task.checkCancellation()
        let result = try await perform()
        guard await isAdmitted(), !Task.isCancelled else { throw CancellationError() }
        return result
    }

    public func authorize(_ original: URLRequest, purpose: Purpose, with token: String) throws -> URLRequest {
        guard permits(original, purpose: purpose), !token.isEmpty else { throw URLError(.userAuthenticationRequired) }
        var request = original
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        request.setValue(nil, forHTTPHeaderField: "Referer")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }
}
