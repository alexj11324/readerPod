import Foundation
import ReaderPodCore
import Testing

@Suite("Notebook Recall Engine Tests")
struct NotebookRecallEngineTests {

    @Test("Recalls high-confidence English topical & phrase matches across other articles")
    func recallsRelevantEnglishHighlights() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-current",
            articleID: "art-current",
            title: "Designing Raft Consensus for Fault-Tolerant Distributed Databases",
            tags: ["distributed-systems", "consensus"],
            plainTextSample: """
            Modern distributed databases rely on consensus protocols like Raft and Paxos to replicate write-ahead logs
            across failure domains. Leader election, quorum replication, and term numbers ensure linearizable reads
            even during network partitions and split-brain scenarios.
            """
        )

        let highlights = [
            NotebookRecallHighlight(
                annotationID: "h-raft",
                itemID: "item-other-1",
                articleID: "art-other-1",
                articleTitle: "In Search of an Understandable Consensus Algorithm",
                sourceDomain: "raft.github.io",
                locatorID: "blk_12",
                quote: "Raft separates leader election, log replication, and safety so distributed consensus stays understandable.",
                note: "Compare quorum replication with Paxos term numbers."
            ),
            NotebookRecallHighlight(
                annotationID: "h-cooking",
                itemID: "item-other-2",
                articleID: "art-other-2",
                articleTitle: "Sourdough Hydration Ratios",
                sourceDomain: "baking.example.com",
                locatorID: "blk_3",
                quote: "Fermenting rye starter overnight develops lactic acidity and an open caramelized crumb.",
                note: "Try 78% hydration next weekend."
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.count == 1)
        #expect(matches.first?.highlight.annotationID == "h-raft")
        #expect((matches.first?.score ?? 0) >= NotebookRecallConfiguration.default.minimumScore)
        #expect(!(matches.first?.matchedTerms.isEmpty ?? true))
    }

    @Test("Recalls Chinese CJK highlights accurately using CJK bigrams and exact phrases")
    func recallsRelevantChineseCJKHighlights() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-zh-current",
            articleID: "art-zh-current",
            title: "间隔重复与长期记忆曲线：如何构建个人知识库",
            tags: ["记忆曲线", "知识管理"],
            plainTextSample: """
            在深度阅读中，单纯收藏文章并不会形成长期记忆。通过间隔重复算法定期回顾笔记，
            结合主动回忆与跨文章联想，能够显著减缓艾宾浩斯遗忘曲线的衰减速度，让零散摘录真正沉淀为个人知识库。
            """
        )

        let highlights = [
            NotebookRecallHighlight(
                annotationID: "h-zh-memory",
                itemID: "item-zh-past-1",
                articleID: "art-zh-past-1",
                articleTitle: "卡片盒笔记法与深度阅读",
                sourceDomain: "sspai.com",
                locatorID: "blk_8",
                quote: "间隔重复与主动回忆结合，可以对抗遗忘曲线并把零散摘录串联成长期记忆。",
                note: "个人知识库的核心不是囤积，而是定时回顾与联想。"
            ),
            NotebookRecallHighlight(
                annotationID: "h-zh-unrelated",
                itemID: "item-zh-past-2",
                articleID: "art-zh-past-2",
                articleTitle: "京都秋季赏枫与茶道体验指南",
                sourceDomain: "travel.example.com",
                locatorID: "blk_2",
                quote: "清晨穿行在岚山竹林小径，品尝现磨宇治抹茶与传统和菓子令人难忘。",
                note: "十一月中旬枫叶最红。"
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.count == 1)
        #expect(matches.first?.highlight.annotationID == "h-zh-memory")
        #expect(matches.first?.isExactPhraseMatch == true)
    }

    @Test("Strictly excludes highlights belonging to the currently opened article by itemID or articleID")
    func excludesSameArticleHighlights() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "lib-item-42",
            articleID: "canonical-article-42",
            title: "Understanding Swift 6 Actors and Data-Race Isolation",
            tags: ["swift", "concurrency"],
            plainTextSample: """
            Swift 6 enforces strict compile-time data-race safety through actor isolation, Sendable value types,
            and structured concurrency task groups across MainActor boundaries.
            """
        )

        let highlights = [
            NotebookRecallHighlight(
                annotationID: "same-item",
                itemID: "lib-item-42",
                articleID: "different-alias",
                articleTitle: "Understanding Swift 6 Actors",
                locatorID: "blk_1",
                quote: "Swift 6 enforces strict compile-time data-race safety through actor isolation and Sendable value types."
            ),
            NotebookRecallHighlight(
                annotationID: "same-article",
                itemID: "discover-item-99",
                articleID: "canonical-article-42",
                articleTitle: "Understanding Swift 6 Actors",
                locatorID: "blk_2",
                quote: "Structured concurrency task groups across MainActor boundaries prevent subtle data races."
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.isEmpty)
    }

    @Test("Produces zero false-positive matches on unrelated articles even with common stopwords or single vague word")
    func zeroFalsePositivesOnUnrelatedArticles() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-astronomy",
            articleID: "art-astronomy",
            title: "James Webb Telescope Captures Protoplanetary Disk Spectroscopy",
            tags: ["astronomy", "exoplanets"],
            plainTextSample: """
            Astronomers analyzing mid-infrared spectroscopy from the James Webb Space Telescope observed silicate dust
            grains coalescing inside a young protoplanetary disk orbiting a red dwarf star four hundred light-years away.
            This work shows how planetary atmospheres accrete volatile water vapor early in stellar evolution.
            """
        )

        let unrelatedHighlights = [
            NotebookRecallHighlight(
                annotationID: "u-1",
                itemID: "item-u1",
                articleID: "art-u1",
                articleTitle: "Minimalist Wardrobe Principles",
                locatorID: "blk_1",
                quote: "Choosing durable wool coats and neutral linen shirts simplifies morning decisions throughout the year.",
                note: "Good system for daily work."
            ),
            NotebookRecallHighlight(
                annotationID: "u-2",
                itemID: "item-u2",
                articleID: "art-u2",
                articleTitle: "Coffee Extraction Chemistry",
                locatorID: "blk_2",
                quote: "Pour-over brewing temperature and grind uniformity govern bitter versus sweet flavor extraction.",
                note: "Water temperature matters early in the bloom."
            ),
            NotebookRecallHighlight(
                annotationID: "u-3",
                itemID: "item-u3",
                articleID: "art-u3",
                articleTitle: "古代建筑斗拱结构",
                locatorID: "blk_3",
                quote: "木结构榫卯工艺在不使用一颗铁钉的情况下承受千年风雨与地震荷载。",
                note: "中国传统建筑美学非常迷人。"
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: unrelatedHighlights)
        #expect(matches.isEmpty)
    }

    @Test("Caps output at 3 diverse cross-article matches and ranks strongest match first")
    func capsAtThreeMatchesAcrossDistinctSourceArticles() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-gpu",
            articleID: "art-gpu",
            title: "GPU Shader Compilation, Metal Tile Memory, and Frame Pacing",
            tags: ["metal", "graphics", "performance"],
            plainTextSample: """
            Apple Silicon GPUs use tile-based deferred rendering with fast on-chip tile memory. Avoiding pipeline
            state stalls, minimizing shader compilation hitches, and maintaining 120Hz frame pacing require pre-warming
            Metal compute pipelines and eliminating unnecessary render pass load/store bandwidth.
            """
        )

        let highlights = [
            NotebookRecallHighlight(
                annotationID: "g-1a",
                itemID: "art-1",
                articleID: "art-1",
                articleTitle: "Metal Performance Best Practices",
                locatorID: "blk_1",
                quote: "Tile-based deferred rendering keeps intermediate attachments in on-chip tile memory to cut bandwidth.",
                note: "Key for 120Hz frame pacing and Metal render pass load/store optimization."
            ),
            NotebookRecallHighlight(
                annotationID: "g-1b",
                itemID: "art-1",
                articleID: "art-1",
                articleTitle: "Metal Performance Best Practices",
                locatorID: "blk_2",
                quote: "Pre-warming Metal shader compilation avoids frame pacing hitches on Apple Silicon GPUs."
            ),
            NotebookRecallHighlight(
                annotationID: "g-2",
                itemID: "art-2",
                articleID: "art-2",
                articleTitle: "Shader Pipelines Explained",
                locatorID: "blk_3",
                quote: "Pipeline state stalls happen when shader compilation runs lazily during interactive frame pacing."
            ),
            NotebookRecallHighlight(
                annotationID: "g-3",
                itemID: "art-3",
                articleID: "art-3",
                articleTitle: "Apple Silicon Architecture Notes",
                locatorID: "blk_4",
                quote: "Apple Silicon GPUs pair unified memory bandwidth with tile memory for deferred rendering."
            ),
            NotebookRecallHighlight(
                annotationID: "g-4",
                itemID: "art-4",
                articleID: "art-4",
                articleTitle: "Mobile Graphics Rendering Loop",
                locatorID: "blk_5",
                quote: "Render pass load and store actions directly impact GPU memory bandwidth and frame pacing."
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.count == 3)
        let uniqueArticles = Set(matches.map(\.highlight.articleID))
        #expect(uniqueArticles.count == 3)
        #expect(matches.first?.highlight.annotationID == "g-1a")
    }

    @Test("Async recall executes off-main-actor and scales comfortably under 15ms for 1,000 highlights")
    func performanceBudgetForOneThousandHighlights() async {
        let article = NotebookRecallArticleContext(
            itemID: "perf-current",
            articleID: "perf-current",
            title: "Incremental Static Analysis and SQLite WAL Concurrency in Local-First Apps",
            tags: ["sqlite", "local-first", "concurrency"],
            plainTextSample: String(
                repeating: "Local-first iOS applications rely on SQLite WAL mode for concurrent reads and durable writes across app extensions while keeping main-thread frame latency below 8ms. ",
                count: 35
            )
        )

        var highlights: [NotebookRecallHighlight] = []
        highlights.reserveCapacity(1_000)

        for idx in 0..<997 {
            highlights.append(
                NotebookRecallHighlight(
                    annotationID: "noise-\(idx)",
                    itemID: "noise-item-\(idx)",
                    articleID: "noise-art-\(idx)",
                    articleTitle: "Botanical Field Guide Entry \(idx)",
                    sourceDomain: "flora.example.com",
                    locatorID: "blk_\(idx)",
                    quote: "Alpine conifers adapt to seasonal snowpack elevation \(idx) through resinous needles and shallow roots.",
                    note: idx % 4 == 0 ? "Observed near glacier ridge trail \(idx)." : ""
                )
            )
        }

        highlights.append(
            NotebookRecallHighlight(
                annotationID: "signal-1",
                itemID: "sig-item-1",
                articleID: "sig-art-1",
                articleTitle: "SQLite WAL Deep Dive",
                sourceDomain: "sqlite.org",
                locatorID: "blk_10",
                quote: "SQLite WAL mode enables concurrent reads alongside durable writes in local-first iOS applications.",
                note: "Critical for ShareExtension database safety."
            )
        )
        highlights.append(
            NotebookRecallHighlight(
                annotationID: "signal-2",
                itemID: "sig-item-2",
                articleID: "sig-art-2",
                articleTitle: "Local-First Software Principles",
                sourceDomain: "inkandswitch.com",
                locatorID: "blk_4",
                quote: "Local-first applications keep durable writes on-device so main-thread latency stays instantaneous.",
                note: "Connects to SQLite WAL concurrency."
            )
        )
        highlights.append(
            NotebookRecallHighlight(
                annotationID: "signal-3",
                itemID: "sig-item-3",
                articleID: "sig-art-3",
                articleTitle: "Zero-Hitch App Extensions",
                sourceDomain: "developer.apple.com",
                locatorID: "blk_7",
                quote: "App extensions sharing SQLite WAL storage must avoid blocking main-thread frame latency."
            )
        )

        _ = await NotebookRecallEngine.recall(for: article, in: highlights)

        let clock = ContinuousClock()
        var matches: [NotebookRecallMatch] = []
        let elapsed = await clock.measure {
            matches = await NotebookRecallEngine.recall(for: article, in: highlights)
        }

        #expect(matches.count == 3)
        #expect(Set(matches.map(\.highlight.annotationID)) == Set(["signal-1", "signal-2", "signal-3"]))

        let elapsedMS = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        #if DEBUG
        // TSan instruments every memory access across 44 parallel suites on CI VMs,
        // so guard only against catastrophic regressions in Debug/TSan builds.
        #expect(elapsedMS < 2_500.0, "Unexpected Debug/TSan slowdown for 1,000 highlights: \(elapsedMS)ms")
        #else
        #expect(elapsedMS < 15.0, "Expected < 15ms Release recall for 1,000 highlights; took \(elapsedMS)ms")
        #endif
    }

    // MARK: - Deterministic Link-Graph Tests (Author / Entity / Wiki-Link / CJK / Tag)

    @Test("Recalls cross-article highlights by the same author via authorID or normalized authorName even when wording differs")
    func recallsSameAuthorAcrossDistinctArticlesWithDifferentWording() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-pg-2",
            articleID: "art-pg-2",
            title: "How to Do Great Work",
            plainTextSample: "Curiosity and independent ambition compound quietly over decades when you choose problems that genuinely pull at you.",
            authorName: "Paul Graham",
            authorID: "author-pg-canonical",
            sourceDomain: "paulgraham.com"
        )

        let highlights = [
            // Exact authorID match with completely disjoint vocabulary
            NotebookRecallHighlight(
                annotationID: "h-pg-by-id",
                itemID: "item-pg-1",
                articleID: "art-pg-1",
                articleTitle: "Maker's Schedule, Manager's Schedule",
                sourceDomain: "paulgraham.com",
                locatorID: "blk_4",
                quote: "A single meeting can blow a whole afternoon by breaking it into two pieces each too small to do anything hard in.",
                authorName: "Paul Graham",
                authorID: "author-pg-canonical"
            ),
            // Normalized authorName match (handle suffix & casing normalized) when authorID absent
            NotebookRecallHighlight(
                annotationID: "h-pg-by-name",
                itemID: "item-pg-0",
                articleID: "art-pg-0",
                articleTitle: "Taste for Makers",
                sourceDomain: "paulgraham.com",
                locatorID: "blk_9",
                quote: "Good design is simple, timeless, and solves the right problem cleanly.",
                authorName: "paul graham (@paulg)"
            ),
            // Fail-closed disambiguation: same display name, DIFFERENT canonical authorID -> must NOT match
            NotebookRecallHighlight(
                annotationID: "h-different-person-same-name",
                itemID: "item-other-pg",
                articleID: "art-other-pg",
                articleTitle: "Gardening Tips for Spring",
                sourceDomain: "gardening.example.com",
                locatorID: "blk_2",
                quote: "Composting fallen leaves improves soil drainage before planting tomatoes.",
                authorName: "Paul Graham",
                authorID: "author-gardener-other"
            ),
            // Same article by same author -> strictly excluded!
            NotebookRecallHighlight(
                annotationID: "h-same-article",
                itemID: "item-pg-2",
                articleID: "art-pg-2",
                articleTitle: "How to Do Great Work",
                sourceDomain: "paulgraham.com",
                locatorID: "blk_1",
                quote: "Curiosity compounds quietly.",
                authorName: "Paul Graham",
                authorID: "author-pg-canonical"
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.count == 2)
        #expect(Set(matches.map(\.highlight.annotationID)) == Set(["h-pg-by-id", "h-pg-by-name"]))
        for match in matches {
            #expect(match.primaryConnection == .sameAuthor("Paul Graham"))
            #expect(match.connections.contains(.sameAuthor("Paul Graham")))
        }
    }

    @Test("Rejects generic placeholder author names like Staff or Editor to prevent false same-author links")
    func rejectsGenericPlaceholderAuthors() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-news-1",
            articleID: "art-news-1",
            title: "Central Bank Holds Benchmark Rate Steady",
            plainTextSample: "Policymakers kept overnight interest rates unchanged while monitoring quarterly inflation.",
            authorName: "Editorial Staff",
            sourceDomain: "news.example.com"
        )
        let unrelatedHighlight = NotebookRecallHighlight(
            annotationID: "h-staff",
            itemID: "item-news-2",
            articleID: "art-news-2",
            articleTitle: "Alpine Ski Resort Opens Early",
            sourceDomain: "travel.example.com",
            locatorID: "blk_1",
            quote: "Fresh powder coated the northern gondola slopes ahead of December.",
            authorName: "Staff"
        )
        let exactGeneric = NotebookRecallHighlight(
            annotationID: "h-staff-exact",
            itemID: "item-news-3",
            articleID: "art-news-3",
            articleTitle: "Vintage Camera Auction Results",
            sourceDomain: "auction.example.com",
            locatorID: "blk_2",
            quote: "Rangefinder lenses from the 1960s fetched record bids.",
            authorName: "Editorial Team"
        )

        let staffArticle = NotebookRecallArticleContext(
            itemID: "item-staff-a",
            articleID: "art-staff-a",
            title: "Oceanography Expedition Update",
            plainTextSample: "Deep-sea submersibles mapped hydrothermal vents along the ridge.",
            authorName: "Staff"
        )

        #expect(NotebookRecallEngine.findMatches(for: currentArticle, in: [unrelatedHighlight, exactGeneric]).isEmpty)
        #expect(NotebookRecallEngine.findMatches(for: staffArticle, in: [unrelatedHighlight]).isEmpty)
    }

    @Test("DeterministicEntityExtractor extracts wiki-links, capitalized proper nouns & technical terms while filtering sentence-initial stopwords")
    func deterministicEntityExtractorEnglishAndWikiLinks() {
        let sample = """
        The Liquid Glass chrome stays responsive in SwiftUI. This approach avoids layout shifts.
        When PostgreSQL runs behind Cloudflare Workers, RevenueCat and Apple Silicon keep latency low.
        However, simple abstractions still matter. After deployment, see [[Spaced Repetition]] and [[Liquid Glass|glass UI]].
        HOW TO READ BOOKS FASTER should not be treated as an entity.
        """

        let entities = DeterministicEntityExtractor.extract(from: sample)
        let canonicals = Set(entities.map(\.canonical))

        // Must extract explicit wiki-links, multi-word proper nouns, and CamelCase technical terms
        #expect(canonicals.contains("spaced repetition"))
        #expect(canonicals.contains("liquid glass"))
        #expect(canonicals.contains("swiftui"))
        #expect(canonicals.contains("postgresql"))
        #expect(canonicals.contains("cloudflare workers"))
        #expect(canonicals.contains("revenuecat"))
        #expect(canonicals.contains("apple silicon"))

        // Wiki-link wins kind precedence for [[Liquid Glass|glass UI]]
        let liquidGlass = entities.first { $0.canonical == "liquid glass" }
        #expect(liquidGlass?.kind == .wikiLink)

        // Must reject sentence-initial stopwords & shouting ALL-CAPS phrases
        for noise in ["the", "this", "when", "however", "after", "the liquid glass", "how to read books"] {
            #expect(!canonicals.contains(noise), "Unexpected noisy entity extracted: \(noise)")
        }

        // Pure stopword sentences produce zero entities
        let pureStopwords = "The quick brown fox jumps. This works well. When rain falls, however, people stay inside. After dinner, everyone rested."
        #expect(DeterministicEntityExtractor.extract(from: pureStopwords).isEmpty)
    }

    @Test("Recalls highlights via explicit [[wiki-links]] and shared English entities with highest connection priority")
    func recallsViaWikiLinksAndSharedEnglishConcepts() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-edge-now",
            articleID: "art-edge-now",
            title: "Deploying Low-Latency Services on Cloudflare Workers",
            plainTextSample: """
            Running stateless edge logic on Cloudflare Workers alongside PostgreSQL connection pooling
            dramatically reduces cold-start tail latency for global mobile readers.
            """
        )

        let highlights = [
            // Explicit [[wiki-link]] in user note (different prose wording in quote!)
            NotebookRecallHighlight(
                annotationID: "h-wikilink",
                itemID: "item-wl-1",
                articleID: "art-wl-1",
                articleTitle: "Personal Architecture Notebook",
                sourceDomain: "notes.example.com",
                locatorID: "blk_1",
                quote: "Moving routing closer to users eliminates cross-ocean TCP handshakes.",
                note: "Remember this pattern for [[Cloudflare Workers]] deployments."
            ),
            // Shared CamelCase technical entity (PostgreSQL) without wiki-link
            NotebookRecallHighlight(
                annotationID: "h-entity",
                itemID: "item-pg-ent",
                articleID: "art-pg-ent",
                articleTitle: "Schema Safety in Production",
                sourceDomain: "db.example.com",
                locatorID: "blk_5",
                quote: "PostgreSQL metadata-only defaults let teams add columns without rewriting large tables."
            ),
            // Unrelated highlight starting with stopwords
            NotebookRecallHighlight(
                annotationID: "h-noise",
                itemID: "item-noise-stop",
                articleID: "art-noise-stop",
                articleTitle: "Evening Walks",
                sourceDomain: "journal.example.com",
                locatorID: "blk_2",
                quote: "However, walking through autumn parks clears the mind. After sunset, streetlights flicker on.",
                note: "This habit feels calming."
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.count == 2)
        #expect(matches.first?.highlight.annotationID == "h-wikilink")
        #expect(matches.first?.primaryConnection == .sharedConcept("Cloudflare Workers"))

        let pgMatch = matches.first { $0.highlight.annotationID == "h-entity" }
        #expect(pgMatch?.primaryConnection == .sharedConcept("PostgreSQL"))
    }

    @Test("DeterministicEntityExtractor extracts CJK quoted concepts (《》/「」/『』/“”) and recalls cross-article Chinese/Japanese notes")
    func extractsAndRecallsCJKQuotedConcepts() {
        let cjkText = """
        在深度阅读中，《卡片盒笔记法》与「第一性原理」和『深度阅读』常被反复提及，
        作者把这种方法称为“间隔重复”，但她说：“今天天气很好，我们一起去公园散步吧。”
        单字“好”和超长句子《这是一段超过十六个汉字而且非常冗长不应该被当成核心概念提取的句子》应被过滤。
        """

        let extracted = DeterministicEntityExtractor.extractQuotedCJKConcepts(from: cjkText)
        let canonicals = Set(extracted.map(\.canonical))

        #expect(canonicals.contains("卡片盒笔记法"))
        #expect(canonicals.contains("第一性原理"))
        #expect(canonicals.contains("深度阅读"))
        #expect(canonicals.contains("间隔重复"))
        #expect(!canonicals.contains("好"))
        #expect(!canonicals.contains("今天天气很好，我们一起去公园散步吧。"))
        #expect(!canonicals.contains("这是一段超过十六个汉字而且非常冗长不应该被当成核心概念提取的句子"))

        // Cross-article recall via CJK quoted concept even when rest of sentence differs
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-zh-now",
            articleID: "art-zh-now",
            title: "长期写作的底层方法",
            plainTextSample: "许多高产作家在整理灵感时都会重新审视《卡片盒笔记法》带来的复利效应。"
        )
        let pastHighlights = [
            NotebookRecallHighlight(
                annotationID: "h-zh-concept",
                itemID: "item-zh-prev",
                articleID: "art-zh-prev",
                articleTitle: "阅读与思考习惯",
                sourceDomain: "book.example.com",
                locatorID: "blk_3",
                quote: "把零散想法写成独立卡片，而不是按文件夹死板归档。",
                note: "呼应了「卡片盒笔记法」的核心原则。"
            ),
            NotebookRecallHighlight(
                annotationID: "h-zh-noise",
                itemID: "item-zh-noise",
                articleID: "art-zh-noise",
                articleTitle: "手冲咖啡水温控制",
                sourceDomain: "coffee.example.com",
                locatorID: "blk_1",
                quote: "浅烘豆建议用九十二度热水焖蒸三十秒。"
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: pastHighlights)
        #expect(matches.count == 1)
        #expect(matches.first?.highlight.annotationID == "h-zh-concept")
        #expect(matches.first?.primaryConnection == .sharedConcept("卡片盒笔记法"))
    }

    @Test("Recalls highlights sharing normalized case-insensitive user tags and ignores system state tags")
    func recallsSharedUserTags() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-tag-now",
            articleID: "art-tag-now",
            title: "Designing Calm Reading Surfaces",
            tags: ["Typography", "iOS-Craft", "queue"],
            plainTextSample: "Generous vertical rhythm and crisp serif headings let long essays breathe on small screens."
        )

        let highlights = [
            NotebookRecallHighlight(
                annotationID: "h-tag-hit",
                itemID: "item-tag-past",
                articleID: "art-tag-past",
                articleTitle: "Swiss Grid History",
                sourceDomain: "design.example.com",
                locatorID: "blk_6",
                quote: "Baseline alignment gives dense pages an effortless sense of order.",
                tags: ["#ios_craft"]
            ),
            // Only shares system-state tag "queue" -> must NOT trigger false positive!
            NotebookRecallHighlight(
                annotationID: "h-system-tag-only",
                itemID: "item-tag-sys",
                articleID: "art-tag-sys",
                articleTitle: "Marine Biology Notes",
                sourceDomain: "ocean.example.com",
                locatorID: "blk_1",
                quote: "Coral polyps build calcium carbonate reefs in sunlit shallow waters.",
                tags: ["queue"]
            )
        ]

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: highlights)
        #expect(matches.count == 1)
        #expect(matches.first?.highlight.annotationID == "h-tag-hit")
        #expect(matches.first?.primaryConnection == .sharedTag("ios_craft"))
    }

    @Test("Orders multi-signal connections strongest first (wiki-link > sameAuthor > sharedConcept > sharedTag > relatedPassage)")
    func ordersConnectionsStrongestFirst() {
        let currentArticle = NotebookRecallArticleContext(
            itemID: "item-multi-now",
            articleID: "art-multi-now",
            title: "SwiftUI Animation Performance and Liquid Glass",
            tags: ["swiftui-craft"],
            plainTextSample: """
            Building fluid SwiftUI interfaces with Liquid Glass requires keeping frame pacing steady
            and avoiding unnecessary view invalidation across scrolling lists.
            """,
            authorName: "Jane Doe",
            authorID: "author-jane-doe"
        )

        let highlight = NotebookRecallHighlight(
            annotationID: "h-multi",
            itemID: "item-multi-past",
            articleID: "art-multi-past",
            articleTitle: "Rendering Pipelines on iOS",
            sourceDomain: "swift.example.com",
            locatorID: "blk_8",
            quote: "Avoiding unnecessary view invalidation keeps SwiftUI scrolling lists steady at 120Hz.",
            note: "Connects directly to [[Liquid Glass]] chrome rules.",
            authorName: "Jane Doe",
            authorID: "author-jane-doe",
            tags: ["swiftui-craft"]
        )

        let matches = NotebookRecallEngine.findMatches(for: currentArticle, in: [highlight])
        #expect(matches.count == 1)
        let connections = matches.first?.connections ?? []
        #expect(connections.count >= 4)
        #expect(connections.first == .sharedConcept("Liquid Glass"))
        #expect(connections.contains(.sameAuthor("Jane Doe")))
        #expect(connections.contains(.sharedTag("swiftui-craft")))

        if let wlIdx = connections.firstIndex(of: .sharedConcept("Liquid Glass")),
           let authorIdx = connections.firstIndex(of: .sameAuthor("Jane Doe")),
           let tagIdx = connections.firstIndex(of: .sharedTag("swiftui-craft")) {
            #expect(wlIdx < authorIdx)
            #expect(authorIdx < tagIdx)
        }
    }

    @Test("Entity extraction stays under 5ms on 6,000-character bilingual article in Release builds")
    func entityExtractionPerformanceBudget() {
        let bilingualSample = String(
            repeating: "When Cloudflare Workers queries PostgreSQL behind Liquid Glass and SwiftUI, 《卡片盒笔记法》与「第一性原理」和 [[Spaced Repetition]] stay responsive on Apple Silicon. ",
            count: 42
        )
        _ = DeterministicEntityExtractor.extract(from: bilingualSample)

        let clock = ContinuousClock()
        var extracted: [ExtractedEntity] = []
        let elapsed = clock.measure {
            extracted = DeterministicEntityExtractor.extract(from: bilingualSample)
        }
        #expect(!extracted.isEmpty)

        let elapsedMS = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        #if DEBUG
        #expect(elapsedMS < 500.0, "Unexpected Debug/TSan slowdown in DeterministicEntityExtractor: \(elapsedMS)ms")
        #else
        #expect(elapsedMS < 5.0, "Expected < 5ms Release entity extraction; took \(elapsedMS)ms")
        #endif
    }
}
