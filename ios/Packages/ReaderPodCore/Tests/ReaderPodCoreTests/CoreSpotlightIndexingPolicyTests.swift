import Foundation
import ReaderPodCore
import Testing

@Suite("Core Spotlight Indexing Policy & Privacy Tests (ADR-0051 / Issue #51)")
struct CoreSpotlightIndexingPolicyTests {

    private static func makeCandidate(
        id: String = "item-1",
        articleID: String = "art-1",
        title: String = "How Durable Knowledge Workflows Scale",
        authors: [String] = ["Ada Lovelace"],
        sourceDomain: String = "example.org",
        canonicalURL: String = "https://example.org/essays/durable-workflows",
        sourceType: SourceType = .web,
        tags: [String] = ["systems", "reading"],
        summary: String = "A concise summary of durable local-first reading workflows.",
        snippet: String = "",
        accessState: AccessState = .publicFull,
        importStatus: ImportStatus = .ready,
        savedVia: SavedVia = .manual,
        isDeleted: Bool = false,
        isRevoked: Bool = false,
        isPrivateNewsletter: Bool = false,
        isPrivateLocalDocument: Bool = false
    ) -> SpotlightArticleCandidate {
        SpotlightArticleCandidate(
            id: id,
            articleID: articleID,
            title: title,
            authors: authors,
            sourceDomain: sourceDomain,
            canonicalURL: canonicalURL,
            sourceType: sourceType,
            tags: tags,
            summary: summary,
            snippet: snippet,
            accessState: accessState,
            importStatus: importStatus,
            savedVia: savedVia,
            publishedAt: Date(timeIntervalSince1970: 1_765_000_000),
            savedAt: Date(timeIntervalSince1970: 1_765_000_500),
            updatedAt: Date(timeIntervalSince1970: 1_765_000_900),
            isDeleted: isDeleted,
            isRevoked: isRevoked,
            isPrivateNewsletter: isPrivateNewsletter,
            isPrivateLocalDocument: isPrivateLocalDocument
        )
    }

    // MARK: - 1. Fail-Closed Opt-In Defaults & Per-Zone Privacy Filtering

    @Test("Defaults are fail-closed: Spotlight indexing OFF and private newsletters/docs OFF")
    func defaultsAreFailClosed() {
        let defaults = SpotlightPrivacySettings()
        #expect(defaults.isSpotlightIndexingEnabled == false)
        #expect(defaults.includePrivateNewslettersAndDocs == false)

        let policy = CoreSpotlightIndexingPolicy(settings: defaults)
        let decision = policy.evaluate(
            Self.makeCandidate(),
            accountID: "user_2abcXYZ",
            isAuthorized: true
        )
        #expect(decision == .excluded(.spotlightDisabled))
    }

    @Test("Private newsletters and local documents stay excluded unless explicitly opted in")
    func privateNewslettersAndLocalDocsExcludedByDefault() {
        let standardOnlyPolicy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: false
            )
        )

        let gmailItem = Self.makeCandidate(
            id: "gmail-991",
            articleID: "gmail-991",
            title: "Private Investor Update",
            sourceDomain: "sender@private-fund.example",
            canonicalURL: "readerpod-mail://gmail/991"
        )
        let forwardedItem = Self.makeCandidate(
            id: "fwd-442",
            articleID: "fwd-442",
            title: "Forwarded Internal Memo",
            canonicalURL: "readerpod-mail://forwarding/442"
        )
        let localPDF = Self.makeCandidate(
            id: "pdf-10",
            articleID: "pdf-10",
            title: "Q4 Confidential Plan.pdf",
            sourceDomain: "local-pdf",
            canonicalURL: "readerpod://local-pdf/q4-plan.pdf"
        )
        let localEPUB = Self.makeCandidate(
            id: "epub-20",
            articleID: "epub-20",
            title: "Private Manuscript",
            sourceDomain: "local",
            canonicalURL: "readerpod://local/epub/manuscript.epub"
        )
        let p1HostedEPUB = Self.makeCandidate(
            id: "p1-epub-1",
            articleID: "p1-epub-1",
            title: "P1 Imported Book",
            sourceDomain: "epub.local",
            canonicalURL: "https://local.getreaderpod.app/p1-epub-1",
            tags: ["epub", "p1-import"]
        )
        let localParserVariants: [(String, String)] = [
            ("local.pdf", "https://local.getreaderpod.app/doc-pdf"),
            ("local.text", "https://local.getreaderpod.app/doc-txt"),
            ("local.markdown", "https://local.getreaderpod.app/doc-md"),
            ("local.html", "https://local.getreaderpod.app/doc-html"),
            ("local.epub", "https://local.getreaderpod.app/doc-epub"),
            ("pdf.local", "https://local.getreaderpod.app/doc-p1-pdf")
        ]
        let publicWeb = Self.makeCandidate(
            id: "web-1",
            articleID: "web-1",
            title: "Public Longform Essay"
        )

        #expect(standardOnlyPolicy.evaluate(gmailItem, accountID: "acct-A", isAuthorized: true) == .excluded(.privateNewsletterOptOut))
        #expect(standardOnlyPolicy.evaluate(forwardedItem, accountID: "acct-A", isAuthorized: true) == .excluded(.privateNewsletterOptOut))
        #expect(standardOnlyPolicy.evaluate(localPDF, accountID: "acct-A", isAuthorized: true) == .excluded(.privateLocalDocumentOptOut))
        #expect(standardOnlyPolicy.evaluate(localEPUB, accountID: "acct-A", isAuthorized: true) == .excluded(.privateLocalDocumentOptOut))
        #expect(standardOnlyPolicy.evaluate(p1HostedEPUB, accountID: "acct-A", isAuthorized: true) == .excluded(.privateLocalDocumentOptOut))
        for kind in [SourceType.pdf, .epub] {
            let ownedFile = Self.makeCandidate(
                sourceDomain: "local-document",
                canonicalURL: "document://\(kind.rawValue)/3c84af11-2b4b-4d4c-b95c-76ac666ba584",
                sourceType: kind, tags: [], accessState: .authorizedFull, savedVia: .fileImport
            )
            #expect(CoreSpotlightIndexingPolicy.classifyZone(for: ownedFile) == .privateLocalDocument)
            #expect(standardOnlyPolicy.evaluate(ownedFile, accountID: "acct-A", isAuthorized: true)
                == .excluded(.privateLocalDocumentOptOut))
        }
        for (domain, url) in localParserVariants {
            let localDoc = Self.makeCandidate(
                id: "doc-\(domain)",
                articleID: "doc-\(domain)",
                title: "Imported \(domain)",
                sourceDomain: domain,
                canonicalURL: url
            )
            #expect(
                standardOnlyPolicy.evaluate(localDoc, accountID: "acct-A", isAuthorized: true) == .excluded(.privateLocalDocumentOptOut),
                "Expected local import domain '\(domain)' to be classified as privateLocalDocument"
            )
        }

        if case .eligible(let doc) = standardOnlyPolicy.evaluate(publicWeb, accountID: "acct-A", isAuthorized: true) {
            #expect(doc.zone == .standardLibraryArticle)
            #expect(doc.uniqueIdentifier == "article:web-1")
            #expect(doc.deepLinkURL.absoluteString == "readerpod://article/web-1")
        } else {
            Issue.record("Expected standard public web article to be eligible when Spotlight is enabled")
        }

        // When user explicitly opts into private content, items become eligible with sanitized metadata & 500-char snippet cap.
        let includePrivatePolicy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: true
            )
        )
        let longPrivateBody = String(repeating: "Confidential newsletter sentence. ", count: 60)
        let optedInGmail = Self.makeCandidate(
            id: "gmail-991",
            articleID: "gmail-991",
            title: "Private Investor Update",
            authors: ["Jane Doe", "secret@private-fund.example"],
            sourceDomain: "sender@private-fund.example",
            canonicalURL: "readerpod-mail://gmail/991",
            summary: "",
            snippet: longPrivateBody
        )
        if case .eligible(let doc) = includePrivatePolicy.evaluate(optedInGmail, accountID: "acct-A", isAuthorized: true) {
            #expect(doc.zone == .privateNewsletter)
            #expect(doc.contentKind == .newsletter)
            #expect(doc.snippet.count <= includePrivatePolicy.limits.maxSnippetLength)
            #expect(doc.snippet.count == 500)
            #expect(doc.snippet.hasSuffix("…"))
            // Raw email addresses must never leak into sourceDomain, authors, or keywords.
            #expect(doc.sourceDomain == "private-fund.example")
            #expect(!doc.sourceDomain.contains("@"))
            #expect(doc.authors == ["Jane Doe"])
            #expect(!doc.keywords.contains(where: { $0.contains("@") }))
        } else {
            Issue.record("Expected private newsletter to be eligible when includePrivateNewslettersAndDocs is true")
        }
    }

    @Test("Never indexes paywall previews, failed/partial extractions, unready imports, poisoned login walls, deleted, or revoked items")
    func excludesPaywalledFailedUnreadyDeletedAndRevokedItems() {
        let policy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: true
            )
        )

        let restrictedStates: [AccessState] = [.paywallPreview, .partialExtraction, .fetchFailed, .unsupportedFormat]
        for state in restrictedStates {
            let decision = policy.evaluate(
                Self.makeCandidate(accessState: state),
                accountID: "acct-A",
                isAuthorized: true
            )
            #expect(decision == .excluded(.restrictedAccessState), "AccessState \(state.rawValue) must be excluded")
        }

        let unreadyStatuses: [ImportStatus] = [.queued, .processing, .fallback, .failed]
        for status in unreadyStatuses {
            let decision = policy.evaluate(
                Self.makeCandidate(importStatus: status),
                accountID: "acct-A",
                isAuthorized: true
            )
            #expect(decision == .excluded(.unreadyImportStatus), "ImportStatus \(status.rawValue) must be excluded")
        }

        #expect(policy.evaluate(Self.makeCandidate(isDeleted: true), accountID: "acct-A", isAuthorized: true) == .excluded(.deletedItem))
        #expect(policy.evaluate(Self.makeCandidate(isRevoked: true), accountID: "acct-A", isAuthorized: true) == .excluded(.revokedAccess))
        #expect(policy.evaluate(Self.makeCandidate(title: "   \n  "), accountID: "acct-A", isAuthorized: true) == .excluded(.emptyTitle))
        #expect(policy.evaluate(Self.makeCandidate(id: "", articleID: ""), accountID: "acct-A", isAuthorized: true) == .excluded(.emptyCanonicalID))
        #expect(policy.evaluate(Self.makeCandidate(), accountID: "acct-A", isAuthorized: false) == .excluded(.unauthenticated))
        #expect(policy.evaluate(Self.makeCandidate(), accountID: nil, isAuthorized: true) == .excluded(.missingAccountIdentity))

        let poisonedGmail = Self.makeCandidate(
            id: "gmail-poison",
            articleID: "gmail-poison",
            title: "Gmail",
            sourceDomain: "accounts.google.com",
            canonicalURL: "https://accounts.google.com/ServiceLogin",
            summary: "Sign in to continue to Gmail"
        )
        #expect(policy.evaluate(poisonedGmail, accountID: "acct-A", isAuthorized: true) == .excluded(.poisonedLoginPlaceholder))
    }

    // MARK: - 2. Account-Scoped Opaque Domain Identifier (Zero Raw PII)

    @Test("Account-scoped domain identifier uses opaque SHA-256 prefix with zero raw email or user ID")
    func opaqueAccountDomainIdentifierContainsZeroPII() throws {
        let email = "alice.reader@example.com"
        let clerkUserID = "user_2xK9pLmN012345"

        let domainA = try #require(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: email))
        let domainASameCaseInsensitive = try #require(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "  ALICE.READER@EXAMPLE.COM "))
        let domainB = try #require(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: clerkUserID))

        #expect(domainA.hasPrefix("app.readerpod.spotlight."))
        #expect(domainA == domainASameCaseInsensitive)
        #expect(domainA != domainB)
        #expect(domainA.count == "app.readerpod.spotlight.".count + CoreSpotlightIndexingPolicy.accountHashHexLength)
        #expect(!domainA.localizedCaseInsensitiveContains("alice"))
        #expect(!domainA.localizedCaseInsensitiveContains("example.com"))
        #expect(!domainB.localizedCaseInsensitiveContains(clerkUserID))
        #expect(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: nil) == nil)
        #expect(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "   ") == nil)
    }

    // MARK: - 3. Deterministic Identifiers, Deep Links & Authorization Verification

    @Test("Deterministic item identifiers and readerpod://article/<id> deep links reject path traversal")
    func identifiersAndDeepLinksRoundTripAndRejectTraversal() throws {
        let canonicalID = "art_2026-12-09_abc"
        let itemID = try #require(CoreSpotlightIndexingPolicy.itemIdentifier(for: canonicalID))
        #expect(itemID == "article:art_2026-12-09_abc")
        #expect(CoreSpotlightIndexingPolicy.canonicalArticleID(fromSpotlightIdentifier: itemID) == canonicalID)

        let url = try #require(CoreSpotlightIndexingPolicy.deepLinkURL(forArticleID: canonicalID))
        #expect(url.absoluteString == "readerpod://article/art_2026-12-09_abc")
        #expect(CoreSpotlightIndexingPolicy.articleID(fromDeepLinkURL: url) == canonicalID)

        // Malformed / traversal identifiers & URLs must fail closed.
        let unsafeIDs = ["", "   ", ".", "..", "../secret", "a/b", "a\\b", "art?token=1", "art#frag", "line\nbreak"]
        for unsafe in unsafeIDs {
            #expect(CoreSpotlightIndexingPolicy.itemIdentifier(for: unsafe) == nil)
            #expect(CoreSpotlightIndexingPolicy.deepLinkURL(forArticleID: unsafe) == nil)
        }

        let invalidURLs = [
            "https://example.com/article/123",
            "readerpod://save?url=https://example.com",
            "readerpod://oauth/gmail",
            "readerpod://article/",
            "readerpod://article/a/b",
            "readerpod://article/..%2Fsecret",
            "readerpod://article/%2e%2e"
        ]
        for raw in invalidURLs {
            if let parsed = URL(string: raw) {
                #expect(CoreSpotlightIndexingPolicy.articleID(fromDeepLinkURL: parsed) == nil, "URL \(raw) must be rejected")
            }
        }
    }

    @Test("canOpenSpotlightItem enforces authentication, active account domain match, and library membership")
    func authorizationVerifierEnforcesAccountAndOwnershipBoundaries() throws {
        let policy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true)
        )
        let accountADomain = try #require(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-A"))
        let accountBDomain = try #require(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-B"))

        // Authorized owner opening valid article -> allow
        #expect(
            policy.canOpenSpotlightItem(
                identifier: "article:art-42",
                currentAccountID: "acct-A",
                isAuthorized: true,
                indexedDomainIdentifier: accountADomain,
                authorizedArticleIDs: ["art-42", "art-99"]
            ) == true
        )

        // Signed out -> deny
        #expect(
            policy.evaluateOpenRequest(
                identifier: "article:art-42",
                currentAccountID: "acct-A",
                isAuthorized: false
            ) == .deny(.unauthenticated)
        )

        // Missing account ID -> deny
        #expect(
            policy.evaluateOpenRequest(
                identifier: "article:art-42",
                currentAccountID: nil,
                isAuthorized: true
            ) == .deny(.missingAccountIdentity)
        )

        // Cross-account mismatch (Account B active, Spotlight domain belongs to Account A) -> deny
        #expect(
            policy.evaluateOpenRequest(
                identifier: "article:art-42",
                currentAccountID: "acct-B",
                isAuthorized: true,
                indexedDomainIdentifier: accountADomain
            ) == .deny(.accountMismatch)
        )

        // Deleted / revoked / missing article not in Account B's library -> deny
        #expect(
            policy.evaluateOpenRequest(
                identifier: "article:art-42",
                currentAccountID: "acct-B",
                isAuthorized: true,
                indexedDomainIdentifier: accountBDomain,
                authorizedArticleIDs: ["art-other"]
            ) == .deny(.articleNotAuthorizedOrMissing)
        )

        // Deep-link URL evaluation shares identical authorization guard
        let deepLink = try #require(CoreSpotlightIndexingPolicy.deepLinkURL(forArticleID: "art-42"))
        #expect(
            policy.evaluateDeepLinkURL(
                deepLink,
                currentAccountID: "acct-A",
                isAuthorized: true,
                indexedDomainIdentifier: accountADomain,
                authorizedArticleIDs: ["art-42"]
            ) == .allow(articleID: "art-42", deepLinkURL: deepLink)
        )
        #expect(
            policy.evaluateDeepLinkURL(
                deepLink,
                currentAccountID: "acct-B",
                isAuthorized: true,
                indexedDomainIdentifier: accountADomain
            ) == .deny(.accountMismatch)
        )
    }

    // MARK: - 4. Bounded Batch Chunking (#30 Performance Budget)

    @Test("Bounded batch chunker enforces max 50 items per batch and deduplicates IDs on large libraries")
    func boundedBatchChunkerHandlesLargeLibrariesAndDeduplicates() {
        let policy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true),
            limits: SpotlightIndexingLimits(maxBatchSize: 50, maxTotalIndexedItems: 1_000, maxSnippetLength: 500)
        )

        // 125 unique articles + 10 duplicate IDs -> 125 deduplicated -> batches of [50, 50, 25]
        var candidates: [SpotlightArticleCandidate] = (0..<125).map { idx in
            Self.makeCandidate(
                id: "item-\(idx)",
                articleID: "art-\(idx)",
                title: "Essay #\(idx)",
                summary: String(repeating: "Word ", count: 200) // > 500 chars
            )
        }
        for idx in 0..<10 {
            candidates.append(
                Self.makeCandidate(
                    id: "item-\(idx)",
                    articleID: "art-\(idx)",
                    title: "Updated Essay #\(idx)"
                )
            )
        }

        let plan = policy.plan(
            for: .fullLibraryReindex(
                candidates: candidates,
                accountID: "acct-perf",
                isAuthorized: true
            )
        )

        #expect(plan.shouldDeleteAll == true)
        #expect(plan.upsertBatches.map(\.count) == [50, 50, 25])
        #expect(plan.totalUpsertCount == 125)
        for batch in plan.upsertBatches {
            #expect(batch.count <= 50)
            for doc in batch {
                #expect(doc.snippet.count <= 500)
            }
        }
        // Last-write-wins deduplication preserved updated title for art-0
        let allDocs = plan.upsertBatches.flatMap { $0 }
        let updatedZero = allDocs.first { $0.articleID == "art-0" }
        #expect(updatedZero?.title == "Updated Essay #0")
    }

    // MARK: - 5. Revocation & Lifecycle Deletion Plan Matrix

    @Test("Lifecycle plan generator emits guaranteed cleanup for opt-out, sign-out, account switch, delete, cache clear, revocation, and access downgrade")
    func lifecyclePlanGeneratorCoversAllRevocationPaths() throws {
        let enabledPolicy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: false
            )
        )
        let domainA = try #require(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-A"))

        // 1. Opt-out toggle -> full wipe
        let optOutPlan = enabledPolicy.plan(for: .optOutToggled)
        #expect(optOutPlan.shouldDeleteAll == true)
        #expect(optOutPlan.upsertBatches.isEmpty)

        // 2. Private content opt-out -> targeted deletion of private IDs
        let privateOptOutPlan = enabledPolicy.plan(for: .privateContentOptOut(privateItemIDs: ["gmail-1", "pdf-2", "gmail-1", ""]))
        #expect(privateOptOutPlan.shouldDeleteAll == false)
        #expect(privateOptOutPlan.itemIdentifiersToDelete == ["article:gmail-1", "article:pdf-2"])

        // 3. Sign-out & Account deletion -> full wipe + previous domain deletion
        let signOutPlan = enabledPolicy.plan(for: .signOut(previousAccountID: "acct-A"))
        #expect(signOutPlan.shouldDeleteAll == true)
        #expect(signOutPlan.domainIdentifiersToDelete == [domainA])
        #expect(signOutPlan.upsertBatches.isEmpty)

        let erasurePlan = enabledPolicy.plan(for: .accountDeletion(previousAccountID: "acct-A"))
        #expect(erasurePlan.shouldDeleteAll == true)
        #expect(erasurePlan.domainIdentifiersToDelete == [domainA])

        // 4. Account switch A -> B -> wipes A and indexes only B's eligible standard articles
        let bPublic = Self.makeCandidate(id: "b-1", articleID: "b-1", title: "Account B Public Article")
        let bPrivate = Self.makeCandidate(
            id: "gmail-b",
            articleID: "gmail-b",
            title: "Account B Private Newsletter",
            canonicalURL: "readerpod-mail://gmail/b"
        )
        let switchPlan = enabledPolicy.plan(
            for: .accountSwitch(
                previousAccountID: "acct-A",
                newAccountID: "acct-B",
                isAuthorized: true,
                newCandidates: [bPublic, bPrivate]
            )
        )
        #expect(switchPlan.shouldDeleteAll == true)
        #expect(switchPlan.domainIdentifiersToDelete == [domainA])
        #expect(switchPlan.totalUpsertCount == 1)
        #expect(switchPlan.upsertBatches.first?.first?.articleID == "b-1")
        #expect(switchPlan.upsertBatches.first?.first?.domainIdentifier != domainA)
        #expect(switchPlan.exclusionCounts[.privateNewsletterOptOut] == 1)

        // 5. Single & bulk article delete
        let singleDelete = enabledPolicy.plan(for: .articleDeleted(canonicalID: "art-77"))
        #expect(singleDelete.itemIdentifiersToDelete == ["article:art-77"])
        let bulkDelete = enabledPolicy.plan(for: .articlesBulkDeleted(canonicalIDs: ["art-1", "art-2", "art-1"]))
        #expect(bulkDelete.itemIdentifiersToDelete == ["article:art-1", "article:art-2"])

        // 6. Cache clear -> full wipe (no rebuild when rebuildCandidates omitted)
        let cacheClearPlan = enabledPolicy.plan(for: .cacheCleared(activeAccountID: "acct-A", isAuthorized: true))
        #expect(cacheClearPlan.shouldDeleteAll == true)
        #expect(cacheClearPlan.upsertBatches.isEmpty)

        // 7. Entitlement revocation -> targeted item deletion and optional account domain purge
        let revokeItems = enabledPolicy.plan(for: .entitlementRevoked(affectedCanonicalIDs: ["art-paid-1"]))
        #expect(revokeItems.itemIdentifiersToDelete == ["article:art-paid-1"])
        #expect(revokeItems.shouldDeleteAll == false)

        let revokeDomain = enabledPolicy.plan(
            for: .entitlementRevoked(
                affectedCanonicalIDs: [],
                clearEntireAccountDomain: true,
                accountID: "acct-A"
            )
        )
        #expect(revokeDomain.domainIdentifiersToDelete == [domainA])

        // 8. Metadata update: eligible update upserts; access downgrade to paywall auto-deletes!
        let eligibleUpdate = enabledPolicy.plan(
            for: .articleUpdated(
                candidate: Self.makeCandidate(articleID: "art-88", title: "Renamed Essay"),
                accountID: "acct-A",
                isAuthorized: true
            )
        )
        #expect(eligibleUpdate.totalUpsertCount == 1)
        #expect(eligibleUpdate.itemIdentifiersToDelete.isEmpty)

        let downgradedUpdate = enabledPolicy.plan(
            for: .articleUpdated(
                candidate: Self.makeCandidate(articleID: "art-88", accessState: .paywallPreview),
                accountID: "acct-A",
                isAuthorized: true
            )
        )
        #expect(downgradedUpdate.totalUpsertCount == 0)
        #expect(downgradedUpdate.itemIdentifiersToDelete == ["article:art-88"])
        #expect(downgradedUpdate.exclusionCounts[.restrictedAccessState] == 1)
    }

    // MARK: - 6. GRDB LocalLibraryRecord Adapter & TSan Concurrency Verification

    @Test("LocalLibraryRecord adapter fails closed on unknown accessState/importStatus and preserves GRDB FTS5")
    func localRecordAdapterAndFTS5Preservation() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)

        let validRecord = LocalLibraryRecord(
            id: "rec-1",
            articleID: "art-fts-1",
            sourceType: "web",
            canonicalURL: "https://example.org/fts5",
            sourceDomain: "example.org",
            title: "SQLite FTS5 Remains Primary In-App Search",
            authorsText: "Alan Kay, Adele Goldberg",
            tagsText: "sqlite search",
            note: "Must never be replaced by Core Spotlight",
            accessState: "public_full",
            importStatus: "ready",
            cachedContentText: "Offline full-text search remains instantaneous in GRDB."
        )
        try store.upsert(validRecord)

        // Verify GRDB FTS5 search remains 100% functional
        let hits = try store.searchOffline(query: "SQLite")
        #expect(hits.map(\.id) == ["rec-1"])

        let policy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true)
        )
        let candidate = SpotlightArticleCandidate(record: validRecord)
        if case .eligible(let doc) = policy.evaluate(candidate, accountID: "acct-fts", isAuthorized: true) {
            #expect(doc.articleID == "art-fts-1")
            #expect(doc.authors == ["Alan Kay", "Adele Goldberg"])
            #expect(doc.snippet.contains("Must never be replaced"))
        } else {
            Issue.record("Expected valid LocalLibraryRecord to be eligible")
        }

        // Corrupted / unknown accessState in DB must fail closed
        let corruptedRecord = LocalLibraryRecord(
            id: "rec-bad",
            articleID: "art-bad",
            canonicalURL: "https://example.org/corrupted",
            title: "Unknown Access",
            accessState: "unknown_future_state",
            importStatus: "ready"
        )
        let badCandidate = SpotlightArticleCandidate(record: corruptedRecord)
        #expect(policy.evaluate(badCandidate, accountID: "acct-fts", isAuthorized: true) == .excluded(.restrictedAccessState))
    }

    @Test("Policy engine is Sendable and data-race free under concurrent task group execution (TSan)")
    func concurrentPolicyEvaluationsAreDataRaceFree() async {
        let policy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: false
            )
        )

        let eligibleCount = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var localEligible = 0
                    for idx in 0..<40 {
                        let isPrivate = (idx % 4 == 0)
                        let candidate = Self.makeCandidate(
                            id: "w\(worker)-\(idx)",
                            articleID: "w\(worker)-\(idx)",
                            title: "Concurrent Article \(worker)-\(idx)",
                            canonicalURL: isPrivate
                                ? "readerpod-mail://gmail/\(worker)-\(idx)"
                                : "https://example.org/p/\(worker)/\(idx)"
                        )
                        if case .eligible = policy.evaluate(
                            candidate,
                            accountID: "acct-worker-\(worker)",
                            isAuthorized: true
                        ) {
                            localEligible += 1
                        }
                    }
                    return localEligible
                }
            }
            var total = 0
            for await count in group {
                total += count
            }
            return total
        }

        // 8 workers * 30 non-private articles each = 240 eligible
        #expect(eligibleCount == 240)
    }
}
