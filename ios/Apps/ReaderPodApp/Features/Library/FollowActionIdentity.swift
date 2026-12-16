import Foundation

/// A display suggestion can use approximate names. A write must identify
/// a single subscribed source. Never fold case in an opaque path/query,
/// merge www aliases, or infer an Unfollow target from a shared host.
enum FollowActionIdentity {
    static func key(_ raw: String) -> String? {
        guard var url = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil
        else { return nil }
        url.scheme = scheme
        url.host = host
        url.fragment = nil
        if (scheme == "https" && url.port == 443) || (scheme == "http" && url.port == 80) { url.port = nil }
        if url.percentEncodedPath.isEmpty { url.percentEncodedPath = "/" }
        return url.string
    }

    static func same(_ first: String, _ second: String) -> Bool {
        guard let value = key(first) else { return false }
        return value == key(second)
    }

    static func match(
        _ subscriptions: [FeedSubscriptionItem], urls: [String], author: String? = nil
    ) -> FeedSubscriptionItem? {
        let keys = Set(urls.compactMap { key($0) })
        let explicit = author?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let byURL = subscriptions.filter { row in
            guard let value = key(row.feedURL) else { return false }
            return keys.contains(value)
        }
        if !byURL.isEmpty { return byURL.count == 1 ? byURL.first : nil }
        guard !explicit.isEmpty else { return nil }
        let byID = subscriptions.filter { $0.authorID?.lowercased() == explicit }
        return byID.count == 1 ? byID.first : nil
    }
}

extension ReaderPodAppStore {
    func acceptsFeedResult(_ lease: FeedLease) -> Bool {
        !Task.isCancelled && currentFeedLease == lease
    }

    /// Preview requests may update only the previously selected, still
    /// active follow. A new same-URL subscription is a distinct intent.
    func feedPreviewRecipient(_ original: FeedSubscriptionItem?, lease: FeedLease) -> FeedSubscriptionItem? {
        guard let original, stillFollowing(original.id, url: original.feedURL, lease: lease) else { return nil }
        return subscriptions.first { $0.id == original.id }
    }
}
