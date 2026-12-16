#if DEBUG
import Foundation
import ReaderPodCore
import SwiftUI

#if targetEnvironment(simulator)
/// Fake session only in a DEBUG simulator test with *all* production
/// configuration removed. No dynamic host, real login, or account mutation.
struct ReaderPodLoopbackSession: Sendable {
    let subject: String
    let fixtureCredential: String
    let endpoint: URL

    static let active: Self? = {
        let info = ProcessInfo.processInfo
        guard info.arguments.contains("--isolated-reader-qa"),
              !info.arguments.contains("--reader-performance-copy-qa"),
              let actor = info.environment["READERPOD_SYNTHETIC_ACTOR"],
              ["a", "b"].contains(actor),
              Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String == "http://127.0.0.1:9",
              ["CLERK_PUBLISHABLE_KEY", "POSTHOG_PROJECT_TOKEN", "REVENUECAT_PUBLIC_API_KEY"]
                .allSatisfy({ (Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "").isEmpty }),
              let endpoint = URL(string: "http://127.0.0.1:18765/v1") else { return nil }
        return Self(subject: "user_\(actor)fixture",
                    fixtureCredential: "qa-actor-\(actor)", endpoint: endpoint)
    }()

    func accepts(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == endpoint.scheme && url.host == endpoint.host &&
            url.port == endpoint.port && url.path.hasPrefix("/v1/")
    }
}
#endif

/// Explicit opt-in only on an uncredentialed loopback build. Deliberately not
/// available to a normal development app, TestFlight or the App Store binary.
@MainActor
enum ReaderPodIsolatedAcceptance {
    static var requested: Bool {
        ProcessInfo.processInfo.arguments.contains("--isolated-reader-qa")
    }

    static var copyAndScrollRequested: Bool {
        #if targetEnvironment(simulator)
        requested && ProcessInfo.processInfo.arguments.contains("--reader-performance-copy-qa")
        #else
        false
        #endif
    }

    static let store: ReaderPodAppStore? = requested ? makeStore() : nil

    private static func makeStore() -> ReaderPodAppStore? {
        #if targetEnvironment(simulator)
        if let session = ReaderPodLoopbackSession.active {
            guard let db = try? ReaderPodDatabase.inMemory() else { return nil }
            let store = ReaderPodAppStore(
                database: db, apiBaseURL: session.endpoint,
                authTokenProvider: StaticAuthTokenProvider(token: session.fixtureCredential),
                overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
            )
            store.isGetStartedDismissed = true
            return store
        }
        #endif
        let keys = ["CLERK_PUBLISHABLE_KEY", "POSTHOG_PROJECT_TOKEN", "REVENUECAT_PUBLIC_API_KEY"]
        guard LiveServicesManager.apiBaseURL.absoluteString == "http://127.0.0.1:9",
              keys.allSatisfy({ (Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "").isEmpty }),
              LiveServicesManager.currentUserID == nil,
              let db = try? ReaderPodDatabase.inMemory() else {
            return nil
        }
        let args = ProcessInfo.processInfo.arguments
        // Only the guarded, in-memory Copy/Scroll simulator fixture may
        // select this per-launch preferences domain. No normal domain writes.
        let preferences: UserDefaults?
        #if targetEnvironment(simulator)
        if copyAndScrollRequested {
            guard let isolated = UserDefaults(suiteName: "app.readerpod.qa.copy-scroll.\(UUID().uuidString)") else {
                return nil
            }
            preferences = isolated
        } else {
            preferences = nil
        }
        #else
        preferences = nil
        #endif
        let store = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: !args.contains("--first-launch"),
            spotlightAccountIDProvider: { nil }, isolatedPreferenceDefaults: preferences
        )
        store.discoverFeedProbe = { _ in .transportUnavailable }
        store.isGetStartedDismissed = true
        if args.contains("--english-reader") {
            store.languagePreferences.preferredReadLanguage = .en
        }
        guard !args.contains("--empty-library") else { return store }
        #if targetEnvironment(simulator)
        if copyAndScrollRequested {
            ReaderStructureFixture.installCopyAndScroll(store, control: args.contains("--reader-performance-control"))
            return store
        }
        if args.contains("--reader-structure-qa") {
            ReaderStructureFixture.install(store)
            return store
        }
        if args.contains("--reader-media-qa") || args.contains("--reader-images-qa") || args.contains("--reader-preview-qa") {
            seedMedia(store, arguments: args)
            return store
        }
        #endif

        let paragraphs = (1...22).map { index in
            ContentBlock(
                locatorID: "glacier-p\(index)", position: index - 1, blockType: "paragraph",
                plainText: "The glacier retreated across the valley. A ribbon of blue ice marked the waterline at observation \(index)."
            )
        }
        let card = DiscoverCardItem(
            id: "isolated-glacier", articleID: "isolated-glacier-work",
            canonicalURL: "https://readerpod.invalid/glacier", sourceName: "Fixture", sourceDomain: "fixture",
            authors: [], title: "Glacier Notebook", summary: "A local survey of the ice.", detectedLanguage: "en",
            translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: 5,
            coverImageURL: nil, editorialTone: .slate, topics: [],
            reasonKind: .editorialPick, reasonLabel: "Top Picks",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            blocks: paragraphs, contentKind: "article", bodyCompleteness: .full
        )
        let glacier = store.saveDiscoverCard(card, recordSaveSignal: false, suppressBanner: true)
        if args.contains("--bilingual-fixture") {
            store.languagePreferences.preferredReadLanguage = .zhHans
            store.languagePreferences.autoTranslateArticles = false
            let cache = LiveTranslationCache.shared
            let scope = glacier.textScope
            let title = cache.titleLocatorID(for: glacier.articleID, originalTitle: glacier.title)
            var entries = [scope.key(locatorID: title, source: glacier.title, targetLanguage: .zhHans): "冰川笔记"]
            for block in paragraphs {
                entries[scope.key(block: block, targetLanguage: .zhHans)] =
                    "冰川沿山谷退去。第\(block.position + 1)次观测时，一条蓝色冰带标出了水位。"
            }
            cache.installFixture(entries)
        }
        if args.contains("--episode-library") {
            for (slug, title, recording, captions) in [
                ("index", "Polar Stations", false, false),
                ("field", "Valley Signals", true, true),
                ("ridge", "Finding the Ridge", true, false)
            ] {
                let saved = store.saveDiscoverCard(
                    episode(slug: slug, title: title, recording: recording),
                    recordSaveSignal: false, suppressBanner: true
                )
                if captions, let i = store.items.firstIndex(where: { $0.id == saved.id }) {
                    store.items[i].transcriptMetadata = publisher
                    store.items[i].transcriptSegments = segments
                    store.persist(store.items[i], includeContent: true)
                }
            }
        }
        return store
    }

    static func episode(slug: String, title: String, recording: Bool) -> DiscoverCardItem {
        DiscoverCardItem(
            id: "isolated-episode-\(slug)", articleID: "isolated-episode-work-\(slug)",
            canonicalURL: "https://readerpod.invalid/episodes/\(slug)", sourceName: "Field Recordings",
            sourceDomain: "fixture", authors: [], title: title, summary: "Dispatches from the ice.",
            detectedLanguage: "en", translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: 2,
            coverImageURL: nil, editorialTone: .slate, topics: [], reasonKind: .editorialPick,
            reasonLabel: "Top Picks", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            blocks: [ContentBlock(locatorID: "note-\(slug)", position: 0, blockType: "paragraph",
                                  plainText: "The crew returns to the valley for its spring survey.")],
            contentKind: "podcast", audioURL: recording ? "https://readerpod.invalid/recording/\(slug).mp3" : nil,
            bodyCompleteness: .full
        )
    }

    static let publisher = TranscriptMetadata(
        audioLanguage: "en", transcriptLanguage: "en", sourceKind: .rssTranscript, isTranslatedTrack: false
    )
    static let segments = [
        TranscriptSegment(locatorID: "field-1", startMS: 0, endMS: 4200, text: "We walked over the ice to the first marker."),
        TranscriptSegment(locatorID: "field-2", startMS: 4200, endMS: 7700, text: "You can hear the steady crackle of meltwater.")
    ]

    #if targetEnvironment(simulator)
    /// Always local and isolated. Optional spoken fixtures come only from
    /// the designated UI test, never a network service or user recording.
    static func syntheticRecording(for source: URL) -> URL? {
        guard requested, source.host == "readerpod.invalid",
              ["/recording/field.mp3", "/recording/ridge.mp3"].contains(source.path),
              ProcessInfo.processInfo.arguments.contains("--episode-library") || ReaderPodLoopbackSession.active != nil else { return nil }
        let spoken = ReaderPodLoopbackSession.active != nil && source.path == "/recording/field.mp3"
            ? IsolatedRecordingProbe.twoSpokenCues : nil
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(
            spoken == nil ? "synthetic-recording.wav" : "field-qa-spoken.wav"
        )
        let duration: UInt32 = ProcessInfo.processInfo.arguments.contains("--short-recording") ? 12 : 90
        let count = duration * 8_000
        var bytes = Data()
        func text(_ text: String) { bytes.append(contentsOf: text.utf8) }
        func field<T: FixedWidthInteger>(_ raw: T) {
            withUnsafeBytes(of: raw.littleEndian) { bytes.append(contentsOf: $0) }
        }
        text("RIFF"); field(count + 36); text("WAVEfmt "); field(UInt32(16)); field(UInt16(1)); field(UInt16(1))
        field(UInt32(8000)); field(UInt32(8000)); field(UInt16(1)); field(UInt16(8)); text("data"); field(count)
        bytes.append(Data(repeating: 128, count: Int(count)))
        if let spoken {
            guard duration == 90 else { return nil }
            bytes.replaceSubrange(44..<(44 + spoken.first.count), with: spoken.first)
            let middle = 44 + 18 * 8_000
            bytes.replaceSubrange(middle..<(middle + spoken.second.count), with: spoken.second)
        }
        do { try bytes.write(to: output, options: .atomic); return output } catch { return nil }
    }
    #endif
}

/// Runs the actual native permission presenter and denial transition only.
/// No AI/voice client is attached, even if Allow is chosen.
struct ReaderPodPromptAcceptance: View {
    @State private var state = "Not requested"
    var body: some View {
        VStack {
            Button("Request translation") {
                Task {
                    let request = ReaderCloudSharing.Request(.translate, documentID: "local-glacier", revision: 1)
                    let granted = await ReaderCloudSharing.shared.authorize(request)
                    state = granted ? "Allowed" : "Denied"
                }
            }
            Text(state).accessibilityIdentifier("acceptance.permission.state")
        }
    }
}
#endif
