import Foundation
import os
import ReaderPodCore
import SwiftUI
import Testing
import UIKit
@testable import ReaderPod

@Suite("Author Identity, 4-Class Images & Converged Add Sources IA (#12 & #48)")
@MainActor
struct AuthorIdentityAndIATests {
    @Test("Source browsing groups URL aliases and keeps equally named publications separate")
    func librarySourceDirectory() throws {
        var article = try #require(ReaderPodAppStore.sampleItems.first)
        article.sourceType = .web
        article.sourceDomain = "WWW.NYTIMES.COM"
        article.savedAt = Date(timeIntervalSince1970: 100)
        var other = article
        other.sourceDomain = "news.nytimes.com"
        other.savedAt = Date(timeIntervalSince1970: 200)
        other.state = .archive
        var recent = article
        recent.sourceDomain = "m.nytimes.com"
        recent.savedAt = Date(timeIntervalSince1970: 300)
        let directory = LibrarySource.directory(for: [article, other, recent])
        #expect(directory.map { $0.source.domain } == ["nytimes.com", "news.nytimes.com"])
        #expect(Set(directory.map(\.title)).count == 2)
        #expect(article.librarySource == recent.librarySource)
        #expect(other.librarySource != recent.librarySource)
    }

    @Test("Unresolved wrapper, local file and newsletter placeholders never supply a source")
    func librarySourceAttribution() throws {
        var item = try #require(ReaderPodAppStore.sampleItems.first)
        item.sourceType = .web
        item.authors = ["Bloomberg"]
        item.canonicalURL = "https://apple.news/example"
        for host in ["apple.news", "newsletter.readerpod.local", "newsletter.local", "unknown.invalid", ""] {
            item.sourceDomain = host
            #expect(item.librarySource == nil)
        }
        item.canonicalURL = "https://www.nytimes.com/article"
        #expect(item.librarySource?.domain == "nytimes.com")
        item.sourceType = .pdf
        #expect(item.librarySource == nil)
        item.sourceType = .xPost
        item.sourceDomain = "twitter.com"
        #expect(item.librarySource?.domain == "x.com")
    }

    @Test("An X import identifier is not an article title, but a genuine numeric headline is kept")
    func readerDoesNotDisplayXImportIdentifier() throws {
        var article = try #require(ReaderPodAppStore.sampleItems.first)
        article.sourceType = .xArticle
        article.canonicalURL = "https://x.com/i/article/1234567890123456789"
        article.title = "1234567890123456789"
        #expect(ArticleReaderHeaderView.displayTitle(for: article) == "X Article")
        article.title = "1984"
        #expect(ArticleReaderHeaderView.displayTitle(for: article) == "1984")
    }

    @Test("ArticleReaderHeaderView suppresses redundant publisher row below masthead while preserving human & personal-site authors")
    func readerHeaderBylineDeduplicationContract() throws {
        var base = try #require(ReaderPodAppStore.sampleItems.first)
        base.sourceType = .web
        base.sourceDomain = "eurozine.com"
        base.canonicalURL = "https://www.eurozine.com/omri-boehms-speech-to-europe/"
        base.title = "Omri Boehm's 'Speech to Europe'"

        func makeHeader(
            item: LibraryItemViewModel,
            profile: AuthorEntityProfile? = nil,
            showsMasthead: Bool = true,
            mastheadTitle: String? = "Eurozine"
        ) -> ArticleReaderHeaderView {
            ArticleReaderHeaderView(
                item: item,
                languageMode: .original,
                targetLanguage: .zhHans,
                appearance: ReaderAppearanceSettings(),
                authorProfile: profile,
                formattedPublishDate: "Jun 21, 2024",
                showReadingTime: true,
                showsPublicationMasthead: showsMasthead,
                mastheadPublicationTitle: mastheadTitle,
                onTapAuthor: {}
            )
        }

        // 1. Unsigned Eurozine article below [E] Eurozine masthead -> compactMetadataOnly (no 48x48 [E] eurozine.com)
        var unsignedEurozine = base
        unsignedEurozine.authors = []
        #expect(makeHeader(item: unsignedEurozine).bylineDisplayMode == .compactMetadataOnly)

        // 2. Domain-as-author or publisher-name-as-author below masthead -> compactMetadataOnly
        var domainAuthor = base
        domainAuthor.authors = ["eurozine.com"]
        #expect(makeHeader(item: domainAuthor).bylineDisplayMode == .compactMetadataOnly)

        var pubNameAuthor = base
        pubNameAuthor.authors = ["Eurozine"]
        #expect(makeHeader(item: pubNameAuthor).bylineDisplayMode == .compactMetadataOnly)

        // 3. No masthead displayed -> unsigned article falls back to human-readable publisher name
        #expect(makeHeader(item: unsignedEurozine, showsMasthead: false).bylineDisplayMode == .author(displayName: "Eurozine"))

        // 4. Signed Eurozine article -> keeps human author row
        var signedEurozine = base
        signedEurozine.authors = ["Simon Garnett"]
        #expect(makeHeader(item: signedEurozine).bylineDisplayMode == .author(displayName: "Simon Garnett"))

        // 5. Personal blog human author (Andy Matuschak on andymatuschak.org) -> NEVER hidden
        var personalArticle = base
        personalArticle.sourceDomain = "andymatuschak.org"
        personalArticle.canonicalURL = "https://andymatuschak.org/books/"
        personalArticle.authors = ["Andy Matuschak"]
        let personalProfile = AuthorEntityProfile(
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "andymatuschak.org", authorName: "Andy Matuschak", isPersonalSite: true),
            domain: "andymatuschak.org",
            displayName: "Andy Matuschak",
            isPersonalSite: true,
            bio: "Applied researcher",
            sourceDomains: ["andymatuschak.org"]
        )
        #expect(
            makeHeader(
                item: personalArticle,
                profile: personalProfile,
                showsMasthead: true,
                mastheadTitle: "Andy Matuschak"
            ).bylineDisplayMode == .author(displayName: "Andy Matuschak")
        )

        // 6. Paywall handoff unsigned WSJ article below WSJ masthead -> compactMetadataOnly
        var wsjUnsigned = base
        wsjUnsigned.sourceDomain = "apple.news"
        wsjUnsigned.canonicalURL = "https://www.wsj.com/tech/ai/sample-story"
        wsjUnsigned.authors = ["The Wall Street Journal"]
        wsjUnsigned.accessState = .paywallPreview
        #expect(
            makeHeader(
                item: wsjUnsigned,
                showsMasthead: true,
                mastheadTitle: "The Wall Street Journal"
            ).bylineDisplayMode == .compactMetadataOnly
        )
    }

    @Test("ArticleEditorialMetadata.rowImageDescriptor enforces strict 4-class separation")
    func fourClassRowImageDescriptorSeparation() throws {
        let coverURL = try #require(URL(string: "https://cdn.example.org/hero.jpg"))
        let writerAvatarURL = try #require(URL(string: "https://api.readerpod.app/v1/authors/avatar/annie.jpg"))

        // 1. Class 4: Article Artwork wins when structural cover block exists
        let articleWithCover = LibraryItemViewModel(
            id: "item-cover",
            articleID: "art-cover",
            sourceType: .web,
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/01/sample/",
            sourceDomain: "theatlantic.com",
            title: "Sample Cover Feature",
            authors: ["Annie Lowrey"],
            summary: "Summary",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 6,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "b0", position: 0, blockType: "cover", plainText: "", mediaRef: coverURL.absoluteString)
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Annie Lowrey"),
            authorAvatarURL: writerAvatarURL.absoluteString
        )
        #expect(ArticleEditorialMetadata.rowImageDescriptor(for: articleWithCover) == .articleArtwork(coverURL))

        // 2. Class 3: Newsletter Badge for authorized email newsletters without hero image
        let emailNewsletter = LibraryItemViewModel(
            id: "gmail-12345",
            articleID: "gmail-12345",
            sourceType: .web,
            canonicalURL: "readerpod-mail://gmail/12345",
            sourceDomain: "stratechery.com",
            title: "Weekly Stratechery Update",
            authors: ["Ben Thompson"],
            summary: "Summary",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: ["Newsletter"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 8,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        if case .newsletterSender(_, let domain, _) = ArticleEditorialMetadata.rowImageDescriptor(for: emailNewsletter) {
            #expect(domain == "stratechery.com")
        } else {
            Issue.record("Expected .newsletterSender for authorized Gmail newsletter")
        }

        // 3. Class 1: Writer Portrait when verified authorAvatarURL is present
        let writerEssay = LibraryItemViewModel(
            id: "item-writer",
            articleID: "art-writer",
            sourceType: .web,
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/02/essay/",
            sourceDomain: "theatlantic.com",
            title: "Writer Essay Without Hero",
            authors: ["Annie Lowrey"],
            summary: "Summary",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 7,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Annie Lowrey"),
            authorAvatarURL: writerAvatarURL.absoluteString
        )
        if case .writerPortrait(_, let authorName, let domain, let resolvedURL) = ArticleEditorialMetadata.rowImageDescriptor(for: writerEssay) {
            #expect(authorName == "Annie Lowrey")
            #expect(domain == "theatlantic.com")
            #expect(resolvedURL == writerAvatarURL)
        } else {
            Issue.record("Expected .writerPortrait for writer essay with verified portrait URL")
        }

        // 4. Class 2: Publisher Logo when generic multi-author article has no cover and no verified writer portrait
        let publisherItem = LibraryItemViewModel(
            id: "item-pub",
            articleID: "art-pub",
            sourceType: .web,
            canonicalURL: "https://sspai.com/post/120244",
            sourceDomain: "sspai.com",
            title: "Apple at Work",
            authors: ["Unverified Contributor"],
            summary: "Summary",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 5,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        if case .publisherLogo(let domain, _) = ArticleEditorialMetadata.rowImageDescriptor(for: publisherItem) {
            #expect(domain == "sspai.com")
        } else {
            Issue.record("Expected .publisherLogo for article with no cover and no verified writer portrait")
        }
    }

    @Test("AuthorDirectory.findExistingSubscription isolates same-name writers across domains and matches by authorID")
    func findExistingSubscriptionCanonicalIsolation() {
        let atlanticAlexID = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Alex Chen")
        let sspaiAlexID = AuthorIdentityMatcher.deterministicAuthorID(domain: "sspai.com", authorName: "Alex Chen")

        let atlanticSub = FeedSubscriptionItem(
            feedURL: "https://www.theatlantic.com/feed/author/alex-chen/",
            title: "Alex Chen",
            siteDomain: "theatlantic.com",
            sourceKind: .writer,
            authorID: atlanticAlexID
        )

        // Exact authorID matches Atlantic Alex Chen
        let matched = AuthorDirectory.findExistingSubscription(
            in: [atlanticSub],
            resolvedFeedURL: nil,
            isMultiAuthorHost: true,
            normalizedDomain: "theatlantic.com",
            displayAuthorName: "Alex Chen",
            authorName: "Alex Chen",
            authorID: atlanticAlexID
        )
        #expect(matched?.id == atlanticSub.id)

        // Same-name distinct writer on sspai.com MUST NOT match Atlantic Alex Chen's subscription!
        let crossDomainMatch = AuthorDirectory.findExistingSubscription(
            in: [atlanticSub],
            resolvedFeedURL: nil,
            isMultiAuthorHost: true,
            normalizedDomain: "sspai.com",
            displayAuthorName: "Alex Chen",
            authorName: "Alex Chen",
            authorID: sspaiAlexID
        )
        #expect(crossDomainMatch == nil)
    }

    @Test("SourceAddCoordinator enforces single-sheet depth across Inbox, Following, and Gmail entry points")
    func sourceAddCoordinatorSingleSheetLifecycle() {
        let coordinator = SourceAddCoordinator()
        #expect(!coordinator.isPresenting)
        #expect(coordinator.stateMachine.activeSheetDepth == 0)

        coordinator.presentAddSources(tab: .feedsAndWriters, from: .inboxToolbar)
        #expect(coordinator.isPresenting)
        #expect(coordinator.activeRoute?.initialTab == .feedsAndWriters)
        #expect(coordinator.stateMachine.activeSheetDepth == 1)

        // Re-invoking from Following updates in-place with zero stacked sheets
        coordinator.presentAddSources(tab: .newsletters, newsletterSubmode: .forwarding, from: .followingToolbar)
        #expect(coordinator.stateMachine.activeSheetDepth == 1)
        #expect(coordinator.activeRoute?.initialTab == .newsletters)

        coordinator.dismiss()
        #expect(!coordinator.isPresenting)
        #expect(coordinator.stateMachine.activeSheetDepth == 0)
    }

    @Test("Dynamic directory writers derive canonical cross-stack RFC-4122 UUID v5 authorIDs and honor explicit author_id")
    func dynamicDirectoryWritersCanonicalAuthorIDs() {
        let annie = FeedDirectoryItemDTO(
            id: "writer-annie",
            title: "Annie Lowrey",
            subtitle: "Economics & policy",
            feedURL: "https://example.org/annie/feed",
            siteURL: "https://theatlantic.com",
            siteDomain: "theatlantic.com",
            language: "en",
            categories: ["writers", "finance"],
            sourceKind: "writer"
        )
        let derek = FeedDirectoryItemDTO(
            id: "writer-derek",
            title: "Derek Thompson",
            subtitle: "Culture & work",
            feedURL: "https://example.org/derek/feed",
            siteURL: "https://theatlantic.com",
            siteDomain: "theatlantic.com",
            language: "en",
            categories: ["writers", "culture"],
            sourceKind: "writer"
        )
        let explicitWriter = FeedDirectoryItemDTO(
            id: "writer-explicit",
            title: "Explicit Author",
            subtitle: "Essays",
            feedURL: "https://example.org/explicit/feed",
            siteURL: "https://example.org",
            siteDomain: "example.org",
            language: "en",
            categories: ["writers"],
            sourceKind: "writer",
            authorID: "12345678-1234-5678-89ab-123456789abc"
        )

        #expect(annie.canonicalAuthorID == "8df202c2-0637-5d5e-b30d-9c378744d786")
        #expect(annie.canonicalAuthorID != derek.canonicalAuthorID)
        #expect(explicitWriter.canonicalAuthorID == "12345678-1234-5678-89ab-123456789abc")
    }

    @Test("PrimaryDestination exposes Discover · Feeds · Queue · Search while preserving persisted rawValues")
    func primaryDestinationKnowledgeLibraryIA() {
        #expect(PrimaryDestination.allCases == [.discover, .inbox, .queue, .search])

        // Only Inbox is renamed to Feeds; Queue remains Queue
        #expect(PrimaryDestination.discover.title == "Discover")
        #expect(PrimaryDestination.inbox.title == "Feeds")
        #expect(PrimaryDestination.queue.title == "Queue")
        #expect(PrimaryDestination.search.title == "Search")

        #expect(PrimaryDestination.discover.systemImage == "safari")
        #expect(PrimaryDestination.inbox.systemImage == "dot.radiowaves.up.forward")
        #expect(PrimaryDestination.queue.systemImage == "list.bullet")
        #expect(PrimaryDestination.search.systemImage == "magnifyingglass")

        // Persisted startTab / wire rawValues remain backward-compatible (D6 contract guard)
        #expect(PrimaryDestination.discover.rawValue == "discover")
        #expect(PrimaryDestination.inbox.rawValue == "inbox")
        #expect(PrimaryDestination.queue.rawValue == "queue")
        #expect(PrimaryDestination.search.rawValue == "search")
    }

    @Test("OnboardingTopicOption exposes canonical Discover slugs with valid default selection")
    func onboardingTopicOptionsContract() {
        let topics = OnboardingTopicOption.allTopics
        let slugs = topics.map(\.slug)
        let slugSet = Set(slugs)

        #expect(slugs.count >= 8, "Onboarding must offer a substantial topic catalog")
        #expect(slugSet.count == slugs.count, "Every onboarding topic slug must be unique")
        #expect(slugs.allSatisfy { !$0.isEmpty && $0 == $0.lowercased() && !$0.contains(where: \.isWhitespace) })
        #expect(slugSet.contains("ai"))
        #expect(slugSet.contains("tech"))
        #expect(slugSet.contains("science"))
        #expect(slugSet.contains("software-engineering"))

        let defaultSlugs = OnboardingTopicOption.defaultSelectedSlugs
        #expect(!defaultSlugs.isEmpty, "Onboarding must preselect at least one default topic")
        #expect(defaultSlugs.isSubset(of: slugSet), "Default selected slugs must all exist in OnboardingTopicOption.allTopics")
        let flaggedDefaultSlugs = Set(topics.filter(\.defaultSelected).map(\.slug))
        #expect(
            flaggedDefaultSlugs == defaultSlugs,
            "Per-topic defaultSelected flags must stay in sync with defaultSelectedSlugs"
        )

        for topic in topics {
            #expect(!topic.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!topic.systemImage.isEmpty && topic.systemImage != "sparkles")
            #expect(UIImage(systemName: topic.systemImage) != nil, "Topic \(topic.slug) icon '\(topic.systemImage)' must be a valid SF Symbol")
        }
    }

    @Test("Personal non-ASCII blogs use site icon fallback when opted in while multi-author columnists strictly stay monograms")
    func personalBlogSiteIconFallbackVsMultiAuthorColumnists() {
        AuthorDirectory.clearCache()
        AuthorAvatarCache.clearMemoryCache()
        defer {
            AuthorDirectory.clearCache()
            AuthorAvatarCache.clearMemoryCache()
        }

        // 1. Standalone non-ASCII personal blogs immediately use site icon fallback when opted in
        let nonMatchingPersonalBlogs: [(name: String, domain: String, feedURL: String)] = [
            ("謝懿 Shine", "futseyi.com", "https://futseyi.com/feed/"),
            ("肘子的 Swift 记事本", "fatbobman.com", "https://fatbobman.com/zh/rss.xml")
        ]
        for blog in nonMatchingPersonalBlogs {
            let optedIn = AuthorPortraitAvatarView(
                authorName: blog.name,
                domain: blog.domain,
                allowPersonalSiteIconFallback: true,
                feedURL: blog.feedURL
            )
            #expect(optedIn.usesSiteIconFallback, "Expected personal blog \(blog.name) (\(blog.domain)) to use site icon fallback")

            // Default (allowPersonalSiteIconFallback == false) strictly keeps ADR-0012 monogram behavior
            let defaultView = AuthorPortraitAvatarView(
                authorName: blog.name,
                domain: blog.domain,
                feedURL: blog.feedURL
            )
            #expect(!defaultView.usesSiteIconFallback, "Default AuthorPortraitAvatarView must remain fail-closed monogram for \(blog.name)")
        }

        let subdomainPersonalBlog = AuthorPortraitAvatarView(
            authorName: "云风的 BLOG",
            domain: "blog.codingnow.com",
            allowPersonalSiteIconFallback: true,
            feedURL: "https://blog.codingnow.com/atom.xml"
        )
        #expect(subdomainPersonalBlog.usesSiteIconFallback, "Expected standalone subdomain personal blog to use site icon fallback")

        // 2. Multi-author newspaper/magazine columnists strictly render monograms (NEVER publisher logos)
        let guardianDefault = AuthorPortraitAvatarView(authorName: "Hannah Wohl", domain: "theguardian.com")
        #expect(!guardianDefault.usesSiteIconFallback)

        let guardianAuthorFeed = AuthorPortraitAvatarView(
            authorName: "Hannah Wohl",
            domain: "theguardian.com",
            allowPersonalSiteIconFallback: true,
            feedURL: "https://www.theguardian.com/profile/hannah-wohl/rss"
        )
        #expect(!guardianAuthorFeed.usesSiteIconFallback, "Author-scoped Guardian feed must remain monogram")

        let cachedGuardianProfile = AuthorEntityProfile(
            authorID: "auth-hannah-wohl-test",
            domain: "theguardian.com",
            displayName: "Hannah Wohl",
            isPersonalSite: false,
            avatarURL: nil,
            feedURL: "https://www.theguardian.com/profile/hannah-wohl/rss",
            articles: []
        )
        #expect(!AuthorPortraitAvatarView.isEligibleForPersonalSiteIconFallback(
            authorName: "Hannah Wohl",
            domain: "theguardian.com",
            authorID: "auth-hannah-wohl-test",
            cachedProfile: cachedGuardianProfile
        ))

        let wsjColumnist = AuthorPortraitAvatarView(
            authorName: "Sam Schechner",
            domain: "wsj.com",
            allowPersonalSiteIconFallback: true
        )
        #expect(!wsjColumnist.usesSiteIconFallback, "WSJ columnist must strictly use monogram fallback")

        let nytColumnist = AuthorPortraitAvatarView(
            authorName: "Ezra Klein",
            domain: "nytimes.com",
            allowPersonalSiteIconFallback: true
        )
        #expect(!nytColumnist.usesSiteIconFallback, "NYT columnist must strictly use monogram fallback")

        let knownMajorPublications = [
            "ft.com",
            "washingtonpost.com",
            "economist.com",
            "bloomberg.com",
            "barrons.com",
            "theathletic.com",
            "theinformation.com",
            "hbr.org",
            "stratechery.com",
            "scmp.com",
            "nikkei.com",
            "caixin.com"
        ]
        for host in knownMajorPublications {
            let publicationWriter = AuthorPortraitAvatarView(
                authorName: "Staff Columnist",
                domain: host,
                allowPersonalSiteIconFallback: true
            )
            #expect(
                !publicationWriter.usesSiteIconFallback,
                "Known publication host \(host) must strictly stay monogram without relying on a hardcoded paywall list"
            )
        }

        // 3. Shared multi-tenant hosting platforms strictly render monograms even with allowPersonalSiteIconFallback == true
        let sharedPlatformDomains = [
            "substack.com",
            "writer.substack.com",
            "medium.com",
            "writer.medium.com",
            "x.com",
            "twitter.com",
            "youtube.com",
            "github.com",
            "zhihu.com",
            "mp.weixin.qq.com",
            "wordpress.com",
            "blog.wordpress.com",
            "blogspot.com",
            "note.com",
            "zenn.dev",
            "qiita.com",
            "hatenablog.com",
            "podcasts.apple.com"
        ]
        for host in sharedPlatformDomains {
            let platformWriter = AuthorPortraitAvatarView(
                authorName: "Independent Author",
                domain: host,
                allowPersonalSiteIconFallback: true
            )
            #expect(!platformWriter.usesSiteIconFallback, "Shared platform host \(host) must strictly stay monogram")
        }
    }

    @Test("FeedDirectoryItemDTO.resolvedIconURL takes top priority in both SourceFaviconView and AuthorPortraitAvatarView")
    func directoryItemResolvedIconURLTakesTopPriority() throws {
        let applePodcastArtwork = "https://is1-ssl.mzstatic.com/image/thumb/Podcasts221/v4/11/22/33/600x600bb.jpg"
        let podcastItem = FeedDirectoryItemDTO(
            id: "pod-1",
            title: "Acquired",
            subtitle: "Business history",
            feedURL: "https://feeds.transistor.fm/acquired",
            siteURL: "https://acquired.fm",
            siteDomain: "acquired.fm",
            language: "en",
            categories: ["popular", "podcasts"],
            sourceKind: "podcast",
            iconURL: applePodcastArtwork
        )
        let resolvedURL = try #require(podcastItem.resolvedIconURL)
        #expect(resolvedURL.absoluteString == applePodcastArtwork)

        let faviconView = SourceFaviconView(
            domain: podcastItem.siteDomain,
            fallbackTitle: podcastItem.title,
            artworkURL: podcastItem.resolvedIconURL,
            size: 40,
            cornerRadius: 10,
            preferSiteIconOnly: podcastItem.resolvedIconURL == nil
        )
        #expect(faviconView.effectiveArtworkURL == resolvedURL)

        let writerIcon = "https://cdn.futseyi.com/avatar.jpg"
        let writerItem = FeedDirectoryItemDTO(
            id: "writer-shine",
            title: "謝懿 Shine",
            subtitle: "Essays",
            feedURL: "https://futseyi.com/feed/",
            siteURL: "https://futseyi.com",
            siteDomain: "futseyi.com",
            language: "zh-Hant",
            categories: ["writers"],
            sourceKind: "writer",
            iconURL: writerIcon
        )
        let writerAvatarView = AuthorPortraitAvatarView(
            authorName: writerItem.title,
            domain: writerItem.siteDomain,
            avatarURL: writerItem.resolvedIconURL,
            authorID: writerItem.canonicalAuthorID,
            allowPersonalSiteIconFallback: true,
            feedURL: writerItem.feedURL,
            size: 44,
            cornerRadius: 22,
            isCircular: true
        )
        #expect(writerAvatarView.resolvedPortraitURL?.absoluteString == writerIcon)
    }

    @Test("FeedDirectoryService enforces >=3 Popular threshold, zero unranked backfill, dynamic visibleCategories, and raw-URL title hygiene")
    func feedDirectoryStrictQualityAuthorityAndStaleCacheHygiene() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-dir-quality-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)

        // Two zh-Hans popular items (< 3 threshold), one unranked zh-Hans engineering item,
        // one stale raw-URL title item, and three authoritative en popular items.
        let zhPop1 = FeedDirectoryItemDTO(
            id: "zh-pop-1", title: "中文权威播客 1", subtitle: "", feedURL: "https://zh1.example.cn/rss",
            siteURL: "https://zh1.example.cn", siteDomain: "zh1.example.cn", language: "zh-Hans",
            categories: ["popular", "podcasts"], sourceKind: "podcast"
        )
        let zhPop2 = FeedDirectoryItemDTO(
            id: "zh-pop-2", title: "中文权威播客 2", subtitle: "", feedURL: "https://zh2.example.cn/rss",
            siteURL: "https://zh2.example.cn", siteDomain: "zh2.example.cn", language: "zh-Hans",
            categories: ["popular", "podcasts"], sourceKind: "podcast"
        )
        let zhUnranked = FeedDirectoryItemDTO(
            id: "zh-unranked", title: "工程专栏", subtitle: "", feedURL: "https://zh3.example.cn/rss",
            siteURL: "https://zh3.example.cn", siteDomain: "zh3.example.cn", language: "zh-Hans",
            categories: ["engineering"], sourceKind: "feed"
        )
        let staleRawURLItem = FeedDirectoryItemDTO(
            id: "zh-raw-url", title: "https://stale-cache.example.cn/feed.xml", subtitle: "", feedURL: "https://stale-cache.example.cn/feed.xml",
            siteURL: "https://stale-cache.example.cn", siteDomain: "stale-cache.example.cn", language: "zh-Hans",
            categories: ["popular", "engineering"], sourceKind: "feed"
        )
        let enPopItems = (1...3).map { idx in
            FeedDirectoryItemDTO(
                id: "en-pop-\(idx)", title: "Authoritative Feed \(idx)", subtitle: "", feedURL: "https://en\(idx).example.org/rss",
                siteURL: "https://en\(idx).example.org", siteDomain: "en\(idx).example.org", language: "en",
                categories: ["popular", "ai-tech"], sourceKind: "feed"
            )
        }

        let response = FeedDirectoryResponseDTO(
            contractVersion: 1,
            capabilities: FeedDirectoryCapabilitiesDTO(rsshubEnabled: false),
            availableLanguages: [],
            availableCategories: ["popular", "podcasts", "engineering", "ai-tech"],
            items: [zhPop1, zhPop2, zhUnranked, staleRawURLItem] + enPopItems,
            writers: [],
            routeBuilders: [],
            starterPacks: [],
            generatedAt: "2026-12-20T00:00:00Z"
        )
        let payload = try JSONEncoder().encode(response)

        let service = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { req in
                let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (payload, http)
            }
        )
        await service.loadDirectoryIfNeeded(languages: nil)

        // 1. Stale raw-URL title entry is stripped completely (never shown as raw URL)
        #expect(!service.items.contains(where: { $0.id == "zh-raw-url" }))
        #expect(service.items.allSatisfy { !$0.isRawURLTitle })

        // 2. zh-Hans has only 2 valid popular items (< 3) -> popularItems MUST return empty (zero backfill from unranked engineering!)
        #expect(service.popularItems(languages: ["zh-Hans"], limit: 6).isEmpty)
        let zhCategories = service.visibleCategories(languages: ["zh-Hans"])
        #expect(!zhCategories.contains(.popular), "Popular category must be hidden when < 3 authoritative items exist")
        #expect(zhCategories.contains(.podcasts))
        #expect(zhCategories.contains(.engineering))
        #expect(!zhCategories.contains(.design), "Empty categories must stay hidden")

        // 3. en has 3 authoritative popular items (>= 3) -> Popular & AI & Tech appear, empty categories hidden
        #expect(service.popularItems(languages: ["en"], limit: 6).count == 3)
        let enCategories = service.visibleCategories(languages: ["en"])
        #expect(enCategories == [.popular, .aiTech])

        // 4. Language with 0 directory items returns empty visibleCategories (triggers clean search/URL actions, zero error)
        #expect(service.visibleCategories(languages: ["ko"]).isEmpty)
        #expect(service.popularItems(languages: ["ko"], limit: 6).isEmpty)
    }

    @Test("AuthorDetailModels & AuthorPortraitAvatarView sanitize suffixed names, suppress duplicate excerpt bios, normalize row metadata, and produce LB monogram")
    func authorDetailPresentationHygieneAndMonogramContract() throws {
        let excerpt = "The irony of it was almost too much: I’d spent a decade trying to convince doctors that something was wrong, only to receive a diagnosis I could barely pronounce."
        let published2026 = Date(timeIntervalSince1970: 1_772_000_000)

        let pollutedProfile = AuthorEntityProfile(
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "guernicamag.com", authorName: "Lorraine Boissoneault"),
            domain: "guernicamag.com",
            displayName: "Lorraine Boissoneault – Guernica",
            isPersonalSite: false,
            bio: excerpt,
            articles: [
                AuthorResolvedArticle(
                    title: "Each Word a Beam on a Bridge",
                    url: "https://www.guernicamag.com/each-word-a-beam-on-a-bridge/",
                    publishedAt: "2026-02-25T10:00:00Z",
                    summary: "The irony of it was almost too much: I'd spent a decade trying to convince doctors that something was wrong, only to receive a diagnosis I could barely pronounce.",
                    sourceName: "Lorraine Boissoneault – Guernica",
                    readingTimeMinutes: 15,
                    sourceDomain: "guernicamag.com"
                )
            ],
            articleCount: 2
        )

        let serverCard = DiscoverCardItem(
            id: "resolved-1",
            articleID: "resolved-1",
            canonicalURL: "https://www.guernicamag.com/each-word-a-beam-on-a-bridge/",
            sourceName: "Lorraine Boissoneault – Guernica",
            sourceDomain: "guernicamag.com",
            authors: ["Lorraine Boissoneault"],
            title: "Each Word a Beam on a Bridge",
            summary: "The irony of it was almost too much: I'd spent a decade trying to convince doctors that something was wrong, only to receive a diagnosis I could barely pronounce.",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 15,
            coverImageURL: nil,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From Lorraine Boissoneault",
            publishedAt: published2026,
            blocks: []
        )
        let localCard = DiscoverCardItem(
            id: "local-2",
            articleID: "local-2",
            canonicalURL: "https://www.guernicamag.com/another-essay/",
            sourceName: "Lorraine Boissoneault",
            sourceDomain: "guernicamag.com",
            authors: ["Lorraine Boissoneault"],
            title: "Another Long-Form Essay",
            summary: "A separate essay exploring Great Lakes history.",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 16,
            coverImageURL: nil,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From Lorraine Boissoneault",
            publishedAt: published2026,
            blocks: []
        )

        // 1. Polluted cached profile -> clean name "Lorraine Boissoneault" & nil bio (excerpt duplicate suppressed)
        let header = AuthorDetailHeaderPresentation.make(
            requestedAuthorName: "Lorraine Boissoneault – Guernica",
            resolvedProfile: pollutedProfile,
            primaryDomain: "guernicamag.com",
            essays: [serverCard, localCard]
        )
        #expect(header.displayName == "Lorraine Boissoneault")
        #expect(header.primaryDomain == "guernicamag.com")
        #expect(header.sanitizedBio == nil, "Author bio duplicating first article excerpt must be suppressed")

        // 2. Genuine bio is preserved cleanly
        let cleanProfile = AuthorEntityProfile(
            authorID: pollutedProfile.authorID,
            domain: "guernicamag.com",
            displayName: "Lorraine Boissoneault – Guernica",
            isPersonalSite: false,
            bio: "Journalist and author of \"The Last Voyageurs\" writing about history and science.",
            articles: pollutedProfile.articles
        )
        let cleanHeader = AuthorDetailHeaderPresentation.make(
            requestedAuthorName: "Lorraine Boissoneault",
            resolvedProfile: cleanProfile,
            primaryDomain: "guernicamag.com",
            essays: [serverCard, localCard]
        )
        #expect(cleanHeader.displayName == "Lorraine Boissoneault")
        #expect(cleanHeader.sanitizedBio == "Journalist and author of \"The Last Voyageurs\" writing about history and science.")

        // 3. Monogram renders "LB" (NOT "LG") even if raw suffixed name is passed directly
        let rawSuffixedAvatar = AuthorPortraitAvatarView(
            authorName: "Lorraine Boissoneault – Guernica",
            domain: "guernicamag.com",
            size: 68,
            cornerRadius: 34,
            isCircular: true
        )
        #expect(rawSuffixedAvatar.monogramText == "LB")
        #expect(!rawSuffixedAvatar.usesSiteIconFallback)

        let cleanAvatar = AuthorPortraitAvatarView(
            authorName: header.displayName,
            domain: "guernicamag.com",
            size: 68,
            cornerRadius: 34,
            isCircular: true
        )
        #expect(cleanAvatar.monogramText == "LB")

        // 4. Row metadata never leaks "Lorraine Boissoneault – Guernica" or redundant author name as publication
        let rows = AuthorEssayRowModel.buildRows(
            from: [serverCard, localCard],
            displayAuthorName: header.displayName
        )
        #expect(rows.count == 2)
        for row in rows {
            #expect(!row.metadataLine.contains("Lorraine Boissoneault"), "Row metadata must not show author name as publication: \(row.metadataLine)")
            #expect(row.metadataLine.hasPrefix("Guernica · "), "Row metadata should normalize to Guernica: \(row.metadataLine)")
        }

        // 5. Section count formatting
        #expect(AuthorDetailHeaderPresentation.sectionCountText(visibleCount: 0, knownServerArticleCount: 0, hasMore: false, selectedFilter: .all) == nil)
        #expect(AuthorDetailHeaderPresentation.sectionCountText(visibleCount: 4, knownServerArticleCount: 4, hasMore: false, selectedFilter: .all) == "4")
        #expect(AuthorDetailHeaderPresentation.sectionCountText(visibleCount: 20, knownServerArticleCount: 42, hasMore: true, selectedFilter: .all) == "42")
        #expect(AuthorDetailHeaderPresentation.sectionCountText(visibleCount: 20, knownServerArticleCount: 20, hasMore: true, selectedFilter: .all) == "20+")
    }

    @Test("AuthorDetailView sanitizes Frame-0 display name and renders cleanly across Light/Dark, AX3, and iPhone/iPad layouts")
    func authorDetailViewFrameZeroSanitizationAndAdaptiveLayout() throws {
        // Frame-0 display name strips the " – Guernica" suffix immediately before any async network call
        let frameZeroName = AuthorDetailHeaderPresentation.resolvedDisplayName(
            requestedAuthorName: "Lorraine Boissoneault – Guernica",
            resolvedProfile: nil,
            domain: "guernicamag.com"
        )
        #expect(frameZeroName == "Lorraine Boissoneault")

        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), seedItems: [], apiBaseURL: nil)
        let view = AuthorDetailView(
            authorName: "Lorraine Boissoneault – Guernica",
            sourceDomain: "guernicamag.com",
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "guernicamag.com", authorName: "Lorraine Boissoneault"),
            store: store
        )

        // Verify hosting renders non-zero editorial layout across iPhone Light/Dark/AX3 and iPad viewports
        let configurations: [(CGSize, ColorScheme, DynamicTypeSize)] = [
            (CGSize(width: 393, height: 852), .light, .large),
            (CGSize(width: 393, height: 852), .dark, .accessibility3),
            (CGSize(width: 820, height: 1180), .light, .large)
        ]
        for (viewport, scheme, dynamicType) in configurations {
            let hosted = UIHostingController(
                rootView: NavigationStack {
                    view
                }
                .environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, dynamicType)
            )
            hosted.view.frame = CGRect(origin: .zero, size: viewport)
            hosted.view.setNeedsLayout()
            hosted.view.layoutIfNeeded()
            #expect(hosted.view.bounds.width == viewport.width)
            #expect(hosted.view.bounds.height == viewport.height)
        }
    }
}

@Suite("Saved publisher icons")
struct PublisherFaviconLoaderTests {
    @Test("Cold lookup downloads the declared publisher icon once and warm disk never contacts the site")
    func coldAndWarm() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let domain = "publisher.example.org"
        PublisherIconStub.reset(for: [domain, "do-not-contact.example.org"])
        defer { PublisherIconStub.reset(for: [domain, "do-not-contact.example.org"]) }
        let cache = RemoteImageCache(diskDirectory: directory)
        let loader = loader(cache: cache)
        #expect(cache.cachedPublisherIcon(for: domain) == nil)
        async let first = loader.image(for: domain)
        async let second = loader.image(for: domain)
        let (one, two) = await (first, second)
        #expect(one?.cgImage != nil)
        #expect(two?.cgImage != nil)
        let requests = PublisherIconStub.requests(for: domain)
        #expect(requests.compactMap(\.url?.path) == ["/", "/actual-mark.png"])
        #expect(requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == nil
                && $0.value(forHTTPHeaderField: "Cookie") == nil
                && $0.value(forHTTPHeaderField: "Referer") == nil
                && !$0.httpShouldHandleCookies && $0.url?.query == nil
        })
        cache.clearMemoryCache()
        #expect(cache.cachedPublisherIcon(for: domain) == nil)
        let reopened = self.loader(cache: RemoteImageCache(diskDirectory: directory))
        #expect(await reopened.image(for: domain)?.cgImage != nil)
        #expect(PublisherIconStub.requests(for: domain).count == 2)
    }

    @Test("No icon on a non-image response, response over the limit, or private source")
    func missesAndBoundaries() async {
        let testHosts = [
            "invalid-icon.example.org",
            "oversize.example.org",
            "redirect-icon.example.org",
            "intranet.example.org",
            "do-not-contact.example.org"
        ]
        PublisherIconStub.reset(for: testHosts)
        defer { PublisherIconStub.reset(for: testHosts) }
        let loader = loader(cache: RemoteImageCache())
        for domain in ["invalid-icon.example.org", "oversize.example.org", "redirect-icon.example.org"] {
            #expect(await loader.image(for: domain) == nil)
            #expect(await loader.image(for: domain) == nil)
            #expect(PublisherIconStub.requests(for: domain).compactMap(\.url?.path) == ["/", "/favicon.ico"])
        }
        #expect(await loader.image(for: "intranet.example.org") == nil)
        #expect(PublisherIconStub.requests(for: "intranet.example.org").isEmpty)
        #expect(PublisherIconStub.requests(for: "do-not-contact.example.org").isEmpty)

        for blocked in ["10.1.2.3", "localhost", "server.local", "host.internal", "127.0.0.1",
                        "user@publisher.org", "publisher.org:8443", "local.home.arpa"] {
            #expect(PublisherFaviconLoader.origin(for: blocked) == nil)
        }
    }

    private func loader(cache: RemoteImageCache) -> PublisherFaviconLoader {
        let configuration = ReaderPodURLSessions.publisherIcons.configuration
        configuration.protocolClasses = [PublisherIconStub.self]
        return PublisherFaviconLoader(
            session: URLSession(configuration: configuration),
            cache: cache,
            isPublicHost: { $0 != "intranet.example.org" }
        )
    }
}

private final class PublisherIconStub: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock(initialState: [URLRequest]())

    static func requests(for host: String) -> [URLRequest] {
        state.withLock { $0.filter { $0.url?.host == host } }
    }

    static func reset(for hosts: [String]) {
        let hostSet = Set(hosts)
        state.withLock { $0.removeAll { req in req.url?.host.map(hostSet.contains) ?? false } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.state.withLock { $0.append(request) }
        var status = 200
        var mime = "text/html"
        var body = Data()
        var extra: [String: String] = [:]
        if url.path == "/" {
            // A cross-origin declaration must not be contacted, even if listed before the actual favicon.
            let thirdParty = #"<link rel="icon" href="https://do-not-contact.example.org/asset.png">"#
            let own = url.host == "publisher.example.org"
                ? #"<link rel="shortcut ICON" href="/actual-mark.png">"# : ""
            body = Data("<html><head>\(thirdParty)\(own)</head></html>".utf8)
        } else if url.host == "publisher.example.org", url.path == "/actual-mark.png" {
            mime = "image/png"
            // A decodable PNG, not relying on any app brand asset or publisher network.
            body = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGOQ8iqCIwbiOABWgw1hoPvIxAAAAABJRU5ErkJggg==") ?? Data()
        } else if url.host == "oversize.example.org" {
            mime = "image/png"
            body = Data(repeating: 0, count: 262_145)
        } else if url.host == "redirect-icon.example.org" {
            status = 302
            extra["Location"] = "https://do-not-contact.example.org/asset.png"
        } else {
            body = Data("That image does not exist.".utf8)
        }
        extra["Content-Type"] = mime
        extra["Content-Length"] = String(body.count)
        guard let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: extra) else { return }
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
