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

    @Test("The library command uses the current service and stays hidden when unconfigured")
    func libraryExamples() throws {
        for host in ["dev.example.org", "release.example.org", "localhost:8443"] {
            for path in ["/v1", "/v1/", "/test/v1", "/reader's/v1"] {
                let base = try #require(URL(string: "https://\(host)\(path)"))
                let command = try #require(ReaderPodLinks.libraryCommand(baseURL: base))
                let prefix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    .replacingOccurrences(of: "'", with: "%27")
                #expect(command.contains("https://\(host)/\(prefix)/library"))
                #expect(command.contains("Bearer <YOUR_API_TOKEN>"))
            }
        }
        for raw in ["http://example.org/v1", "readerpod-unconfigured://api", "/v1"] {
            let base = try #require(URL(string: raw))
            #expect(ReaderPodLinks.libraryCommand(baseURL: base) == nil)
        }
    }
}
