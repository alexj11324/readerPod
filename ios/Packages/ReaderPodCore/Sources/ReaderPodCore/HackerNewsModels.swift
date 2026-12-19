import Foundation

// MARK: - Hacker News Dual-Core Discussion DTOs

public struct HNStoryDTO: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: Int
    public let title: String
    public let url: String?
    public let hnURL: String
    public let author: String
    public let points: Int
    public let numComments: Int
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case url
        case hnURL = "hn_url"
        case author
        case points
        case numComments = "num_comments"
        case createdAt = "created_at"
    }

    public init(
        id: Int,
        title: String,
        url: String?,
        hnURL: String,
        author: String,
        points: Int,
        numComments: Int,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.hnURL = hnURL
        self.author = author
        self.points = points
        self.numComments = numComments
        self.createdAt = createdAt
    }
}

public struct HNCommentDTO: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: Int
    public let parentID: Int?
    public let author: String
    public let text: String
    public let createdAt: Date
    public let depth: Int
    public let childrenCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case parentID = "parent_id"
        case author
        case text
        case createdAt = "created_at"
        case depth
        case childrenCount = "children_count"
    }

    public init(
        id: Int,
        parentID: Int?,
        author: String,
        text: String,
        createdAt: Date,
        depth: Int,
        childrenCount: Int
    ) {
        self.id = id
        self.parentID = parentID
        self.author = author
        self.text = text
        self.createdAt = createdAt
        self.depth = depth
        self.childrenCount = childrenCount
    }
}

public struct HNDiscussionLookupResponse: Codable, Equatable, Sendable {
    public let found: Bool
    public let story: HNStoryDTO?
    public let comments: [HNCommentDTO]
    public let cached: Bool?

    public init(
        found: Bool,
        story: HNStoryDTO?,
        comments: [HNCommentDTO],
        cached: Bool? = nil
    ) {
        self.found = found
        self.story = story
        self.comments = comments
        self.cached = cached
    }
}

public struct HNDebatePointDTO: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String {
        "\(topic)-\(citedCommentIDs.map(String.init).joined(separator: ","))"
    }

    public let topic: String
    public let pro: String
    public let con: String
    public let citedCommentIDs: [Int]

    enum CodingKeys: String, CodingKey {
        case topic
        case pro
        case con
        case citedCommentIDs = "cited_comment_ids"
    }

    public init(
        topic: String,
        pro: String,
        con: String,
        citedCommentIDs: [Int]
    ) {
        self.topic = topic
        self.pro = pro
        self.con = con
        self.citedCommentIDs = citedCommentIDs
    }
}

public struct HNNotableInsightDTO: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(commentID)-\(author)" }

    public let text: String
    public let author: String
    public let commentID: Int

    enum CodingKeys: String, CodingKey {
        case text
        case author
        case commentID = "comment_id"
    }

    public init(text: String, author: String, commentID: Int) {
        self.text = text
        self.author = author
        self.commentID = commentID
    }
}

public struct HNDiscussionDigestDTO: Codable, Equatable, Sendable {
    public let hnID: Int
    public let targetLang: String
    public let overview: String
    public let consensus: [String]
    public let debates: [HNDebatePointDTO]
    public let notableInsights: [HNNotableInsightDTO]
    public let providerModel: String?
    public let promptVersion: String?
    public let cached: Bool
    public let generatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case hnID = "hn_id"
        case targetLang = "target_lang"
        case overview
        case consensus
        case debates
        case notableInsights = "notable_insights"
        case providerModel = "provider_model"
        case promptVersion = "prompt_version"
        case cached
        case generatedAt = "generated_at"
    }

    public init(
        hnID: Int,
        targetLang: String,
        overview: String,
        consensus: [String],
        debates: [HNDebatePointDTO],
        notableInsights: [HNNotableInsightDTO],
        providerModel: String? = nil,
        promptVersion: String? = nil,
        cached: Bool = false,
        generatedAt: Date? = nil
    ) {
        self.hnID = hnID
        self.targetLang = targetLang
        self.overview = overview
        self.consensus = consensus
        self.debates = debates
        self.notableInsights = notableInsights
        self.providerModel = providerModel
        self.promptVersion = promptVersion
        self.cached = cached
        self.generatedAt = generatedAt
    }
}

public struct HNCommentTranslationResponse: Codable, Equatable, Sendable {
    public let hnID: Int
    public let targetLang: String
    public let translations: [String: String]
    public let cachedCount: Int
    public let translatedCount: Int
    public let providerModel: String?

    enum CodingKeys: String, CodingKey {
        case hnID = "hn_id"
        case targetLang = "target_lang"
        case translations
        case cachedCount = "cached_count"
        case translatedCount = "translated_count"
        case providerModel = "provider_model"
    }

    public init(
        hnID: Int,
        targetLang: String,
        translations: [String: String],
        cachedCount: Int,
        translatedCount: Int,
        providerModel: String? = nil
    ) {
        self.hnID = hnID
        self.targetLang = targetLang
        self.translations = translations
        self.cachedCount = cachedCount
        self.translatedCount = translatedCount
        self.providerModel = providerModel
    }

    public func translatedText(for commentID: Int) -> String? {
        guard let value = translations[String(commentID)]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

// MARK: - Request Payloads

public struct HNDiscussionDigestRequest: Codable, Equatable, Sendable {
    public let hnID: Int
    public let targetLang: String?
    public let forceRefresh: Bool?

    enum CodingKeys: String, CodingKey {
        case hnID = "hn_id"
        case targetLang = "target_lang"
        case forceRefresh = "force_refresh"
    }

    public init(hnID: Int, targetLang: String? = nil, forceRefresh: Bool? = nil) {
        self.hnID = hnID
        self.targetLang = targetLang
        self.forceRefresh = forceRefresh
    }
}

public struct HNTranslateCommentsRequest: Codable, Equatable, Sendable {
    public let hnID: Int
    public let commentIDs: [Int]
    public let targetLang: String

    enum CodingKeys: String, CodingKey {
        case hnID = "hn_id"
        case commentIDs = "comment_ids"
        case targetLang = "target_lang"
    }

    public init(hnID: Int, commentIDs: [Int], targetLang: String) {
        self.hnID = hnID
        self.commentIDs = commentIDs
        self.targetLang = targetLang
    }
}

// MARK: - Pure URL Detection & Nested Comment Tree Helpers

public enum HackerNewsURLDetector: Sendable {
    /// Extracts a positive Hacker News item ID from `https://news.ycombinator.com/item?id=<id>`.
    public static func extractItemID(from urlString: String) -> Int? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased() else {
            return nil
        }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        guard host == "news.ycombinator.com" else { return nil }
        let normalizedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard normalizedPath == "item" else { return nil }
        guard let rawID = components.queryItems?.first(where: { $0.name == "id" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty,
              rawID.count <= 12,
              rawID.allSatisfy(\.isASCII),
              rawID.allSatisfy(\.isNumber),
              let parsed = Int(rawID),
              parsed > 0 else {
            return nil
        }
        return parsed
    }

    /// Returns true only for public `http(s)` article URLs eligible for HN lookup
    /// (excludes local files, `localhost`, IP literals, and empty URLs).
    public static func isLookupEligibleURL(_ urlString: String) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 2048,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty,
              rawHost.contains("."),
              rawHost != "localhost",
              !rawHost.hasSuffix(".local"),
              !rawHost.allSatisfy({ $0.isNumber || $0 == "." }) else {
            return false
        }
        return true
    }

    /// Filters a flat depth-first comment list by hiding descendants of collapsed comments.
    public static func visibleComments(
        from comments: [HNCommentDTO],
        collapsedIDs: Set<Int>
    ) -> [HNCommentDTO] {
        guard !collapsedIDs.isEmpty else { return comments }
        var visible: [HNCommentDTO] = []
        visible.reserveCapacity(comments.count)
        var hiddenBelowDepth: Int? = nil

        for comment in comments {
            if let threshold = hiddenBelowDepth {
                if comment.depth > threshold {
                    continue
                }
                hiddenBelowDepth = nil
            }
            visible.append(comment)
            if collapsedIDs.contains(comment.id) {
                hiddenBelowDepth = comment.depth
            }
        }
        return visible
    }

    /// Returns the count of nested descendants directly beneath `commentID` in the flattened list.
    public static func hiddenDescendantCount(
        for commentID: Int,
        in comments: [HNCommentDTO]
    ) -> Int {
        guard let startIdx = comments.firstIndex(where: { $0.id == commentID }) else {
            return 0
        }
        let baseDepth = comments[startIdx].depth
        var count = 0
        var idx = startIdx + 1
        while idx < comments.count, comments[idx].depth > baseDepth {
            count += 1
            idx += 1
        }
        return count
    }

    /// Returns all ancestor comment IDs for `commentID` so jumping to a cited comment can auto-expand them.
    public static func ancestorIDs(
        for commentID: Int,
        in comments: [HNCommentDTO]
    ) -> Set<Int> {
        let byID = Dictionary(uniqueKeysWithValues: comments.map { ($0.id, $0) })
        var ancestors: Set<Int> = []
        var current = byID[commentID]?.parentID
        var guardSteps = 0
        while let parentID = current, guardSteps < 16 {
            guardSteps += 1
            guard let parent = byID[parentID] else { break }
            ancestors.insert(parent.id)
            current = parent.parentID
        }
        return ancestors
    }
}
