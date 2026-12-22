import Foundation
import ReaderPodCore
import Testing

struct ReaderPodLinksTests {
    @Test("Sharing opens the configured app and keeps the original link, state and note")
    func shareDestinations() throws {
        let fields = [
            URLQueryItem(name: "url", value: "https://example.org/p?a=1&b=2#story"),
            URLQueryItem(name: "idempotencyKey", value: "fixture-123"),
            URLQueryItem(name: "tags", value: "语言,Books"),
            URLQueryItem(name: "note", value: "Café & 读书 📚 + 50%"),
            URLQueryItem(name: "favorite", value: "1"),
            URLQueryItem(name: "archive", value: "1")
        ]
        for scheme in ["readerpod", "readerpod-dev", "readerpod-qa"] {
            for mask in 0..<(1 << fields.count) {
                let items = fields.indices.filter { mask & (1 << $0) != 0 }.map { fields[$0] }
                let url = try #require(ReaderPodLinks.saveURL(appScheme: scheme, queryItems: items))
                let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
                #expect(parts.scheme == scheme)
                #expect(parts.host == "save")
                #expect((parts.queryItems ?? []) == items)
                #expect(parts.fragment == nil)
            }
        }
    }

    @Test("The MCP agent example uses the current service via OAuth and stays hidden when unconfigured")
    func libraryExamples() throws {
        for host in ["dev.example.org", "release.example.org", "localhost:8443"] {
            for path in ["/v1", "/v1/", "/test/v1"] {
                let base = try #require(URL(string: "https://\(host)\(path)"))
                let endpoint = try #require(MCPAgentConfigurationBuilder.mcpEndpointURL(from: base))
                let snippet = MCPAgentConfigurationBuilder.configurationSnippet(for: .claudeCode, endpointURL: endpoint)
                #expect(endpoint.absoluteString.hasPrefix("https://\(host)"))
                #expect(endpoint.absoluteString.hasSuffix("/v1/mcp"))
                #expect(snippet.contains(endpoint.absoluteString))
                #expect(!snippet.contains("Authorization"))
                #expect(!snippet.contains("Bearer"))
            }
        }
        for raw in ["http://example.org/v1", "readerpod-unconfigured://api", "/v1"] {
            let base = try #require(URL(string: raw))
            #expect(MCPAgentConfigurationBuilder.mcpEndpointURL(from: base) == nil)
        }
    }
}
