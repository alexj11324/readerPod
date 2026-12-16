import XCTest
@testable import ReaderPod
import ReaderPodCore

@MainActor
final class QueueLinkAddressTests: XCTestCase {
    func testCanonicalInputRespectsWebOnlyBoundary() {
        for value in ["", "   ", "not-a-url", "https://", "mailto:a@example.com", "file:///tmp/report.html",
                      "https://guest:pass@readerpod.invalid", "https://bad..host/path", "a b.com", "//host.invalid/x",
                      "https://readerpod.invalid:99999", "readerpod://save?url=https://readerpod.invalid"] {
            XCTAssertNil(QueueLinkAddress.parse(value), "Rejected address was accepted: " + value)
        }
        XCTAssertEqual(QueueLinkAddress.parse("  readerpod.invalid/article?id=1  ")?.absoluteString,
                       "https://readerpod.invalid/article?id=1")
        XCTAssertNotNil(QueueLinkAddress.parse("https://readerpod.invalid/链接"))
    }

    func testInvalidInputCannotInsertAPhantomRow() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let before = store.items
        for input in ["", "   ", "not-a-link", "https://user@example.com"] {
            XCTAssertNil(store.saveURL(input))
        }
        XCTAssertEqual(store.items, before)
    }
}
