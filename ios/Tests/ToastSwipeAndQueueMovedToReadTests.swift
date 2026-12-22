import Foundation
@testable import ReaderPod
import ReaderPodCore
import XCTest

@MainActor
final class ToastSwipeAndQueueMovedToReadTests: XCTestCase {
    // MARK: - Queue Option A ("Moved to Read · View") Detection

    func testMovedToReadTriggersWhenUnreadQueueItemFinishesReading() {
        let session = QueueMovedToReadDetector.beginSession(
            itemID: "article-42",
            openedFromUnreadSegment: true,
            initialProgressRatio: 0.12
        )
        XCTAssertNotNil(session)

        XCTAssertTrue(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: session,
                currentSegmentIsUnread: true,
                latestState: .queue,
                latestProgressRatio: 0.95
            )
        )
        XCTAssertTrue(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: session,
                currentSegmentIsUnread: true,
                latestState: .queue,
                latestProgressRatio: 1.0
            )
        )
    }

    func testMovedToReadDoesNotTriggerWhenStillUnreadArchivedDeletedOrOpenedFromRead() {
        let validSession = QueueMovedToReadDetector.beginSession(
            itemID: "article-42",
            openedFromUnreadSegment: true,
            initialProgressRatio: 0.40
        )
        XCTAssertNotNil(validSession)

        // Still below 95% threshold
        XCTAssertFalse(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: validSession,
                currentSegmentIsUnread: true,
                latestState: .queue,
                latestProgressRatio: 0.949
            )
        )

        // Archived while reading
        XCTAssertFalse(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: validSession,
                currentSegmentIsUnread: true,
                latestState: .archive,
                latestProgressRatio: 1.0
            )
        )

        // Moved to inbox/feeds
        XCTAssertFalse(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: validSession,
                currentSegmentIsUnread: true,
                latestState: .inbox,
                latestProgressRatio: 1.0
            )
        )

        // Deleted while reading
        XCTAssertFalse(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: validSession,
                currentSegmentIsUnread: true,
                latestState: nil,
                latestProgressRatio: nil
            )
        )

        // User already switched segment to Read
        XCTAssertFalse(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: validSession,
                currentSegmentIsUnread: false,
                latestState: .queue,
                latestProgressRatio: 1.0
            )
        )

        // Opened from Read segment -> session must not start
        XCTAssertNil(
            QueueMovedToReadDetector.beginSession(
                itemID: "article-read",
                openedFromUnreadSegment: false,
                initialProgressRatio: 0.1
            )
        )

        // Already >= 0.95 when opened -> session must not start
        XCTAssertNil(
            QueueMovedToReadDetector.beginSession(
                itemID: "article-already-read",
                openedFromUnreadSegment: true,
                initialProgressRatio: 0.95
            )
        )

        // Manual session struct opened from Read must also be rejected
        let readSegmentSession = QueueOpenedArticleSession(
            itemID: "article-read",
            openedFromUnreadSegment: false,
            initialProgressRatio: 0.2
        )
        XCTAssertFalse(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: readSegmentSession,
                currentSegmentIsUnread: true,
                latestState: .queue,
                latestProgressRatio: 1.0
            )
        )
    }

    // MARK: - Whole-Family Dark Toast Swipe-Dismiss Static Contract

    private static func resolveRepoFile(relativePath: String) -> URL? {
        var seeds: [URL] = [
            Bundle.main.bundleURL,
            Bundle(for: Self.self).bundleURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        ]
        for envKey in [
            "XCTestBundlePath",
            "XCTestConfigurationFilePath",
            "DYLD_FRAMEWORK_PATH",
            "__XPC_DYLD_FRAMEWORK_PATH",
            "DYLD_LIBRARY_PATH",
            "READERPOD_WORKTREE_ROOT",
            "GITHUB_WORKSPACE",
            "SRCROOT",
            "PROJECT_DIR",
        ] {
            if let rawValue = ProcessInfo.processInfo.environment[envKey], !rawValue.isEmpty {
                for segment in rawValue.split(separator: ":").map(String.init) where !segment.isEmpty {
                    seeds.append(URL(fileURLWithPath: segment))
                }
            }
        }
        let rawFile = #filePath
        if !rawFile.hasPrefix("/^") {
            seeds.append(URL(fileURLWithPath: rawFile))
        }
        for seed in seeds {
            var cursor = seed
            for _ in 0..<10 {
                let candidate = cursor.appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    private func readAppSource(_ relativePath: String) throws -> String {
        let url = try XCTUnwrap(
            Self.resolveRepoFile(relativePath: "ios/Apps/ReaderPodApp/\(relativePath)"),
            "Unable to locate ios/Apps/ReaderPodApp/\(relativePath) from test bundle or environment"
        )
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testEveryDarkToastPrimitiveWiresCanonicalToastSwipeToDismiss() throws {
        let primitives: [(name: String, file: String, anchor: String)] = [
            ("DiscoverDarkToastBar", "SharedUI/DiscoverView.swift", "public struct DiscoverDarkToastBar: View"),
            ("UndoToastBar", "Features/Queue/QueueToolbarsAndArchiveView.swift", "public struct UndoToastBar: View"),
            ("DarkStatusToast", "Features/Queue/QueueSheetsView.swift", "struct DarkStatusToast: View"),
            ("PaywallRedemptionToastBanner", "SharedUI/ProPaywallComponents.swift", "struct PaywallRedemptionToastBanner: View"),
            ("Global bannerMessage pill", "ReaderPodApp.swift", "if let banner = store.bannerMessage,"),
        ]

        for primitive in primitives {
            let source = try readAppSource(primitive.file)
            let anchorRange = try XCTUnwrap(
                source.range(of: primitive.anchor),
                "Expected \(primitive.name) anchor in \(primitive.file)"
            )
            let tail = String(source[anchorRange.lowerBound...].prefix(3500))
            XCTAssertTrue(
                tail.contains(".toastSwipeToDismiss("),
                "\(primitive.name) in \(primitive.file) must wire canonical .toastSwipeToDismiss(...)"
            )
        }
    }

    func testDiscoverDarkToastBarRequiresNonOptionalOnDismissAtCompileTime() throws {
        let source = try readAppSource("SharedUI/DiscoverView.swift")
        let anchorRange = try XCTUnwrap(source.range(of: "public struct DiscoverDarkToastBar: View"))
        let structHead = String(source[anchorRange.lowerBound...].prefix(900))
        XCTAssertTrue(
            structHead.contains("public let onDismiss: () -> Void"),
            "DiscoverDarkToastBar.onDismiss must remain non-optional so callers cannot forget dismissal"
        )
        XCTAssertTrue(
            structHead.contains("onDismiss: @escaping () -> Void"),
            "DiscoverDarkToastBar.init must require non-optional onDismiss: @escaping () -> Void"
        )
    }

    func testMovedToReadToastLocalizationsShipAcrossAllSevenLocales() throws {
        let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]
        for key in ["Moved to Read", "View"] {
            for locale in requiredLocales {
                let path = try XCTUnwrap(
                    Bundle.main.path(forResource: locale, ofType: "lproj"),
                    "Missing compiled \(locale).lproj"
                )
                let bundle = try XCTUnwrap(Bundle(path: path))
                let value = bundle.localizedString(forKey: key, value: "", table: "Localizable")
                XCTAssertFalse(value.isEmpty, "Missing localization for '\(key)' in \(locale)")
                if locale != "en" {
                    XCTAssertNotEqual(
                        value,
                        key,
                        "Expected translated value for '\(key)' in \(locale), got raw English key"
                    )
                }
            }
        }
    }

    func testToastSwipeModifierGuardsCancelledGesturesAndIdentityResets() throws {
        let modifierSource = try readAppSource("DesignSystem/ToastSwipeDismiss.swift")
        XCTAssertTrue(
            modifierSource.contains("@GestureState private var isGestureTracking"),
            "ToastSwipeToDismissModifier must track @GestureState so cancelled drags recover without onEnded"
        )
        XCTAssertTrue(
            modifierSource.contains(".updating($isGestureTracking)"),
            "DragGesture must bind .updating($isGestureTracking) for cancel recovery"
        )
        XCTAssertTrue(
            modifierSource.contains("handleDragCancelledIfNeeded()"),
            "ToastSwipeToDismissModifier must handle cancelled gestures via isGestureTracking onChange"
        )
        XCTAssertTrue(
            modifierSource.contains("resetSwipeState("),
            "ToastSwipeToDismissModifier must reset swipe/dismiss state on onAppear and resetID change"
        )

        let queueSource = try readAppSource("Features/Queue/QueueListView.swift")
        let onDisappearRange = try XCTUnwrap(queueSource.range(of: ".onDisappear {"))
        let onDisappearBody = String(queueSource[onDisappearRange.lowerBound...].prefix(300))
        XCTAssertTrue(
            onDisappearBody.contains("movedToReadToastID = nil"),
            "QueueListView.onDisappear must clear movedToReadToastID alongside cancelling movedToReadDismissTask"
        )
        XCTAssertTrue(
            queueSource.contains(".id(toastID)"),
            "QueueListView Moved to Read toast must carry explicit .id(toastID)"
        )

        let appSource = try readAppSource("ReaderPodApp.swift")
        XCTAssertTrue(
            appSource.contains("if store.bannerMessage == banner"),
            "ReaderPodApp bannerMessage onDismiss must guard against clearing a newer replacement banner"
        )
        XCTAssertTrue(
            appSource.contains(".id(banner)"),
            "ReaderPodApp bannerMessage pill must carry explicit .id(banner)"
        )
    }
}
