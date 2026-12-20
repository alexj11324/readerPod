import Foundation
import ReaderPodCore

struct AuthorDetailHeaderPresentation: Equatable {
    let displayName: String
    let primaryDomain: String
    let sanitizedBio: String?

    static func resolvedDisplayName(
        requestedAuthorName: String,
        resolvedProfile: AuthorEntityProfile?,
        domain: String?,
        siteName: String? = nil
    ) -> String {
        let effectiveDomain: String = {
            if let profileDomain = resolvedProfile?.domain.trimmingCharacters(in: .whitespacesAndNewlines),
               !profileDomain.isEmpty {
                return profileDomain
            }
            return domain?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }()

        let rawCandidate: String = {
            if let profile = resolvedProfile,
               AuthorRegistryCacheStore.isAuthorNameCompatible(
                   requested: requestedAuthorName,
                   candidate: profile.displayName,
                   domain: effectiveDomain.isEmpty ? nil : effectiveDomain
               ) {
                let trimmed = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
            return requestedAuthorName.trimmingCharacters(in: .whitespacesAndNewlines)
        }()

        let sanitized = AuthorIdentityMatcher.sanitizedDisplayName(
            rawCandidate,
            domain: effectiveDomain.isEmpty ? nil : effectiveDomain,
            siteName: siteName
        )
        return sanitized.isEmpty ? rawCandidate : sanitized
    }

    static func make(
        requestedAuthorName: String,
        resolvedProfile: AuthorEntityProfile?,
        primaryDomain: String,
        siteName: String? = nil,
        essays: [DiscoverCardItem]
    ) -> AuthorDetailHeaderPresentation {
        let effectiveDomain = primaryDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        let compatibleProfile: AuthorEntityProfile? = {
            guard let resolvedProfile else { return nil }
            let domainForCheck = resolvedProfile.domain.isEmpty ? effectiveDomain : resolvedProfile.domain
            guard AuthorRegistryCacheStore.isAuthorNameCompatible(
                requested: requestedAuthorName,
                candidate: resolvedProfile.displayName,
                domain: domainForCheck.isEmpty ? nil : domainForCheck
            ) else {
                return nil
            }
            return resolvedProfile
        }()

        let displayName = resolvedDisplayName(
            requestedAuthorName: requestedAuthorName,
            resolvedProfile: compatibleProfile,
            domain: effectiveDomain,
            siteName: siteName
        )

        let articleTitles = essays.map(\.title) + (compatibleProfile?.articles.map(\.title) ?? [])
        let articleSummaries = essays.map(\.summary) + (compatibleProfile?.articles.compactMap(\.summary) ?? [])
        let sanitizedBio = AuthorIdentityMatcher.sanitizedAuthorBio(
            compatibleProfile?.bio,
            articleTitles: articleTitles,
            articleSummaries: articleSummaries
        )

        return AuthorDetailHeaderPresentation(
            displayName: displayName,
            primaryDomain: effectiveDomain,
            sanitizedBio: sanitizedBio
        )
    }

    static func sectionCountText(
        visibleCount: Int,
        knownServerArticleCount: Int,
        hasMore: Bool,
        selectedFilter: AuthorWorkFilter
    ) -> String? {
        guard visibleCount > 0 else { return nil }
        if selectedFilter == .all && hasMore {
            if knownServerArticleCount > visibleCount {
                return "\(knownServerArticleCount)"
            }
            return "\(visibleCount)+"
        }
        return "\(visibleCount)"
    }
}

struct AuthorEssayRowModel: Identifiable, Equatable {
    let essay: DiscoverCardItem
    let metadataLine: String
    let canonicalURLKey: String
    var id: String { essay.id }

    static func buildRows(
        from merged: [DiscoverCardItem],
        displayAuthorName: String,
        siteNameLookup: (String) -> String? = { _ in nil },
        canonicalURLKey: (String) -> String = { AuthorRegistryCacheStore.canonicalArticleURLKey($0) }
    ) -> [AuthorEssayRowModel] {
        var inferredSiteNameByDomain: [String: String] = [:]
        for essay in merged {
            let rowDomain = AuthorIdentityMatcher.normalizedDomain(
                from: essay.sourceDomain.isEmpty ? essay.canonicalURL : essay.sourceDomain
            )
            guard !rowDomain.isEmpty else { continue }
            if inferredSiteNameByDomain[rowDomain] == nil,
               let cached = siteNameLookup(rowDomain)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cached.isEmpty {
                inferredSiteNameByDomain[rowDomain] = cached
                continue
            }
            guard inferredSiteNameByDomain[rowDomain] == nil else { continue }
            let rawCandidate = essay.publisherSiteName ?? essay.sourceName
            if let cleaned = AuthorIdentityMatcher.sanitizedPublicationSourceLabel(
                rawCandidate,
                domain: rowDomain,
                authorName: displayAuthorName
            ) {
                let lower = cleaned.lowercased()
                let isRawDomain = lower == rowDomain || lower == "www.\(rowDomain)"
                let isAuthorDuplicate = AuthorRegistryCacheStore.isAuthorNameCompatible(
                    requested: displayAuthorName,
                    candidate: cleaned,
                    domain: rowDomain
                ) && !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: rowDomain)
                if !isRawDomain && !isAuthorDuplicate {
                    inferredSiteNameByDomain[rowDomain] = cleaned
                }
            }
        }

        return merged.map { essay in
            let rowDomain = AuthorIdentityMatcher.normalizedDomain(
                from: essay.sourceDomain.isEmpty ? essay.canonicalURL : essay.sourceDomain
            )
            let fallbackSite = rowDomain.isEmpty ? nil : inferredSiteNameByDomain[rowDomain]
            let rowSource = AuthorDirectory.rowSourceLabel(
                sourceName: essay.publisherSiteName ?? essay.sourceName,
                sourceDomain: rowDomain,
                displayAuthorName: displayAuthorName,
                fallbackSiteName: fallbackSite
            )
            return AuthorEssayRowModel(
                essay: essay,
                metadataLine: AuthorDirectory.essayMetadataLine(for: essay, sourceLabel: rowSource),
                canonicalURLKey: canonicalURLKey(essay.canonicalURL)
            )
        }
    }

    static func mergeDuplicateEssay(existing: DiscoverCardItem, incoming: DiscoverCardItem) -> DiscoverCardItem {
        let existingCover = existing.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingCover = incoming.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bestCover: String? = AuthorDirectory.validHTTPURL(existingCover) != nil ? existingCover
            : (AuthorDirectory.validHTTPURL(incomingCover) != nil ? incomingCover : (existing.coverImageURL ?? incoming.coverImageURL))
        let bestPublishedAt = existing.publishedAt != .distantPast ? existing.publishedAt : incoming.publishedAt
        let bestSummary = existing.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? incoming.summary : existing.summary
        let bestBlocks = existing.blocks.isEmpty ? incoming.blocks : existing.blocks
        let bestReadingMinutes = (existing.blocks.isEmpty && !incoming.blocks.isEmpty) ? incoming.readingTimeMinutes : existing.readingTimeMinutes
        let bestSourceName = existing.sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? incoming.sourceName : existing.sourceName
        let bestAudioURL = (existing.audioURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? existing.audioURL : incoming.audioURL
        let bestContentKind: String? = (existing.isPodcast || incoming.isPodcast) ? "podcast"
            : ((existing.contentKind?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? existing.contentKind : incoming.contentKind)

        return DiscoverCardItem(
            id: existing.id, articleID: existing.articleID.isEmpty ? incoming.articleID : existing.articleID,
            canonicalURL: existing.canonicalURL.isEmpty ? incoming.canonicalURL : existing.canonicalURL,
            sourceName: bestSourceName, sourceDomain: existing.sourceDomain.isEmpty ? incoming.sourceDomain : existing.sourceDomain,
            authors: existing.authors.isEmpty ? incoming.authors : existing.authors,
            primaryAuthorID: existing.primaryAuthorID ?? incoming.primaryAuthorID, authorAvatarURL: existing.authorAvatarURL ?? incoming.authorAvatarURL,
            title: existing.title.isEmpty ? incoming.title : existing.title, summary: bestSummary, detectedLanguage: existing.detectedLanguage,
            translatedTitle: existing.translatedTitle ?? incoming.translatedTitle, translatedSummary: existing.translatedSummary ?? incoming.translatedSummary,
            readingTimeMinutes: bestReadingMinutes, coverImageURL: bestCover,
            coverImageWidth: existing.coverImageWidth ?? incoming.coverImageWidth,
            coverImageHeight: existing.coverImageHeight ?? incoming.coverImageHeight,
            coverImageAspectRatio: existing.coverImageAspectRatio ?? incoming.coverImageAspectRatio,
            editorialTone: existing.editorialTone, topics: existing.topics.isEmpty ? incoming.topics : existing.topics,
            reasonKind: existing.reasonKind, reasonLabel: existing.reasonLabel, publishedAt: bestPublishedAt, blocks: bestBlocks,
            contentKind: bestContentKind, audioURL: bestAudioURL,
            publisherSiteName: existing.publisherSiteName ?? incoming.publisherSiteName,
            publisherBrandColor: existing.publisherBrandColor ?? incoming.publisherBrandColor,
            publisherLogoURL: existing.publisherLogoURL ?? incoming.publisherLogoURL,
            publisherLogoSVGURL: existing.publisherLogoSVGURL ?? incoming.publisherLogoSVGURL,
            publisherIconURL: existing.publisherIconURL ?? incoming.publisherIconURL
        )
    }
}
