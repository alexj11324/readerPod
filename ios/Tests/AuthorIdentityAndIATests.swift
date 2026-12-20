import Foundation
import os
import ReaderPodCore
import Testing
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
        let slugs = OnboardingTopicOption.allTopics.map(\.slug)
        #expect(slugs.count == 12)
        #expect(Set(slugs).count == 12)
        #expect(slugs.contains("ai"))
        #expect(slugs.contains("tech"))
        #expect(slugs.contains("science"))
        #expect(slugs.contains("software-engineering"))
        #expect(OnboardingTopicOption.defaultSelectedSlugs == Set(["ai", "tech", "science"]))
        #expect(OnboardingTopicOption.allTopics.allSatisfy { !$0.systemImage.isEmpty && $0.systemImage != "sparkles" })
    }
}

@Suite("Saved publisher icons")
struct PublisherFaviconLoaderTests {
    @Test("Cold lookup downloads the declared publisher icon once and warm disk never contacts the site")
    func coldAndWarm() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let domain = "publisher.example.org"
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
