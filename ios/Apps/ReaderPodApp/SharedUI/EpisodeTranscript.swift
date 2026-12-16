import Foundation
import Observation
import ReaderPodCore
import SwiftUI

extension LibraryItemViewModel {
    var hasUsableTranscript: Bool {
        (accessState == .publicFull || accessState == .authorizedFull)
            && transcriptSegments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    func sameEpisode(as other: LibraryItemViewModel) -> Bool {
        id == other.id && articleID == other.articleID && contentVersion == other.contentVersion
            && readOwnerKey == other.readOwnerKey && canonicalURL == other.canonicalURL
            && audioEnclosureURL == other.audioEnclosureURL
            && accessState == other.accessState && sourceType == other.sourceType
    }
}

/// Only the mounted item's current content receipt can establish absence.
/// A missing body, a failed request or an empty local cache means unknown.
enum EpisodeTranscriptStatus: Equatable, Sendable {
    case present, checking, unavailable, offline, processing, failed, eligible, generating, localOnly, noSource, modelUnavailable
    case verifiedAbsent, withdrawing, withdrawn, unconfirmed

    static func verified(
        existing: Bool, hasMedia: Bool, status: String?, allowed: Bool?, supplied: TranscriptPayload?
    ) -> Self {
        if existing { return .present }
        if let supplied {
            return supplied.segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                ? .present : .failed
        }
        switch status {
        case "none": return !hasMedia ? .noSource : allowed == true ? .eligible : .verifiedAbsent
        case "processing": return .processing
        // A valid denial, an unverified publisher or disabled generation is not
        // a failed network check. Original-only playback remains independent.
        case "unavailable": return hasMedia ? .unavailable : .noSource
        case "ready": return .failed
        default: return .unavailable
        }
    }
}

/// A grant for a named model is never a grant for the default service or vice versa.
struct EpisodeGenerationScope {
    let canUseDefault: Bool
    let allowedKeys: Set<String>

    init(standard: Bool?, named: [String]?) {
        canUseDefault = standard == true
        allowedKeys = Set((named ?? []).filter { !$0.isEmpty })
    }

    func allows(_ key: String?) -> Bool { key.map(allowedKeys.contains) ?? canUseDefault }
}

/// A live authorization capability, never a cached flag or an inferred model.
/// The release coordinator has no issuer until a reviewed service is installed.
/// The sole supported consent flow is one default Fish job via Cloudflare and
/// Vercel AI Gateway. A different route requires a new reviewed disclosure.
@MainActor @Observable
final class EpisodeTranscriptCoordinator {
    struct Key: Hashable, Sendable {
        let epoch: UUID
        let owner: String
        let subject: CloudSTTClient.Subject
        let source: URL?
    }

    private var states: [Key: EpisodeTranscriptStatus] = [:]
    typealias FirstRequest = @MainActor (ArticleContentPayload, Key) -> FirstTranscriptConsent?
    private let firstRequest: FirstRequest?
    private var offers: [Key: FirstTranscriptConsent] = [:]
    private var busy: [Key: UUID] = [:]
    private var uncertain: Set<Key> = []
    var hasActiveJob: Bool { !busy.isEmpty }

    init(firstRequest: FirstRequest? = nil) { self.firstRequest = firstRequest }

    /// Pure binding seam, with no default transport, route or policy. The
    /// operator must supply a separately reviewed policy and the actual
    /// current key; the app does not install either from /content metadata.
    static func boundFirstRequest(
        reviewedPolicy: String,
        currentKey: @escaping @MainActor (Key) -> Key?,
        now: @escaping @MainActor () -> Date,
        exchange: @escaping FirstTranscriptConsent.Exchange
    ) -> FirstRequest {
        { payload, key in
            guard let source = key.source else { return nil }
            let binding = FirstTranscriptConsent.Binding(
                owner: key.owner, epoch: key.epoch, subject: key.subject, audioURL: source.absoluteString
            )
            return FirstTranscriptConsent(
                payload: payload, binding: binding, reviewedPolicy: reviewedPolicy,
                current: { currentKey(key) == key ? binding : nil },
                now: now, exchange: exchange
            )
        }
    }

    func invalidate() {
        states.removeAll()
        offers.removeAll()
        busy.removeAll()
        uncertain.removeAll()
    }

    func key(_ item: LibraryItemViewModel, _ store: ReaderPodAppStore) -> Key? {
        guard item.sourceType == .podcast,
              item.accessState == .publicFull || item.accessState == .authorizedFull,
              item.importStatus == ImportStatus.ready.rawValue, item.contentVersion > 0,
              let owner = store.signedReadingOwner, item.readOwnerKey == owner, item.textScope.isCurrent,
              let epoch = store.readingEpoch, let id = UUID(uuidString: item.id),
              let article = UUID(uuidString: item.articleID),
              store.items.contains(where: { $0.sameEpisode(as: item) && $0.importStatus == item.importStatus })
        else { return nil }
        let stream = AudioPlayerController.directAudioStreamURL(for: item)
        let source = stream.flatMap {
            $0.scheme?.lowercased() == "https" && $0.absoluteString == item.audioEnclosureURL ? $0 : nil
        }
        return Key(epoch: epoch, owner: owner, subject: .init(itemID: id, articleID: article, version: item.contentVersion),
                   source: source)
    }

    func status(_ item: LibraryItemViewModel, _ store: ReaderPodAppStore) -> EpisodeTranscriptStatus {
        if item.hasUsableTranscript { return .present }
        guard item.permitsOriginalAudio else { return .unavailable }
        if store.isOfflineMode { return .offline }
        guard let key = key(item, store) else {
            return AudioPlayerController.directAudioStreamURL(for: item) == nil ? .noSource : .localOnly
        }
        if busy[key] != nil { return states[key] == .withdrawing ? .withdrawing : .generating }
        if uncertain.contains(key), states[key] != .processing { return .unconfirmed }
        guard states[key] == .eligible else { return states[key] ?? .checking }
        guard store.speechModelRouting.choice(store) == nil else { return .modelUnavailable }
        guard offers[key]?.canOffer == true else { return .failed }
        return .eligible
    }

    func observe(_ payload: ArticleContentPayload, item: LibraryItemViewModel, store: ReaderPodAppStore) {
        guard let key = key(item, store), payload.articleID == item.articleID,
              payload.contentVersion == item.contentVersion else { return }
        // Do not confuse permission to start a consent flow with submission
        // permission. A legacy boolean or selected model is not a signed offer.
        if busy[key] != nil && !item.hasUsableTranscript && payload.transcript == nil
            && payload.transcriptStatus == "none" { return }
        let offer = !item.hasUsableTranscript && key.source != nil && !uncertain.contains(key)
            && payload.transcriptStatus == "none" && payload.transcript == nil
            && payload.generationAllowed == false && payload.allowedSTTModelKeys == []
            ? firstRequest?(payload, key) : nil
        let verified = EpisodeTranscriptStatus.verified(
            existing: item.hasUsableTranscript, hasMedia: key.source != nil, status: payload.transcriptStatus,
            allowed: offer?.canOffer == true, supplied: payload.transcript
        )
        if item.hasUsableTranscript { uncertain.remove(key) }
        offers[key] = verified == .eligible ? offer : nil
        // A response containing text is "present" only after a successful,
        // owner-bound cache commit updates the displayed item too.
        states[key] = verified == .present && !item.hasUsableTranscript ? .failed : verified
    }

    func verify(_ item: LibraryItemViewModel, store: ReaderPodAppStore) async {
        guard !store.isOfflineMode, !item.hasUsableTranscript,
              let key = key(item, store), busy[key] == nil else { return }
        states[key] = .checking
        await store.loadSavedBody(item, verifyEpisode: true)
        if states[key] == .checking { states[key] = .failed }
    }

    func expiry(_ item: LibraryItemViewModel, store: ReaderPodAppStore) -> Date? {
        guard let key = key(item, store), busy[key] == nil else { return nil }
        return offers[key]?.expires
    }

    func expire(_ item: LibraryItemViewModel, store: ReaderPodAppStore, deadline: Date) {
        guard let key = key(item, store), busy[key] == nil,
              offers[key]?.expires == deadline, offers[key]?.canOffer == false else { return }
        offers[key] = nil
        states[key] = .failed
    }

    /// Only the visible first-generation action may start a job. A service
    /// reply cannot be rendered in place of the verified, persisted document.
    func generate(_ item: LibraryItemViewModel, store: ReaderPodAppStore) async {
        guard let key = key(item, store), status(item, store) == .eligible,
              let request = offers[key], busy[key] == nil else { return }
        let id = UUID()
        busy[key] = id
        let sharing = ReaderCloudSharing.shared
        let policy = sharing.activeGeneration
        func current() -> Bool {
            guard busy[key] == id, states[key] == .eligible,
                  !store.isOfflineMode, sharing.activeGeneration == policy,
                  let live = store.items.first(where: { $0.sameEpisode(as: item) }),
                  !live.hasUsableTranscript, self.key(live, store) == key,
                  store.speechModelRouting.choice(store) == nil else { return false }
            return true
        }
        let decision = await sharing.confirmSingleTranscription(.init(.transcribe, item: item))
        guard current(), decision, request.canOffer, !Task.isCancelled else {
            if busy[key] == id { busy[key] = nil }
            return
        }
        let result = await request.submit(current: current)
        await finish(result, id: id, for: key, item: item, store: store)
    }

    func withdraw(_ item: LibraryItemViewModel, store: ReaderPodAppStore) async {
        guard let key = key(item, store), busy[key] != nil, !item.hasUsableTranscript,
              let request = offers[key], states[key] != .withdrawing else { return }
        // Any older task, including one returning an approval, is invalid now.
        let id = UUID()
        busy[key] = id
        states[key] = .withdrawing
        let result = await request.withdraw()
        await finish(result, id: id, for: key, item: item, store: store)
    }

    private func finish(_ result: FirstTranscriptConsent.Result, id: UUID, for key: Key,
                        item: LibraryItemViewModel, store: ReaderPodAppStore) async {
        guard busy[key] == id else { return }
        busy[key] = nil
        offers[key] = nil
        guard let current = store.items.first(where: { $0.sameEpisode(as: item) }),
              self.key(current, store) == key, !current.hasUsableTranscript else { return }
        switch result {
        case .withdrawn:
            states[key] = .withdrawn
        case .declined:
            states[key] = .failed
        case .changed:
            states[key] = .failed
            _ = await store.refreshLibrary(forceInventory: true)
        case .unconfirmed:
            uncertain.insert(key)
            states[key] = .unconfirmed
        case .checkContent:
            // Obtain only a fresh GET. Until it finds the winning document,
            // a potentially consumed offer cannot become a second action.
            uncertain.insert(key)
            await verify(current, store: store)
        }
    }
}

struct EpisodeTranscriptPanel: View {
    let item: LibraryItemViewModel
    let store: ReaderPodAppStore
    private var coordinator: EpisodeTranscriptCoordinator { store.episodeTranscripts }
    private var state: EpisodeTranscriptStatus { coordinator.status(item, store) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch state {
            case .present: EmptyView()
            case .eligible:
                Text("No transcript available").font(.headline)
                Text("Generate a transcript using cloud AI. Playing the original never starts transcription.")
                Button { Task { await coordinator.generate(item, store: store) } } label: {
                    Label("Generate Transcript", systemImage: "captions.bubble")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("episode.generateTranscript")
            case .checking: ProgressView("Checking for a transcript…")
            case .generating:
                ProgressView("Requesting transcription…")
                Button("Withdraw Permission", role: .cancel) {
                    Task { await coordinator.withdraw(item, store: store) }
                }.buttonStyle(.bordered)
                Text("Once the recording is sent, it can’t be recalled.")
            case .withdrawing: ProgressView("Checking whether the request can be stopped…")
            case .withdrawn:
                Text("Permission withdrawn before this transcription started.")
                checkAgain("Check Status")
            case .unconfirmed:
                Text("We couldn’t confirm whether transcription started. Checking the status won’t send another request to the transcription service.")
                checkAgain("Check Status")
            case .processing:
                Text("A transcript is being prepared.")
                checkAgain("Check Status")
            case .modelUnavailable:
                Text("The selected transcription model isn’t available for this episode.")
            case .failed:
                Text("Couldn’t verify the transcript. Checking again won’t start a new transcription.")
                checkAgain("Retry")
            case .offline: Text("Go online to check for a transcript.")
            case .localOnly: Text("No transcript saved on this device.")
            case .noSource: Text("No transcript or playable recording available.")
            case .verifiedAbsent:
                Text("No transcript was found for this episode. Cloud transcription isn’t available.")
            case .unavailable:
                Text("Transcript availability couldn’t be verified. Playing the recording won’t start transcription.")
            }
        }
        .font(.body)
        .multilineTextAlignment(.leading)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .task(id: coordinator.expiry(item, store: store)) {
            guard let deadline = coordinator.expiry(item, store: store) else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            coordinator.expire(item, store: store, deadline: deadline)
        }
        .task(id: store.isOfflineMode ? nil : coordinator.key(item, store)) {
            guard !store.isOfflineMode else { return }
            await coordinator.verify(item, store: store)
        }
    }

    private func checkAgain(_ title: LocalizedStringKey) -> some View {
        Button(title) { Task { await coordinator.verify(item, store: store) } }.buttonStyle(.bordered)
    }
}
