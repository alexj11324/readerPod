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
}
