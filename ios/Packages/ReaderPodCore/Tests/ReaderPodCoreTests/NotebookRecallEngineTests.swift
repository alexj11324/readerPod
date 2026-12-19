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
}
