import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

@Suite("Specs 002–007 Core Models, Validators & GRDB v2 Migration Tests")
struct Specs002To007CoreTests {

    // MARK: - Spec 002: Discover Models

    @Test("DiscoverSection, DiscoverCard, and DiscoverReasonLabel encode/decode OpenAPI snake_case fields")
    func discoverModelsRoundTrip() throws {
        let published = Date(timeIntervalSince1970: 1_765_000_000)
        let cards = [
            DiscoverCard(
                catalogItemID: "cat-1",
                articleID: "art-1",
                canonicalURL: "https://paulgraham.com/greatwork.html",
                title: "How to Do Great Work",
                summary: "Practical principles for choosing and pursuing ambitious work.",
                translatedTitle: "如何做出伟大的工作",
                translatedSummary: "选择和追求有野心工作的实用原则。",
                translationDisclosure: "Machine translated from en",
                authors: [DiscoverAuthor(name: "Paul Graham", slug: "paul-graham")],
                sourceName: "Paul Graham Essays",
                sourceDomain: "paulgraham.com",
                detectedLanguage: "en",
                topics: ["essays", "craft"],
                readingTimeMinutes: 28,
                publishedAt: published,
                reason: .editorialPick,
                isSaved: false
            ),
            DiscoverCard(
                catalogItemID: "cat-2",
                articleID: "art-2",
                canonicalURL: "https://example.com/hn-story",
                title: "Memory Wall in Modern Inference",
                summary: "Why bandwidth dominates latency.",
                sourceName: "Systems Blog",
                sourceDomain: "example.com",
                publishedAt: published,
                reason: .externalTrending(source: "Hacker News"),
                isSaved: true
            ),
            DiscoverCard(
                catalogItemID: "cat-3",
                articleID: "art-3",
                canonicalURL: "https://example.com/follow-up",
                title: "Cache-Aware Transformers",
                summary: "Companion piece on KV-cache locality.",
                sourceName: "ML Notes",
                sourceDomain: "example.com",
                publishedAt: published,
                reason: .becauseYouRead(articleTitle: "Memory Wall", anchorArticleID: "art-2"),
                isSaved: false
            )
        ]

        let section = DiscoverSection(
            sectionKey: .topPicks,
            title: "Top Picks",
            subtitle: "Curated by editors",
            layout: .carouselHero,
            hasMore: true,
            cards: cards
        )
        let feed = DiscoverFeedResponse(
            personalizationState: .coldStartAnonymous,
            generatedAt: published,
            sections: [section]
        )

        let encoder = ReaderPodAPIClient.makeEncoder()
        let decoder = ReaderPodAPIClient.makeDecoder()
        let data = try encoder.encode(feed)
        let decoded = try decoder.decode(DiscoverFeedResponse.self, from: data)

        #expect(decoded == feed)
        #expect(decoded.sections.first?.cards[0].reason.label == "Editorial Pick")
        #expect(decoded.sections.first?.cards[1].reason.isExternalSignal == true)
        #expect(decoded.sections.first?.cards[1].reason.label == "External Trending · Hacker News")
        #expect(decoded.sections.first?.cards[2].reason.anchorArticleID == "art-2")
    }

    @Test("DiscoverCard decodes Discover V2 nullable published_at, empty summary, and podcast_episode fields")
    func discoverV2CardContractDecoding() throws {
        let json = """
        {
          "catalog_item_id": "cat-pod-1",
          "article_id": "art-pod-1",
          "canonical_url": "https://podcasts.apple.com/us/podcast/id123?i=9001",
          "title": "Inside Modern Compilers",
          "summary": "",
          "translated_title": null,
          "translated_summary": null,
          "translation_disclosure": null,
          "authors": [{"name": "Systems Cast", "slug": "systems-cast"}],
          "source_name": "Apple Podcasts Top Episodes",
          "source_domain": "podcasts.apple.com",
          "cover_image_url": null,
          "detected_language": "en",
          "topics": ["software-engineering"],
          "reading_time_minutes": 42,
          "published_at": null,
          "content_kind": "podcast_episode",
          "audio_enclosure_url": "https://cdn.example.org/episodes/9001.mp3",
          "duration_seconds": 2520,
          "reason": {
            "reason_type": "topic_match",
            "label": "Matches your interest in software-engineering",
            "is_external_signal": false,
            "anchor_article_id": null
          },
          "is_saved": false
        }
        """.data(using: .utf8)!

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(DiscoverCard.self, from: json)
        #expect(decoded.publishedAt == nil)
        #expect(decoded.summary == "")
        #expect(decoded.translatedTitle == nil)
        #expect(decoded.contentKind == "podcast_episode")
        #expect(decoded.audioEnclosureURL == "https://cdn.example.org/episodes/9001.mp3")
        #expect(decoded.durationSeconds == 2520)
    }

    @Test("All iOS Discover surfaces route open/save/dismiss canonically with 600s TTL and zero half-wired viewport headers")
    func discoverWholeFamilyWiringAndTTLContractGuard() throws {
        let iosDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ReaderPodCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ReaderPodCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
        let appDir = iosDir.appendingPathComponent("Apps/ReaderPodApp")

        let discoverViewSrc = try String(
            contentsOf: appDir.appendingPathComponent("SharedUI/DiscoverView.swift"),
            encoding: .utf8
        )
        let readerBodySrc = try String(
            contentsOf: appDir.appendingPathComponent("Features/Reader/ArticleReaderView+BodyCompleteness.swift"),
            encoding: .utf8
        )
        let readerSupportSrc = try String(
            contentsOf: appDir.appendingPathComponent("Features/Reader/ReaderSupportViews.swift"),
            encoding: .utf8
        )
        let serviceSrc = try String(
            contentsOf: appDir.appendingPathComponent("Services/LiveDiscoverService.swift"),
            encoding: .utf8
        )

        #expect(discoverViewSrc.contains("store.openDiscoverCardPreview("))
        #expect(readerBodySrc.contains("store.openDiscoverCardPreview("))
        #expect(readerSupportSrc.contains("store.openDiscoverCardPreview("))
        #expect(discoverViewSrc.contains("store.refreshDiscoverIfStale()"))
        #expect(discoverViewSrc.contains("@Environment(\\.scenePhase)"))
        #expect(discoverViewSrc.contains("discoverTabReselectionRevision"))
        #expect(serviceSrc.contains("cacheTTLSeconds: TimeInterval = 10 * 60"))
        #expect(!serviceSrc.contains("X-ReaderPod-Discover-Viewport"))
        #expect(!discoverViewSrc.contains("X-ReaderPod-Discover-Viewport"))
    }

    // MARK: - Spec 003: Translation Models

    @Test("TranslatedBlock preserves exact canonical locatorID and ReadingDisplayMode raw values")
    func translationModelsPreserveLocatorID() throws {
        let locator = LocatorBuilder.blockLocator(position: 0, plainText: "Hello World")
        let block = TranslatedBlock(
            locatorID: locator,
            segmentIndex: 0,
            status: .completed,
            isPassthrough: false,
            translatedText: "你好，世界",
            translatedRichSpans: [
                TranslatedRichSpan(start: 0, end: 2, kind: .bold)
            ]
        )
        let payload = ArticleTranslationPayload(
            articleID: "art-1",
            contentVersion: 1,
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            status: .completed,
            completedSegments: 1,
            totalSegments: 1,
            disclosureLabel: "Machine translated from en",
            blocks: [block]
        )

        let data = try ReaderPodAPIClient.makeEncoder().encode(payload)
        let decoded = try ReaderPodAPIClient.makeDecoder().decode(ArticleTranslationPayload.self, from: data)

        #expect(decoded == payload)
        #expect(decoded.blocks.first?.locatorID == locator)
        #expect(ReadingDisplayMode.fullTranslation.rawValue == "full_translation")
        #expect(ReadingDisplayMode.bilingual.rawValue == "bilingual")
        #expect(TranslationStatus.partialFailed.rawValue == "partial_failed")
    }

    // MARK: - Spec 004: Audio & Notebook Models

    @Test("AudioTrackMetadata resolves bidirectional locatorID <-> timestamp cues and supports ReaderTheme & AudioLanguageMode")
    func audioAndNotebookModels() throws {
        let loc0 = LocatorBuilder.blockLocator(position: 0, plainText: "First paragraph.")
        let loc1 = LocatorBuilder.blockLocator(position: 1, plainText: "Second paragraph.")

        let track = AudioTrackMetadata(
            id: "trk-1",
            articleID: "art-1",
            contentVersion: 1,
            translationVersion: 1,
            audioMode: .translated,
            language: "zh-Hans",
            voiceID: "voice_zh_01",
            providerName: "edge_tts",
            status: .ready,
            totalSegments: 1,
            readySegments: 1,
            totalDurationMS: 8_000,
            cacheHit: true,
            timestamps: [
                AudioSegmentTimestamp(locatorID: loc0, startMS: 0, endMS: 3_500),
                AudioSegmentTimestamp(locatorID: loc1, startMS: 3_500, endMS: 8_000)
            ]
        )

        #expect(track.locatorID(atOffsetMS: 1_200) == loc0)
        #expect(track.locatorID(atOffsetMS: 4_000) == loc1)
        #expect(track.startMS(forLocatorID: loc0) == 0)
        #expect(track.startMS(forLocatorID: loc1) == 3_500)
        #expect(track.startMS(forLocatorID: "blk_v1_9999_deadbeef") == nil)

        #expect(ReaderTheme.allCases == [.light, .dark, .sepia, .pureBlack])
        #expect(ReaderTheme.pureBlack.rawValue == "pure_black")
        #expect(AudioLanguageMode.allCases == [.original, .translated])
    }

    // MARK: - Spec 005: CitationGroundingValidator

    @Test("CitationGroundingValidator strips hallucinated locators and separates inArticle vs externalKnowledge")
    func citationGroundingValidatorStripsHallucinatedLocators() {
        let validBlockLocator = LocatorBuilder.blockLocator(position: 0, plainText: "Memory bandwidth is the primary bottleneck.")
        let validTranscriptLocator = LocatorBuilder.transcriptLocator(position: 0, startMS: 0, text: "Welcome to the episode.")
        let hallucinatedLocator = "blk_v1_9999_ffffffff"

        let blocks = [
            ContentBlock(
                locatorID: validBlockLocator,
                position: 0,
                blockType: "paragraph",
                plainText: "Memory bandwidth is the primary bottleneck."
            )
        ]
        let transcripts = [
            TranscriptSegment(
                locatorID: validTranscriptLocator,
                startMS: 0,
                endMS: 2000,
                speaker: "Host",
                text: "Welcome to the episode."
            )
        ]

        let message = FolioMessage(
            id: "msg-1",
            threadID: "thr-1",
            role: .assistant,
            actionKind: .qa,
            responseLanguage: "en",
            contentMarkdown: "The article argues memory bandwidth dominates [1] and claims quantum speedup [2]. For background [3].",
            answerSections: [
                FolioAnswerSection(
                    evidenceKind: .inArticle,
                    bodyMarkdown: "The article argues memory bandwidth dominates [1] and claims quantum speedup [2].",
                    citationIndices: [1, 2],
                    unverifiedFlag: false
                ),
                FolioAnswerSection(
                    evidenceKind: .externalKnowledge,
                    bodyMarkdown: "For background [3], see the Memory Wall paper.",
                    citationIndices: [3],
                    unverifiedFlag: false
                )
            ],
            citations: [
                FolioCitation(
                    citationIndex: 1,
                    locatorID: validBlockLocator,
                    evidenceKind: .inArticle,
                    quotedSnippet: "Memory bandwidth is the primary bottleneck."
                ),
                FolioCitation(
                    citationIndex: 2,
                    locatorID: hallucinatedLocator,
                    evidenceKind: .inArticle,
                    quotedSnippet: "Hallucinated quote."
                ),
                FolioCitation(
                    citationIndex: 3,
                    locatorID: nil,
                    evidenceKind: .externalKnowledge,
                    quotedSnippet: "Wulf & McKee (1995)",
                    title: "Hitting the Memory Wall",
                    url: "https://example.org/memory-wall"
                )
            ],
            status: .completed,
            verificationStatus: .allVerified,
            strippedCitationCount: 0
        )

        let result = CitationGroundingValidator.validate(
            message: message,
            blocks: blocks,
            transcriptSegments: transcripts
        )

        #expect(result.verificationStatus == .strippedInvalid)
        #expect(result.inArticleCitations.count == 1)
        #expect(result.inArticleCitations.first?.locatorID == validBlockLocator)
        #expect(result.externalKnowledgeCitations.count == 1)
        #expect(result.externalKnowledgeCitations.first?.evidenceKind == .externalKnowledge)
        #expect(result.strippedCitations.count == 1)
        #expect(result.strippedCitations.first?.locatorID == hallucinatedLocator)

        #expect(result.sanitizedMessage.strippedCitationCount == 1)
        #expect(result.sanitizedMessage.verificationStatus == .strippedInvalid)
        #expect(!result.sanitizedMessage.contentMarkdown.contains("[2]"))
        #expect(result.sanitizedMessage.contentMarkdown.contains("[1]"))
        #expect(result.sanitizedMessage.contentMarkdown.contains("[3]"))
        #expect(result.sanitizedMessage.answerSections[0].citationIndices == [1])
        #expect(result.sanitizedMessage.answerSections[0].unverifiedFlag == true)
        #expect(result.sanitizedMessage.answerSections[1].unverifiedFlag == false)
    }

    @Test("CitationGroundingValidator returns allVerified when every inArticle locator exists")
    func citationGroundingValidatorAllVerified() {
        let validLocator = LocatorBuilder.blockLocator(position: 1, plainText: "Verified paragraph.")
        let message = FolioMessage(
            threadID: "thr-2",
            role: .assistant,
            contentMarkdown: "Grounded claim [1].",
            citations: [
                FolioCitation(citationIndex: 1, locatorID: validLocator, evidenceKind: .inArticle, quotedSnippet: "Verified paragraph.")
            ]
        )

        let result = CitationGroundingValidator.validate(message: message, validLocatorIDs: [validLocator])
        #expect(result.verificationStatus == .allVerified)
        #expect(result.strippedCitations.isEmpty)
        #expect(result.inArticleCitations.count == 1)
        #expect(result.sanitizedMessage.strippedCitationCount == 0)
    }

    // MARK: - Spec 006: ConflictResolver & PersonalDataExporter

    @Test("ConflictResolver preserves concurrent user notes and highlights without data loss")
    func conflictResolverPreservesNotesAndHighlights() {
        let mergedNote = ConflictResolver.resolveNote(
            localBody: "iPad offline note about section 2",
            localBaseVersion: 1,
            remoteBody: "iPhone note about section 2",
            remoteVersion: 2,
            localDeviceLabel: "iPad",
            remoteDeviceLabel: "iPhone"
        )
        #expect(mergedNote.hasConflict == true)
        #expect(mergedNote.resolvedVersion == 3)
        #expect(mergedNote.mergedBody.contains("iPhone note about section 2"))
        #expect(mergedNote.mergedBody.contains("iPad offline note about section 2"))

        // Clean fast-forward when local base version matches or exceeds remote
        let fastForward = ConflictResolver.resolveNote(
            localBody: "Updated note",
            localBaseVersion: 2,
            remoteBody: "Old note",
            remoteVersion: 2
        )
        #expect(fastForward.hasConflict == false)
        #expect(fastForward.mergedBody == "Updated note")
        #expect(fastForward.resolvedVersion == 3)

        // Highlights: distinct UUIDs on overlapping ranges coexist; same UUID merges notes non-destructively
        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        let t2 = Date(timeIntervalSince1970: 1_765_000_100)
        let sharedID = "hl-shared"
        let localHighlights = [
            HighlightRecord(
                id: sharedID,
                libraryItemID: "item-1",
                articleID: "art-1",
                startLocatorID: "blk_v1_0000_a591a6d4",
                startOffset: 0,
                endOffset: 10,
                quotedText: "Hello World",
                noteBody: "Local thought",
                version: 1,
                createdAt: t1,
                updatedAt: t2
            ),
            HighlightRecord(
                id: "hl-local-only",
                libraryItemID: "item-1",
                articleID: "art-1",
                startLocatorID: "blk_v1_0000_a591a6d4",
                startOffset: 2,
                endOffset: 8,
                quotedText: "llo Wo",
                createdAt: t2,
                updatedAt: t2
            )
        ]
        let remoteHighlights = [
            HighlightRecord(
                id: sharedID,
                libraryItemID: "item-1",
                articleID: "art-1",
                startLocatorID: "blk_v1_0000_a591a6d4",
                startOffset: 0,
                endOffset: 10,
                quotedText: "Hello World",
                noteBody: "Remote thought",
                version: 2,
                createdAt: t1,
                updatedAt: t1
            ),
            HighlightRecord(
                id: "hl-remote-only",
                libraryItemID: "item-1",
                articleID: "art-1",
                startLocatorID: "blk_v1_0000_a591a6d4",
                startOffset: 0,
                endOffset: 5,
                quotedText: "Hello",
                createdAt: t1,
                updatedAt: t1
            )
        ]

        let resolvedHighlights = ConflictResolver.resolveHighlights(local: localHighlights, remote: remoteHighlights)
        #expect(resolvedHighlights.count == 3)
        let shared = resolvedHighlights.first(where: { $0.id == sharedID })
        #expect(shared?.hasConflict == true)
        #expect(shared?.noteBody.contains("Local thought") == true)
        #expect(shared?.noteBody.contains("Remote thought") == true)

        // Tags add-wins union
        let resolvedTags = ConflictResolver.resolveTags(
            localTags: ["Swift", "Sync"],
            remoteTags: ["sync", "old", "reading"],
            localRemoved: ["old"]
        )
        #expect(resolvedTags == ["reading", "swift", "sync"])

        // Progress resolution: explicit seek wins over background furthest progress
        let progress = ConflictResolver.resolveProgress(
            localLocatorID: "blk_v1_0001_aaaaaaaa",
            localRatio: 0.2,
            localTimestamp: t2,
            localExplicitSeek: true,
            remoteLocatorID: "blk_v1_0008_bbbbbbbb",
            remoteRatio: 0.8,
            remoteTimestamp: t1,
            remoteExplicitSeek: false
        )
        #expect(progress.locatorID == "blk_v1_0001_aaaaaaaa")
        #expect(progress.progressRatio == 0.2)
    }

    @Test("PersonalDataExporter exports open JSON and Markdown excluding soft-deleted highlights")
    func personalDataExporterJSONAndMarkdown() throws {
        let exportedAt = Date(timeIntervalSince1970: 1_765_000_000)
        let item = LocalLibraryRecord(
            id: "item-1",
            articleID: "art-1",
            canonicalURL: "https://paulgraham.com/greatwork.html",
            title: "How to Do Great Work",
            authorsText: "Paul Graham",
            state: "queue",
            tagsText: "essays craft",
            note: "Read again next quarter.",
            savedAt: exportedAt
        )
        let activeHighlight = HighlightRecord(
            id: "hl-1",
            libraryItemID: "item-1",
            articleID: "art-1",
            startLocatorID: "blk_v1_0000_a591a6d4",
            quotedText: "Work on something that genuinely interests you.",
            noteBody: "Core thesis",
            color: .yellow,
            createdAt: exportedAt,
            updatedAt: exportedAt
        )
        let deletedHighlight = HighlightRecord(
            id: "hl-deleted",
            libraryItemID: "item-1",
            articleID: "art-1",
            startLocatorID: "blk_v1_0001_deadbeef",
            quotedText: "Deleted highlight should not export.",
            createdAt: exportedAt,
            updatedAt: exportedAt,
            deletedAt: exportedAt
        )

        let jsonData = try PersonalDataExporter.exportJSON(
            items: [item],
            highlights: [activeHighlight, deletedHighlight],
            exportedAt: exportedAt
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedBundle = try decoder.decode(PersonalDataExportBundle.self, from: jsonData)
        #expect(decodedBundle.schemaVersion == 1)
        #expect(decodedBundle.libraryItems.count == 1)
        #expect(decodedBundle.highlights.count == 1)
        #expect(decodedBundle.highlights.first?.id == "hl-1")

        let markdown = PersonalDataExporter.exportMarkdown(
            items: [item],
            highlights: [activeHighlight, deletedHighlight],
            exportedAt: exportedAt
        )
        #expect(markdown.contains("# ReaderPod Personal Data Export"))
        #expect(markdown.contains("## How to Do Great Work"))
        #expect(markdown.contains("https://paulgraham.com/greatwork.html"))
        #expect(markdown.contains("#essays"))
        #expect(markdown.contains("Read again next quarter."))
        #expect(markdown.contains("> Work on something that genuinely interests you."))
        #expect(markdown.contains("`blk_v1_0000_a591a6d4`"))
        #expect(markdown.contains("Core thesis"))
        #expect(!markdown.contains("Deleted highlight should not export."))
    }

    // MARK: - Spec 007: EPUBLocatorBridge

    @Test("EPUBLocatorBridge maps CFI <-> locatorID deterministically including mid-block offset fallback")
    func epubLocatorBridgeMapping() {
        let loc1 = EPUBLocatorBridge.makeEPUBLocatorID(spineIndex: 2, blockPosition: 14, plainText: "Chapter Two Opening")
        let loc2 = EPUBLocatorBridge.makeEPUBLocatorID(spineIndex: 2, blockPosition: 15, plainText: "Second paragraph in chapter two")

        #expect(loc1.hasPrefix("epub_v1_s002_0014_"))
        #expect(EPUBLocatorBridge.isValidCFI("epubcfi(/6/6!/4/2/28/1:0)") == true)
        #expect(EPUBLocatorBridge.isValidCFI("invalid-cfi") == false)

        let bridge = EPUBLocatorBridge(entries: [
            EPUBLocatorEntry(locatorID: loc1, spineIndex: 2, href: "OEBPS/chapter2.xhtml", cfi: "epubcfi(/6/6!/4/2/28/1:0)"),
            EPUBLocatorEntry(locatorID: loc2, spineIndex: 2, href: "OEBPS/chapter2.xhtml", cfi: "epubcfi(/6/6!/4/2/30/1:0)")
        ])

        #expect(bridge.cfi(forLocatorID: loc1) == "epubcfi(/6/6!/4/2/28/1:0)")
        #expect(bridge.locatorID(forCFI: "epubcfi(/6/6!/4/2/28/1:0)") == loc1)
        #expect(bridge.nearestLocatorID(forCFI: "epubcfi(/6/6!/4/2/28/1:42)") == loc1)
        #expect(bridge.nearestLocatorID(forCFI: "epubcfi(/6/6!/4/2/30/1:18)") == loc2)
        #expect(bridge.locatorID(forCFI: "epubcfi(/6/99!/4/2/1/1:0)") == nil)
    }

    // MARK: - GRDB v2 Migration Compatibility & CRUD

    @Test("GRDB v2_highlights_translations_sync migration upgrades cleanly from v1 without breaking v1 data")
    func grdbV2MigrationPreservesV1AndSupportsNewTables() throws {
        let dbQueue = try DatabaseQueue()

        // 1. Run ONLY v1 migration and insert a v1 row
        var v1OnlyMigrator = DatabaseMigrator()
        v1OnlyMigrator.registerMigration("v1_initial_library_and_fts5") { db in
            try db.create(table: "local_library_items") { t in
                t.primaryKey("id", .text)
                t.column("articleID", .text).notNull().indexed()
                t.column("sourceType", .text).notNull()
                t.column("canonicalURL", .text).notNull()
                t.column("title", .text).notNull()
                t.column("authorsText", .text).notNull().defaults(to: "")
                t.column("state", .text).notNull().indexed()
                t.column("queueOrder", .double).notNull().defaults(to: 0)
                t.column("isPinned", .boolean).notNull().defaults(to: false)
                t.column("isFavorite", .boolean).notNull().defaults(to: false)
                t.column("tagsText", .text).notNull().defaults(to: "")
                t.column("note", .text).notNull().defaults(to: "")
                t.column("accessState", .text).notNull().defaults(to: "public_full")
                t.column("progressLocatorID", .text)
                t.column("progressRatio", .double).notNull().defaults(to: 0)
            }
            try db.create(table: "pending_import_queue") { t in
                t.primaryKey("idempotencyKey", .text)
                t.column("submittedURL", .text).notNull()
                t.column("tagsJSON", .text).notNull().defaults(to: "[]")
                t.column("note", .text).notNull().defaults(to: "")
                t.column("xSaveMode", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("retryCount", .integer).notNull().defaults(to: 0)
            }
            try db.create(virtualTable: "local_search_fts", using: FTS5()) { t in
                t.synchronize(withTable: "local_library_items")
                t.column("title")
                t.column("authorsText")
                t.column("tagsText")
                t.column("note")
            }
        }
        try v1OnlyMigrator.migrate(dbQueue)
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO local_library_items
                    (id, articleID, sourceType, canonicalURL, title, state)
                    VALUES ('v1-item', 'v1-art', 'web', 'https://example.com/v1', 'Legacy V1 Article', 'queue')
                """
            )
        }

        // 2. Run full ReaderPodDatabase migrator (v2_content_blocks_transcripts_and_fts5 + v2_highlights_translations_sync)
        let db = try ReaderPodDatabase(dbWriter: dbQueue)

        // Verify v1 row survived intact and FTS5 still finds it
        let legacyItem = try db.fetchItem(id: "v1-item")
        #expect(legacyItem?.title == "Legacy V1 Article")
        #expect(try db.searchOffline(query: "Legacy").map(\.id) == ["v1-item"])

        // Verify local_highlights CRUD + soft delete
        let locator = LocatorBuilder.blockLocator(position: 0, plainText: "Legacy body text")
        let highlight = HighlightRecord(
            id: "hl-v2-1",
            libraryItemID: "v1-item",
            articleID: "v1-art",
            startLocatorID: locator,
            quotedText: "Legacy body text",
            noteBody: "Migrated note",
            color: .blue
        )
        try db.upsertHighlight(highlight)
        #expect(try db.fetchHighlights(libraryItemID: "v1-item").count == 1)

        try db.softDeleteHighlight(id: "hl-v2-1")
        #expect(try db.fetchHighlights(libraryItemID: "v1-item").isEmpty)
        #expect(try db.fetchHighlights(libraryItemID: "v1-item", includeDeleted: true).count == 1)

        // Verify local_translations CRUD preserving exact locatorID
        let translated = TranslatedBlock(
            locatorID: locator,
            segmentIndex: 0,
            status: .completed,
            isPassthrough: false,
            translatedText: "旧版正文文本"
        )
        try db.saveTranslatedBlocks(
            articleID: "v1-art",
            contentVersion: 1,
            targetLanguage: "zh-Hans",
            blocks: [translated]
        )
        let fetchedTranslations = try db.fetchTranslatedBlocks(
            articleID: "v1-art",
            contentVersion: 1,
            targetLanguage: "zh-Hans"
        )
        #expect(fetchedTranslations == [translated])

        // Verify local_sync_cursor CRUD
        let cursor = LocalSyncCursorRecord(
            deviceID: "ios-device-001",
            lastSyncedCursor: 42,
            minValidCursor: 10,
            resyncRequired: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_765_000_000)
        )
        try db.saveSyncCursor(cursor)
        let fetchedCursor = try db.fetchSyncCursor()
        #expect(fetchedCursor?.deviceID == "ios-device-001")
        #expect(fetchedCursor?.lastSyncedCursor == 42)
    }
}
