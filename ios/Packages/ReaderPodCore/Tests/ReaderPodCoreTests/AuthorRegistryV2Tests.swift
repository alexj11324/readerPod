import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Author Registry V2 Isolation, Migration & Frame-0 Hydration")
struct AuthorRegistryV2Tests {
    private func makeTempCacheDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-author-registry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Hannah Wohl and Oliver Bullough on theguardian.com NEVER collide in AuthorRegistryCacheStore")
    func hannahWohlAndOliverBulloughNeverCollide() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AuthorRegistryCacheStore(cacheDirectory: dir)

        let hannahArticles = [
            AuthorResolvedArticle(
                title: "What are OnlyFans creators really selling?",
                url: "https://www.theguardian.com/news/2026/dec/08/what-are-onlyfans-creators-really-selling",
                publishedAt: "2026-12-08T09:00:00Z",
                summary: "Inside the economics of creator platforms.",
                sourceName: "The Guardian"
            )
        ]
        let hannahProfile = AuthorEntityProfile(
            authorID: "auth_hannah_wohl_guardian",
            domain: "theguardian.com",
            displayName: "Hannah Wohl",
            isPersonalSite: false,
            avatarURL: "https://cdn.readerpod.app/v1/authors/avatar/hannah.jpg",
            feedURL: "https://www.theguardian.com/profile/hannah-wohl/rss",
            articles: hannahArticles,
            articleCount: 4,
            enrichmentStatus: "completed",
            enrichmentLayer: "rsshub"
        )

        // 1. Multi-author writers MUST be stored under composite writer + authorID keys
        store.recordWriterProfile(
            domain: "theguardian.com",
            authorName: "Hannah Wohl",
            authorID: hannahProfile.authorID,
            profile: hannahProfile
        )

        // 2. Attempting recordDiscovered with isPersonalSite == false MUST be ignored (zero bare-domain write!)
        store.recordDiscovered(
            domain: "theguardian.com",
            displayName: "Hannah Wohl",
            avatarURL: hannahProfile.avatarURL,
            feedURL: hannahProfile.feedURL,
            isPersonalSite: false,
            articles: hannahArticles,
            authorID: hannahProfile.authorID
        )

        // 3. Bare-domain lookup on a multi-author host MUST return nil
        #expect(store.profile(forDomain: "theguardian.com") == nil)

        // 4. Opening Oliver Bullough BEFORE he is cached MUST NEVER return Hannah Wohl
        let oliverBeforeCache = store.profile(
            forAuthorID: nil,
            authorName: "Oliver Bullough",
            domain: "theguardian.com"
        )
        #expect(oliverBeforeCache == nil)

        // 5. Even if a stale/wrong authorID pointing to Hannah is paired with "Oliver Bullough", fail closed!
        let conflictingIDLookup = store.profile(
            forAuthorID: "auth_hannah_wohl_guardian",
            authorName: "Oliver Bullough",
            domain: "theguardian.com"
        )
        #expect(conflictingIDLookup == nil)

        // 6. Now record Oliver Bullough on the same publication domain
        let oliverArticles = [
            AuthorResolvedArticle(
                title: "How dirty money reshaped global finance",
                url: "https://www.theguardian.com/world/2026/dec/07/dirty-money-global-finance",
                publishedAt: "2026-12-07T08:00:00Z",
                summary: "Follow the shell companies.",
                sourceName: "The Guardian"
            )
        ]
        let oliverProfile = AuthorEntityProfile(
            authorID: "auth_oliver_bullough_guardian",
            domain: "theguardian.com",
            displayName: "Oliver Bullough",
            isPersonalSite: false,
            avatarURL: "https://cdn.readerpod.app/v1/authors/avatar/oliver.jpg",
            feedURL: "https://www.theguardian.com/profile/oliver-bullough/rss",
            articles: oliverArticles,
            articleCount: 18,
            enrichmentStatus: "completed",
            enrichmentLayer: "rsshub"
        )
        store.recordWriterProfile(
            domain: "theguardian.com",
            authorName: "Oliver Bullough",
            authorID: oliverProfile.authorID,
            profile: oliverProfile
        )

        // 7. Verify strict 1:1 isolation by both authorID and (authorName, domain)
        let resolvedHannah = try #require(
            store.profile(forAuthorID: "auth_hannah_wohl_guardian", authorName: "Hannah Wohl", domain: "theguardian.com")
        )
        let resolvedOliver = try #require(
            store.profile(forAuthorID: "auth_oliver_bullough_guardian", authorName: "Oliver Bullough", domain: "theguardian.com")
        )
        #expect(resolvedHannah.displayName == "Hannah Wohl")
        #expect(resolvedHannah.articles == hannahArticles)
        #expect(resolvedOliver.displayName == "Oliver Bullough")
        #expect(resolvedOliver.articles == oliverArticles)
        #expect(resolvedHannah.avatarURL != resolvedOliver.avatarURL)
        #expect(store.profile(forDomain: "theguardian.com") == nil)

        // 8. Verify article matcher never cross-matches their articles
        let hannahArticleMatchesOliver = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: ["Oliver Bullough"],
            targetDomain: "theguardian.com",
            isMultiAuthorHost: true,
            itemAuthors: ["Hannah Wohl"],
            itemAuthorsDisplay: "Hannah Wohl",
            itemDomain: "theguardian.com",
            itemCanonicalURL: hannahArticles[0].url
        )
        #expect(!hannahArticleMatchesOliver)
    }

    @Test("v2 -> v3 migration explicitly purges poisoned bare-domain entries while preserving valid personal sites and writers")
    func v2ToV3MigrationPurgesPoisonedKeys() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let poisonedGuardian = AuthorEntityProfile(
            domain: "theguardian.com",
            displayName: "Hannah Wohl",
            isPersonalSite: false,
            avatarURL: "https://example.com/hannah.jpg"
        )
        let poisonedSharedHost = AuthorEntityProfile(
            domain: "x.com",
            displayName: "Random Account",
            isPersonalSite: true,
            avatarURL: "https://example.com/x.jpg"
        )
        let validPersonalSite = AuthorEntityProfile(
            authorID: "auth_pg",
            domain: "paulgraham.com",
            displayName: "Paul Graham",
            isPersonalSite: true,
            avatarURL: "https://unavatar.io/x/paulg",
            feedURL: "https://www.aaronsw.com/2002/feeds/pgessays.rss",
            articles: [
                AuthorResolvedArticle(title: "How to Do Great Work", url: "https://paulgraham.com/greatwork.html")
            ]
        )
        let validWriter = AuthorEntityProfile(
            authorID: "auth_ob_v2",
            domain: "theguardian.com",
            displayName: "Oliver Bullough",
            isPersonalSite: false,
            avatarURL: "https://cdn.readerpod.app/v1/authors/avatar/ob.jpg",
            articles: [
                AuthorResolvedArticle(title: "Butler to the World", url: "https://www.theguardian.com/books/butler")
            ]
        )

        let v2Envelope = AuthorRegistryCacheStore.DiskCacheEnvelope(
            schemaVersion: 2,
            entries: [
                "theguardian.com": .init(profile: poisonedGuardian, cachedAt: now, lastAccessedAt: now),
                "x.com": .init(profile: poisonedSharedHost, cachedAt: now, lastAccessedAt: now),
                "paulgraham.com": .init(profile: validPersonalSite, cachedAt: now, lastAccessedAt: now),
                "writer:theguardian.com:oliver bullough": .init(profile: validWriter, cachedAt: now, lastAccessedAt: now)
            ]
        )
        let v2URL = dir.appendingPathComponent(AuthorRegistryCacheStore.legacyV2Filename, isDirectory: false)
        try JSONEncoder().encode(v2Envelope).write(to: v2URL, options: .atomic)

        // First load triggers v2 -> v3 migration
        let store = AuthorRegistryCacheStore(cacheDirectory: dir)
        #expect(store.profile(forDomain: "theguardian.com", now: now) == nil)
        #expect(store.profile(forDomain: "x.com", now: now) == nil)

        let migratedPG = try #require(store.profile(forDomain: "paulgraham.com", now: now))
        #expect(migratedPG.displayName == "Paul Graham")
        #expect(migratedPG.articles.count == 1)

        let migratedOB = try #require(
            store.profile(forAuthorID: "auth_ob_v2", authorName: "Oliver Bullough", domain: "theguardian.com", now: now)
        )
        #expect(migratedOB.displayName == "Oliver Bullough")
        #expect(migratedOB.articles.count == 1)

        // Verify v3 disk file exists with schemaVersion == 3 and v2 file was removed
        let v3URL = dir.appendingPathComponent(AuthorRegistryCacheStore.v3Filename, isDirectory: false)
        #expect(FileManager.default.fileExists(atPath: v3URL.path))
        #expect(!FileManager.default.fileExists(atPath: v2URL.path))

        let persistedEnvelope = try JSONDecoder().decode(
            AuthorRegistryCacheStore.DiskCacheEnvelope.self,
            from: Data(contentsOf: v3URL)
        )
        #expect(persistedEnvelope.schemaVersion == 3)
        #expect(persistedEnvelope.entries["theguardian.com"] == nil)
        #expect(persistedEnvelope.entries["x.com"] == nil)
        #expect(persistedEnvelope.entries["paulgraham.com"] != nil)
        #expect(persistedEnvelope.entries["writer:theguardian.com:oliver bullough"] != nil)
        #expect(persistedEnvelope.entries["id:auth_ob_v2"] != nil)

        // Verify cold reload from v3 file stays clean
        let reloadedStore = AuthorRegistryCacheStore(cacheDirectory: dir)
        #expect(reloadedStore.profile(forDomain: "theguardian.com", now: now) == nil)
        #expect(reloadedStore.profile(forAuthorID: "auth_ob_v2", now: now)?.displayName == "Oliver Bullough")
    }

    @Test("profile(forAuthorID:authorName:domain:) only falls back to bare domain for verified personal sites")
    func strictProfileLookupPersonalSiteRules() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let seeds: [String: AuthorEntityProfile] = [
            "paulgraham.com": AuthorEntityProfile(
                domain: "paulgraham.com",
                displayName: "Paul Graham",
                isPersonalSite: true,
                avatarURL: "https://unavatar.io/x/paulg"
            ),
            "theatlantic.com": AuthorEntityProfile(
                domain: "theatlantic.com",
                displayName: "The Atlantic",
                isPersonalSite: false,
                avatarURL: nil
            )
        ]
        let store = AuthorRegistryCacheStore(cacheDirectory: dir, curatedSeeds: seeds)

        // Verified personal site resolves for bare domain, empty authorName, and raw-domain authorName
        #expect(store.profile(forDomain: "paulgraham.com")?.displayName == "Paul Graham")
        #expect(store.profile(forAuthorID: nil, authorName: "", domain: "paulgraham.com")?.displayName == "Paul Graham")
        #expect(store.profile(forAuthorID: nil, authorName: "paulgraham.com", domain: "paulgraham.com")?.displayName == "Paul Graham")
        // Unrelated human name on a personal site domain must NOT hijack Paul Graham
        #expect(store.profile(forAuthorID: nil, authorName: "Guest Writer", domain: "paulgraham.com") == nil)

        // Non-personal curated publication NEVER resolves via bare domain or for an individual contributor
        #expect(store.profile(forDomain: "theatlantic.com") == nil)
        #expect(store.profile(forAuthorID: nil, authorName: "Ed Yong", domain: "theatlantic.com") == nil)
        // Explicit publication name lookup still works
        #expect(store.profile(forAuthorID: nil, authorName: "The Atlantic", domain: "theatlantic.com")?.displayName == "The Atlantic")
    }

    @Test("Frame-0 hydration updates avatars & authorID without wiping cached articles and is thread-safe under TSan")
    func frameZeroAvatarHydrationAndConcurrencySafety() async throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let registryStore = AuthorRegistryCacheStore(cacheDirectory: dir)
        let avatarStore = AuthorAvatarCacheStore(storageKey: nil, maxEntries: 100)

        // Pre-populate Oliver Bullough with resolved bibliography
        let cachedArticles = [
            AuthorResolvedArticle(title: "Article One", url: "https://www.theguardian.com/ob/1"),
            AuthorResolvedArticle(title: "Article Two", url: "https://www.theguardian.com/ob/2")
        ]
        registryStore.recordWriterProfile(
            domain: "theguardian.com",
            authorName: "Oliver Bullough",
            authorID: "auth_oliver_1",
            profile: AuthorEntityProfile(
                authorID: "auth_oliver_1",
                domain: "theguardian.com",
                displayName: "Oliver Bullough",
                isPersonalSite: false,
                avatarURL: nil,
                articles: cachedArticles,
                articleCount: 14,
                enrichmentStatus: "completed",
                enrichmentLayer: "registry_cache"
            )
        )

        // Frame-0 Discover card hydration arrives with R2 avatar URL and empty articles
        let obAvatarURL = try #require(URL(string: "https://api.readerpod.app/v1/authors/avatar/oliver.webp"))
        let hwAvatarURL = try #require(URL(string: "https://api.readerpod.app/v1/authors/avatar/hannah.webp"))

        registryStore.hydrateFrameZeroAuthor(
            authorID: "auth_oliver_1",
            authorName: "Oliver Bullough",
            domain: "theguardian.com",
            avatarURL: obAvatarURL.absoluteString
        )
        avatarStore.store(
            url: obAvatarURL,
            authorID: "auth_oliver_1",
            itemID: "card-ob-1",
            authorName: "Oliver Bullough",
            domain: "theguardian.com"
        )
        avatarStore.store(
            url: hwAvatarURL,
            authorID: "auth_hannah_1",
            itemID: "card-hw-1",
            authorName: "Hannah Wohl",
            domain: "theguardian.com"
        )

        // Verify Oliver's avatar is now available on Frame 0 AND his 2 cached articles + articleCount were preserved
        let hydratedOB = try #require(
            registryStore.profile(forAuthorID: "auth_oliver_1", authorName: "Oliver Bullough", domain: "theguardian.com")
        )
        #expect(hydratedOB.avatarURL == obAvatarURL.absoluteString)
        #expect(hydratedOB.articles.count == 2)
        #expect(hydratedOB.resolvedArticleCount == 14)
        #expect(hydratedOB.enrichmentStatus == "completed")
        #expect(registryStore.profile(forDomain: "theguardian.com") == nil)

        // Verify AuthorAvatarCacheStore isolates Oliver and Hannah cleanly on the same domain
        #expect(avatarStore.url(authorID: "auth_oliver_1", itemID: "", authorName: "Oliver Bullough", domain: "theguardian.com") == obAvatarURL)
        #expect(avatarStore.url(authorID: "auth_hannah_1", itemID: "", authorName: "Hannah Wohl", domain: "theguardian.com") == hwAvatarURL)

        // Concurrent reads & writes under Thread Sanitizer
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<12 {
                group.addTask {
                    let authorID = "auth_writer_\(idx)"
                    let name = "Writer \(idx)"
                    let urlStr = "https://api.readerpod.app/v1/authors/avatar/\(idx).webp"
                    registryStore.hydrateFrameZeroAuthor(
                        authorID: authorID,
                        authorName: name,
                        domain: "example-news.org",
                        avatarURL: urlStr
                    )
                    if let parsed = URL(string: urlStr) {
                        avatarStore.store(url: parsed, authorID: authorID, itemID: "item-\(idx)", authorName: name, domain: "example-news.org")
                    }
                    _ = registryStore.profile(forAuthorID: authorID, authorName: name, domain: "example-news.org")
                    _ = avatarStore.url(authorID: authorID, itemID: "item-\(idx)", authorName: name, domain: "example-news.org")
                }
            }
        }
        #expect(registryStore.profile(forDomain: "example-news.org") == nil)
    }

    @Test("Decodes Author Registry V2 wire payload and DiscoverCard primary_author_id + author_avatar_url")
    func decodesV2AuthorAndDiscoverContracts() throws {
        let authorV2JSON = """
        {
          "author_id": "auth_9b1deb4d",
          "domain": "theguardian.com",
          "display_name": "Oliver Bullough",
          "is_personal_site": false,
          "avatar_url": "https://api.readerpod.app/v1/authors/avatar/ob123.webp",
          "avatar_source": "r2_mirror",
          "avatar_license": "editorial",
          "avatar_attribution": null,
          "feed_url": "https://www.theguardian.com/profile/oliver-bullough/rss",
          "bio": "Journalist and author of Moneyland.",
          "same_as": ["https://x.com/oliverbullough"],
          "articles": [
            {
              "title": "How shell companies hide wealth",
              "url": "https://www.theguardian.com/world/2026/dec/01/shell-companies",
              "published_at": "2026-12-01T10:00:00Z",
              "summary": "Investigation into offshore finance.",
              "source_name": "The Guardian",
              "cover_image_url": "https://i.guim.co.uk/img/cover.jpg",
              "reading_time_minutes": 11
            }
          ],
          "article_count": 24,
          "source": "registry_cache",
          "enrichment_layer": "rsshub",
          "enrichment_status": "stale_refreshing",
          "stale_while_revalidate": true,
          "cached_at": "2026-12-08T08:00:00Z",
          "identity_conflict": false,
          "bibliography_exhausted": true
        }
        """

        let decodedAuthor = try JSONDecoder().decode(AuthorResolveResponseDTO.self, from: Data(authorV2JSON.utf8))
        let entity = decodedAuthor.toEntityProfile(
            fallbackDomain: "theguardian.com",
            fallbackAuthorName: "Oliver Bullough",
            isXHost: false
        )
        #expect(entity.authorID == "auth_9b1deb4d")
        #expect(entity.displayName == "Oliver Bullough")
        #expect(entity.isPersonalSite == false)
        #expect(entity.avatarURL == "https://api.readerpod.app/v1/authors/avatar/ob123.webp")
        #expect(entity.enrichmentLayer == "rsshub")
        #expect(entity.enrichmentStatus == "stale_refreshing")
        #expect(entity.staleWhileRevalidate == true)
        #expect(entity.resolvedArticleCount == 24)
        #expect(entity.articles.first?.readingTimeMinutes == 11)
        #expect(entity.identityConflict == false)
        #expect(entity.bibliographyExhausted == true)

        let discoverCardJSON = """
        {
          "catalog_item_id": "cat-ob-1",
          "article_id": "art-ob-1",
          "canonical_url": "https://www.theguardian.com/world/2026/dec/01/shell-companies",
          "title": "How shell companies hide wealth",
          "summary": "Investigation into offshore finance.",
          "authors": [
            {
              "name": "Oliver Bullough",
              "slug": "oliver-bullough",
              "author_id": "auth_9b1deb4d",
              "avatar_url": "https://api.readerpod.app/v1/authors/avatar/ob123.webp"
            }
          ],
          "source_name": "The Guardian",
          "source_domain": "theguardian.com",
          "detected_language": "en",
          "reading_time_minutes": 11,
          "reason": {
            "reason_type": "editorial_pick",
            "label": "Editorial Pick",
            "is_external_signal": false
          },
          "is_saved": false
        }
        """

        let decodedCard = try ReaderPodAPIClient.makeDecoder().decode(DiscoverCard.self, from: Data(discoverCardJSON.utf8))
        #expect(decodedCard.primaryAuthorID == "auth_9b1deb4d")
        #expect(decodedCard.authorAvatarURL == "https://api.readerpod.app/v1/authors/avatar/ob123.webp")
        #expect(decodedCard.authors.first?.authorID == "auth_9b1deb4d")
        #expect(decodedCard.authors.first?.avatarURL == "https://api.readerpod.app/v1/authors/avatar/ob123.webp")
    }

    @Test("Decodes cross-platform AuthorResolveResponseDTO pagination/kind fields and stays backward compatible")
    func decodesCrossPlatformResolveAndBackwardCompatibility() throws {
        let enrichedJSON = """
        {
          "author_id": "auth_cross_01",
          "domain": "theguardian.com",
          "display_name": "Oliver Bullough",
          "is_personal_site": false,
          "avatar_url": "https://api.readerpod.app/v1/authors/avatar/ob.webp",
          "bio": "Author of Moneyland and Butler to the World.",
          "same_as": ["https://x.com/oliverbullough"],
          "articles": [
            {
              "title": "How dirty money reshaped London",
              "url": "https://www.theguardian.com/world/2026/nov/10/dirty-money-london",
              "published_at": "2026-11-10T09:00:00Z",
              "summary": "Following shell companies through Westminster.",
              "source_domain": "theguardian.com",
              "source_name": "The Guardian",
              "reading_time_minutes": 12,
              "content_kind": "article",
              "audio_url": null
            },
            {
              "title": "Kleptocracy Unpacked (Podcast)",
              "url": "https://podcasts.apple.com/us/podcast/kleptocracy-unpacked/id999?i=1001",
              "published_at": "2026-11-04T15:30:00Z",
              "summary": "Deep-dive conversation on global finance.",
              "source_domain": "podcasts.apple.com",
              "source_name": "The Long Read Podcast",
              "cover_image_url": "https://cdn.example.com/podcast-art.jpg",
              "reading_time_minutes": 44,
              "content_kind": "podcast",
              "audio_url": "https://cdn.example.com/episodes/kleptocracy.mp3"
            }
          ],
          "article_count": 38,
          "has_more": true,
          "next_cursor": "20",
          "content_kinds": ["article", "podcast"],
          "source_domains": ["theguardian.com", "nytimes.com", "podcasts.apple.com"],
          "enrichment_status": "completed",
          "enrichment_layer": "rsshub"
        }
        """

        let dto = try JSONDecoder().decode(AuthorResolveResponseDTO.self, from: Data(enrichedJSON.utf8))
        let profile = dto.toEntityProfile(
            fallbackDomain: "theguardian.com",
            fallbackAuthorName: "Oliver Bullough",
            isXHost: false
        )

        #expect(profile.hasMore == true)
        #expect(profile.nextCursor == "20")
        #expect(profile.contentKinds == ["article", "podcast"])
        #expect(profile.sourceDomains == ["theguardian.com", "nytimes.com", "podcasts.apple.com"])
        #expect(profile.resolvedArticleCount == 38)
        #expect(profile.primaryDomainWorkCount == 1)
        #expect(profile.writtenWorkCount == 1)
        #expect(profile.articles.count == 2)
        #expect(profile.articles[0].resolvedSourceDomain == "theguardian.com")
        #expect(profile.articles[0].normalizedContentKind == "article")
        #expect(profile.articles[0].isPodcast == false)
        #expect(profile.articles[1].resolvedSourceDomain == "podcasts.apple.com")
        #expect(profile.articles[1].sourceName == "The Long Read Podcast")
        #expect(profile.articles[1].normalizedContentKind == "podcast")
        #expect(profile.articles[1].isPodcast == true)
        #expect(profile.articles[1].audioURL == "https://cdn.example.com/episodes/kleptocracy.mp3")

        // Legacy payload missing all v2 pagination/kind fields still decodes cleanly
        let legacyJSON = """
        {
          "domain": "paulgraham.com",
          "display_name": "Paul Graham",
          "is_personal_site": true,
          "articles": [
            {
              "title": "Do Things that Don't Scale",
              "url": "https://paulgraham.com/ds.html"
            }
          ]
        }
        """
        let legacyDTO = try JSONDecoder().decode(AuthorResolveResponseDTO.self, from: Data(legacyJSON.utf8))
        let legacyProfile = legacyDTO.toEntityProfile(
            fallbackDomain: "paulgraham.com",
            fallbackAuthorName: "Paul Graham",
            isXHost: false
        )
        #expect(legacyProfile.hasMore == nil)
        #expect(legacyProfile.nextCursor == nil)
        #expect(legacyProfile.contentKinds == nil)
        #expect(legacyProfile.sourceDomains == nil)
        #expect(legacyProfile.articles.first?.resolvedSourceDomain == "paulgraham.com")
        #expect(legacyProfile.articles.first?.normalizedContentKind == "article")
        #expect(legacyProfile.articles.first?.audioURL == nil)
    }

    @Test("Decodes GET /v1/authors/{author_id}/articles paginated response DTO")
    func decodesAuthorArticlesPageResponseDTO() throws {
        let pageJSON = """
        {
          "author_id": "auth_9b1deb4d",
          "articles": [
            {
              "title": "Offshore Empire Revisited",
              "url": "https://www.nytimes.com/2026/10/12/opinion/offshore-empire.html",
              "published_at": "2026-10-12T12:00:00Z",
              "summary": "Why secrecy jurisdictions endure.",
              "source_domain": "nytimes.com",
              "source_name": "The New York Times",
              "cover_image_url": "https://static01.nyt.com/images/offshore.jpg",
              "reading_time_minutes": 9,
              "content_kind": "article",
              "audio_url": null
            },
            {
              "title": "Inside Moneyland",
              "url": "https://podcasts.apple.com/us/podcast/inside-moneyland/id123?i=456",
              "published_at": "2026-10-02T08:00:00Z",
              "summary": "Audio interview on cross-border kleptocracy.",
              "source_domain": "podcasts.apple.com",
              "source_name": "Ezra Klein Show",
              "reading_time_minutes": 52,
              "content_kind": "podcast",
              "audio_url": "https://cdn.example.com/audio/moneyland.mp3"
            }
          ],
          "article_count": 42,
          "returned_count": 2,
          "cursor": "20",
          "next_cursor": "22",
          "has_more": true,
          "fetched_new_count": 2,
          "served_from_cache": false,
          "content_kinds": ["article", "podcast"],
          "source_domains": ["theguardian.com", "nytimes.com", "podcasts.apple.com"],
          "continuation_incomplete": true,
          "retry_after_seconds": 600
        }
        """

        let page = try JSONDecoder().decode(AuthorArticlesPageResponseDTO.self, from: Data(pageJSON.utf8))
        #expect(page.authorID == "auth_9b1deb4d")
        #expect(page.articles.count == 2)
        #expect(page.articleCount == 42)
        #expect(page.returnedCount == 2)
        #expect(page.cursor == "20")
        #expect(page.nextCursor == "22")
        #expect(page.hasMore == true)
        #expect(page.fetchedNewCount == 2)
        #expect(page.servedFromCache == false)
        #expect(page.contentKinds == ["article", "podcast"])
        #expect(page.sourceDomains == ["theguardian.com", "nytimes.com", "podcasts.apple.com"])
        #expect(page.continuationIncomplete == true)
        #expect(page.retryAfterSeconds == 600)
        #expect(page.articles[0].sourceDomain == "nytimes.com")
        #expect(page.articles[0].sourceName == "The New York Times")
        #expect(page.articles[1].isPodcast == true)
        #expect(page.articles[1].audioURL == "https://cdn.example.com/audio/moneyland.mp3")
    }

    @Test("appendPaginatedArticles deduplicates by canonical URL, advances cursor, preserves isolation, and persists to v3 cache")
    func appendPaginatedArticlesDeduplicatesPersistsAndAdvancesCursor() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let store = AuthorRegistryCacheStore(cacheDirectory: dir)

        let page1Articles = [
            AuthorResolvedArticle(
                title: "Article One",
                url: "https://www.theguardian.com/world/2026/dec/01/article-one",
                publishedAt: "2026-12-01T10:00:00Z",
                sourceName: "The Guardian",
                readingTimeMinutes: 10,
                sourceDomain: "theguardian.com",
                contentKind: "article"
            ),
            AuthorResolvedArticle(
                title: "Article Two",
                url: "https://www.theguardian.com/world/2026/nov/28/article-two",
                publishedAt: "2026-11-28T10:00:00Z",
                sourceName: "The Guardian",
                readingTimeMinutes: 8,
                sourceDomain: "theguardian.com",
                contentKind: "article"
            )
        ]

        store.recordWriterProfile(
            domain: "theguardian.com",
            authorName: "Oliver Bullough",
            authorID: "auth_ob_paginated",
            profile: AuthorEntityProfile(
                authorID: "auth_ob_paginated",
                domain: "theguardian.com",
                displayName: "Oliver Bullough",
                isPersonalSite: false,
                avatarURL: "https://api.readerpod.app/v1/authors/avatar/ob.webp",
                bio: "Investigative journalist and author.",
                articles: page1Articles,
                articleCount: 6,
                enrichmentStatus: "completed",
                enrichmentLayer: "rsshub",
                hasMore: true,
                nextCursor: "2",
                contentKinds: ["article"],
                sourceDomains: ["theguardian.com"]
            ),
            now: now
        )

        // Page 2 includes 1 canonical-URL duplicate (with tracking query + trailing slash), 1 NYT essay, and 1 podcast
        let page2 = AuthorArticlesPageResponseDTO(
            authorID: "auth_ob_paginated",
            articles: [
                AuthorResolvedArticle(
                    title: "Article Two",
                    url: "https://theguardian.com/world/2026/nov/28/article-two/?utm_source=x&ref=home",
                    summary: "Backfilled summary on duplicate URL.",
                    sourceName: "The Guardian",
                    sourceDomain: "theguardian.com",
                    contentKind: "article"
                ),
                AuthorResolvedArticle(
                    title: "Cross-Platform Essay",
                    url: "https://www.nytimes.com/2026/11/15/opinion/cross-platform.html",
                    publishedAt: "2026-11-15T09:00:00Z",
                    sourceName: "The New York Times",
                    readingTimeMinutes: 7,
                    sourceDomain: "nytimes.com",
                    contentKind: "article"
                ),
                AuthorResolvedArticle(
                    title: "Podcast Guest Episode",
                    url: "https://podcasts.apple.com/us/podcast/episode-1/id777?i=101",
                    publishedAt: "2026-11-10T08:00:00Z",
                    sourceName: "The Ezra Klein Show",
                    readingTimeMinutes: 48,
                    sourceDomain: "podcasts.apple.com",
                    contentKind: "podcast",
                    audioURL: "https://cdn.example.com/ep1.mp3"
                )
            ],
            articleCount: 6,
            returnedCount: 3,
            cursor: "2",
            nextCursor: "4",
            hasMore: true,
            fetchedNewCount: 2,
            servedFromCache: false,
            contentKinds: ["article", "podcast"],
            sourceDomains: ["theguardian.com", "nytimes.com", "podcasts.apple.com"]
        )

        let afterPage2 = try #require(
            store.appendPaginatedArticles(
                authorID: "auth_ob_paginated",
                domain: "theguardian.com",
                authorName: "Oliver Bullough",
                page: page2,
                updatePaginationCursor: true,
                now: now
            )
        )

        #expect(afterPage2.articles.count == 4)
        #expect(afterPage2.articles[0].title == "Article One")
        #expect(afterPage2.articles[1].summary == "Backfilled summary on duplicate URL.")
        #expect(afterPage2.articles[2].sourceDomain == "nytimes.com")
        #expect(afterPage2.articles[3].isPodcast == true)
        #expect(afterPage2.articles[3].audioURL == "https://cdn.example.com/ep1.mp3")
        #expect(afterPage2.hasMore == true)
        #expect(afterPage2.nextCursor == "4")
        #expect(afterPage2.resolvedArticleCount == 6)
        #expect(Set(afterPage2.contentKinds ?? []) == Set(["article", "podcast"]))
        #expect(Set(afterPage2.sourceDomains ?? []) == Set(["theguardian.com", "nytimes.com", "podcasts.apple.com"]))
        // Multi-author isolation MUST remain unbroken
        #expect(store.profile(forDomain: "theguardian.com", now: now) == nil)

        // Filtered kind=podcast fetch with updatePaginationCursor: false appends podcast WITHOUT clobbering the "all" cursor
        let podcastFilteredPage = AuthorArticlesPageResponseDTO(
            authorID: "auth_ob_paginated",
            articles: [
                AuthorResolvedArticle(
                    title: "Second Podcast Appearance",
                    url: "https://podcasts.apple.com/us/podcast/episode-2/id888?i=202",
                    sourceName: "Longform Podcast",
                    readingTimeMinutes: 55,
                    sourceDomain: "podcasts.apple.com",
                    contentKind: "podcast",
                    audioURL: "https://cdn.example.com/ep2.mp3"
                )
            ],
            articleCount: 6,
            returnedCount: 1,
            cursor: "0",
            nextCursor: nil,
            hasMore: false,
            contentKinds: ["article", "podcast"],
            sourceDomains: ["podcasts.apple.com"]
        )
        let afterFiltered = try #require(
            store.appendPaginatedArticles(
                authorID: "auth_ob_paginated",
                domain: "theguardian.com",
                authorName: "Oliver Bullough",
                page: podcastFilteredPage,
                updatePaginationCursor: false,
                now: now
            )
        )
        #expect(afterFiltered.articles.count == 5)
        #expect(afterFiltered.hasMore == true)
        #expect(afterFiltered.nextCursor == "4")

        // Final "all" page exhausts pagination
        let finalPage = AuthorArticlesPageResponseDTO(
            authorID: "auth_ob_paginated",
            articles: [
                AuthorResolvedArticle(
                    title: "Final Archive Essay",
                    url: "https://www.theatlantic.com/ideas/archive/2026/09/final-essay/",
                    sourceName: "The Atlantic",
                    readingTimeMinutes: 14,
                    sourceDomain: "theatlantic.com",
                    contentKind: "article"
                )
            ],
            articleCount: 6,
            returnedCount: 1,
            cursor: "4",
            nextCursor: nil,
            hasMore: false,
            contentKinds: ["article", "podcast"],
            sourceDomains: ["theguardian.com", "nytimes.com", "podcasts.apple.com", "theatlantic.com"]
        )
        let afterFinal = try #require(
            store.appendPaginatedArticles(
                authorID: "auth_ob_paginated",
                domain: "theguardian.com",
                authorName: "Oliver Bullough",
                page: finalPage,
                updatePaginationCursor: true,
                now: now
            )
        )
        #expect(afterFinal.articles.count == 6)
        #expect(afterFinal.hasMore == false)
        #expect(afterFinal.nextCursor == nil)

        // Cold reload from v3 disk file renders all 6 persisted works + metadata instantly
        let reloaded = AuthorRegistryCacheStore(cacheDirectory: dir)
        let cachedProfile = try #require(
            reloaded.profile(
                forAuthorID: "auth_ob_paginated",
                authorName: "Oliver Bullough",
                domain: "theguardian.com",
                now: now
            )
        )
        #expect(cachedProfile.articles.count == 6)
        #expect(cachedProfile.hasMore == false)
        #expect(cachedProfile.nextCursor == nil)
        #expect(cachedProfile.bio == "Investigative journalist and author.")
        #expect(cachedProfile.articles.filter(\.isPodcast).count == 2)
        #expect(cachedProfile.articles.first(where: { $0.isPodcast })?.audioURL == "https://cdn.example.com/ep1.mp3")
        #expect(cachedProfile.resolvedSourceDomains.contains("theatlantic.com"))
        #expect(reloaded.profile(forDomain: "theguardian.com", now: now) == nil)
    }

    @Test("appendPaginatedArticles updates verified personal sites across bare-domain and authorID keys safely under TSan")
    func appendPaginatedArticlesPersonalSiteAndConcurrency() async throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AuthorRegistryCacheStore(cacheDirectory: dir)
        store.recordDiscovered(
            domain: "paulgraham.com",
            displayName: "Paul Graham",
            avatarURL: "https://unavatar.io/x/paulg",
            feedURL: "https://www.aaronsw.com/2002/feeds/pgessays.rss",
            isPersonalSite: true,
            articles: [
                AuthorResolvedArticle(
                    title: "Founder Mode",
                    url: "https://paulgraham.com/foundermode.html",
                    sourceName: "Paul Graham",
                    sourceDomain: "paulgraham.com",
                    contentKind: "article"
                )
            ],
            authorID: "auth_pg_personal",
            articleCount: 25,
            hasMore: true,
            nextCursor: "1",
            contentKinds: ["article"],
            sourceDomains: ["paulgraham.com"]
        )

        await withTaskGroup(of: Void.self) { group in
            for pageIdx in 1...6 {
                group.addTask {
                    let page = AuthorArticlesPageResponseDTO(
                        authorID: "auth_pg_personal",
                        articles: [
                            AuthorResolvedArticle(
                                title: "Essay \(pageIdx)",
                                url: "https://paulgraham.com/essay-\(pageIdx).html",
                                sourceName: "Paul Graham",
                                sourceDomain: "paulgraham.com",
                                contentKind: "article"
                            )
                        ],
                        articleCount: 25,
                        returnedCount: 1,
                        cursor: "\(pageIdx)",
                        nextCursor: "\(pageIdx + 1)",
                        hasMore: true,
                        contentKinds: ["article"],
                        sourceDomains: ["paulgraham.com"]
                    )
                    store.appendPaginatedArticles(
                        authorID: "auth_pg_personal",
                        domain: "paulgraham.com",
                        authorName: "Paul Graham",
                        page: page
                    )
                }
            }
        }

        let byDomain = try #require(store.profile(forDomain: "paulgraham.com"))
        let byID = try #require(store.profile(forAuthorID: "auth_pg_personal", authorName: "Paul Graham", domain: "paulgraham.com"))
        #expect(byDomain.articles.count == 7)
        #expect(byID.articles.count == 7)
        #expect(byDomain.hasMore == true)
    }
}

// MARK: - works_reconcile_revision regression (Issue #12 acceptance)

extension AuthorRegistryV2Tests {
    @Test("mid-pagination additive discovery must NOT reset local works or cursor")
    func additiveDiscoveryDoesNotResetPaginationState() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AuthorRegistryCacheStore(cacheDirectory: dir)
        let authorID = "auth_rev_add"

        let article1 = AuthorResolvedArticle(
            title: "First",
            url: "https://example.com/first",
            publishedAt: "2026-12-01T00:00:00Z",
            sourceDomain: "example.com",
            contentKind: "article"
        )
        store.recordWriterProfile(
            domain: "example.com",
            authorName: "Ada Writer",
            authorID: authorID,
            profile: AuthorEntityProfile(
                authorID: authorID,
                domain: "example.com",
                displayName: "Ada Writer",
                isPersonalSite: true,
                articles: [article1],
                articleCount: 5,
                hasMore: true,
                nextCursor: "1",
                worksReconcileRevision: 3
            ),
            now: Date()
        )

        // Same reconcile revision, server added one new article mid-pagination.
        let page = AuthorArticlesPageResponseDTO(
            authorID: authorID,
            articles: [
                article1,
                AuthorResolvedArticle(
                    title: "Second",
                    url: "https://example.com/second",
                    publishedAt: "2026-11-01T00:00:00Z",
                    sourceDomain: "example.com",
                    contentKind: "article"
                )
            ],
            articleCount: 5,
            nextCursor: "2",
            hasMore: true,
            worksReconcileRevision: 3
        )
        let updated = store.appendPaginatedArticles(authorID: authorID, domain: "example.com", authorName: "Ada Writer", page: page)
        #expect(updated?.articles.count == 2)
        #expect(updated?.nextCursor == "2")
    }

    @Test("authoritative reconcile revision bump discards cached works and cursor")
    func reconcileRevisionBumpResetsCachedWorks() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AuthorRegistryCacheStore(cacheDirectory: dir)
        let authorID = "auth_rev_del"

        let wrongAuthorNoise = AuthorResolvedArticle(
            title: "Wrong Author Noise",
            url: "https://example.com/noise",
            publishedAt: "2026-12-01T00:00:00Z",
            sourceDomain: "example.com",
            contentKind: "article"
        )
        let legit = AuthorResolvedArticle(
            title: "Legit",
            url: "https://example.com/legit",
            publishedAt: "2026-11-15T00:00:00Z",
            sourceDomain: "example.com",
            contentKind: "article"
        )
        store.recordWriterProfile(
            domain: "example.com",
            authorName: "Ada Writer",
            authorID: authorID,
            profile: AuthorEntityProfile(
                authorID: authorID,
                domain: "example.com",
                displayName: "Ada Writer",
                isPersonalSite: true,
                articles: [wrongAuthorNoise, legit],
                articleCount: 2,
                hasMore: true,
                nextCursor: "7",
                worksReconcileRevision: 3
            ),
            now: Date()
        )

        // Server reconciled away the wrong-author noise: revision bumped, first page no longer contains it.
        let page = AuthorArticlesPageResponseDTO(
            authorID: authorID,
            articles: [legit],
            articleCount: 1,
            nextCursor: nil,
            hasMore: false,
            worksReconcileRevision: 4
        )
        let updated = store.appendPaginatedArticles(authorID: authorID, domain: "example.com", authorName: "Ada Writer", page: page)
        #expect(updated?.articles.count == 1)
        #expect(updated?.articles.first?.url == "https://example.com/legit")
        // Shrinking counts must be honored after a destructive reconcile.
        #expect(updated?.articleCount == 1)
        // Cursor from the pre-reconcile session must not survive.
        #expect(updated?.nextCursor == nil)
    }

    @Test("server-authoritative merge replaces stale kind and metadata on the same URL")
    func serverAuthoritativeMergeReplacesStaleKind() throws {
        let dir = try makeTempCacheDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AuthorRegistryCacheStore(cacheDirectory: dir)
        let authorID = "auth_rev_kind"

        let stale = AuthorResolvedArticle(
            title: "Old Title",
            url: "https://example.com/work",
            publishedAt: "2026-12-01T00:00:00Z",
            sourceDomain: "example.com",
            contentKind: "article"
        )
        store.recordWriterProfile(
            domain: "example.com",
            authorName: "Ada Writer",
            authorID: authorID,
            profile: AuthorEntityProfile(
                authorID: authorID,
                domain: "example.com",
                displayName: "Ada Writer",
                isPersonalSite: true,
                articles: [stale],
                articleCount: 1,
                worksReconcileRevision: 5
            ),
            now: Date()
        )

        let corrected = AuthorResolvedArticle(
            title: "Corrected Title",
            url: "https://example.com/work",
            publishedAt: "2026-12-01T00:00:00Z",
            sourceDomain: "example.com",
            contentKind: "podcast",
            audioURL: "https://example.com/work.mp3"
        )
        let page = AuthorArticlesPageResponseDTO(
            authorID: authorID,
            articles: [corrected],
            articleCount: 1,
            nextCursor: nil,
            hasMore: false,
            worksReconcileRevision: 5
        )
        let updated = store.appendPaginatedArticles(authorID: authorID, domain: "example.com", authorName: "Ada Writer", page: page)
        #expect(updated?.articles.count == 1)
        #expect(updated?.articles.first?.contentKind == "podcast")
        #expect(updated?.articles.first?.title == "Corrected Title")
        #expect(updated?.articles.first?.audioURL == "https://example.com/work.mp3")
    }
}
