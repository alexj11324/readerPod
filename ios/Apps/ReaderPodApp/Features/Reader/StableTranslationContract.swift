import Foundation
import ReaderPodCore

/// The only way to select stable endpoints is a successful, non-billing
/// capability read from this exact API origin. Do not probe by POST, allow
/// redirects or fall back to the old endpoint after dispatch.
struct StableTranslationContract: Sendable {
    static let name = "stable_leaf_v1"

    // The capability document is not an access grant. A stable POST
    // requires an authenticated reader even when legacy service is public.
    // The live lease and generation are checked before every dispatch.
    static func canDispatch(scope: ReaderTextScope, bearerToken: String?) -> Bool {
        scope.requiresSignedAccess && bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private struct Offer: Decodable, Equatable {
        let locator_contract: String
        let revision_echo: Bool
        let max_blocks: Int
        let transport: [String]
    }

    let revision: String
    let stream: URL
    let json: URL

    private init(revision: String, base: URL) {
        self.revision = revision
        stream = base.appending(path: "translations/blocks/stable/stream")
        json = base.appending(path: "translations/blocks/stable")
    }

    static func revision(
        scope: ReaderTextScope, title: String, language: SupportedLanguage, blocks: [ContentBlock]
    ) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let source = try? encoder.encode(blocks) else { return nil }
        let digest = LocatorBuilder.sha256Hex(String(decoding: source, as: UTF8.self))
        return "revision1_" + scope.key(locatorID: digest, source: title, targetLanguage: language)
    }

    /// Ordinary title/prose locators can contain an article or publisher ID.
    /// Opaque aliases keep them out of a structured request too.
    func identifier(for locator: String) -> String {
        Self.identifier(for: locator, revision: revision)
    }

    static func identifier(for locator: String, revision: String) -> String {
        "unit1_" + LocatorBuilder.sha256Hex("\(revision):\(locator.utf8.count):\(locator)")
    }

    static func negotiate(
        base: URL, revision: String, bearerToken: String?,
        transport: any HTTPTransport = ReaderPodURLSessions.api
    ) async -> Self? {
        guard !Task.isCancelled, !revision.isEmpty, base.host != nil, base.user == nil,
              base.password == nil, base.query == nil, base.fragment == nil,
              base.scheme == "https" || (base.scheme == "http" && base.host == "127.0.0.1") else { return nil }
        let url = base.appending(path: "translations/blocks/capabilities")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await transport.data(for: request),
              !Task.isCancelled, let http = response as? HTTPURLResponse, http.url == url,
              http.statusCode == 200, http.mimeType == "application/json", data.count <= 4096 else { return nil }
        func directives(_ header: String) -> Set<String> {
            Set((http.value(forHTTPHeaderField: header) ?? "").lowercased().split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) })
        }
        let cache = directives("Cache-Control")
        guard cache.isSuperset(of: ["private", "no-store"]), !cache.contains("public"),
              directives("Vary").contains("authorization"),
              let offer = try? JSONDecoder().decode(Offer.self, from: data),
              offer.locator_contract == Self.name, offer.revision_echo, offer.max_blocks == 12,
              offer.transport.count == 2, Set(offer.transport) == ["json", "sse"] else { return nil }
        return Self(revision: revision, base: base)
    }
}


/// Membership is scoped to the current authenticated application life and
/// hashed article/edition/language. No text or raw locator is retained.
/// A terminal receipt releases its own keys; cancellation is *not* proof
/// that the Worker did not accept (and possibly bill) a prior request.
struct StableTranslationAttempts: Sendable {
    private var inDoubt: [String: Set<String>] = [:]

    static func key(scope: ReaderTextScope, target: SupportedLanguage) -> String {
        scope.key(locatorID: "stable_leaf_v1", source: "attempts", targetLanguage: target)
    }

    func contains(_ unit: String, for key: String) -> Bool {
        inDoubt[key]?.contains(unit) == true
    }

    func hasPending(for key: String) -> Bool { inDoubt[key]?.isEmpty == false }

    mutating func reserve(_ units: [String], for key: String) -> Bool {
        guard !units.isEmpty, units.count <= 4,
              !units.contains(where: { $0.isEmpty || contains($0, for: key) }),
              Set(units).count == units.count else { return false }
        inDoubt[key, default: []].formUnion(units)
        return true
    }

    mutating func verified(_ units: [String], for key: String) {
        inDoubt[key]?.subtract(units)
        if inDoubt[key]?.isEmpty == true { inDoubt.removeValue(forKey: key) }
    }
}
