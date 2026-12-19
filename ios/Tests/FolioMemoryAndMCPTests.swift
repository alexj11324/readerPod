import Foundation
@testable import ReaderPod
import ReaderPodCore
import XCTest

final class FolioMemoryAndMCPTests: XCTestCase {
    private static let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]

    func testFolioMemoryAndMCPLocalizedKeysExistAcrossAllSevenLocales() throws {
        let keys = [
            "Folio Memory",
            "Personalize with Folio Memory",
            "Suggest from Highlights",
            "Connect AI Agents (MCP)",
            "Copy Configuration",
            "Approve & Save",
        ]

        for locale in Self.requiredLocales {
            let path = try XCTUnwrap(
                Bundle.main.path(forResource: locale, ofType: "lproj"),
                "Missing compiled \(locale).lproj"
            )
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in keys {
                let localized = bundle.localizedString(forKey: key, value: "", table: "Localizable")
                XCTAssertFalse(localized.isEmpty, "Empty localization for '\(key)' in \(locale)")
                if locale != "en" {
                    XCTAssertNotEqual(localized, key, "Expected translated string for '\(key)' in \(locale)")
                }
            }
        }
    }

    func testMCPEndpointAndSnippetsUsePlaceholderTokenOnly() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://getreaderpod.app/v1"))
        let endpoint = try XCTUnwrap(MCPAgentConfigurationBuilder.mcpEndpointURL(from: baseURL))
        XCTAssertEqual(endpoint.absoluteString, "https://getreaderpod.app/v1/mcp")

        for client in MCPAgentClientKind.allCases {
            let snippet = MCPAgentConfigurationBuilder.configurationSnippet(for: client, endpointURL: endpoint)
            XCTAssertTrue(snippet.contains("<YOUR_API_TOKEN>"))
            XCTAssertFalse(snippet.contains("rp_live_"))
        }
    }

    func testFolioMemoryCodecRoundTrip() {
        let sections = [
            FolioMemorySection(heading: "Background", items: ["Distributed systems engineer"]),
            FolioMemorySection(heading: "Interests", items: ["Databases", "Swift concurrency"]),
        ]
        let md = FolioMemoryDocumentCodec.serialize(sections: sections)
        let reparsed = FolioMemoryDocumentCodec.parseSections(from: md)
        XCTAssertEqual(reparsed, sections)
    }
}
