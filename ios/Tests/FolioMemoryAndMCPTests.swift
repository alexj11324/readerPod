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
            "New",
            "Updates previous note",
            "Suggested Changes",
            "Review these changes before updating your Folio Memory.",
            "Open source article %@",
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

    func testMCPEndpointAndSnippetsUseOAuthOnlyWithZeroStaticTokens() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://getreaderpod.app/v1"))
        let endpoint = try XCTUnwrap(MCPAgentConfigurationBuilder.mcpEndpointURL(from: baseURL))
        XCTAssertEqual(endpoint.absoluteString, "https://getreaderpod.app/v1/mcp")

        for client in MCPAgentClientKind.allCases {
            let snippet = MCPAgentConfigurationBuilder.configurationSnippet(for: client, endpointURL: endpoint)
            XCTAssertTrue(snippet.contains("https://getreaderpod.app/v1/mcp"))
            XCTAssertFalse(snippet.contains("Authorization"))
            XCTAssertFalse(snippet.contains("Bearer"))
            XCTAssertFalse(snippet.contains("rp_live_"))
        }
    }

    func testFolioMemoryCodecRoundTrip() {
        let citedEntry = FolioMemoryEntry(
            text: "Prefers usage-based pricing over seat tiers",
            sourceItemID: "item_123",
            sourceTitle: "Pricing in AI",
            recordedAt: "2026-12-19"
        )
        let sections = [
            FolioMemorySection(heading: "Background", items: ["Distributed systems engineer"]),
            FolioMemorySection(heading: "Interests", items: ["Databases", "Swift concurrency"]),
            FolioMemorySection(heading: "Current Focus", entries: [citedEntry]),
        ]
        let md = FolioMemoryDocumentCodec.serialize(sections: sections)
        XCTAssertTrue(md.contains("[Pricing in AI](readerpod://item/item_123) · 2026-12-19"))
        let reparsed = FolioMemoryDocumentCodec.parseSections(from: md)
        XCTAssertEqual(reparsed, sections)
        XCTAssertEqual(reparsed[2].entries.first?.sourceItemID, "item_123")
        XCTAssertEqual(reparsed[2].entries.first?.sourceTitle, "Pricing in AI")
        XCTAssertEqual(reparsed[2].entries.first?.recordedAt, "2026-12-19")
    }

    func testFolioMemorySupersedingProposalDecoding() throws {
        let json = """
        {
          "proposed_markdown": "# Reading Memory\\n\\n## Current Focus\\n- Prefers usage-based pricing · [Pricing in AI](readerpod://item/item_123) · 2026-12-19\\n",
          "additions": ["[Current Focus] Prefers usage-based pricing"],
          "proposals": [
            {
              "action": "update",
              "section": "Current Focus",
              "text": "Prefers usage-based pricing",
              "replaces_text": "Prefers seat-based SaaS pricing",
              "source_item_id": "item_123",
              "source_title": "Pricing in AI",
              "recorded_at": "2026-12-19"
            }
          ],
          "unchanged": false
        }
        """
        let decoded = try JSONDecoder().decode(FolioMemoryDistillResponseDTO.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.effectiveProposals.count, 1)
        XCTAssertEqual(decoded.effectiveProposals[0].action, .update)
        XCTAssertEqual(decoded.effectiveProposals[0].replacesText, "Prefers seat-based SaaS pricing")
        XCTAssertEqual(decoded.effectiveProposals[0].sourceTitle, "Pricing in AI")
    }
}
