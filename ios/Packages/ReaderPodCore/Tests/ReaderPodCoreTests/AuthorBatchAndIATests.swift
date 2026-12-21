import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Author Identity, Batch Hydration, Source Add State Machine & Newsletter Dedup (#12 & #48)")
struct AuthorBatchAndIATests {
    @Test("Cross-stack RFC-4122 UUID v5 author_id matches Cloudflare Edge byte-for-byte")
    func crossStackDeterministicAuthorIDParity() {
        #expect(
            AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Annie Lowrey")
                == "8df202c2-0637-5d5e-b30d-9c378744d786"
        )
        #expect(
            AuthorIdentityMatcher.deterministicAuthorID(domain: "www.nytimes.com", authorName: "Ezra Klein")
                == "474b63a6-e462-59a2-930d-abb333a3e08a"
        )
        #expect(
            AuthorIdentityMatcher.deterministicAuthorID(domain: "luttig.substack.com", authorName: "John Luttig")
                == "5b6f4a9d-f32b-5d92-8116-8b33bd84d743"
        )
        #expect(
            AuthorIdentityMatcher.deterministicAuthorID(domain: "paulgraham.com", authorName: "Paul Graham")
                == "a7618d94-72ce-5e98-a90a-1f0d92c4058b"
        )
        #expect(
            AuthorIdentityMatcher.deterministicAuthorID(domain: "sspai.com", authorName: "Alex Chen")
                == "ec179618-a680-5982-82a2-649b1df79640"
        )

        // Same-name distinct authors on different domains MUST produce distinct canonical UUIDs
        let atlanticAlex = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Alex Chen")
        let sspaiAlex = AuthorIdentityMatcher.deterministicAuthorID(domain: "sspai.com", authorName: "Alex Chen")
        #expect(atlanticAlex != sspaiAlex)

        // Two distinct writers on the same multi-author publication MUST produce distinct canonical UUIDs
        let annie = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Annie Lowrey")
        let derek = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Derek Thompson")
        #expect(annie != derek)
    }

    @Test("Same-name distinct authors never bleed articles, avatars, or registry profiles across domains")
    func sameNameDistinctAuthorsStayIsolated() throws {
        let atlanticAlexID = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Alex Chen")
        let sspaiAlexID = AuthorIdentityMatcher.deterministicAuthorID(domain: "sspai.com", authorName: "Alex Chen")

        // 1. AuthorIdentityMatcher: distinct author_ids fail closed even with identical name
        #expect(
            !AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: ["Alex Chen"],
                targetDomain: "theatlantic.com",
                isMultiAuthorHost: true,
                itemAuthors: ["Alex Chen"],
                itemAuthorsDisplay: "Alex Chen",
                itemDomain: "sspai.com",
                itemCanonicalURL: "https://sspai.com/post/120244",
                targetAuthorID: atlanticAlexID,
                itemAuthorID: sspaiAlexID
            )
        )

        // 2. AuthorIdentityMatcher: even when itemAuthorID is nil, requireDomainScopeWhenIDMissing isolates unrelated domains
        #expect(
            !AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: ["Alex Chen"],
                targetDomain: "theatlantic.com",
                isMultiAuthorHost: true,
                itemAuthors: ["Alex Chen"],
                itemAuthorsDisplay: "Alex Chen",
                itemDomain: "sspai.com",
                itemCanonicalURL: "https://sspai.com/post/120244",
                targetAuthorID: atlanticAlexID,
                itemAuthorID: nil,
                knownTargetDomains: ["theatlantic.com"],
                requireDomainScopeWhenIDMissing: true
            )
        )

        // 3. Same author across verified multi-publication sourceDomains DOES match
        #expect(
            AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: ["Ezra Klein"],
                targetDomain: "nytimes.com",
                isMultiAuthorHost: true,
                itemAuthors: ["Ezra Klein"],
                itemAuthorsDisplay: "Ezra Klein",
                itemDomain: "vox.com",
                itemCanonicalURL: "https://www.vox.com/policy/ezra-essay",
                targetAuthorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "nytimes.com", authorName: "Ezra Klein"),
                itemAuthorID: nil,
                knownTargetDomains: ["nytimes.com", "vox.com"],
                requireDomainScopeWhenIDMissing: true
            )
        )

        // 4. AuthorAvatarCacheStore: storing Atlantic Alex Chen NEVER bleeds into sspai Alex Chen
        let avatarStore = AuthorAvatarCacheStore(storageKey: nil, maxEntries: 50)
        let atlanticPortrait = try #require(URL(string: "https://api.readerpod.app/v1/authors/avatar/alex-atlantic.jpg"))
        avatarStore.store(
            url: atlanticPortrait,
            authorID: atlanticAlexID,
            itemID: "",
            authorName: "Alex Chen",
            domain: "theatlantic.com"
        )
        #expect(
            avatarStore.url(authorID: atlanticAlexID, authorName: "Alex Chen", domain: "theatlantic.com") == atlanticPortrait
        )
        #expect(
            avatarStore.url(authorID: sspaiAlexID, authorName: "Alex Chen", domain: "sspai.com") == nil
        )
        #expect(
            avatarStore.url(authorID: nil, authorName: "Alex Chen", domain: "sspai.com") == nil
        )

        // 5. AuthorRegistryCacheStore: profile lookup by name+domain rejects same-name profile from unrelated domain
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("readerpod-same-name-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let registry = AuthorRegistryCacheStore(cacheDirectory: tmpDir)
        registry.recordWriterProfile(
            domain: "theatlantic.com",
            authorName: "Alex Chen",
            authorID: atlanticAlexID,
            profile: AuthorEntityProfile(
                authorID: atlanticAlexID,
                domain: "theatlantic.com",
                displayName: "Alex Chen",
                isPersonalSite: false,
                avatarURL: atlanticPortrait.absoluteString
            )
        )
        #expect(registry.profile(forAuthorID: atlanticAlexID, authorName: "Alex Chen", domain: "theatlantic.com")?.authorID == atlanticAlexID)
        #expect(registry.profile(forAuthorID: sspaiAlexID, authorName: "Alex Chen", domain: "sspai.com") == nil)
        #expect(registry.profile(forAuthorID: nil, authorName: "Alex Chen", domain: "sspai.com") == nil)
    }

    @Test("AuthorAvatarCacheStore supports positive TTL, negative caching TTL, and invalidation")
    func avatarCachePositiveNegativeTTLAndInvalidation() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let store = AuthorAvatarCacheStore(
            storageKey: nil,
            maxEntries: 50,
            positiveTTLSeconds: 3600,
            negativeTTLSeconds: 600
        )
        let derekID = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Derek Thompson")
        let annieID = AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Annie Lowrey")
        let annieURL = try #require(URL(string: "https://api.readerpod.app/v1/authors/avatar/annie.jpg"))

        // Negative cache tombstone prevents re-querying within 600s
        store.recordMissing(authorID: derekID, authorName: "Derek Thompson", domain: "theatlantic.com", now: baseDate)
        #expect(
            store.status(authorID: derekID, authorName: "Derek Thompson", domain: "theatlantic.com", now: baseDate.addingTimeInterval(300))
                == .negativeCacheHit
        )
        #expect(
            store.status(authorID: derekID, authorName: "Derek Thompson", domain: "theatlantic.com", now: baseDate.addingTimeInterval(601))
                == .miss
        )

        // Positive cache expires cleanly after 3600s and supports explicit invalidation
        store.store(url: annieURL, authorID: annieID, authorName: "Annie Lowrey", domain: "theatlantic.com", now: baseDate)
        #expect(
            store.status(authorID: annieID, authorName: "Annie Lowrey", domain: "theatlantic.com", now: baseDate.addingTimeInterval(1800))
                == .hit(annieURL)
        )
        #expect(
            store.status(authorID: annieID, authorName: "Annie Lowrey", domain: "theatlantic.com", now: baseDate.addingTimeInterval(3601))
                == .miss
        )

        store.store(url: annieURL, authorID: annieID, authorName: "Annie Lowrey", domain: "theatlantic.com", now: baseDate)
        store.invalidate(authorID: annieID, authorName: "Annie Lowrey", domain: "theatlantic.com")
        #expect(
            store.status(authorID: annieID, authorName: "Annie Lowrey", domain: "theatlantic.com", now: baseDate)
                == .miss
        )
    }

    @Test("Reopening the avatar cache discards only v1 entries and preserves verified v2 hits and misses")
    func avatarCacheUpgradePurgesLegacyPoisonedStore() throws {
        // Only the default store migrates. Keep all variants in one synchronous test that restores both keys.
        let defaults = UserDefaults.standard
        let legacyKey = "readerpod.author_avatar_cache.v1"
        let currentKey = AuthorAvatarCacheStore.defaultStorageKey
        let previousLegacy = defaults.object(forKey: legacyKey)
        let previousCurrent = defaults.object(forKey: currentKey)
        defer {
            defaults.set(previousLegacy, forKey: legacyKey)
            defaults.set(previousCurrent, forKey: currentKey)
        }

        let timestamp = 1_700_000_000
        let storedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let poisonedID = AuthorIdentityMatcher.deterministicAuthorID(domain: "theguardian.com", authorName: "Cache Repair Writer")
        let logo = try #require(URL(string: "https://cdn.example/publisher-logo.png"))
        let portrait = try #require(URL(string: "https://cdn.example/writer.jpg"))
        let missing = "__missing__@\(timestamp)"
        defaults.set([
            "author_id:verified": "__ts__@\(timestamp)|\(portrait.absoluteString)",
            "author_id:missing": missing
        ], forKey: currentKey)

        for poisoned in [logo.absoluteString, "__ts__@\(timestamp)|\(logo.absoluteString)"] {
            defaults.set([
                "author_id:\(poisonedID)": poisoned, "author_id:old-missing": missing,
                "author_id:verified": missing, "author_id:missing": poisoned
            ], forKey: legacyKey)
            let legacy = AuthorAvatarCacheStore(storageKey: legacyKey)
            try #require(legacy.status(authorID: poisonedID, now: storedAt) == .hit(logo))
            try #require(legacy.status(authorID: "old-missing", now: storedAt) == .negativeCacheHit)

            for age in [0.0, 300.0] {
                let now = storedAt.addingTimeInterval(age)
                let store = AuthorAvatarCacheStore()
                #expect(defaults.object(forKey: legacyKey) == nil)
                #expect(store.status(
                    authorID: poisonedID, authorName: "Cache Repair Writer", domain: "theguardian.com", now: now
                ) == .miss)
                #expect(store.status(authorID: "old-missing", now: now) == .miss)
                #expect(store.status(authorID: "verified", now: now) == .hit(portrait))
                #expect(store.status(authorID: "missing", now: now) == .negativeCacheHit)
            }
        }
    }

    @Test("AuthorBatchHydrationCoordinator deduplicates in-flight requests, honors negative cache, and bounds batch size")
    func batchHydrationCoordinatorDedupAndBounds() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let avatarStore = AuthorAvatarCacheStore(storageKey: nil, maxEntries: 100)
        let coordinator = AuthorBatchHydrationCoordinator(maxBatchSize: 2)

        let annie = AuthorBatchLookupItem(
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Annie Lowrey"),
            domain: "theatlantic.com",
            authorName: "Annie Lowrey"
        )
        let derek = AuthorBatchLookupItem(
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "theatlantic.com", authorName: "Derek Thompson"),
            domain: "theatlantic.com",
            authorName: "Derek Thompson"
        )
        let ezra = AuthorBatchLookupItem(
            authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "nytimes.com", authorName: "Ezra Klein"),
            domain: "nytimes.com",
            authorName: "Ezra Klein"
        )

        // First claim splits 3 unique items (plus duplicate Annie) into bounded chunks [2, 1]
        let firstClaim = coordinator.claimBatches(for: [annie, derek, ezra, annie], avatarStore: avatarStore, now: now)
        #expect(firstClaim.batches.count == 2)
        #expect(firstClaim.batches[0].count == 2)
        #expect(firstClaim.batches[1].count == 1)
        #expect(firstClaim.claimedKeys.count == 3)

        // Second concurrent claim while first is in-flight yields 0 batches (zero duplicate network calls!)
        let concurrentClaim = coordinator.claimBatches(for: [annie, derek, ezra], avatarStore: avatarStore, now: now)
        #expect(concurrentClaim.batches.isEmpty)

        // Decode realistic POST /v1/authors/batch payload where Annie has portrait, Derek has multi_author_publication, Ezra misses
        let responseJSON = """
        {
          "results": [
            {
              "key": "\(annie.key)",
              "author_id": "\(annie.authorID ?? "")",
              "found": true,
              "domain": "theatlantic.com",
              "display_name": "Annie Lowrey",
              "is_personal_site": false,
              "avatar_url": "https://api.readerpod.app/v1/authors/avatar/annie.jpg",
              "avatar_source": "json_ld_author_image",
              "feed_url": "https://www.theatlantic.com/feed/author/annie-lowrey/",
              "stale_while_revalidate": false,
              "cached_at": "2026-12-09T10:00:00Z"
            },
            {
              "key": "\(derek.key)",
              "author_id": "\(derek.authorID ?? "")",
              "found": true,
              "domain": "theatlantic.com",
              "display_name": "Derek Thompson",
              "is_personal_site": false,
              "avatar_url": "https://theatlantic.com/logo.png",
              "avatar_source": "multi_author_publication",
              "feed_url": null,
              "stale_while_revalidate": false,
              "cached_at": "2026-12-09T10:00:00Z"
            },
            {
              "key": "\(ezra.key)",
              "author_id": "\(ezra.authorID ?? "")",
              "found": false,
              "domain": "nytimes.com",
              "display_name": "Ezra Klein",
              "is_personal_site": false,
              "avatar_url": null,
              "avatar_source": "none",
              "feed_url": null,
              "stale_while_revalidate": false,
              "cached_at": null
            }
          ],
          "checked_count": 3,
          "hit_count": 2,
          "read_only": true
        }
        """
        let decoded = try JSONDecoder().decode(AuthorBatchLookupResponseDTO.self, from: Data(responseJSON.utf8))
        let hydrated = coordinator.apply(
            response: decoded,
            requestedItems: [annie, derek, ezra],
            avatarStore: avatarStore,
            now: now
        )
        coordinator.finish(keys: firstClaim.claimedKeys)

        #expect(hydrated == 1)
        #expect(coordinator.inFlightCount() == 0)
        #expect(avatarStore.url(authorID: annie.authorID, authorName: "Annie Lowrey", domain: "theatlantic.com", now: now)?.absoluteString == "https://api.readerpod.app/v1/authors/avatar/annie.jpg")
        // Derek's multi_author_publication URL MUST be rejected & negatively cached
        #expect(avatarStore.status(authorID: derek.authorID, authorName: "Derek Thompson", domain: "theatlantic.com", now: now) == .negativeCacheHit)
        #expect(avatarStore.status(authorID: ezra.authorID, authorName: "Ezra Klein", domain: "nytimes.com", now: now) == .negativeCacheHit)

        // Subsequent scroll / re-mount claims 0 network batches because Annie is positive-cached and Derek/Ezra are negative-cached!
        let nextScrollClaim = coordinator.claimBatches(for: [annie, derek, ezra], avatarStore: avatarStore, now: now.addingTimeInterval(60))
        #expect(nextScrollClaim.batches.isEmpty)
    }

    @Test("Signal-driven FollowedSourceKind inference and canonicalFeedID avoid hardcoded publication whitelists")
    func signalDrivenFollowedSourceKindInference() {
        #expect(
            AuthorIdentityMatcher.inferSourceKind(
                feedURL: "https://www.theatlantic.com/feed/author/annie-lowrey/",
                siteDomain: "theatlantic.com",
                title: "Annie Lowrey"
            ) == .writer
        )
        #expect(
            AuthorIdentityMatcher.inferSourceKind(
                feedURL: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/column/ezra-klein/rss.xml",
                siteDomain: "nytimes.com",
                title: "Ezra Klein"
            ) == .writer
        )
        #expect(
            AuthorIdentityMatcher.inferSourceKind(
                feedURL: "https://luttig.substack.com/feed",
                siteDomain: "luttig.substack.com",
                title: "John Luttig",
                authorID: AuthorIdentityMatcher.deterministicAuthorID(domain: "luttig.substack.com", authorName: "John Luttig")
            ) == .writer
        )
        #expect(
            AuthorIdentityMatcher.inferSourceKind(
                feedURL: "https://digest.beehiiv.com/feed",
                siteDomain: "digest.beehiiv.com",
                title: "Weekly Digest"
            ) == .newsletter
        )
        #expect(
            AuthorIdentityMatcher.inferSourceKind(
                feedURL: "https://sspai.com/feed",
                siteDomain: "sspai.com",
                title: "少数派"
            ) == .feed
        )

        let id1 = AuthorIdentityMatcher.canonicalFeedID(for: "https://www.sspai.com/feed/")
        let id2 = AuthorIdentityMatcher.canonicalFeedID(for: "https://sspai.com/feed")
        #expect(!id1.isEmpty)
        #expect(id1 == id2)
    }

    @Test("SourceAddStateMachine prevents duplicate stacked sheets and unifies Inbox/Following/Gmail flows")
    func sourceAddStateMachineGuaranteesSingleSheet() {
        var machine = SourceAddStateMachine()
        #expect(!machine.isPresenting)
        #expect(machine.activeSheetDepth == 0)

        // Direct 1-tap from Inbox +
        machine.presentAddSources(tab: .feedsAndWriters, from: .inboxToolbar)
        #expect(machine.isPresenting)
        #expect(machine.activeSheetDepth == 1)
        #expect(machine.activeRoute?.initialTab == .feedsAndWriters)
        #expect(machine.activeEntryPoint == .inboxToolbar)

        // Re-triggering from Following + updates route in place without stacking a second sheet
        machine.presentAddSources(tab: .newsletters, newsletterSubmode: .forwarding, from: .followingToolbar)
        #expect(machine.activeSheetDepth == 1)
        #expect(machine.activeRoute?.initialTab == .newsletters)
        #expect(machine.activeRoute?.newsletterSubmode == .forwarding)
        #expect(machine.activeRoute?.openGmailManagement == false)

        // Gmail connection states: disconnected opens setup tab, connected/expired opens Gmail management
        machine.presentGmailManagement(health: .disconnected, from: .inboxEmptyState)
        #expect(machine.activeRoute?.openGmailManagement == false)
        machine.presentGmailManagement(health: .sessionExpired, from: .inboxExpiredBanner)
        #expect(machine.activeRoute?.openGmailManagement == true)
        #expect(machine.activeSheetDepth == 1)

        // Dismiss clears cleanly
        machine.dismiss()
        #expect(!machine.isPresenting)
        #expect(machine.activeSheetDepth == 0)
    }

    @Test("InboxNewsletterDeduplicator gives precedence to authorized newsletter over unread public RSS item without clobbering Queue")
    func inboxNewsletterDeduplicatorPrecedence() {
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

        let publicInboxItem = InboxDedupCandidate(
            id: "rss-1",
            title: "The Economics of Agentic Software Engineering",
            sourceDomain: "stratechery.com",
            authors: ["Ben Thompson"],
            publishedAt: baseDate,
            isAuthorizedNewsletter: false,
            isUnreadInboxOnly: true
        )
        let incomingNewsletter = InboxDedupCandidate(
            id: "gmail-1",
            title: "[Stratechery] The Economics of Agentic Software Engineering",
            sourceDomain: "stratechery.com",
            authors: ["Ben Thompson"],
            publishedAt: baseDate.addingTimeInterval(1800),
            isAuthorizedNewsletter: true,
            isUnreadInboxOnly: true
        )

        // Authorized newsletter supersedes unread public Inbox duplicate
        #expect(
            InboxNewsletterDeduplicator.resolveIncomingNewsletter(incomingNewsletter, existingItems: [publicInboxItem])
                == .supersedePublicInboxItem(existingID: "rss-1")
        )

        // If user already moved the public copy to Queue (not unread Inbox-only), preserve user Queue item and skip dup
        let queuedPublicItem = InboxDedupCandidate(
            id: "rss-queued",
            title: "The Economics of Agentic Software Engineering",
            sourceDomain: "stratechery.com",
            authors: ["Ben Thompson"],
            publishedAt: baseDate,
            isAuthorizedNewsletter: false,
            isUnreadInboxOnly: false
        )
        #expect(
            InboxNewsletterDeduplicator.resolveIncomingNewsletter(incomingNewsletter, existingItems: [queuedPublicItem])
                == .skipAlreadyPresent(existingID: "rss-queued")
        )

        // Incoming public RSS post is skipped when authorized newsletter already exists
        #expect(
            InboxNewsletterDeduplicator.shouldSkipPublicFeedEntry(publicInboxItem, existingItems: [incomingNewsletter])
        )

        // Unrelated domain/author OR short generic title NEVER false-deduplicates
        let shortGenericA = InboxDedupCandidate(
            id: "g-short",
            title: "Weekly Note",
            sourceDomain: "example.com",
            authors: ["Ben Thompson"],
            publishedAt: baseDate,
            isAuthorizedNewsletter: true,
            isUnreadInboxOnly: true
        )
        let shortGenericB = InboxDedupCandidate(
            id: "r-short",
            title: "Weekly Note",
            sourceDomain: "example.com",
            authors: ["Ben Thompson"],
            publishedAt: baseDate,
            isAuthorizedNewsletter: false,
            isUnreadInboxOnly: true
        )
        #expect(!InboxNewsletterDeduplicator.isSameIssue(newsletter: shortGenericA, publicArticle: shortGenericB))

        // Out-of-window (> 7 days) never false-deduplicates
        let oldPublic = InboxDedupCandidate(
            id: "rss-old",
            title: "The Economics of Agentic Software Engineering",
            sourceDomain: "stratechery.com",
            authors: ["Ben Thompson"],
            publishedAt: baseDate.addingTimeInterval(-10 * 24 * 60 * 60),
            isAuthorizedNewsletter: false,
            isUnreadInboxOnly: true
        )
        #expect(!InboxNewsletterDeduplicator.isSameIssue(newsletter: incomingNewsletter, publicArticle: oldPublic))
    }
}
