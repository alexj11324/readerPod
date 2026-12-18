import CryptoKit
import Foundation
import GRDB

/// Zone B metadata only. A visit is neither a saved item nor permission to cache a body.
public struct LocalRecentRead: Identifiable, Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "local_recent_reads"
    public let scope: String
    public let id: String
    public let articleID: String
    public let canonicalURL: String
    public let title: String
    public let sourceDomain: String
    public let authors: [String]
    public let estimatedMinutes: Int
    public let requiresLibrary: Bool
    public let readAt: TimeInterval

    public init(
        scope: String, articleID: String, canonicalURL: String, title: String,
        sourceDomain: String, authors: [String], estimatedMinutes: Int,
        requiresLibrary: Bool, readAt: TimeInterval
    ) {
        self.scope = scope
        self.id = Self.key(canonicalURL: canonicalURL, articleID: articleID)
        self.articleID = articleID
        self.canonicalURL = canonicalURL
        self.title = title
        self.sourceDomain = sourceDomain
        self.authors = authors
        self.estimatedMinutes = estimatedMinutes
        self.requiresLibrary = requiresLibrary
        self.readAt = readAt
    }

    public static func scope(accountID: String?) -> String {
        guard let accountID = accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accountID.isEmpty else { return "local" }
        let digest = SHA256.hash(data: Data("readerpod.recent.v1:\(accountID)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func key(canonicalURL: String, articleID: String) -> String {
        let key = ArticleReferenceIdentity.canonicalURLKey(canonicalURL)
        return key.isEmpty ? "article:\(articleID)" : "url:\(key)"
    }

    public func matches(id: String, articleID: String) -> Bool {
        self.id == id || (!articleID.isEmpty && self.articleID == articleID)
    }
}

/// Use one identity for Discover, saved-item lookup and replay. URL paths and queries
/// can distinguish different articles even when only the case of one letter differs.
public enum ArticleReferenceIdentity {
    public static func canonicalURLKey(_ canonicalURL: String) -> String {
        let raw = canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        guard var parts = URLComponents(string: raw), let host = parts.host?.lowercased() else {
            return raw
        }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        parts.fragment = nil
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) {
            parts.port = nil
        }
        // RFC 3986: host is case-insensitive, path and query values may identify distinct stories.
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path
        if let items = parts.percentEncodedQueryItems {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                return !name.hasPrefix("utm_") && !["fbclid", "gclid", "ref", "mc_cid", "mc_eid"].contains(name)
            }
            parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        }
        return parts.string ?? raw
    }
}

extension ReaderPodDatabase {
    public func recentReads(scope: String) throws -> [LocalRecentRead] {
        try dbWriter.read { db in
            try LocalRecentRead.filter(Column("scope") == scope)
                .order(Column("readAt").desc, Column("id").asc).fetchAll(db)
        }
    }

    /// Match by either canonical URL or stable article ID, even across a catalog replacement.
    public func recordReads(_ visits: [LocalRecentRead], scope: String, removing ids: Set<String> = []) throws {
        try dbWriter.write { db in
            let owned = LocalRecentRead.filter(Column("scope") == scope)
            if !ids.isEmpty {
                try owned.filter(ids.contains(Column("id"))).deleteAll(db)
            }
            for visit in visits where visit.scope == scope {
                let byURL = Column("id") == visit.id
                let byArticle = Column("articleID") == visit.articleID
                let matches = owned.filter(visit.articleID.isEmpty ? byURL : (byURL || byArticle))
                if try matches.filter(Column("readAt") > visit.readAt).fetchCount(db) > 0 { continue }
                try matches.deleteAll(db)
                try visit.insert(db)
            }
        }
    }

    public func deleteRecentReads(scope: String, ids: Set<String>? = nil) throws {
        try dbWriter.write { db in
            let owned = LocalRecentRead.filter(Column("scope") == scope)
            if let ids {
                try owned.filter(ids.contains(Column("id"))).deleteAll(db)
            } else {
                try owned.deleteAll(db)
            }
        }
    }
}
