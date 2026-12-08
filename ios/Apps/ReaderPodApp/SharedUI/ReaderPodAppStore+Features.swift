import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - 002–007 Feature Extensions on ReaderPodAppStore

@MainActor
public extension ReaderPodAppStore {
    // MARK: - 002 Discover Logic

    var visibleDiscoverSections: [DiscoverSectionModel] {
        discoverCatalog.compactMap { section in
            if section.key.isPersonalized && !personalizationEnabled {
                return nil
            }
            let filteredItems = section.items.filter { card in
                !isCardDismissed(card)
            }
            guard !filteredItems.isEmpty else { return nil }
            return DiscoverSectionModel(key: section.key, items: filteredItems)
        }
    }

    func isCardDismissed(_ card: DiscoverCardItem) -> Bool {
        for target in dismissedDiscoverTargets {
            switch target {
            case .article(let id):
                if card.id == id || card.articleID == id { return true }
            case .author(let author):
                if card.authors.contains(where: { $0.caseInsensitiveCompare(author) == .orderedSame }) {
                    return true
                }
            case .source(let domain):
                if card.sourceDomain.caseInsensitiveCompare(domain) == .orderedSame {
                    return true
                }
            case .topic(let topic):
                if card.topics.contains(where: { $0.caseInsensitiveCompare(topic) == .orderedSame }) {
                    return true
                }
            }
        }
        return false
    }

    static func normalizedCanonicalURLKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        components.scheme = components.scheme?.lowercased()
        if let host = components.host?.lowercased() {
            components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid" && name != "ref"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        var result = (components.string ?? trimmed).lowercased()
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    func isDiscoverCardSaved(_ card: DiscoverCardItem) -> Bool {
        let targetKey = Self.normalizedCanonicalURLKey(card.canonicalURL)
        return items.contains { item in
            if !targetKey.isEmpty, Self.normalizedCanonicalURLKey(item.canonicalURL) == targetKey {
                return true
            }
            return item.articleID == card.articleID
        }
    }

    @discardableResult
    func saveDiscoverCard(_ card: DiscoverCardItem) -> LibraryItemViewModel {
        let targetKey = Self.normalizedCanonicalURLKey(card.canonicalURL)
        if let existing = items.first(where: { item in
            if !targetKey.isEmpty, Self.normalizedCanonicalURLKey(item.canonicalURL) == targetKey {
                return true
            }
            return item.articleID == card.articleID
        }) {
            if existing.state != .queue {
                moveItem(existing.id, to: .queue)
            }
            bannerMessage = "Already in your Queue."
            return existing
        }

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let newItem = LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: card.articleID,
            sourceType: .web,
            canonicalURL: card.canonicalURL,
            sourceDomain: card.sourceDomain,
            title: card.title,
            authors: card.authors,
            summary: card.summary,
            state: .queue,
            queueOrder: topOrder,
            isPinned: false,
            isFavorite: false,
            tags: card.topics,
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: card.readingTimeMinutes,
            publishedAt: card.publishedAt,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: card.blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        items.insert(newItem, at: 0)
        persist(newItem, includeContent: !newItem.blocks.isEmpty)
        bannerMessage = "Saved \"\(card.title)\" to Queue."
        return newItem
    }

    func markNotInterested(_ target: NotInterestedTarget) {
        if !dismissedDiscoverTargets.contains(target) {
            dismissedDiscoverTargets.append(target)
        }
        lastDismissedTarget = target
    }

    func undoLastNotInterested() {
        guard let last = lastDismissedTarget else { return }
        dismissedDiscoverTargets.removeAll { $0 == last }
        lastDismissedTarget = nil
    }

    func dismissNotInterestedToast() {
        lastDismissedTarget = nil
    }

    func resetPersonalization() {
        dismissedDiscoverTargets.removeAll()
        lastDismissedTarget = nil
        bannerMessage = "Personalization history and dismissals reset."
    }

    // MARK: - 004 Highlights, Notes & Notebook

    func annotations(for itemID: String) -> [ReaderAnnotation] {
        annotations
            .filter { $0.itemID == itemID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func annotation(for itemID: String, locatorID: String) -> ReaderAnnotation? {
        annotations.first { $0.itemID == itemID && $0.locatorID == locatorID }
    }

    @discardableResult
    func upsertAnnotation(
        item: LibraryItemViewModel,
        locatorID: String,
        quotedText: String,
        noteBody: String = "",
        color: HighlightColor = .yellow,
        viewLanguage: String = "en"
    ) -> ReaderAnnotation {
        if let idx = annotations.firstIndex(where: { $0.itemID == item.id && $0.locatorID == locatorID }) {
            annotations[idx].noteBody = noteBody
            annotations[idx].color = color
            annotations[idx].updatedAt = Date()
            return annotations[idx]
        }
        let created = ReaderAnnotation(
            itemID: item.id,
            articleID: item.articleID,
            articleTitle: item.title,
            sourceDomain: item.sourceDomain,
            locatorID: locatorID,
            quotedText: quotedText,
            noteBody: noteBody,
            color: color,
            viewLanguage: viewLanguage
        )
        annotations.insert(created, at: 0)
        return created
    }

    func updateAnnotationNote(id: String, noteBody: String) {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[idx].noteBody = noteBody
        annotations[idx].updatedAt = Date()
    }

    func deleteAnnotation(id: String) {
        annotations.removeAll { $0.id == id }
    }

    // MARK: - 005 AI Co-Reader

    func coReaderMessages(for itemID: String) -> [CoReaderMessage] {
        coReaderThreads[itemID] ?? []
    }

    func sendCoReaderPrompt(
        _ prompt: String,
        for item: LibraryItemViewModel,
        selectedBlock: ContentBlock?,
        allowExternalContext: Bool
    ) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isOfflineMode else { return }

        var history = coReaderThreads[item.id] ?? []
        history.append(
            CoReaderMessage(
                isUser: true,
                text: trimmed,
                selectedQuote: selectedBlock.map { String($0.plainText.prefix(120)) }
            )
        )

        let response = CoReaderGroundingGate.generateGroundedResponse(
            prompt: trimmed,
            item: item,
            selectedBlock: selectedBlock,
            allowExternalContext: allowExternalContext,
            responseLanguage: languagePreferences.preferredReadLanguage
        )
        history.append(response)
        coReaderThreads[item.id] = history
    }

    func clearCoReaderThread(for itemID: String) {
        coReaderThreads[itemID] = []
    }

    // MARK: - 006 Data Portability & Account Erasure

    func exportPersonalDataJSON() -> String {
        let payload: [String: Any] = [
            "schema_version": 1,
            "exported_at": Date.now.formatted(.iso8601),
            "preferred_read_language": languagePreferences.preferredReadLanguage.rawValue,
            "library_items": items.map { item in
                [
                    "id": item.id,
                    "article_id": item.articleID,
                    "title": item.title,
                    "canonical_url": item.canonicalURL,
                    "state": item.state.rawValue,
                    "tags": item.tags,
                    "progress_locator_id": item.progressLocatorID ?? "",
                    "progress_ratio": item.progressRatio
                ] as [String: Any]
            },
            "annotations": annotations.map { ann in
                [
                    "id": ann.id,
                    "article_id": ann.articleID,
                    "article_title": ann.articleTitle,
                    "locator_id": ann.locatorID,
                    "color": ann.color.rawValue,
                    "quoted_text": ann.quotedText,
                    "note_body": ann.noteBody
                ] as [String: Any]
            },
            "subscriptions": subscriptions.map { sub in
                [
                    "title": sub.title,
                    "feed_url": sub.feedURL,
                    "status": sub.status.rawValue
                ]
            }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    func exportPersonalDataMarkdown() -> String {
        var lines: [String] = [
            "# ReaderPod Personal Data Export",
            "",
            "- Exported: \(Date().formatted(date: .abbreviated, time: .shortened))",
            "- Library Items: \(items.count)",
            "- Highlights & Notes: \(annotations.count)",
            "- RSS Subscriptions: \(subscriptions.count)",
            "",
            "## Highlights & Notes",
            ""
        ]

        if annotations.isEmpty {
            lines.append("_No highlights or notes recorded yet._")
        } else {
            for ann in annotations {
                lines.append("### \(ann.articleTitle)")
                lines.append("- Locator: `\(ann.locatorID)` · Color: `\(ann.color.label)`")
                lines.append("> \(ann.quotedText)")
                if !ann.noteBody.isEmpty {
                    lines.append("")
                    lines.append("**Note:** \(ann.noteBody)")
                }
                lines.append("")
            }
        }

        lines.append("## Library")
        lines.append("")
        for item in items {
            let tagLine = item.tags.isEmpty ? "" : " (\(item.tags.map { "#\($0)" }.joined(separator: " ")))"
            lines.append("- [\(item.title)](\(item.canonicalURL)) — `\(item.state.rawValue)`\(tagLine)")
        }

        return lines.joined(separator: "\n")
    }

    func deleteAccountAndWipeLocalData() {
        audioPlayer.stop()
        for item in items {
            deleteItem(item.id)
        }
        items.removeAll()
        annotations.removeAll()
        coReaderThreads.removeAll()
        subscriptions.removeAll()
        dismissedDiscoverTargets.removeAll()
        undoSnapshot = nil
        selectedArticleID = nil
        isProEntitled = false
        isAuthenticated = false
        bannerMessage = "Account deletion scheduled and local data cleared."
    }

    // MARK: - 007 P1 Newsletter & EPUB/PDF Import

    func rotateNewsletterAddress() {
        let token = String(UUID().uuidString.prefix(6)).lowercased()
        newsletterForwardingAddress = "reader-\(token)@mail.getreaderpod.app"
        bannerMessage = "Newsletter forwarding address rotated."
    }

    @discardableResult
    func importP1Document(title: String, kind: P1DocumentKind, fileURL: URL? = nil) -> LibraryItemViewModel {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled \(kind.rawValue) Document"
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let articleID = "p1-\(kind.rawValue.lowercased())-\(UUID().uuidString.prefix(8))"
        let introText = kind == .epub
            ? "Imported EPUB into your private library."
            : "Imported PDF into your private library."
        let locatorPrefix = kind == .epub ? "epub_v1_00_0000" : "pdf_v1_p1_0000"
        let blocks = [
            ContentBlock(
                locatorID: "\(locatorPrefix)_head",
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: cleanTitle
            ),
            ContentBlock(
                locatorID: "\(locatorPrefix)_body",
                position: 1,
                blockType: "paragraph",
                plainText: introText
            )
        ]

        let topOrder = (items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let newItem = LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: articleID,
            sourceType: .web,
            canonicalURL: fileURL?.absoluteString ?? "https://local.getreaderpod.app/\(articleID)",
            sourceDomain: kind == .epub ? "epub.local" : "pdf.local",
            title: cleanTitle,
            authors: ["Personal Import"],
            summary: introText,
            state: .queue,
            queueOrder: topOrder,
            isPinned: false,
            isFavorite: false,
            tags: [kind.rawValue.lowercased(), "p1-import"],
            note: "",
            accessState: .authorizedFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 15,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        items.insert(newItem, at: 0)
        bannerMessage = "Imported \(kind.rawValue) \"\(cleanTitle)\" to Queue."
        return newItem
    }
}

// MARK: - Truthful Editorial Discover & Annotation Fixtures

public extension ReaderPodAppStore {
    static let sampleAnnotations: [ReaderAnnotation] = [
        ReaderAnnotation(
            id: "ann-sample-1",
            itemID: "item-queue-1",
            articleID: "art-pg-great-work",
            articleTitle: "How to Do Great Work",
            sourceDomain: "paulgraham.com",
            locatorID: LocatorBuilder.blockLocator(
                position: 2,
                plainText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to."
            ),
            quotedText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.",
            noteBody: "Core heuristic for choosing long-horizon engineering projects.",
            color: .yellow,
            viewLanguage: "en",
            createdAt: Date().addingTimeInterval(-3_600 * 4),
            updatedAt: Date().addingTimeInterval(-3_600 * 4)
        )
    ]

    private static func makeBlocks(_ title: String, _ paragraphs: [String]) -> [ContentBlock] {
        var result: [ContentBlock] = [
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: title),
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: title
            )
        ]
        for (idx, text) in paragraphs.enumerated() {
            let pos = idx + 1
            result.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: text),
                    position: pos,
                    blockType: idx == 1 ? "blockquote" : "paragraph",
                    plainText: text
                )
            )
        }
        return result
    }

    static let sampleDiscoverSections: [DiscoverSectionModel] = [
        DiscoverSectionModel(
            key: .topPicks,
            items: [
                DiscoverCardItem(
                    id: "disc-top-1",
                    articleID: "art-local-first",
                    canonicalURL: "https://inkandswitch.com/local-first-calm-focus",
                    sourceName: "Ink & Switch",
                    sourceDomain: "inkandswitch.com",
                    authors: ["Martin Kleppmann", "Peter van Hardenberg"],
                    title: "Designing Local-First Software for Calm Focus",
                    summary: "How local SQLite databases and deterministic sync engines keep reading apps fast on flights and subways.",
                    detectedLanguage: "en",
                    translatedTitle: "为专注而设计的本地优先软件",
                    translatedSummary: "探索本地 SQLite 数据库与确定性同步引擎如何让阅读应用在航班与地铁中依然流畅可用。",
                    readingTimeMinutes: 14,
                    coverImageURL: nil,
                    editorialTone: .slate,
                    topics: ["local-first", "systems"],
                    reasonKind: .editorialPick,
                    reasonLabel: "Editorial Pick",
                    publishedAt: Date().addingTimeInterval(-86_400 * 3),
                    blocks: makeBlocks("Designing Local-First Software for Calm Focus", [
                        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync.",
                        "When every paragraph carries a deterministic locator ID, highlights, translations, and audio playback remain permanently aligned.",
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-top-2",
                    articleID: "art-typography-thinking",
                    canonicalURL: "https://practicaltypography.com/thinking-deeply",
                    sourceName: "Practical Typography",
                    sourceDomain: "practicaltypography.com",
                    authors: ["Matthew Butterick"],
                    title: "Why Typography Shapes How Deeply We Think",
                    summary: "Line length, leading, and serif rhythm quietly determine whether a long-form essay holds our attention.",
                    detectedLanguage: "en",
                    translatedTitle: "为什么排版会影响我们思考的深度",
                    translatedSummary: "行宽、行距与衬线节奏悄然决定了一篇长文能否真正留住读者的深度注意力。",
                    readingTimeMinutes: 10,
                    coverImageURL: nil,
                    editorialTone: .warmPaper,
                    topics: ["design", "typography"],
                    reasonKind: .editorialPick,
                    reasonLabel: "Editorial Pick",
                    publishedAt: Date().addingTimeInterval(-86_400 * 5),
                    blocks: makeBlocks("Why Typography Shapes How Deeply We Think", [
                        "Good typography disappears so the author's argument can take center stage without visual fatigue.",
                        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-top-3",
                    articleID: "art-durable-knowledge",
                    canonicalURL: "https://notes.andymatuschak.org/durable-knowledge",
                    sourceName: "Evergreen Notes",
                    sourceDomain: "notes.andymatuschak.org",
                    authors: ["Andy Matuschak"],
                    title: "The Architecture of Durable Personal Knowledge",
                    summary: "Why open export formats and verifiable passage citations outlast every proprietary note-taking trend.",
                    detectedLanguage: "en",
                    translatedTitle: "持久个人知识库的架构设计",
                    translatedSummary: "为何开放的导出格式与可验证的段落引用能够超越一切封闭笔记工具的周期。",
                    readingTimeMinutes: 12,
                    coverImageURL: nil,
                    editorialTone: .sage,
                    topics: ["knowledge", "craft"],
                    reasonKind: .editorialPick,
                    reasonLabel: "Editorial Pick",
                    publishedAt: Date().addingTimeInterval(-86_400 * 7),
                    blocks: makeBlocks("The Architecture of Durable Personal Knowledge", [
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.",
                        "When every paragraph carries a deterministic locator ID, highlights, translations, and audio playback remain permanently aligned."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .forYou,
            items: [
                DiscoverCardItem(
                    id: "disc-foryou-1",
                    articleID: "art-distributed-queues",
                    canonicalURL: "https://blog.cloudflare.com/reliable-distributed-queues",
                    sourceName: "Cloudflare Engineering",
                    sourceDomain: "blog.cloudflare.com",
                    authors: ["Systems Team"],
                    title: "Notes on Building Reliable Distributed Queues",
                    summary: "Practical lessons on idempotency keys, dead-letter queues, and edge workflows without always-on daemons.",
                    detectedLanguage: "en",
                    translatedTitle: "构建可靠分布式队列的工程笔记",
                    translatedSummary: "关于幂等键、死信队列与边缘工作流的实战经验，无需常驻轮询进程。",
                    readingTimeMinutes: 11,
                    coverImageURL: nil,
                    editorialTone: .navy,
                    topics: ["systems", "cloudflare"],
                    reasonKind: .topicMatch,
                    reasonLabel: "Topics: #systems, #craft",
                    publishedAt: Date().addingTimeInterval(-86_400 * 2),
                    blocks: makeBlocks("Notes on Building Reliable Distributed Queues", [
                        "Idempotency keys and monotonic cursors eliminate duplicate writes when mobile clients reconnect after hours offline.",
                        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-foryou-2",
                    articleID: "art-editorial-trust",
                    canonicalURL: "https://stratechery.com/independent-newsletters-trust",
                    sourceName: "Stratechery",
                    sourceDomain: "stratechery.com",
                    authors: ["Ben Thompson"],
                    title: "How Independent Newsletters Rebuilt Editorial Trust",
                    summary: "Direct reader relationships and transparent sourcing are replacing opaque social-feed engagement bait.",
                    detectedLanguage: "en",
                    translatedTitle: "独立通讯如何重建编辑信任",
                    translatedSummary: "直接的读者关系与透明的信息溯源，正在取代不透明的社交信息流流量诱饵。",
                    readingTimeMinutes: 9,
                    coverImageURL: nil,
                    editorialTone: .deepInk,
                    topics: ["strategy", "media"],
                    reasonKind: .topicMatch,
                    reasonLabel: "Topics: #strategy",
                    publishedAt: Date().addingTimeInterval(-86_400 * 4),
                    blocks: makeBlocks("How Independent Newsletters Rebuilt Editorial Trust", [
                        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity.",
                        "Readers increasingly prefer quiet vertical queues over algorithmic feeds."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .becauseYouRead,
            items: [
                DiscoverCardItem(
                    id: "disc-byr-1",
                    articleID: "art-technical-essays",
                    canonicalURL: "https://paulgraham.com/useful-essays.html",
                    sourceName: "Paul Graham Essays",
                    sourceDomain: "paulgraham.com",
                    authors: ["Paul Graham"],
                    title: "The Craft of Writing Technical Essays That Age Well",
                    summary: "Writing for clarity forces you to discover which ideas actually hold up ten years later.",
                    detectedLanguage: "en",
                    translatedTitle: "撰写经久不衰的技术长文之工艺",
                    translatedSummary: "为了清晰表达而写作，会迫使你发现哪些思想在十年后依然站得住脚。",
                    readingTimeMinutes: 13,
                    coverImageURL: nil,
                    editorialTone: .terracotta,
                    topics: ["essays", "craft"],
                    reasonKind: .becauseYouRead,
                    reasonLabel: "Because you read How to Do Great Work",
                    publishedAt: Date().addingTimeInterval(-86_400 * 10),
                    blocks: makeBlocks("The Craft of Writing Technical Essays That Age Well", [
                        "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.",
                        "Good typography disappears so the author's argument can take center stage without visual fatigue."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-byr-2",
                    articleID: "art-reading-twice",
                    canonicalURL: "https://fs.blog/reading-books-twice",
                    sourceName: "Farnam Street",
                    sourceDomain: "fs.blog",
                    authors: ["Shane Parrish"],
                    title: "On Reading Books Twice and Keeping Margin Notes",
                    summary: "Why returning to the same passage years later with your original margin notes compounds comprehension.",
                    detectedLanguage: "en",
                    translatedTitle: "关于重读经典与保留批注笔记",
                    translatedSummary: "为何多年后带着当年的批注笔记重读同一段落，能让理解力产生复利效应。",
                    readingTimeMinutes: 8,
                    coverImageURL: nil,
                    editorialTone: .warmPaper,
                    topics: ["essays", "reading"],
                    reasonKind: .becauseYouRead,
                    reasonLabel: "Because you read How to Do Great Work",
                    publishedAt: Date().addingTimeInterval(-86_400 * 12),
                    blocks: makeBlocks("On Reading Books Twice and Keeping Margin Notes", [
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.",
                        "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .trending,
            items: [
                DiscoverCardItem(
                    id: "disc-trend-1",
                    articleID: "art-hn-sqlite-wal",
                    canonicalURL: "https://sqlite.org/wal-notes-external",
                    sourceName: "Hacker News",
                    sourceDomain: "sqlite.org",
                    authors: ["D. Richard Hipp"],
                    title: "Designing Local-First Software for Calm Focus",
                    summary: "External Hacker News discussion on SQLite WAL concurrency for mobile extensions and offline-first sync.",
                    detectedLanguage: "en",
                    translatedTitle: "为专注而设计的本地优先软件",
                    translatedSummary: "Hacker News 热门讨论：SQLite WAL 并发机制在移动端扩展与离线优先同步中的实践。",
                    readingTimeMinutes: 14,
                    coverImageURL: nil,
                    editorialTone: .deepInk,
                    topics: ["systems", "sqlite"],
                    reasonKind: .externalTrending,
                    reasonLabel: "External Trending · Hacker News",
                    publishedAt: Date().addingTimeInterval(-3_600 * 8),
                    blocks: makeBlocks("Designing Local-First Software for Calm Focus", [
                        "Idempotency keys and monotonic cursors eliminate duplicate writes when mobile clients reconnect after hours offline.",
                        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync."
                    ])
                ),
                DiscoverCardItem(
                    id: "disc-trend-2",
                    articleID: "art-hn-calm-reader",
                    canonicalURL: "https://news.ycombinator.com/calm-reading-software",
                    sourceName: "Hacker News",
                    sourceDomain: "stratechery.com",
                    authors: ["Ben Thompson"],
                    title: "Aggregation, Distribution, and Calm Reading Software",
                    summary: "Why vertical queues and transparent provenance are winning back serious readers from social feeds.",
                    detectedLanguage: "en",
                    translatedTitle: "聚合、分发与克制的阅读软件",
                    translatedSummary: "为何纵向阅读队列与透明的内容溯源正在将深度读者从社交信息流中重新赢回。",
                    readingTimeMinutes: 11,
                    coverImageURL: nil,
                    editorialTone: .slate,
                    topics: ["strategy", "media"],
                    reasonKind: .externalTrending,
                    reasonLabel: "External Trending · Hacker News",
                    publishedAt: Date().addingTimeInterval(-3_600 * 14),
                    blocks: makeBlocks("Aggregation, Distribution, and Calm Reading Software", [
                        "Readers increasingly prefer quiet vertical queues over algorithmic feeds.",
                        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .favoriteAuthors,
            items: [
                DiscoverCardItem(
                    id: "disc-author-1",
                    articleID: "art-pg-great-work-disc",
                    canonicalURL: "https://paulgraham.com/greatwork.html",
                    sourceName: "Paul Graham Essays",
                    sourceDomain: "paulgraham.com",
                    authors: ["Paul Graham"],
                    title: "How to Do Great Work",
                    summary: "A field guide to choosing what to work on, building taste, and compounding curiosity over years.",
                    detectedLanguage: "en",
                    translatedTitle: "如何做出伟大的工作",
                    translatedSummary: "一本关于选择事业方向、培养品味并在多年间让好奇心复利增长的实践指南。",
                    readingTimeMinutes: 18,
                    coverImageURL: nil,
                    editorialTone: .navy,
                    topics: ["essays", "craft"],
                    reasonKind: .favoriteAuthor,
                    reasonLabel: "New from Paul Graham",
                    publishedAt: Date().addingTimeInterval(-86_400 * 14),
                    blocks: makeBlocks("How to Do Great Work", [
                        "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones.",
                        "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.",
                        "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful."
                    ])
                )
            ]
        ),
        DiscoverSectionModel(
            key: .timelessClassics,
            items: [
                DiscoverCardItem(
                    id: "disc-classic-1",
                    articleID: "art-classic-bush",
                    canonicalURL: "https://www.theatlantic.com/magazine/archive/1945/07/as-we-may-think/303881/",
                    sourceName: "The Atlantic Archive",
                    sourceDomain: "theatlantic.com",
                    authors: ["Vannevar Bush"],
                    title: "On Reading Books Twice and Keeping Margin Notes",
                    summary: "An enduring meditation on associative trails, personal libraries, and how tools extend human memory.",
                    detectedLanguage: "en",
                    translatedTitle: "关于重读经典与保留批注笔记",
                    translatedSummary: "一篇关于联想路径、个人藏书馆以及工具如何延展人类记忆的经典沉思。",
                    readingTimeMinutes: 16,
                    coverImageURL: nil,
                    editorialTone: .sage,
                    topics: ["classics", "history"],
                    reasonKind: .timelessClassic,
                    reasonLabel: "Timeless Classic",
                    publishedAt: Date().addingTimeInterval(-86_400 * 365),
                    blocks: makeBlocks("On Reading Books Twice and Keeping Margin Notes", [
                        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.",
                        "Good typography disappears so the author's argument can take center stage without visual fatigue."
                    ])
                )
            ]
        )
    ]
}
