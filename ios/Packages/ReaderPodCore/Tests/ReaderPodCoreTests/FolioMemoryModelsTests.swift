import Foundation
import ReaderPodCore
import Testing

struct FolioMemoryModelsTests {
    @Test func parseAndSerializeRoundTripPreservesSectionsAndItems() {
        let initial = """
        # Reading Memory

        ## Background
        - Systems engineer working on iOS and edge infrastructure
        - Reads both English and Chinese long-form essays

        ## Interests
        * Distributed storage and consensus
        1. Typography and editorial design

        ## Current Focus
        - Building ReaderPod Folio personalization

        ## Reading Style
        - Prefer answer-first summaries with technical tradeoffs
        """

        let parsed = FolioMemoryDocumentCodec.parseSections(from: initial)
        #expect(parsed.count == 4)
        #expect(parsed[0].heading == "Background")
        #expect(parsed[0].items == [
            "Systems engineer working on iOS and edge infrastructure",
            "Reads both English and Chinese long-form essays",
        ])
        #expect(parsed[1].heading == "Interests")
        #expect(parsed[1].items == [
            "Distributed storage and consensus",
            "Typography and editorial design",
        ])
        #expect(parsed[2].heading == "Current Focus")
        #expect(parsed[2].items == ["Building ReaderPod Folio personalization"])
        #expect(parsed[3].heading == "Reading Style")
        #expect(parsed[3].items == ["Prefer answer-first summaries with technical tradeoffs"])

        let serialized = FolioMemoryDocumentCodec.serialize(sections: parsed)
        let reparsed = FolioMemoryDocumentCodec.parseSections(from: serialized)
        #expect(reparsed == parsed)
    }

    @Test func addingAndRemovingItemsDeduplicatesAndPreservesOrder() {
        let starter = FolioMemoryDocumentCodec.parseSections(from: FolioMemoryDocumentCodec.starterMarkdown)
        #expect(starter.map(\.heading) == ["Background", "Interests", "Current Focus", "Reading Style"])
        #expect(starter.allSatisfy { $0.items.isEmpty })

        let added = FolioMemoryDocumentCodec.addingItem("Rust & Swift concurrency", toSection: "Interests", in: starter)
        let deduped = FolioMemoryDocumentCodec.addingItem("rust & swift concurrency", toSection: "interests", in: added)
        #expect(deduped[1].items == ["Rust & Swift concurrency"])

        let withCustom = FolioMemoryDocumentCodec.addingItem("Semiconductors", toSection: "Topics to Watch", in: deduped)
        #expect(withCustom.count == 5)
        #expect(withCustom[4].heading == "Topics to Watch")
        #expect(withCustom[4].items == ["Semiconductors"])

        let removed = FolioMemoryDocumentCodec.removingItem(at: 0, fromSection: "Interests", in: withCustom)
        #expect(removed[1].items.isEmpty)
    }

    @Test func utf8ByteLimitAccuratelyCountsMultibyteCJK() {
        let withinLimit = String(repeating: "a", count: FolioMemoryDocumentCodec.maxUTF8Bytes)
        #expect(FolioMemoryDocumentCodec.utf8ByteCount(of: withinLimit) == 16_384)
        #expect(!FolioMemoryDocumentCodec.exceedsByteLimit(withinLimit))

        // Each CJK character is 3 UTF-8 bytes: 5,462 * 3 = 16,386 > 16,384
        let overLimitCJK = String(repeating: "读", count: 5_462)
        #expect(FolioMemoryDocumentCodec.utf8ByteCount(of: overLimitCJK) == 16_386)
        #expect(FolioMemoryDocumentCodec.exceedsByteLimit(overLimitCJK))
    }

    @Test func decodesMemoryAndDistillDTOsFromBackendJSON() throws {
        let memoryJSON = """
        {
          "content_markdown": "# Reading Memory\\n\\n## Background\\n- Product designer\\n",
          "auto_inject_enabled": false,
          "updated_at": "2026-12-19T18:00:00Z",
          "sections": [
            { "heading": "Background", "items": ["Product designer"] }
          ],
          "byte_length": 54,
          "max_bytes": 16384,
          "is_starter_template": false
        }
        """
        let decoded = try JSONDecoder().decode(FolioMemoryDocumentDTO.self, from: Data(memoryJSON.utf8))
        #expect(decoded.autoInjectEnabled == false)
        #expect(decoded.updatedAt == "2026-12-19T18:00:00Z")
        #expect(decoded.sections == [FolioMemorySection(heading: "Background", items: ["Product designer"])])
        #expect(decoded.byteLength == 54)
        #expect(decoded.maxBytes == 16_384)
        #expect(decoded.isStarterTemplate == false)

        let distillJSON = """
        {
          "proposed_markdown": "# Reading Memory\\n\\n## Interests\\n- Edge AI\\n",
          "additions": ["[Interests] Edge AI"],
          "structured_additions": [{ "section": "Interests", "entry": "Edge AI" }],
          "current_markdown": "# Reading Memory\\n",
          "unchanged": false
        }
        """
        let distill = try JSONDecoder().decode(FolioMemoryDistillResponseDTO.self, from: Data(distillJSON.utf8))
        #expect(distill.additions == ["[Interests] Edge AI"])
        #expect(distill.structuredAdditions == [FolioMemoryStructuredAdditionDTO(section: "Interests", entry: "Edge AI")])
        #expect(distill.unchanged == false)
    }

    @Test func mcpConfigurationBuilderGeneratesValidJSONWithPlaceholderTokenOnly() throws {
        let baseWithoutV1 = try #require(URL(string: "https://getreaderpod.app"))
        let baseWithV1 = try #require(URL(string: "https://getreaderpod.app/v1"))
        let insecureHTTP = try #require(URL(string: "http://getreaderpod.app/v1"))

        let endpointA = try #require(MCPAgentConfigurationBuilder.mcpEndpointURL(from: baseWithoutV1))
        let endpointB = try #require(MCPAgentConfigurationBuilder.mcpEndpointURL(from: baseWithV1))
        #expect(endpointA.absoluteString == "https://getreaderpod.app/v1/mcp")
        #expect(endpointB.absoluteString == "https://getreaderpod.app/v1/mcp")
        #expect(MCPAgentConfigurationBuilder.mcpEndpointURL(from: insecureHTTP) == nil)

        for client in MCPAgentClientKind.allCases {
            let snippet = MCPAgentConfigurationBuilder.configurationSnippet(for: client, endpointURL: endpointA)
            #expect(snippet.contains("<YOUR_API_TOKEN>"))
            #expect(!snippet.contains("rp_live_"))
            #expect(snippet.contains("https://getreaderpod.app/v1/mcp"))
            let jsonObj = try JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any]
            let servers = try #require(jsonObj?["mcpServers"] as? [String: Any])
            let rp = try #require(servers["readerpod"] as? [String: Any])
            let headers = try #require(rp["headers"] as? [String: String])
            #expect(headers["Authorization"] == "Bearer <YOUR_API_TOKEN>")
        }
    }

    @Test func apiClientFolioMemoryRoutesSendExpectedMethodsAndPaths() async throws {
        final class StubTransport: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var requests: [URLRequest] = []

            var capturedRequests: [URLRequest] {
                lock.withLock { requests }
            }

            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                lock.withLock { requests.append(request) }
                let url = try #require(request.url)
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                if url.path.hasSuffix("/folio/memory/distill") {
                    let body = """
                    {"proposed_markdown":"# Reading Memory\\n","additions":["[Interests] Compilers"],"unchanged":false}
                    """
                    return (Data(body.utf8), response)
                }
                let body = """
                {"content_markdown":"# Reading Memory\\n\\n## Interests\\n- Compilers\\n","auto_inject_enabled":true,"updated_at":"2026-12-19T19:00:00Z","sections":[{"heading":"Interests","items":["Compilers"]}],"byte_length":46,"max_bytes":16384,"is_starter_template":false}
                """
                return (Data(body.utf8), response)
            }
        }

        let transport = StubTransport()
        let baseURL = try #require(URL(string: "https://getreaderpod.app/v1"))
        let client = ReaderPodAPIClient(
            baseURL: baseURL,
            tokenProvider: StaticAuthTokenProvider(token: "test-jwt"),
            transport: transport
        )

        let fetched = try await client.getFolioMemory()
        #expect(fetched.sections.first?.heading == "Interests")

        let updated = try await client.updateFolioMemory(
            FolioMemoryUpdateRequest(contentMarkdown: fetched.contentMarkdown, autoInjectEnabled: true)
        )
        #expect(updated.autoInjectEnabled == true)

        let distilled = try await client.distillFolioMemory(
            FolioMemoryDistillRequest(recentHighlights: [FolioMemoryHighlightInput(quote: "Compilers are fun")])
        )
        #expect(distilled.additions == ["[Interests] Compilers"])

        let methods = transport.capturedRequests.map(\.httpMethod)
        let paths = transport.capturedRequests.compactMap(\.url?.path)
        #expect(methods == ["GET", "PUT", "POST"])
        #expect(paths == ["/v1/folio/memory", "/v1/folio/memory", "/v1/folio/memory/distill"])
    }

    @Test func provenanceEntriesRoundTripAndPreservePlainBullets() {
        // Plain bullet stays untouched
        let plain = FolioMemoryDocumentCodec.parseEntry(from: "Likes systems architecture")
        #expect(plain == FolioMemoryEntry(text: "Likes systems architecture"))
        #expect(!plain.hasProvenance)
        #expect(FolioMemoryDocumentCodec.formatEntry(plain) == "Likes systems architecture")

        // Cited bullet with ID, title (with brackets), and ISO timestamp normalizes & round-trips cleanly
        let cited = FolioMemoryEntry(
            text: "Prefers usage-based pricing over seat tiers",
            sourceItemID: "item_123",
            sourceTitle: "Pricing in AI [2026]",
            recordedAt: "2026-12-19T14:22:00Z"
        )
        let formatted = FolioMemoryDocumentCodec.formatEntry(cited)
        #expect(
            formatted == "Prefers usage-based pricing over seat tiers · [Pricing in AI (2026)](readerpod://item/item_123) · 2026-12-19"
        )
        let reparsed = FolioMemoryDocumentCodec.parseEntry(from: formatted)
        #expect(reparsed == FolioMemoryEntry(
            text: "Prefers usage-based pricing over seat tiers",
            sourceItemID: "item_123",
            sourceTitle: "Pricing in AI (2026)",
            recordedAt: "2026-12-19"
        ))
        #expect(reparsed.hasProvenance)

        // Title-only CJK entry rejects traversal IDs and invalid calendar dates
        let cjk = FolioMemoryEntry(
            text: "偏好按用量计费模型",
            sourceItemID: "../etc/passwd",
            sourceTitle: "AI 产品定价策略",
            recordedAt: "2026-02-31"
        )
        let formattedCJK = FolioMemoryDocumentCodec.formatEntry(cjk)
        #expect(formattedCJK == "偏好按用量计费模型 · [AI 产品定价策略](readerpod://source)")
        #expect(FolioMemoryDocumentCodec.parseEntry(from: formattedCJK) == FolioMemoryEntry(
            text: "偏好按用量计费模型",
            sourceItemID: nil,
            sourceTitle: "AI 产品定价策略",
            recordedAt: nil
        ))

        // Full document round-trip with mixed plain + cited bullets
        let sections = [
            FolioMemorySection(heading: "Background", items: ["Likes systems architecture"]),
            FolioMemorySection(heading: "Current Focus", entries: [reparsed]),
        ]
        let md = FolioMemoryDocumentCodec.serialize(sections: sections)
        let parsedSections = FolioMemoryDocumentCodec.parseSections(from: md)
        #expect(parsedSections == sections)
        #expect(parsedSections[1].entries.first?.sourceItemID == "item_123")
        #expect(parsedSections[1].entries.first?.sourceTitle == "Pricing in AI (2026)")
        #expect(parsedSections[1].entries.first?.recordedAt == "2026-12-19")
    }

    @Test func decodesCitedEntriesAndSupersedingDistillProposalsWithBackwardCompat() throws {
        let citedMemoryJSON = """
        {
          "content_markdown": "# Reading Memory\\n\\n## Current Focus\\n- Prefers usage-based pricing · [Pricing in AI](readerpod://item/item_123) · 2026-12-19\\n",
          "auto_inject_enabled": true,
          "updated_at": "2026-12-19T19:00:00Z",
          "sections": [
            {
              "heading": "Current Focus",
              "items": ["Prefers usage-based pricing · [Pricing in AI](readerpod://item/item_123) · 2026-12-19"],
              "entries": [
                {
                  "text": "Prefers usage-based pricing",
                  "source_item_id": "item_123",
                  "source_title": "Pricing in AI",
                  "recorded_at": "2026-12-19"
                }
              ]
            }
          ],
          "byte_length": 120,
          "max_bytes": 16384,
          "is_starter_template": false
        }
        """
        let doc = try JSONDecoder().decode(FolioMemoryDocumentDTO.self, from: Data(citedMemoryJSON.utf8))
        #expect(doc.sections.count == 1)
        #expect(doc.sections[0].entries.first?.text == "Prefers usage-based pricing")
        #expect(doc.sections[0].entries.first?.sourceItemID == "item_123")
        #expect(doc.sections[0].entries.first?.sourceTitle == "Pricing in AI")
        #expect(doc.sections[0].entries.first?.recordedAt == "2026-12-19")

        let distillJSON = """
        {
          "proposed_markdown": "# Reading Memory\\n\\n## Current Focus\\n- Prefers usage-based pricing · [Pricing in AI](readerpod://item/item_123) · 2026-12-19\\n",
          "additions": ["[Current Focus] Prefers usage-based pricing"],
          "structured_additions": [{ "section": "Current Focus", "entry": "Prefers usage-based pricing" }],
          "proposals": [
            {
              "action": "update",
              "section": "Current Focus",
              "text": "Prefers usage-based pricing",
              "replaces_text": "Prefers seat-based SaaS pricing",
              "source_item_id": "item_123",
              "source_title": "Pricing in AI",
              "recorded_at": "2026-12-19"
            },
            {
              "action": "add",
              "section": "Interests",
              "text": "Tracks inference unit economics",
              "replaces_text": null,
              "source_item_id": "item_123",
              "source_title": "Pricing in AI",
              "recorded_at": "2026-12-19"
            }
          ],
          "unchanged": false
        }
        """
        let distill = try JSONDecoder().decode(FolioMemoryDistillResponseDTO.self, from: Data(distillJSON.utf8))
        #expect(distill.proposals.count == 2)
        #expect(distill.proposals[0].action == .update)
        #expect(distill.proposals[0].replacesText == "Prefers seat-based SaaS pricing")
        #expect(distill.proposals[0].sourceItemID == "item_123")
        #expect(distill.proposals[1].action == .add)
        #expect(distill.effectiveProposals.count == 2)

        // Legacy response without `proposals` still synthesizes effectiveProposals cleanly
        let legacyJSON = """
        {
          "proposed_markdown": "# Reading Memory\\n",
          "additions": ["[Interests] Edge AI"],
          "unchanged": false
        }
        """
        let legacy = try JSONDecoder().decode(FolioMemoryDistillResponseDTO.self, from: Data(legacyJSON.utf8))
        #expect(legacy.proposals.isEmpty)
        #expect(legacy.effectiveProposals.count == 1)
        #expect(legacy.effectiveProposals[0].action == .add)
        #expect(legacy.effectiveProposals[0].section == "Interests")
        #expect(legacy.effectiveProposals[0].text == "Edge AI")

        // Highlight input encodes item_id & created_at
        let highlight = FolioMemoryHighlightInput(
            quote: "Usage pricing wins",
            note: "Core thesis",
            articleTitle: "Pricing in AI",
            itemID: "item_123",
            createdAt: "2026-12-19"
        )
        let encodedData = try JSONEncoder().encode(highlight)
        let encodedObj = try JSONSerialization.jsonObject(with: encodedData) as? [String: Any]
        #expect(encodedObj?["item_id"] as? String == "item_123")
        #expect(encodedObj?["created_at"] as? String == "2026-12-19")
    }
}
