import Foundation
import ReaderPodCore
import SwiftUI

struct SoftBlueFollowPill: View {
    let isFollowing: Bool
    var isLoading: Bool = false

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(Color(uiColor: .systemBackground))
            } else {
                Text(isFollowing ? "Following" : "Follow")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .foregroundStyle(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
        .padding(.horizontal, 16)
        .frame(minWidth: 82)
        .frame(height: 36)
        .background(isFollowing ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

enum FeedURLMatcher {
    static func normalize(_ urlString: String) -> String {
        var normalized = urlString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    static func normalizeDomain(_ domain: String) -> String {
        AuthorIdentityMatcher.normalizedDomain(from: domain)
    }

    static func isMultiAuthorFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.lowercased()
        return lower.contains("/author/")
            || lower.contains("/authors/")
            || lower.contains("/profile/")
            || lower.contains("/column/")
    }

    static func isMultiAuthorSource(domain: String, feedURL: String, title: String = "") -> Bool {
        if isMultiAuthorFeedURL(feedURL) || AuthorIdentityMatcher.isSharedHostingDomain(domain) {
            return true
        }
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: title, domain: domain)
        }
        return false
    }

    static func authorSlug(from feedURL: String) -> String? {
        guard let url = URL(string: feedURL) else { return nil }
        let components = url.pathComponents
            .map { $0.lowercased() }
            .filter { $0 != "/" && !$0.isEmpty }
        if let idx = components.firstIndex(of: "author"), idx + 1 < components.count {
            return components[idx + 1]
        }
        if let idx = components.firstIndex(of: "column"), idx + 1 < components.count {
            return components[idx + 1]
        }
        return nil
    }
}
