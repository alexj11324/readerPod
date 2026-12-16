import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

@MainActor final class PublishedPreviewBoundaryTests: XCTestCase {
    private func guestCard() throws -> (ReaderPodAppStore, LibraryItemViewModel) {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
        let card = LiveDiscoverCard(
            catalogItemID: "qa-card", articleID: "qa-work", canonicalURL: "https://qa.invalid/work",
            title: "Publisher work", summary: "Not a body", authors: [], sourceName: "QA", sourceDomain: "qa.invalid",
            topics: ["ai"], contentKind: "article", audioEnclosureURL: nil
        )
        return (store, store.makePreviewItem(from: card.toDiscoverCardItem(index: 0)))
    }

    func testAPendingManualImportCannotBorrowAPublicPreviewOrViceVersa() throws {
        let (store, preview) = try guestCard()
        let epoch = try XCTUnwrap(store.relatedSession?.epoch)
        XCTAssertEqual(preview.importStatus, "queued")
        XCTAssertEqual(preview.savedVia, .manual)
        XCTAssertTrue(store.canOpenPreview(preview, generation: epoch))
        var different = preview
        different.discoverPreviewURL = "https://qa.invalid/other"
        XCTAssertFalse(store.canOpenPreview(different, generation: epoch))
        different = preview
        different.readOwnerKey = ReadingProjection.ownerKey("a")
        XCTAssertFalse(store.canOpenPreview(different, generation: epoch))
        let draft = LocalLibraryRecord(id: UUID().uuidString, articleID: preview.articleID,
            canonicalURL: preview.canonicalURL, title: preview.title, readOwnerKey: different.readOwnerKey,
            importStatus: "queued")
        var manual = LibraryItemViewModel(from: draft, blocks: [], transcriptSegments: [])
        XCTAssertNil(manual.publicationRequestURL)
        manual.discoverPreviewURL = preview.canonicalURL
        XCTAssertNil(manual.publicationRequestURL)
        store.resetDiscoverSession()
        XCTAssertFalse(store.canOpenPreview(preview, generation: epoch))
    }

    func testReadProofIsNotInferredFromTextAndIsScopedToCurrentVersionAndOwner() throws {
        let (store, preview) = try guestCard()
        let epoch = try XCTUnwrap(store.relatedSession?.epoch)
        var copy = preview
        copy.blocks = [ContentBlock(locatorID: "one", position: 0, blockType: "paragraph", plainText: "Fixture")]
        copy.bodyCompleteness = .full
        copy.accessState = .publicFull
        XCTAssertFalse(copy.confirmsPublishedBody(in: epoch))
        copy.confirmPublishedBody(source: try XCTUnwrap(copy.publicationRequestURL), generation: epoch)
        XCTAssertTrue(copy.confirmsPublishedBody(in: epoch))
        XCTAssertFalse(copy.confirmsPublishedBody(in: UUID()))
        var replacement = copy
        replacement.contentVersion += 1
        XCTAssertFalse(replacement.confirmsPublishedBody(in: epoch))
        replacement = copy
        replacement.readOwnerKey = ReadingProjection.ownerKey("other")
        XCTAssertFalse(replacement.confirmsPublishedBody(in: epoch))
        replacement = copy
        replacement.accessState = .metadataOnly
        XCTAssertFalse(replacement.confirmsPublishedBody(in: epoch))
    }

    func testArticleIssueOnlyIncludesDisplayedPublicAddressAndUserNote() throws {
        let (store, preview) = try guestCard()
        let epoch = try XCTUnwrap(store.relatedSession?.epoch)
        var item = preview
        item.blocks = [ContentBlock(locatorID: "private-locator", position: 0, blockType: "paragraph", plainText: "Private body")]
        item.bodyCompleteness = .full
        item.accessState = .publicFull
        XCTAssertNil(ReaderArticleIssue(item: item).publicLink, "A full article isn't proof of publication")
        item.confirmPublishedBody(source: try XCTUnwrap(item.publicationRequestURL), generation: epoch)
        let context = ReaderArticleIssue(item: item)
        XCTAssertEqual(context.publicLink, "https://qa.invalid/work")
        let note = "图 + Zoom? a&b=%#\nBcc: nobody@example.invalid"
        let draft = try XCTUnwrap(context.draft(reason: .images, note: "  \(note)  "))
        XCTAssertEqual(draft.body, "Images won’t load\n\nhttps://qa.invalid/work\n\n" + note)
        let url = try XCTUnwrap(draft.emailURL)
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "mailto")
        XCTAssertEqual(parts.path, "support@getreaderpod.app")
        XCTAssertEqual(parts.queryItems?.map(\.name), ["subject", "body"])
        XCTAssertEqual(parts.queryItems?.compactMap(\.value), ["ReaderPod · Article issue", draft.body])
        XCTAssertNil(parts.fragment)
        XCTAssertEqual(context.draft(reason: nil, note: "")?.body, context.publicLink)
        XCTAssertFalse(url.absoluteString.contains("Private"))
        XCTAssertFalse(url.absoluteString.contains("Publisher"))
        XCTAssertFalse(url.absoluteString.contains("private-locator"))
        item.accessState = .metadataOnly
        XCTAssertNil(ReaderArticleIssue(item: item).publicLink)
        item.accessState = .publicFull
        item.readOwnerKey = ReadingProjection.ownerKey("other")
        XCTAssertNil(ReaderArticleIssue(item: item).publicLink)
    }

    func testArticleIssueDoesNotAssumePastedOrSavedURLsArePublic() throws {
        let (store, preview) = try guestCard()
        let epoch = try XCTUnwrap(store.relatedSession?.epoch)
        let userURL = "https://private.example/document?session=not-a-session"
        let local = LocalLibraryRecord(id: "local", articleID: preview.articleID,
            canonicalURL: userURL, title: "My document", importStatus: "ready")
        var saved = LibraryItemViewModel(from: local, blocks: [], transcriptSegments: [])
        saved.accessState = .publicFull
        let context = ReaderArticleIssue(item: saved)
        XCTAssertNil(context.publicLink)
        XCTAssertNil(context.draft(reason: nil, note: " \n "))
        XCTAssertEqual(context.draft(reason: .formatting, note: "")?.body, "Formatting")
        XCTAssertEqual(context.draft(reason: nil, note: "  Check this  ")?.body, "Check this")
        for pointer in [userURL, "https://reader:private@qa.invalid/story", "http://qa.invalid/story",
                        "https://qa.invalid/story#private", "https://127.0.0.1/work", "https://q.local/story",
                        "https://qa.invalid:8080/story", "file:///private/tmp/doc"] {
            var candidate = preview
            candidate.canonicalURL = pointer
            candidate.discoverPreviewURL = pointer
            candidate.bodyCompleteness = .full
            candidate.accessState = .publicFull
            candidate.blocks = [ContentBlock(locatorID: "one", position: 0, blockType: "paragraph", plainText: "Private")]
            if let url = candidate.publicationRequestURL {
                candidate.confirmPublishedBody(source: url, generation: epoch)
            }
            XCTAssertNil(ReaderArticleIssue(item: candidate).publicLink)
        }
        let profile = ReaderSupportDraft(subject: "ReaderPod iOS Feedback · Feature Idea", body: "My idea")
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(profile.emailURL), resolvingAgainstBaseURL: false)?.queryItems?.last?.value, "My idea")
    }
}
