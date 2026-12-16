#if DEBUG
import Observation
import ReaderPodCore
import SwiftUI

/// Debug-only launch dispatch. An isolated test must not start the ordinary
/// root, which configures account providers and opens the user's database.
@main
enum ReaderPodDebugLauncher {
    @MainActor
    static func main() {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--discover-offline-contract") {
            guard let index = arguments.firstIndex(of: "--acceptance-screen"),
                  index + 1 < arguments.count, arguments[index + 1] == "discover" else { return }
            DiscoverAcceptanceHost.main()
            return
        }
        if ReaderPodIsolatedAcceptance.requested, ReaderPodIsolatedAcceptance.store == nil { return }
        ReaderPodApp.main()
    }
}

/// Stock SwiftUI control. No network, pan recognizers, offsets or forced refresh.
@MainActor
private struct NativePairedList: View {
    let fixture: DiscoverAcceptanceFixture
    var body: some View {
        let args = ProcessInfo.processInfo.arguments
        let short = args.contains("--control-short")
        List(0..<(short ? 5 : 38), id: \.self) { number in
            Text("Round \(fixture.callbacks + 1) • Item \(number)")
                .frame(maxWidth: .infinity, minHeight: 66, alignment: .leading)
        }
        .accessibilityIdentifier("control.paired-list")
        .listStyle(.plain)
        .contentMargins(.top, DesignTokens.Spacing.sm, for: .scrollContent)
        .contentMargins(.bottom, 112, for: .scrollContent)
        .navigationTitle("Discover")
        .toolbarTitleDisplayMode(args.contains("--stock-compact-title") ? .inline : .inlineLarge)
        .task { fixture.frameRequests = "I" }
        .refreshable {
            fixture.callbacks += 1
            fixture.frameRequests += "P"
        }
        .readerPodSoftScrollEdges()
    }
}

@MainActor
private struct DiscoverAcceptanceHost: App {
    private let fixture = try? DiscoverAcceptanceFixture()
    @State private var selected = !ProcessInfo.processInfo.arguments.contains("--wire-hidden")
    @State private var foreground = !ProcessInfo.processInfo.arguments.contains("--wire-background")
    @Environment(\.scenePhase) private var realPhase

    var body: some Scene {
        WindowGroup {
            if let fixture {
                NavigationStack {
                    Group {
                        if ProcessInfo.processInfo.arguments.contains("--paired-native-list") {
                            NativePairedList(fixture: fixture)
                        } else if ProcessInfo.processInfo.arguments.contains("--native-inline-control") {
                            ScrollView(.vertical) {
                                Text("Amber Meadow").frame(maxWidth: .infinity, minHeight: 2600)
                            }
                            .navigationTitle("Discover")
                            .toolbarTitleDisplayMode(.inlineLarge)
                            .task { fixture.frameRequests = "I" }
                            .refreshable { fixture.callbacks += 1; fixture.frameRequests += "P" }
                            .readerPodSoftScrollEdges()
                        } else if ProcessInfo.processInfo.arguments.contains("--native-control") {
                            ScrollView(.vertical) {
                                Text("Amber Meadow").frame(
                                    maxWidth: .infinity,
                                    minHeight: ProcessInfo.processInfo.arguments.contains("--control-long") ? 2600 : 650
                                )
                            }
                            .navigationTitle("Discover")
                            .task { fixture.frameRequests = "I" }
                            .refreshable { fixture.callbacks += 1; fixture.frameRequests += "P" }
                        } else if ProcessInfo.processInfo.arguments.contains("--native-list-control") {
                            List(0..<(ProcessInfo.processInfo.arguments.contains("--control-long") ? 60 : 12), id: \.self) { _ in Text("Amber Meadow") }
                                .accessibilityIdentifier("control.native-list")
                                .navigationTitle("Discover")
                                .task { fixture.frameRequests = "I" }
                                .refreshable { fixture.callbacks += 1; fixture.frameRequests += "P" }
                        } else {
                            DiscoverView(store: fixture.store, isSelected: selected)
                                .environment(\.scenePhase, foreground ? realPhase : .inactive)
                        }
                    }
                        .onScrollGeometryChange(for: Int.self) { geo in
                            Int((geo.contentOffset.y + geo.contentInsets.top).rounded())
                        } action: { _, value in
                            fixture.maximumPull = max(fixture.maximumPull, -value)
                        }
                        .onScrollPhaseChange { previous, phase, context in
                            let geometry = context.geometry
                            let offset = Int((geometry.contentOffset.y + geometry.contentInsets.top).rounded())
                            if phase == .tracking || (phase == .interacting && previous != .tracking) {
                                fixture.maximumPull = max(0, -offset)
                                fixture.startOffset = offset
                            }
                            if phase == .idle {
                                fixture.latestPull = "start=\(fixture.startOffset)pt, overscroll=\(fixture.maximumPull)pt, end=\(offset)pt"
                            }
                        }
                        .environment(\.dynamicTypeSize, fixture.dynamicTypeSize)
                        .safeAreaInset(edge: .bottom) {
                            VStack {
                                if !fixture.frameRequests.isEmpty {
                                    Text("Request receipts")
                                        .accessibilityIdentifier("discover.contract.requests")
                                        .accessibilityValue(Text(fixture.frameRequests))
                                        .accessibilityLabel(Text("\(fixture.latestPull), callback=\(fixture.callbacks)"))
                                }
                                if let count = fixture.store.syntheticViewportCount {
                                    Button("Viewport state") {
                                        if !selected { selected = true } else { foreground.toggle() }
                                    }
                                    .accessibilityIdentifier("discover.contract.activate")
                                    .accessibilityValue(Text("\(selected ? "on" : "off")-\(foreground ? "active" : "inactive")-\(count)"))
                                } else {
                                    Text("Discover signals")
                                    .accessibilityIdentifier("discover.contract.signals")
                                        .accessibilityValue(Text(fixture.signals.joined(separator: ",")))
                                }
                                Button("Read saved record") { fixture.readBack() }
                                    .accessibilityIdentifier("discover.contract.read")
                                    .accessibilityValue(Text(fixture.store.syntheticViewportSuffixes ?? ""))
                                Text("Queue receipt")
                                    .accessibilityIdentifier("discover.contract.receipt")
                                    .accessibilityValue(Text(fixture.receipt))
                                    .onChange(of: fixture.store.syntheticViewportSuffixes) { _, _ in
                                        fixture.measureFirstVisibleCard()
                                    }
                            }
                        }
                }
            } else {
                Text("Failed to prepare isolated Discover test")
            }
        }
    }
}

@MainActor
@Observable
private final class DiscoverAcceptanceFixture {
    let database: ReaderPodDatabase
    let store: ReaderPodAppStore
    var signals: [String] = []
    @ObservationIgnored var startOffset = 0
    @ObservationIgnored var maximumPull = 0
    var callbacks = 0
    var latestPull = "No scroll event"
    var receipt = "Not requested"
    @ObservationIgnored private var measurement: (start: ContinuousClock.Instant, previous: UUID?)?
    private var timings: [String] = []

    /// Request creation → first native visible-card callback; no network in this fixture.
    func measureFirstVisibleCard() {
        guard let measurement, let generation = store.discoverTrialViewport?.generation,
              measurement.previous != generation, let count = store.syntheticViewportCount, count > 0 else { return }
        let delta = measurement.start.duration(to: .now).components
        let millis = Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15
        timings.append(String(format: "%.1f", millis))
        receipt = timings.joined(separator: ",")
        self.measurement = nil
    }
    var dynamicTypeSize: DynamicTypeSize {
        ProcessInfo.processInfo.arguments.contains("--discover-accessibility-size") ? .accessibility5 : .large
    }

    init() throws {
        let db = try ReaderPodDatabase.inMemory()
        database = db
        store = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        store.discoverPullProbe = { [weak self] in self?.callbacks += 1 }
        store.discoverSignalProbe = { [weak self] url, signal, section in
            self?.signals.append("\(signal)|\(url)|\(section ?? "")")
        }
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "--discover-frame-case") {
            let args = ProcessInfo.processInfo.arguments
            // No fallback to the real service, including for an unknown case.
            let scenario = args.indices.contains(i + 1) ? args[i + 1] : "invalid-case"
            if scenario == "wire" {
                guard let encoded = ProcessInfo.processInfo.environment["READERPOD_DISCOVER_TEST_DATA"],
                      encoded.count <= 50000, let compressed = Data(base64Encoded: encoded),
                      let bytes = try? (compressed as NSData).decompressed(using: .zlib) as Data,
                      bytes.count < 250000,
                      let wire = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                else { throw URLError(.cannotDecodeContentData) }
                // The synthetic principal and payload never enter any real account.
                store.isAuthenticated = true
                store.discoverWireProbe = { [weak self] request in
                    guard let self else { return .cancelled }
                    return self.replay(request, wire: wire)
                }
                return
            }
            store.discoverFeedProbe = { [weak self] forced in
                guard let self else { return .cancelled }
                self.frameRequests += forced ? "P" : "I"
                if !forced { return Self.selection(updated: false) }
                switch scenario {
                case "replacement": return Self.selection(updated: true)
                case "same": return Self.selection(updated: false)
                case "empty": return .loaded(LiveDiscoverFeedResponse(sections: []), lifetime: 30)
                case "invalid": return .invalidResponse
                case "offline": return .failedTransport(URLError(.notConnectedToInternet))
                case "denied": return .accessDenied
                case "cancelled": return .cancelled
                default: return .invalidResponse
                }
            }
            // The real DiscoverView.task must perform the initial load. No seeded
            // rows or direct application of a refresh result from the fixture.
            return
        }
        // No remote assets. A non-FQDN avoids favicon requests; a real local
        // paragraph prevents placeholder extraction on the ordinary Save path.
        let card = DiscoverCardItem(
            id: "contract-card", articleID: "contract-work",
            canonicalURL: "https://readerpod.invalid/offline-story",
            sourceName: "Fixture", sourceDomain: "fixture", authors: [],
            title: "A synthetic reading", summary: "", detectedLanguage: "en",
            translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: 5,
            coverImageURL: nil, editorialTone: .slate, topics: [],
            reasonKind: .editorialPick, reasonLabel: "Top Picks",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            blocks: [ContentBlock(
                locatorID: "p1", position: 0, blockType: "paragraph", plainText: "Local paragraph"
            )], contentKind: "article", bodyCompleteness: .full
        )
        store.liveDiscoverSections = [
            LiveDiscoverSectionModel(slug: "top_picks", title: "Top Picks", items: [card])
        ]
    }

    var frameRequests: String = ""

    private static func selection(updated: Bool) -> DiscoverResult<LiveDiscoverFeedResponse> {
        let name = updated ? "silver" : "amber"
        let card = LiveDiscoverCard(
            catalogItemID: "contract-\(name)", articleID: "fixture-\(name)",
            canonicalURL: "https://readerpod.invalid/\(name)",
            title: updated ? "Silver Coast" : "Amber Meadow",
            summary: "", sourceName: "Fixture", sourceDomain: "fixture",
            publishedAt: "2026-01-02T12:00:00Z"
        )
        let section = LiveDiscoverSection(sectionKey: "top_picks", title: "Top Picks", cards: [card])
        var feed = LiveDiscoverFeedResponse(sections: [section])
        feed.homeScan = .end
        return .loaded(feed, lifetime: 600)
    }

    private func replay(
        _ request: URLRequest, wire: [String: Any]
    ) -> DiscoverResult<LiveDiscoverFeedResponse> {
        let initial = frameRequests.isEmpty
        let key = initial ? "initial" : (frameRequests == "I" ? "second" : "third")
        measurement = (.now, store.discoverTrialViewport?.generation)
        guard initial || frameRequests == "I" || frameRequests == "IP",
              let url = request.url, url.path.hasSuffix("/discover/feed"),
              request.value(forHTTPHeaderField: "Authorization") == nil,
              let expected = wire[key + "Headers"] as? [String: String],
              let response = wire[key] as? [String: Any],
              let body = response["body"], let status = response["status"] as? Int,
              let control = response["cacheControl"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: body)
        else {
            frameRequests += "invalid-envelope"
            return .invalidResponse
        }
        let ack = "X-ReaderPod-Discover-Viewport"
        let scan = "X-ReaderPod-Discover-Scan"
        let offer = "X-ReaderPod-Discover-Viewport-Accepts"
        guard request.value(forHTTPHeaderField: scan) == expected[scan],
              request.value(forHTTPHeaderField: offer) == expected[offer],
              request.value(forHTTPHeaderField: ack) == expected[ack]
        else {
            let tags = request.value(forHTTPHeaderField: ack)?.split(separator: ":", omittingEmptySubsequences: false).last
            let values = Array(tags ?? "")
            let ids = stride(from: 0, to: values.count, by: 32).map { i in
                String(values[i..<min(i + 32, values.count)].suffix(2))
            }
            print("Synthetic fixture receipt:", ids.joined(separator: ","), "scan:", request.value(forHTTPHeaderField: scan) == expected[scan])
            frameRequests += "v" + ids.joined()
            return .invalidResponse
        }
        var responseHeaders = ["Cache-Control": control]
        responseHeaders["Vary"] = response["vary"] as? String
        responseHeaders["Content-Type"] = response["contentType"] as? String
        guard let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: responseHeaders)
        else { return .invalidResponse }
        let result = LiveDiscoverService.interpret(data, response: http, isHome: true) {
            guard DiscoverPresentation.isLiveHome(http) else { throw URLError(.cannotParseResponse) }
            var decoded = try LiveDiscoverService.decodeFeed($0, request: request, signedLiveTraversal: true)
            decoded.isPrivateLivePresentation = true
            return decoded
        }
        guard case .loaded = result else {
            frameRequests += "invalid-" + key
            return result
        }
        frameRequests += initial ? "I" : "P"
        return result
    }

    func readBack() {
        do {
            let reader = LibraryStore(database: database)
            let records = try reader.fetchItems(sort: .manual)
            guard records.count == 1, let row = records.first else {
                receipt = "Unexpected record count: \(records.count)"
                return
            }
            let blocks = try reader.fetchContentBlocks(articleID: row.articleID)
            store.reloadFromDatabase()
            guard store.items.count == 1, let item = store.items.first,
                  item.id == row.id, item.articleID == row.articleID,
                  item.canonicalURL == row.canonicalURL, item.state == .queue,
                  item.blocks.map(\.plainText) == blocks.map(\.plainText) else {
                receipt = "Mismatched queue reload"
                return
            }
            receipt = [row.state, row.articleID, row.canonicalURL, blocks.map(\.plainText).joined(separator: ",")]
                .joined(separator: "|")
        } catch {
            receipt = "Queue read failed"
        }
    }
}
#endif
