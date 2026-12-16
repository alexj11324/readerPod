import Foundation
import os
import Testing
@testable import ReaderPodCore

@Test func fencedCodeCanonicalClipboardBytesSurviveContentBlockCodable() throws {
    let samples = [
        "\tlet literal = \"资料🙂 | 猫\"  \n\n    print(literal)\n    // preserve tail  ",
        "  SELECT 'emoji🙂';  \n\n\t-- second fence\n  -- second tail  "
    ]
    let source = "```swift\n\(samples[0])\n```\n\n```\n\(samples[1])\n```"
    let blocks = MarkdownBlockProjector.project(markdown: source).blocks.filter { $0.blockType == "code" }
    #expect(blocks.map { Array($0.plainText.utf8) } == samples.map { Array($0.utf8) })
    let persisted = try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode(blocks))
    #expect(persisted.map { Array($0.plainText.utf8) } == samples.map { Array($0.utf8) })
}

private struct ConformanceFixtureSuite: Decodable, Sendable {
    let schemaVersion: Int
    let contentFormat: String
    let dialect: String
    let offsetEncoding: String
    let cases: [ConformanceCase]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case contentFormat = "content_format"
        case dialect
        case offsetEncoding = "offset_encoding"
        case cases
    }
}

private struct ConformanceCase: Decodable, Sendable {
    let id: String
    let description: String
    let markdownBody: String
    let sidecar: MarkdownSidecar?
    let expectedBlocks: [ConformanceExpectedBlock]

    enum CodingKeys: String, CodingKey {
        case id
        case description
        case markdownBody = "markdown_body"
        case sidecar
        case expectedBlocks = "expected_blocks"
    }
}

private struct ConformanceExpectedBlock: Decodable, Sendable {
    let position: Int
    let blockType: String
    let level: Int?
    let plainText: String
    let mediaRef: String?
    let locatorID: String
    let richSpans: [RichSpan]

    enum CodingKeys: String, CodingKey {
        case position
        case blockType = "block_type"
        case level
        case plainText = "plain_text"
        case mediaRef = "media_ref"
        case locatorID = "locator_id"
        case richSpans = "rich_spans"
    }
}

private final class RecordingHeaderTransport: HTTPTransport, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private let responseBody: Data

    init(responseBody: Data) {
        self.responseBody = responseBody
    }

    var lastHeaders: [String: String] {
        lock.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { $0 = request.allHTTPHeaderFields ?? [:] }
        let url = request.url ?? URL(fileURLWithPath: "/")
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (responseBody, response)
    }
}

@Suite("MarkdownBlockProjector & markdown_v1 Conformance Tests")
struct MarkdownBlockProjectorTests {

    private static func loadConformanceSuite() throws -> ConformanceFixtureSuite {
        var repoRoot = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            repoRoot.deleteLastPathComponent()
        }
        let fixtureURL = repoRoot
            .appendingPathComponent("evals", isDirectory: true)
            .appendingPathComponent("markdown-v1-conformance.json", isDirectory: false)
        let data: Data
        if FileManager.default.fileExists(atPath: fixtureURL.path) {
            data = try Data(contentsOf: fixtureURL)
        } else {
            data = Data(embeddedConformanceJSON.utf8)
        }
        return try JSONDecoder().decode(ConformanceFixtureSuite.self, from: data)
    }

    // MARK: - Cross-Stack Conformance Suite (All 6 Cases, incl. #38 Newsletter Digest)

    @Test("Matches all cross-stack evals/markdown-v1-conformance.json cases byte-for-byte")
    func matchesCrossStackConformanceSuite() throws {
        let suite = try Self.loadConformanceSuite()
        #expect(suite.schemaVersion == 1)
        #expect(suite.contentFormat == "markdown_v1")
        #expect(suite.offsetEncoding == "utf16")
        #expect(suite.cases.count >= 6)

        for testCase in suite.cases {
            let projected = MarkdownBlockProjector.project(
                markdown: testCase.markdownBody,
                sidecar: testCase.sidecar
            )
            #expect(
                projected.blocks.count == testCase.expectedBlocks.count,
                "Block count mismatch in \(testCase.id)"
            )
            for (actual, expected) in zip(projected.blocks, testCase.expectedBlocks) {
                #expect(actual.position == expected.position, "\(testCase.id) position mismatch")
                #expect(actual.blockType == expected.blockType, "\(testCase.id) blockType mismatch at \(expected.position)")
                #expect(actual.level == expected.level, "\(testCase.id) level mismatch at \(expected.position)")
                #expect(actual.plainText == expected.plainText, "\(testCase.id) plainText mismatch at \(expected.position)")
                #expect(actual.mediaRef == expected.mediaRef, "\(testCase.id) mediaRef mismatch at \(expected.position)")
                #expect(actual.locatorID == expected.locatorID, "\(testCase.id) locatorID mismatch at \(expected.position)")
                #expect((actual.richSpans ?? []) == expected.richSpans, "\(testCase.id) richSpans mismatch at \(expected.position)")
            }
            if testCase.id == "conf-05-sidecar-media-and-legacy-locator" {
                #expect(projected.locatorAliases["blk_v1_0001_oldalias"] == "blk_v1_0001_legacy02")
                #expect(
                    LocatorBuilder.resolveLocator("blk_v1_0001_oldalias", aliases: projected.locatorAliases)
                        == "blk_v1_0001_legacy02"
                )
            }
        }
    }

    // MARK: - CJK Flanking Normalization, Tables, Formulas, Nested Lists & XSS

    @Test("Normalizes CJK punctuation-adjacent emphasis without leaking zero-width spaces into plainText")
    func cjkFlankingEmphasisProducesCleanPlainTextAndExactUTF16Spans() throws {
        let md = #"由此诞生的**"屋顶上的韩国人"**现象与**「城堡法」**是重要的。"#
        let projected = MarkdownBlockProjector.project(markdown: md)
        let block = try #require(projected.blocks.first)

        #expect(block.plainText == #"由此诞生的"屋顶上的韩国人"现象与「城堡法」是重要的。"#)
        #expect(!block.plainText.contains("\u{200B}"))

        let spans = block.richSpans ?? []
        #expect(spans.count == 2)
        #expect(spans[0] == RichSpan(start: 5, end: 14, kind: "bold", href: nil))
        #expect(spans[1] == RichSpan(start: 17, end: 22, kind: "bold", href: nil))
    }

    @Test("Projects GFM tables with alignments and fenced or display math formulas")
    func projectsGFMTablesAndFormulas() throws {
        let md = """
        | Engine | Speed | Score |
        | :--- | :---: | ---: |
        | TextKit 2 | 120Hz | 100 |
        | WebView | 60Hz | 72 |

        ```latex
        \\int_0^1 x^2 dx = \\frac{1}{3}
        ```

        $$a^2 + b^2 = c^2$$
        """
        let projected = MarkdownBlockProjector.project(markdown: md)
        #expect(projected.blocks.count == 3)

        let tableBlock = projected.blocks[0]
        #expect(tableBlock.blockType == "table")
        let tableData = try #require(projected.tablesByLocator[tableBlock.locatorID])
        #expect(tableData.headers == ["Engine", "Speed", "Score"])
        #expect(tableData.rows == [["TextKit 2", "120Hz", "100"], ["WebView", "60Hz", "72"]])
        #expect(tableData.alignments == ["left", "center", "right"])

        let fencedFormula = projected.blocks[1]
        #expect(fencedFormula.blockType == "formula")
        #expect(fencedFormula.plainText == #"\int_0^1 x^2 dx = \frac{1}{3}"#)

        let displayFormula = projected.blocks[2]
        #expect(displayFormula.blockType == "formula")
        #expect(displayFormula.plainText == "a^2 + b^2 = c^2")
    }

    @Test("Projects nested ordered and unordered lists with accurate depth levels")
    func projectsNestedListsAndCodeLanguage() throws {
        let md = """
        1. First level
           - Second level with `code`
             - Third level
        2. Back to first

        ```python
        print("ok")
        ```
        """
        let projected = MarkdownBlockProjector.project(markdown: md)
        #expect(projected.blocks.count == 5)
        #expect(projected.blocks[0].blockType == "list_item")
        #expect(projected.blocks[0].level == 1)
        #expect(projected.blocks[1].blockType == "list_item")
        #expect(projected.blocks[1].level == 2)
        #expect(projected.blocks[1].richSpans == [RichSpan(start: 18, end: 22, kind: "code", href: nil)])
        #expect(projected.blocks[2].blockType == "list_item")
        #expect(projected.blocks[2].level == 3)
        #expect(projected.blocks[3].blockType == "list_item")
        #expect(projected.blocks[3].level == 1)

        let codeBlock = projected.blocks[4]
        #expect(codeBlock.blockType == "code")
        #expect(projected.codeLanguageByLocator[codeBlock.locatorID] == "python")
    }

    @Test("Filters unsafe javascript:, data:, vbscript:, and control-obfuscated links while keeping safe schemes")
    func sanitizesUnsafeLinkSchemesAndRawScriptBlocks() throws {
        let md = """
        [bad1](javascript:alert(1)) [bad2](data:text/html,boom) [bad3](vbscript:msgbox(1)) [ok1](https://readerpod.app) [ok2](mailto:hi@readerpod.app)

        <script>window.pwned = true;</script>
        """
        let projected = MarkdownBlockProjector.project(markdown: md)
        #expect(projected.blocks.count == 1)
        let para = projected.blocks[0]
        #expect(para.plainText == "bad1 bad2 bad3 ok1 ok2")
        #expect(para.richSpans == [
            RichSpan(start: 15, end: 18, kind: "link", href: "https://readerpod.app"),
            RichSpan(start: 19, end: 22, kind: "link", href: "mailto:hi@readerpod.app")
        ])
        #expect(MarkdownBlockProjector.sanitizedLinkURL("java\tscript:alert(1)") == nil)
        #expect(MarkdownBlockProjector.sanitizedLinkURL("https://example.org/ok") == "https://example.org/ok")
    }

    // MARK: - Sidecar Overlay, Alias Cycles, 4+ Digit Locators & Safe Fallbacks

    @Test("Overlays Edge/Django-serialized video and tweet markdown in-place without duplicating or shifting blocks")
    func sidecarMediaEmbedsAndAliasResolution() throws {
        let md = """
        ![Hero clip](https://cdn.example.org/poster.jpg)

        > Hello from X

        Body prose after embeds.
        """
        let tweetJSON = #"{"tweetID":"123","authorName":"Jane","screenName":"jane","text":"Hello from X","tweetURL":"https://x.com/jane/status/123"}"#
        let sidecar = MarkdownSidecar(
            schemaVersion: 1,
            contentFormat: "markdown_v1",
            contentSha256: LocatorBuilder.sha256Hex(md),
            blocks: [
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0000_vid00001",
                    position: 0,
                    blockType: "video",
                    mediaRef: "https://cdn.example.org/poster.jpg",
                    caption: "Hero clip",
                    mediaMeta: [
                        "video_url": .string("https://cdn.example.org/clip.mp4"),
                        "embed_url": .string("https://player.vimeo.com/video/12345"),
                        "poster": .string("https://cdn.example.org/poster.jpg"),
                        "provider": .string("vimeo"),
                        "duration_seconds": .int(95)
                    ],
                    legacyV1LocatorID: "blk_v1_0000_vid00001"
                ),
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0001_tweet001",
                    position: 1,
                    blockType: "tweet",
                    mediaRef: tweetJSON,
                    caption: "Hello from X",
                    legacyV1LocatorID: "blk_v1_0001_tweet001"
                ),
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0002_prose001",
                    position: 2,
                    blockType: "paragraph",
                    legacyV1LocatorID: "blk_v1_0002_prose001"
                )
            ],
            locatorAliases: [
                "old_a": "mid_b",
                "mid_b": "blk_v1_0000_vid00001",
                "cyc_1": "cyc_2",
                "cyc_2": "cyc_1"
            ]
        )
        let projected = MarkdownBlockProjector.project(markdown: md, sidecar: sidecar)
        #expect(projected.blocks.count == 3)

        let video = projected.blocks[0]
        #expect(video.position == 0)
        #expect(video.blockType == "video")
        #expect(video.locatorID == "blk_v1_0000_vid00001")
        #expect(video.mediaRef == "https://cdn.example.org/clip.mp4")
        #expect(video.level == 95)
        #expect(video.plainText.contains(#""posterURL":"https:\/\/cdn.example.org\/poster.jpg""#)
            || video.plainText.contains(#""posterURL":"https://cdn.example.org/poster.jpg""#))
        #expect(video.plainText.contains(#""provider":"vimeo""#))

        let tweet = projected.blocks[1]
        #expect(tweet.position == 1)
        #expect(tweet.blockType == "tweet")
        #expect(tweet.locatorID == "blk_v1_0001_tweet001")
        #expect(tweet.mediaRef == tweetJSON)
        #expect(tweet.plainText == "Hello from X")

        let prose = projected.blocks[2]
        #expect(prose.position == 2)
        #expect(prose.blockType == "paragraph")
        #expect(prose.locatorID == "blk_v1_0002_prose001")
        #expect(prose.plainText == "Body prose after embeds.")

        #expect(LocatorBuilder.resolveLocator("old_a", aliases: projected.locatorAliases) == "blk_v1_0000_vid00001")
        let resolvedCycle = LocatorBuilder.resolveLocator("cyc_1", aliases: projected.locatorAliases)
        #expect(resolvedCycle == "cyc_1" || resolvedCycle == "cyc_2")

        // 4+ digit position locators remain valid and well-formed.
        let largePosLocator = LocatorBuilder.blockLocator(position: 12_345, plainText: "Long book block")
        #expect(largePosLocator.hasPrefix("blk_v1_12345_"))
        #expect(LocatorBuilder.isValidBlockLocator(largePosLocator))
    }

    @Test("Handles paragraph and blockquote serialized video/tweet variants without block shift")
    func overlaysLinkAndBlockquoteSerializedVideoBlocks() throws {
        let md = """
        [Watch keynote](https://player.vimeo.com/video/999)

        > Standalone quote video

        Final paragraph.
        """
        let sidecar = MarkdownSidecar(
            blocks: [
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0000_vlink01",
                    position: 0,
                    blockType: "video",
                    mediaRef: "https://player.vimeo.com/video/999",
                    mediaMeta: [
                        "embed_url": .string("https://player.vimeo.com/video/999"),
                        "poster": .string("https://cdn.example.org/k.jpg")
                    ]
                ),
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0001_vquote1",
                    position: 1,
                    blockType: "video",
                    mediaRef: "https://cdn.example.org/direct.mp4",
                    mediaMeta: ["poster": .string("https://cdn.example.org/q.jpg")]
                ),
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0002_final01",
                    position: 2,
                    blockType: "paragraph",
                    legacyV1LocatorID: "blk_v1_0002_final01"
                )
            ]
        )
        let projected = MarkdownBlockProjector.project(markdown: md, sidecar: sidecar)
        #expect(projected.blocks.count == 3)
        #expect(projected.blocks[0].blockType == "video")
        #expect(projected.blocks[0].mediaRef == "https://player.vimeo.com/video/999")
        #expect(projected.blocks[1].blockType == "video")
        #expect(projected.blocks[1].mediaRef == "https://cdn.example.org/direct.mp4")
        #expect(projected.blocks[1].plainText == "https://cdn.example.org/q.jpg")
        #expect(projected.blocks[2].blockType == "paragraph")
        #expect(projected.blocks[2].locatorID == "blk_v1_0002_final01")
    }

    @Test("Preserves null entries in Edge sidecar table alignments without shifting columns")
    func preservesNullSidecarTableAlignments() throws {
        let payload = ArticleContentPayload(
            articleID: "art-table-align",
            contentVersion: 1,
            detectedLanguage: "en",
            blocks: [
                ContentBlock(
                    locatorID: "blk_v1_0000_tbl00001",
                    position: 0,
                    blockType: "table",
                    plainText: "Name | Metric | Delta\nAlpha | 42 | +5%"
                )
            ],
            sidecar: MarkdownSidecar(
                blocks: [
                    MarkdownSidecarBlock(
                        locatorID: "blk_v1_0000_tbl00001",
                        position: 0,
                        blockType: "table",
                        mediaMeta: [
                            "headers": .array([.string("Name"), .string("Metric"), .string("Delta")]),
                            "rows": .array([.array([.string("Alpha"), .string("42"), .string("+5%")])]),
                            "alignments": .array([.null, .string("center"), .string("right")])
                        ]
                    )
                ]
            )
        )
        let resolved = MarkdownBlockProjector.resolveBlocks(from: payload, preferMarkdown: false)
        let table = try #require(resolved.tablesByLocator["blk_v1_0000_tbl00001"])
        #expect(table.alignments == ["none", "center", "right"])
    }

    @Test("Strips ZWSP placeholder on migrated empty legacy blocks cleanly")
    func stripsEmptyPlainTextZWSPPlaceholder() throws {
        let md = "\u{200B}\n\nNext real paragraph."
        let sidecar = MarkdownSidecar(
            blocks: [
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0000_empty001",
                    position: 0,
                    blockType: "paragraph",
                    mediaMeta: ["empty_plain_text": .bool(true)],
                    legacyV1LocatorID: "blk_v1_0000_empty001"
                ),
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0001_real0001",
                    position: 1,
                    blockType: "paragraph",
                    legacyV1LocatorID: "blk_v1_0001_real0001"
                )
            ]
        )
        let projected = MarkdownBlockProjector.project(markdown: md, sidecar: sidecar)
        try #require(projected.blocks.count == 2)
        #expect(projected.blocks[0].locatorID == "blk_v1_0000_empty001")
        #expect(projected.blocks[0].plainText == "")
        #expect(!projected.blocks[0].plainText.contains("\u{200B}"))
        #expect(projected.blocks[1].locatorID == "blk_v1_0001_real0001")
        #expect(projected.blocks[1].plainText == "Next real paragraph.")

        // Also strips standalone ZWSP even without sidecar metadata.
        let bare = MarkdownBlockProjector.project(markdown: "\u{200B}")
        try #require(bare.blocks.count == 1)
        #expect(bare.blocks[0].plainText == "")

        // Preserves empty ZWSP block alongside CJK emphasis normalization in the same document.
        let mixed = MarkdownBlockProjector.project(
            markdown: "\u{200B}\n\n" + #"由此诞生的**"屋顶上的韩国人"**现象"#,
            sidecar: sidecar
        )
        try #require(mixed.blocks.count == 2)
        #expect(mixed.blocks[0].plainText == "")
        #expect(mixed.blocks[1].plainText == #"由此诞生的"屋顶上的韩国人"现象"#)
        #expect(mixed.blocks[1].richSpans == [RichSpan(start: 5, end: 14, kind: "bold", href: nil)])
    }

    @Test("Disables smart punctuation so ASCII quotes, apostrophes, dashes, and ellipses stay literal")
    func disablesSmartPunctuationForCrossStackLocatorParity() throws {
        let md = #"Say "hello" -- it's a literal test... really."#
        let projected = MarkdownBlockProjector.project(markdown: md)
        let block = try #require(projected.blocks.first)
        #expect(block.plainText == #"Say "hello" -- it's a literal test... really."#)
        #expect(block.locatorID == LocatorBuilder.blockLocator(position: 0, plainText: md))
    }

    @Test("Safely falls back to legacy blocks on v1 payload, kill-switch off, or unknown future contentFormat")
    func backwardCompatibleV1DecodingAndSafeFallback() throws {
        // Legacy v1 JSON payload with no content_format / markdown_body / sidecar / rich_spans
        let v1JSON = """
        {
          "schema_version": 1,
          "article_id": "art-legacy-v1",
          "content_version": 1,
          "detected_language": "en",
          "blocks": [
            {
              "locator_id": "blk_v1_0000_a591a6d4",
              "position": 0,
              "block_type": "paragraph",
              "level": null,
              "plain_text": "Hello World",
              "media_ref": null
            }
          ],
          "transcript": null
        }
        """
        let v1Payload = try ReaderPodAPIClient.makeDecoder().decode(
            ArticleContentPayload.self,
            from: Data(v1JSON.utf8)
        )
        #expect(v1Payload.contentFormat == nil)
        #expect(v1Payload.markdownBody == nil)
        #expect(v1Payload.blocks.first?.richSpans == nil)

        let v1Resolved = MarkdownBlockProjector.resolveBlocks(from: v1Payload, preferMarkdown: true)
        #expect(v1Resolved.blocks == v1Payload.blocks)

        // Unknown future content_format ("markdown_v99") must fall back safely to payload.blocks
        let futurePayload = ArticleContentPayload(
            articleID: "art-future",
            contentVersion: 3,
            detectedLanguage: "en",
            blocks: v1Payload.blocks,
            contentFormat: "markdown_v99",
            markdownBody: "# Future Syntax\n\nBody"
        )
        let futureResolved = MarkdownBlockProjector.resolveBlocks(from: futurePayload, preferMarkdown: true)
        #expect(futureResolved.blocks == v1Payload.blocks)

        // Kill-switch OFF (preferMarkdown: false) must fall back to payload.blocks even for markdown_v1
        let mdPayload = ArticleContentPayload(
            articleID: "art-md",
            contentVersion: 2,
            detectedLanguage: "en",
            blocks: v1Payload.blocks,
            contentFormat: "markdown_v1",
            markdownBody: "**Bold** prose"
        )
        let killSwitchResolved = MarkdownBlockProjector.resolveBlocks(from: mdPayload, preferMarkdown: false)
        #expect(killSwitchResolved.blocks == v1Payload.blocks)

        let enabledResolved = MarkdownBlockProjector.resolveBlocks(from: mdPayload, preferMarkdown: true)
        #expect(enabledResolved.blocks.first?.plainText == "Bold prose")
        #expect(enabledResolved.blocks.first?.richSpans == [RichSpan(start: 0, end: 4, kind: "bold", href: nil)])
    }

    @Test("ReaderPodAPIClient sends additive X-ReaderPod-Content-Format: markdown_v1 capability header")
    func apiClientSendsMarkdownCapabilityHeader() async throws {
        let responseJSON = """
        {
          "schema_version": 1,
          "article_id": "art-md-api",
          "content_version": 2,
          "detected_language": "en",
          "content_format": "markdown_v1",
          "markdown_body": "Read **clearly**.",
          "content_sha256": "abc123",
          "blocks": [
            {
              "locator_id": "blk_v1_0000_00000001",
              "position": 0,
              "block_type": "paragraph",
              "plain_text": "Read clearly."
            }
          ]
        }
        """
        let transport = RecordingHeaderTransport(responseBody: Data(responseJSON.utf8))
        let client = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.readerpod.example/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "test-token"),
            transport: transport
        )

        let payload = try await client.getArticleContent(itemID: "item-1", preferMarkdown: true)
        #expect(transport.lastHeaders["X-ReaderPod-Content-Format"] == "markdown_v1")
        #expect(payload.contentFormat == "markdown_v1")
        #expect(payload.markdownBody == "Read **clearly**.")

        _ = try await client.getArticleContent(itemID: "item-1", preferMarkdown: false)
        #expect(transport.lastHeaders["X-ReaderPod-Content-Format"] == nil)
    }

    // MARK: - Issue #33 / #34 Parse Performance Budget & Upgrade/Rollback Matrix

    @Test("Cold and warm MarkdownBlockProjector parse latencies stay within long-form and #38 newsletter budgets")
    func coldAndWarmParseLatencyMeetsLongFormAndNewsletterBudgets() throws {
        var longFormSections: [String] = []
        longFormSections.reserveCapacity(140)
        for idx in 1...20 {
            longFormSections.append("## Section \(idx): Distributed Reading Systems & Multilingual Fidelity")
            longFormSections.append(
                "Long-form reading pipelines preserve **typographic nuance**, *semantic links*, and `deterministic locators` across [open specifications](https://example.org/spec/\(idx)) without duplicating prose."
            )
            longFormSections.append(
                "中文长文排版 🚀 需要确保 **UTF-16 偏移量**在 Edge、Django 与 Swift 之间完全一致，并保护 $100 与 $200 货币文本。"
            )
            longFormSections.append("> Architectural restraint in section \(idx) keeps scroll performance locked at 120Hz.")
            longFormSections.append("- **Primary invariant \(idx)**: Single authoritative Markdown source per version.")
            longFormSections.append("- *Secondary invariant \(idx)*: Minimal sidecar with zero duplicated prose.")
            longFormSections.append("![Figure \(idx) pipeline diagram](https://cdn.example.org/fig-\(idx).png)")
        }
        let longFormMarkdown = longFormSections.joined(separator: "\n\n")

        let newsletterMarkdown = """
        ## Morning Markets & AI Digest

        Cloud infrastructure spending hit $1.4B in Q4. Read the [Q4 Cloud Report](https://research.example.com/reports/q4-cloud?digest_id=q4_2026&ref=digest) and [Isolate Latency Notes](https://benchmarks.example.com/v8-isolates?sig=9988).

        | Metric | Q3 | Q4 |
        | --- | --- | --- |
        | Global Revenue | $1.1B | $1.4B |
        | Active Readers | 420K | 585K |

        - **Edge Workers**: Sub-10ms p95 cold start across regions.
        - *Storage*: Immutable Markdown artifacts with deterministic locators.

        ![Q4 Growth Chart](https://cdn.example.com/charts/q4-growth.png)
        """

        let clock = ContinuousClock()

        let longColdStart = clock.now
        let longCold = MarkdownBlockProjector.project(markdown: longFormMarkdown)
        let longColdDuration = clock.now - longColdStart
        let longColdMs = Double(longColdDuration.components.seconds) * 1000.0
            + Double(longColdDuration.components.attoseconds) / 1e15

        let iterations = 10
        let longWarmStart = clock.now
        var longWarmLast = longCold
        for _ in 0..<iterations {
            longWarmLast = MarkdownBlockProjector.project(markdown: longFormMarkdown)
        }
        let longWarmDuration = clock.now - longWarmStart
        let longWarmAvgMs = (Double(longWarmDuration.components.seconds) * 1000.0
            + Double(longWarmDuration.components.attoseconds) / 1e15) / Double(iterations)

        let nlColdStart = clock.now
        let nlCold = MarkdownBlockProjector.project(markdown: newsletterMarkdown)
        let nlColdDuration = clock.now - nlColdStart
        let nlColdMs = Double(nlColdDuration.components.seconds) * 1000.0
            + Double(nlColdDuration.components.attoseconds) / 1e15

        let nlWarmStart = clock.now
        var nlWarmLast = nlCold
        for _ in 0..<iterations {
            nlWarmLast = MarkdownBlockProjector.project(markdown: newsletterMarkdown)
        }
        let nlWarmDuration = clock.now - nlWarmStart
        let nlWarmAvgMs = (Double(nlWarmDuration.components.seconds) * 1000.0
            + Double(nlWarmDuration.components.attoseconds) / 1e15) / Double(iterations)

        print(
            String(
                format: "[MarkdownBench] 140-block cold=%.2fms warm_avg=%.2fms | #38-newsletter cold=%.2fms warm_avg=%.2fms",
                longColdMs, longWarmAvgMs, nlColdMs, nlWarmAvgMs
            )
        )

        #expect(longCold.blocks.count == 140)
        #expect(longWarmLast.blocks.map(\.locatorID) == longCold.blocks.map(\.locatorID))
        #expect(nlCold.blocks.count == 6)
        #expect(nlWarmLast.blocks.map(\.locatorID) == nlCold.blocks.map(\.locatorID))
        #expect(nlCold.blocks.contains(where: { $0.blockType == "table" }))
        #expect(nlCold.blocks.contains(where: { $0.blockType == "image" && $0.mediaRef == "https://cdn.example.com/charts/q4-growth.png" }))

        // Generous TSan-safe CI ceilings (non-TSan typically < 10ms / < 1ms)
        #expect(longColdMs < 500.0, "140-block cold parse exceeded 500ms budget: \(longColdMs)ms")
        #expect(longWarmAvgMs < 200.0, "140-block warm parse exceeded 200ms budget: \(longWarmAvgMs)ms")
        #expect(nlColdMs < 100.0, "#38 newsletter cold parse exceeded 100ms budget: \(nlColdMs)ms")
        #expect(nlWarmAvgMs < 50.0, "#38 newsletter warm parse exceeded 50ms budget: \(nlWarmAvgMs)ms")
    }

    @Test("Upgrade/rollback matrix (json_v1 -> markdown_v1 -> rollback -> unknown v99) preserves user highlight locators")
    func v1ToMarkdownToRollbackMixedClientCompatibilityMatrix() throws {
        let legacyHeadingLocator = "blk_v1_0000_58942969"
        let legacyBodyLocator = "blk_v1_0001_a1b2c3d4"
        let oldAliasLocator = "blk_v1_0001_oldalias"
        let legacyBlocks = [
            ContentBlock(
                locatorID: legacyHeadingLocator,
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: "The Need to Read"
            ),
            ContentBlock(
                locatorID: legacyBodyLocator,
                position: 1,
                blockType: "paragraph",
                plainText: "Good writing sharpens thinking across every language."
            )
        ]

        // Stage 1: Legacy json_v1 server response
        let v1Payload = ArticleContentPayload(
            articleID: "7ff1243b-2f84-41ca-a066-bfbe0dbf9d08",
            contentVersion: 1,
            detectedLanguage: "en",
            blocks: legacyBlocks,
            contentFormat: "json_v1"
        )
        let stage1 = MarkdownBlockProjector.resolveBlocks(from: v1Payload, preferMarkdown: true)
        #expect(stage1.blocks.map(\.locatorID) == [legacyHeadingLocator, legacyBodyLocator])

        // Stage 2: Migrated markdown_v1 response with sidecar legacy_v1_locator_id + alias
        let mdBody = "# The Need to Read\n\n**Good writing** sharpens thinking across every language."
        let sidecar = MarkdownSidecar(
            schemaVersion: 1,
            contentFormat: "markdown_v1",
            contentSha256: LocatorBuilder.sha256Hex(mdBody),
            blocks: [
                MarkdownSidecarBlock(
                    locatorID: legacyHeadingLocator,
                    position: 0,
                    blockType: "heading",
                    level: 1,
                    legacyV1LocatorID: legacyHeadingLocator
                ),
                MarkdownSidecarBlock(
                    locatorID: legacyBodyLocator,
                    position: 1,
                    blockType: "paragraph",
                    legacyV1LocatorID: legacyBodyLocator
                )
            ],
            locatorAliases: [oldAliasLocator: legacyBodyLocator]
        )
        let mdPayload = ArticleContentPayload(
            articleID: "7ff1243b-2f84-41ca-a066-bfbe0dbf9d08",
            contentVersion: 1,
            detectedLanguage: "en",
            blocks: legacyBlocks,
            contentFormat: "markdown_v1",
            markdownBody: mdBody,
            contentSha256: LocatorBuilder.sha256Hex(mdBody),
            sidecar: sidecar
        )
        let stage2 = MarkdownBlockProjector.resolveBlocks(from: mdPayload, preferMarkdown: true)
        #expect(stage2.blocks.map(\.locatorID) == [legacyHeadingLocator, legacyBodyLocator])
        #expect(stage2.blocks[1].richSpans == [RichSpan(start: 0, end: 12, kind: "bold", href: nil)])
        #expect(LocatorBuilder.resolveLocator(oldAliasLocator, aliases: stage2.locatorAliases) == legacyBodyLocator)

        // Stage 3: Client kill-switch rollback (preferMarkdown: false) -> identical locators from blocks[]
        let stage3Rollback = MarkdownBlockProjector.resolveBlocks(from: mdPayload, preferMarkdown: false)
        #expect(stage3Rollback.blocks.map(\.locatorID) == [legacyHeadingLocator, legacyBodyLocator])

        // Stage 4: Unknown future content_format ("markdown_v99") -> fail-safe fallback with identical locators
        let futurePayload = ArticleContentPayload(
            articleID: "7ff1243b-2f84-41ca-a066-bfbe0dbf9d08",
            contentVersion: 2,
            detectedLanguage: "en",
            blocks: legacyBlocks,
            contentFormat: "markdown_v99",
            markdownBody: mdBody,
            sidecar: sidecar
        )
        let stage4Future = MarkdownBlockProjector.resolveBlocks(from: futurePayload, preferMarkdown: true)
        #expect(stage4Future.blocks.map(\.locatorID) == [legacyHeadingLocator, legacyBodyLocator])
    }

    // Embedded copy of evals/markdown-v1-conformance.json used only if tests execute outside repo tree.
    private static let embeddedConformanceJSON = """
    {
      "schema_version": 1,
      "content_format": "markdown_v1",
      "dialect": "gfm+math+footnotes+controlled-html",
      "offset_encoding": "utf16",
      "cases": [
        {
          "id": "conf-01-prose-inline-spans",
          "description": "Heading, inline bold/italic/code/strike/link with UTF-16 offsets, divider, blockquote",
          "markdown_body": "# Designing Calm Readers\\n\\nModern reading requires **clarity**, *restraint*, `fast AST`, ~~noise~~, and [open specs](https://example.org/spec).\\n\\n---\\n\\n> Simplicity is prerequisite for reliability.",
          "expected_blocks": [
            { "position": 0, "block_type": "heading", "level": 1, "plain_text": "Designing Calm Readers", "locator_id": "blk_v1_0000_db9daa25", "rich_spans": [] },
            {
              "position": 1, "block_type": "paragraph", "level": null,
              "plain_text": "Modern reading requires clarity, restraint, fast AST, noise, and open specs.",
              "locator_id": "blk_v1_0001_110f2333",
              "rich_spans": [
                { "start": 24, "end": 31, "kind": "bold", "href": null },
                { "start": 33, "end": 42, "kind": "italic", "href": null },
                { "start": 44, "end": 52, "kind": "code", "href": null },
                { "start": 54, "end": 59, "kind": "strike", "href": null },
                { "start": 65, "end": 75, "kind": "link", "href": "https://example.org/spec" }
              ]
            },
            { "position": 2, "block_type": "divider", "level": null, "plain_text": "", "locator_id": "blk_v1_0002_002cd6bb", "rich_spans": [] },
            { "position": 3, "block_type": "blockquote", "level": null, "plain_text": "Simplicity is prerequisite for reliability.", "locator_id": "blk_v1_0003_df847c3b", "rich_spans": [] }
          ]
        },
        {
          "id": "conf-02-cjk-surrogate-utf16",
          "description": "CJK, emoji surrogate pair (2 UTF-16 units), combining accent, and UTF-16 span offsets",
          "markdown_body": "中文排版 🚀 **核心原则**与 cafe\\u0301 的 [说明](https://example.org/cjk)。",
          "expected_blocks": [
            {
              "position": 0, "block_type": "paragraph", "level": null,
              "plain_text": "中文排版 🚀 核心原则与 cafe\\u0301 的 说明。",
              "locator_id": "blk_v1_0000_0efe878f",
              "rich_spans": [
                { "start": 8, "end": 12, "kind": "bold", "href": null },
                { "start": 22, "end": 24, "kind": "link", "href": "https://example.org/cjk" }
              ]
            }
          ]
        },
        {
          "id": "conf-03-lists-code-table-formula-image",
          "description": "Nested list items, fenced code, GFM table, fenced math formula, standalone image",
          "markdown_body": "- Top item one\\n  - Nested child item\\n- Top item two\\n\\n```swift\\nlet x = 42\\n```\\n\\n| Parser | License |\\n| --- | --- |\\n| markdown-it | MIT |\\n| swift-markdown | Apache-2.0 |\\n\\n```math\\nE = mc^2\\n```\\n\\n![Diagram caption](https://cdn.example.org/fig1.png)",
          "expected_blocks": [
            { "position": 0, "block_type": "list_item", "level": 1, "plain_text": "Top item one", "locator_id": "blk_v1_0000_63b2e02d", "rich_spans": [] },
            { "position": 1, "block_type": "list_item", "level": 2, "plain_text": "Nested child item", "locator_id": "blk_v1_0001_24100238", "rich_spans": [] },
            { "position": 2, "block_type": "list_item", "level": 1, "plain_text": "Top item two", "locator_id": "blk_v1_0002_db4bfdee", "rich_spans": [] },
            { "position": 3, "block_type": "code", "level": null, "plain_text": "let x = 42", "locator_id": "blk_v1_0003_bb46ed2a", "rich_spans": [] },
            { "position": 4, "block_type": "table", "level": null, "plain_text": "Parser | License\\nmarkdown-it | MIT\\nswift-markdown | Apache-2.0", "locator_id": "blk_v1_0004_c98a1b04", "rich_spans": [] },
            { "position": 5, "block_type": "formula", "level": null, "plain_text": "E = mc^2", "locator_id": "blk_v1_0005_2820951a", "rich_spans": [] },
            { "position": 6, "block_type": "image", "level": null, "plain_text": "Diagram caption", "media_ref": "https://cdn.example.org/fig1.png", "locator_id": "blk_v1_0006_bcde4a1f", "rich_spans": [] }
          ]
        },
        {
          "id": "conf-04-xss-link-filter-and-rtl",
          "description": "Unsafe javascript: links stripped from rich_spans while keeping safe links and RTL prose intact",
          "markdown_body": "Visit [click me](javascript:alert(1)) and [safe link](https://example.org/ok).\\n\\nمرحبا بالعالم في قارئ النصوص",
          "expected_blocks": [
            {
              "position": 0, "block_type": "paragraph", "level": null,
              "plain_text": "Visit click me and safe link.",
              "locator_id": "blk_v1_0000_2411e8c6",
              "rich_spans": [
                { "start": 19, "end": 28, "kind": "link", "href": "https://example.org/ok" }
              ]
            },
            { "position": 1, "block_type": "paragraph", "level": null, "plain_text": "مرحبا بالعالم في قارئ النصوص", "locator_id": "blk_v1_0001_40985648", "rich_spans": [] }
          ]
        },
        {
          "id": "conf-05-sidecar-media-and-legacy-locator",
          "description": "Sidecar promotes cover metadata and preserves historical legacy_v1_locator_id without silent re-anchoring",
          "markdown_body": "![Lead cover photo](https://cdn.example.org/hero.jpg)\\n\\nOpening paragraph with preserved legacy locator.",
          "sidecar": {
            "schema_version": 1,
            "content_format": "markdown_v1",
            "dialect": "gfm+math+footnotes+controlled-html",
            "offset_encoding": "utf16",
            "content_sha256": "110bcd5fa34040ba5102b6c2dca37453b975492330dbb82f42888e83c6e4dd75",
            "blocks": [
              { "locator_id": "blk_v1_0000_legacy01", "position": 0, "block_type": "cover", "level": null, "media_ref": "https://cdn.example.org/hero.jpg", "caption": "Lead cover photo", "legacy_v1_locator_id": "blk_v1_0000_legacy01" },
              { "locator_id": "blk_v1_0001_legacy02", "position": 1, "block_type": "paragraph", "level": null, "legacy_v1_locator_id": "blk_v1_0001_legacy02" }
            ],
            "locator_aliases": { "blk_v1_0001_oldalias": "blk_v1_0001_legacy02" }
          },
          "expected_blocks": [
            { "position": 0, "block_type": "cover", "level": null, "plain_text": "Lead cover photo", "media_ref": "https://cdn.example.org/hero.jpg", "locator_id": "blk_v1_0000_legacy01", "rich_spans": [] },
            { "position": 1, "block_type": "paragraph", "level": null, "plain_text": "Opening paragraph with preserved legacy locator.", "locator_id": "blk_v1_0001_legacy02", "rich_spans": [] }
          ]
        },
        {
          "id": "conf-06-newsletter-digest-table-links",
          "description": "Content G (#38) newsletter digest: H2 heading, multi-link paragraph with query hrefs + currency, GFM metrics table, styled list items, and figure image",
          "markdown_body": "## Morning Markets & AI Digest\\n\\nCloud infrastructure spending hit $1.4B in Q4. Read the [Q4 Cloud Report](https://research.example.com/reports/q4-cloud?digest_id=q4_2026&ref=digest) and [Isolate Latency Notes](https://benchmarks.example.com/v8-isolates?sig=9988).\\n\\n| Metric | Q3 | Q4 |\\n| --- | --- | --- |\\n| Global Revenue | $1.1B | $1.4B |\\n| Active Readers | 420K | 585K |\\n\\n- **Edge Workers**: Sub-10ms p95 cold start across regions.\\n- *Storage*: Immutable Markdown artifacts with deterministic locators.\\n\\n![Q4 Growth Chart](https://cdn.example.com/charts/q4-growth.png)",
          "expected_blocks": [
            { "position": 0, "block_type": "heading", "level": 2, "plain_text": "Morning Markets & AI Digest", "locator_id": "blk_v1_0000_5f56110f", "rich_spans": [] },
            {
              "position": 1, "block_type": "paragraph", "level": null,
              "plain_text": "Cloud infrastructure spending hit $1.4B in Q4. Read the Q4 Cloud Report and Isolate Latency Notes.",
              "locator_id": "blk_v1_0001_be581b12",
              "rich_spans": [
                { "start": 56, "end": 71, "kind": "link", "href": "https://research.example.com/reports/q4-cloud?digest_id=q4_2026&ref=digest" },
                { "start": 76, "end": 97, "kind": "link", "href": "https://benchmarks.example.com/v8-isolates?sig=9988" }
              ]
            },
            { "position": 2, "block_type": "table", "level": null, "plain_text": "Metric | Q3 | Q4\\nGlobal Revenue | $1.1B | $1.4B\\nActive Readers | 420K | 585K", "locator_id": "blk_v1_0002_ab7f70ab", "rich_spans": [] },
            {
              "position": 3, "block_type": "list_item", "level": 1,
              "plain_text": "Edge Workers: Sub-10ms p95 cold start across regions.",
              "locator_id": "blk_v1_0003_1870d45f",
              "rich_spans": [{ "start": 0, "end": 12, "kind": "bold", "href": null }]
            },
            {
              "position": 4, "block_type": "list_item", "level": 1,
              "plain_text": "Storage: Immutable Markdown artifacts with deterministic locators.",
              "locator_id": "blk_v1_0004_ee99b3a0",
              "rich_spans": [{ "start": 0, "end": 7, "kind": "italic", "href": null }]
            },
            { "position": 5, "block_type": "image", "level": null, "plain_text": "Q4 Growth Chart", "media_ref": "https://cdn.example.com/charts/q4-growth.png", "locator_id": "blk_v1_0005_9b2540ed", "rich_spans": [] }
          ]
        }
      ]
    }
    """
}
