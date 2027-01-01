import CryptoKit
import Foundation
@testable import ReaderPod
import ReaderPodCore
import SwiftUI
import UIKit
import XCTest

private final class HostedPublicPageNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// One normal GET of public-domain government text, then the real local
/// extractor, library persistence and shipping reader on an isolated simulator.
/// Not a cloud authentication/import test.
@MainActor
final class HostedPublicPageD2Tests: XCTestCase {


    func testActualPublicPageLocalExtractionSaveAndReopen() async throws {
        #if targetEnvironment(simulator)
        XCTAssertEqual(UIDevice.current.userInterfaceIdiom, .phone)
        XCTAssertEqual(Bundle.main.preferredLocalizations.first, "en")
        XCTAssertEqual(UIApplication.shared.preferredContentSizeCategory, .large)
        let isolated = ["CLERK_PUBLISHABLE_KEY", "REVENUECAT_PUBLIC_API_KEY", "POSTHOG_PROJECT_TOKEN", "API_BASE_URL"]
            .allSatisfy { (Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "").isEmpty }
        guard isolated, LiveServicesManager.productReadLease == nil,
              LiveServicesManager.apiBaseURL.scheme == "readerpod-unconfigured" else {
            XCTFail("Hosted local QA must disable product network configuration and account admission.")
            return
        }
        let url = try XCTUnwrap(URL(string: "https://www.archives.gov/founding-docs/constitution-transcript"))
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: HostedPublicPageNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // Exactly one ordinary, unauthenticated request. Do not follow redirects,
        // retry failed requests, or contact a ReaderPod cloud/account service.
        let (data, response) = try await session.data(from: url)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.url, url)
        XCTAssertTrue(http.mimeType == "text/html")
        XCTAssertTrue((1...1_048_576).contains(data.count))
        guard http.statusCode == 200, http.url == url, http.mimeType == "text/html",
              (1...1_048_576).contains(data.count) else { return }
        let html = try XCTUnwrap(String(data: data, encoding: .utf8))
        let article = try XCTUnwrap(LiveWebArticleExtractor.extractFromCapturedHTML(
            html: html, baseURL: url, isAuthorizedCapture: false
        ))
        XCTAssertEqual(article.accessState, .publicFull)
        let prose = article.blocks.map(\.plainText).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(article.title.contains("Constitution"))
        XCTAssertTrue(prose.contains("We the People of the United States"))
        XCTAssertTrue(prose.contains("All legislative Powers herein granted"))
        XCTAssertTrue(prose.contains("The executive Power shall be vested"))
        XCTAssertGreaterThan(prose.split(whereSeparator: \.isWhitespace).count, 1_000)
        // This selected page is public historical prose. Retain the real
        // extracted blocks (no reconstruction), but fail closed if unexpected
        // embedded media would make the later reader render request another host.
        let hasEmbeddedMedia = article.blocks.contains {
            ["image", "video", "audio", "cover"].contains($0.blockType) || $0.mediaRef != nil
        }
        XCTAssertFalse(hasEmbeddedMedia)
        guard article.accessState == .publicFull, !hasEmbeddedMedia else { return }

        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: database, seedItems: [], apiBaseURL: nil,
                                      overrideOnboardingCompleted: true)
        store.isOfflineMode = true
        let entry = ImportedLibraryEntry(
            title: article.title, author: article.authors.first, domain: "archives.gov",
            sourceURL: url.absoluteString, blocks: article.blocks, canonicalMarkdown: article.markdownBody
        )
        let imported = store.importParsedEntries([entry])
        XCTAssertEqual(imported.itemsAdded, 1)
        let item = try XCTUnwrap(store.items.first(where: { $0.canonicalURL == url.absoluteString }))
        XCTAssertEqual(item.state, .queue)
        XCTAssertTrue(ReaderPodAppStore.hasSubstantialExtractedBody(item))
        XCTAssertEqual(item.blocks, article.blocks)
        let displayBlocks = ArticleReaderView.computeDisplayBlocks(for: item)
        XCTAssertGreaterThan(displayBlocks.count, 25)
        let proposedAnchor = try XCTUnwrap(
            displayBlocks.dropFirst(displayBlocks.count / 3).first(where: {
                $0.blockType == "paragraph" && !$0.plainText.isEmpty
            })
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let priorWindow = scene.windows.first(where: \.isKeyWindow)
        defer { priorWindow?.makeKey() }
        var savedLocator = ""
        var savedRatio = 0.0

        // Native shipping ArticleReaderView / TextKit collection, not a replica.
        do {
            let window = mount(item: item, store: store, scene: scene)
            defer { close(window) }
            let collection = try waitForCollection(in: window) { candidate in
                let layout = candidate.collectionViewLayout as? ReaderArticleCollectionLayout
                return layout?.index(forItemID: proposedAnchor.locatorID) != nil &&
                    !candidate.indexPathsForVisibleItems.isEmpty
            }
            try attach(window, name: "PublicPage_ActualReader_Opened")
            let layout = try XCTUnwrap(collection.collectionViewLayout as? ReaderArticleCollectionLayout)
            let coordinator = try XCTUnwrap(collection.delegate as? ReaderArticleCollectionCoordinator)
            let anchorFrame = try XCTUnwrap(layout.frame(forItemID: proposedAnchor.locatorID))
            let anchorIndex = try XCTUnwrap(layout.index(forItemID: proposedAnchor.locatorID))
            let startY = collection.contentOffset.y
            let center = (collection.bounds.height + collection.adjustedContentInset.top
                          - collection.adjustedContentInset.bottom) / 2
            // Drive the actual existing UIKit delegate contract and native
            // scroll geometry, as the stock ReaderCollectionEngineTests do.
            // This is programmatic simulation of a drag, not an XCUI gesture.
            coordinator.scrollViewWillBeginDragging(collection)
            collection.setContentOffset(CGPoint(x: 0, y: anchorFrame.midY - center), animated: false)
            collection.layoutIfNeeded()
            coordinator.scrollViewDidScroll(collection)
            coordinator.scrollViewDidEndDragging(collection, willDecelerate: false)
            XCTAssertGreaterThan(collection.contentOffset.y - startY, 100)
            XCTAssertTrue(collection.indexPathsForVisibleItems.contains(IndexPath(item: anchorIndex, section: 0)))
            try attach(window, name: "PublicPage_ActualReader_DeepPosition")
            try waitUntil("actual reader persisted deep reading progress") {
                (store.savedReadingState(for: item)?.progressRatio ?? 0) > 0.10 &&
                    store.savedReadingState(for: item)?.progressLocatorID != nil
            }
            let saved = try XCTUnwrap(store.savedReadingState(for: item))
            savedLocator = try XCTUnwrap(saved.progressLocatorID)
            savedRatio = saved.progressRatio
            let savedIndex = try XCTUnwrap(displayBlocks.firstIndex(where: { $0.locatorID == savedLocator }))
            XCTAssertGreaterThan(savedIndex, 10)
        }

        // Real local duplicate-save/import and persistence; no synthetic cloud
        // account or external write. A new store reads the same private test DB.
        let duplicate = store.importParsedEntries([entry])
        XCTAssertEqual(duplicate.duplicatesSkipped, 1)
        let reopenedStore = ReaderPodAppStore(database: database, seedItems: [], apiBaseURL: nil,
                                              overrideOnboardingCompleted: true)
        reopenedStore.isOfflineMode = true
        let reopened = try XCTUnwrap(reopenedStore.item(for: item.id))
        XCTAssertEqual(reopened.blocks, item.blocks)
        let reopenedState = try XCTUnwrap(reopenedStore.savedReadingState(for: reopened))
        XCTAssertEqual(reopenedState.progressLocatorID, savedLocator)
        XCTAssertEqual(reopenedState.progressRatio, savedRatio, accuracy: 0.001)
        let window = mount(item: reopened, store: reopenedStore, scene: scene)
        defer { close(window) }
        let collection = try waitForCollection(in: window) { candidate in
            guard let layout = candidate.collectionViewLayout as? ReaderArticleCollectionLayout,
                  let index = layout.index(forItemID: savedLocator) else { return false }
            return candidate.indexPathsForVisibleItems.contains(IndexPath(item: index, section: 0))
                && candidate.contentOffset.y > 100
        }
        XCTAssertGreaterThan(collection.contentOffset.y, 100)
        try attach(window, name: "PublicPage_ActualReader_ReopenedAtSavedPosition")
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let receipt = "source=\(url.absoluteString) HTTP=\(http.statusCode) bytes=\(data.count) sha256=\(digest) " +
            "blocks=\(article.blocks.count) extractedWords=\(prose.split(whereSeparator: \.isWhitespace).count) " +
            "savedRatio=\(savedRatio) reopenedOffset=\(collection.contentOffset.y) " +
            "actualSimulator=\(UIDevice.current.systemVersion) localOnly=true"
        let attachment = XCTAttachment(string: receipt)
        attachment.name = "PublicPage_ActualLocalRoundtripReceipt"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("PublicPage_ActualLocalRoundtripReceipt: \(receipt)")
        #else
        XCTFail("Supplemental QA must never execute on a physical device.")
        #endif
    }

    private func mount(item: LibraryItemViewModel, store: ReaderPodAppStore, scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            ArticleReaderView(item: item, store: store)
        })
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func readerCollection(in view: UIView) -> UICollectionView? {
        if let collection = view as? UICollectionView,
           collection.collectionViewLayout is ReaderArticleCollectionLayout { return collection }
        for child in view.subviews {
            if let found = readerCollection(in: child) { return found }
        }
        return nil
    }

    private func waitForCollection(
        in window: UIWindow, condition: (UICollectionView) -> Bool
    ) throws -> UICollectionView {
        try waitUntil("real reader collection reached requested viewport") {
            window.layoutIfNeeded()
            guard let collection = readerCollection(in: window) else { return false }
            collection.layoutIfNeeded()
            return condition(collection)
        }
        return try XCTUnwrap(readerCollection(in: window))
    }

    private func waitUntil(_ reason: String, condition: () -> Bool) throws {
        // Bounded predicate-driven event loop; no fixed sleep or assumed ready.
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            if condition() { return }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("Timed out: \(reason)")
        throw URLError(.timedOut)
    }

    private func attach(_ window: UIWindow, name: String) throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = try XCTUnwrap(window.windowScene?.screen.scale)
        format.opaque = true
        var captured = false
        let image = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in
            captured = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(captured, "Actual native window screenshot must render")
        XCTAssertGreaterThan(image.size.width, 300)
        XCTAssertGreaterThan(image.size.height, 500)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
