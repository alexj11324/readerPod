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
          "identity_conflict": false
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
}
