import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - Editorial Artwork & Excerpt Metadata Helpers (Zero Hardcoded Discover Seeds)

public enum ArticleEditorialMetadata {
    /// Returns a full-bleed top cover banner URL when the source document has an explicit
    /// structural cover/hero image (`blockType == "cover"`), or — for pre-existing/markdown-extracted
    /// articles with zero image blocks — falls back to the cached editorial cover artwork
    /// (excluding circular author avatars and social-share-only card domains).
    private static func isLikelySocialShareCardURL(_ url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        let host = url.host?.lowercased() ?? ""
        if host.hasPrefix("opengraph.") {
            return true
        }
        let path = url.path.lowercased()
        if path.hasSuffix(".svg") || path.hasSuffix(".ico") {
            return true
        }
        return lower.contains("/og-image")
            || lower.contains("/og_image")
            || lower.contains("social-card")
            || lower.contains("share-card")
            || lower.contains("site-logo")
            || lower.contains("-logo.")
            || lower.contains("/logo.")
    }

    public static func heroBannerURL(for item: LibraryItemViewModel) -> URL? {
        if let coverBlock = item.blocks.first(where: { $0.blockType == "cover" }),
           let mediaRef = coverBlock.mediaRef,
           let url = URL(string: mediaRef),
           !LiveWebArticleExtractor.isWrapperAppIconURL(url) {
            return url
        }
        let hasInlineImage = item.blocks.contains(where: { $0.blockType == "image" })
        guard !hasInlineImage, !item.isTranscriptItem else { return nil }
        if let cached = PodcastArtworkCache.url(
            itemID: item.id,
            canonicalURL: item.canonicalURL,
            title: item.title
        ), !isLikelySocialShareCardURL(cached), !LiveWebArticleExtractor.isWrapperAppIconURL(cached) {
            let avatarURL = item.authorAvatarURL.flatMap(URL.init(string:))
                ?? AuthorAvatarCache.url(authorID: item.authorID, itemID: item.id, authorName: item.effectiveBylineDisplay, domain: item.effectivePublisherDomain)
            if cached != avatarURL {
                return cached
            }
        }
        return nil
    }

    /// Returns a thumbnail/artwork URL for list rows (prefers `cover`, then falls back to first inline `image`).
    public static func heroImageURL(for item: LibraryItemViewModel) -> URL? {
        if let coverURL = item.discoveryCoverURL, !LiveWebArticleExtractor.isWrapperAppIconURL(coverURL) {
            return coverURL
        }
        if let coverURL = heroBannerURL(for: item) {
            return coverURL
        }
        if let imageBlock = item.blocks.first(where: { $0.blockType == "image" }),
           let mediaRef = imageBlock.mediaRef,
           let url = URL(string: mediaRef),
           !LiveWebArticleExtractor.isWrapperAppIconURL(url) {
            return url
        }
        if let cached = PodcastArtworkCache.url(
            itemID: item.id,
            canonicalURL: item.canonicalURL,
            title: item.title
        ), !LiveWebArticleExtractor.isWrapperAppIconURL(cached) {
            return cached
        }
        return nil
    }

    public static func heroCaption(for item: LibraryItemViewModel) -> String? {
        guard let coverBlock = item.blocks.first(where: { $0.blockType == "cover" }) else {
            return nil
        }
        let caption = coverBlock.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        return caption.isEmpty ? nil : caption
    }

    /// Explicit 4-Class leading media resolver for article rows (Inbox, Queue, Search, Notebook):
    /// 1. Article Artwork (`cover` / first inline `image`)
    /// 2. Newsletter Badge (authorized email / forwarded / newsletter items)
    /// 3. Verified Writer Portrait (explicit `authorAvatarURL` or strictly scoped `AuthorAvatarCache` / personal-site portrait)
    /// 4. Publisher Logo (`SourceFaviconView(..., preferSiteIconOnly: true)`)
    public static func rowImageDescriptor(for item: LibraryItemViewModel) -> EntityRowImageDescriptor {
        if let hero = heroImageURL(for: item) {
            return .articleArtwork(hero)
        }

        let effectiveDomain = item.effectivePublisherDomain
        let cleanDomain = AuthorIdentityMatcher.normalizedDomain(from: effectiveDomain)
        let trimmedAuthor = item.effectiveBylineDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNewsletter = ReaderPodAppStore.isEmailNewsletterItem(item)
            || item.tags.contains(where: { $0.localizedCaseInsensitiveContains("newsletter") })
        if isNewsletter {
            return .newsletterSender(
                senderName: trimmedAuthor.isEmpty ? item.title : trimmedAuthor,
                domain: cleanDomain,
                iconURL: nil
            )
        }

        let isVerifiedPersonalSite = AuthorDirectory.curatedSeedProfile(forDomain: effectiveDomain)?.isPersonalSite == true
            || AuthorDirectory.curatedSeedProfile(forAuthorName: trimmedAuthor)?.isPersonalSite == true
        let isPublicationByline: Bool = {
            guard !isVerifiedPersonalSite else { return false }
            if trimmedAuthor.isEmpty { return true }
            if LiveWebArticleExtractor.canonicalPublisherDomain(forDisplayName: trimmedAuthor) == effectiveDomain {
                return true
            }
            if SourceFaviconView.hasBundledBrand(for: effectiveDomain)
                && AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: trimmedAuthor, domain: effectiveDomain) {
                return true
            }
            if let siteName = EditorialBrandMetadataCache.siteName(for: effectiveDomain), !siteName.isEmpty {
                let normSite = siteName.lowercased().hasPrefix("the ")
                    ? String(siteName.lowercased().dropFirst(4))
                    : siteName.lowercased()
                let normAuthor = trimmedAuthor.lowercased().hasPrefix("the ")
                    ? String(trimmedAuthor.lowercased().dropFirst(4))
                    : trimmedAuthor.lowercased()
                if normSite == normAuthor {
                    return true
                }
            }
            return false
        }()

        if !isPublicationByline {
            if let rawAvatar = item.authorAvatarURL,
               let url = URL(string: rawAvatar),
               !LiveWebArticleExtractor.isWrapperAppIconURL(url) {
                return .writerPortrait(
                    authorID: item.authorID,
                    authorName: trimmedAuthor,
                    domain: cleanDomain,
                    avatarURL: url
                )
            }
            if let cached = AuthorAvatarCache.url(
                authorID: item.authorID,
                itemID: item.id,
                authorName: trimmedAuthor,
                domain: cleanDomain
            ), !LiveWebArticleExtractor.isWrapperAppIconURL(cached) {
                return .writerPortrait(
                    authorID: item.authorID,
                    authorName: trimmedAuthor,
                    domain: cleanDomain,
                    avatarURL: cached
                )
            }
            if !cleanDomain.isEmpty,
               let seed = AuthorDirectory.curatedSeedProfile(forDomain: cleanDomain),
               seed.isPersonalSite,
               AuthorRegistryCacheStore.isAuthorNameCompatible(requested: trimmedAuthor, candidate: seed.displayName),
               let raw = seed.avatarURL,
               let url = URL(string: raw) {
                return .writerPortrait(
                    authorID: seed.authorID ?? item.authorID,
                    authorName: trimmedAuthor.isEmpty ? seed.displayName : trimmedAuthor,
                    domain: cleanDomain,
                    avatarURL: url
                )
            }
            if let seed = AuthorDirectory.curatedSeedProfile(forAuthorName: trimmedAuthor),
               seed.isPersonalSite,
               let raw = seed.avatarURL,
               let url = URL(string: raw) {
                return .writerPortrait(
                    authorID: seed.authorID ?? item.authorID,
                    authorName: trimmedAuthor.isEmpty ? seed.displayName : trimmedAuthor,
                    domain: cleanDomain,
                    avatarURL: url
                )
            }
        }

        return .publisherLogo(
            domain: cleanDomain,
            title: trimmedAuthor.isEmpty ? item.title : trimmedAuthor
        )
    }

    public static func rowArtwork(for item: LibraryItemViewModel) -> (url: URL?, isCircular: Bool) {
        switch rowImageDescriptor(for: item) {
        case .articleArtwork(let url):
            return (url, false)
        case .writerPortrait(_, _, _, let avatarURL):
            return (avatarURL, avatarURL != nil)
        case .newsletterSender(_, _, let iconURL):
            return (iconURL, false)
        case .publisherLogo:
            return (nil, false)
        }
    }

    public static func displayExcerpt(for item: LibraryItemViewModel) -> String {
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSummary = cleanExcerptText(item.summary, strippingTitle: trimmedTitle)
        if !cleanedSummary.isEmpty
            && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(cleanedSummary)
            && cleanedSummary.caseInsensitiveCompare(trimmedTitle) != .orderedSame {
            return cleanedSummary
        }
        for block in item.blocks where block.blockType == "paragraph" || block.blockType == "blockquote" {
            let cleaned = cleanExcerptText(block.plainText, strippingTitle: trimmedTitle)
            if cleaned.count >= 25
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(cleaned)
                && cleaned.caseInsensitiveCompare(trimmedTitle) != .orderedSame {
                return cleaned
            }
        }
        return ""
    }

    private static func cleanExcerptText(_ raw: String, strippingTitle trimmedTitle: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        while let match = text.prefixMatch(of: /^\[[\d:]+\]\s*/) {
            text.removeSubrange(match.range)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedTitle.isEmpty,
           let range = text.range(of: trimmedTitle, options: [.anchored, .caseInsensitive]) {
            let afterTitle = text[range.upperBound...]
            if afterTitle.isEmpty || afterTitle.first?.isLetter == false {
                text = String(afterTitle)
                    .trimmingCharacters(
                        in: CharacterSet.whitespacesAndNewlines
                            .union(CharacterSet(charactersIn: "—–-:|•·"))
                    )
            }
        }

        let datelinePattern = /^(?i)(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+(?:\d{1,2},?\s+)?\d{4}(?:\s*[—–\-:|•·]\s*|\s+|$)/
        if let match = text.prefixMatch(of: datelinePattern) {
            text.removeSubrange(match.range)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return text
    }

    /// Returns the article's real extracted content blocks without substituting local hardcoded prose.
    public static func enrichedBlocks(for item: LibraryItemViewModel) -> [ContentBlock] {
        item.blocks
    }

    /// Live author resolution and user library provide real essays; never inject hardcoded seed cards.
    public static func authorEssays(for _: String) -> [DiscoverCardItem] {
        []
    }
}
