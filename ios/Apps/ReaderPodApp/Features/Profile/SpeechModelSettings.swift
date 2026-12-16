import Foundation
import Observation
import ReaderPodCore
import SwiftUI

/// An optional explicit choice is scoped to the current verified reader.
/// Choices neither change the shipping default nor survive a change of account.
/// Availability is fetched independently of anyone's listening history.
@MainActor @Observable
final class SpeechModelRouting {
    struct Session: Hashable {
        let owner: String
        let epoch: UUID
    }

    private(set) var registry = SpeechModelRegistry.fallback
    private(set) var loading = false
    private(set) var unavailable = false
    private var requestID: UUID?
    @ObservationIgnored private var validUntil: ContinuousClock.Instant?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    private var selected: SpeechModelSelection?
    private var session: Session?

    func identity(_ store: ReaderPodAppStore) -> Session? {
        guard !store.isOfflineMode, let owner = store.signedReadingOwner,
              owner == ReadingProjection.ownerKey(LiveServicesManager.currentUserID),
              let epoch = store.readingEpoch, store.apiClient != nil else { return nil }
        return Session(owner: owner, epoch: epoch)
    }

    func reset() {
        validUntil = nil
        expiryTask?.cancel()
        expiryTask = nil
        requestID = nil
        session = nil
        selected = nil
        registry = .fallback
        loading = false
        unavailable = false
    }

    func effectiveRegistry(_ store: ReaderPodAppStore) -> SpeechModelRegistry {
        guard let session, session == identity(store) else { return .fallback }
        return registry
    }

    /// Keep one authenticated response for a short navigation session. This is
    /// display-only; explicit checks and every dispatch revalidate the route.
    func checkForDisplay(_ store: ReaderPodAppStore) async {
        guard let identity = identity(store) else { reset(); return }
        if identity == session, loading || validUntil.map({ $0 > ContinuousClock().now }) == true {
            return
        }
        await refresh(store)
    }

    func refresh(_ store: ReaderPodAppStore) async {
        guard let identity = identity(store), let api = store.apiClient else { reset(); return }
        if session != identity { reset() }
        session = identity
        validUntil = nil
        expiryTask?.cancel()
        expiryTask = nil
        let attempt = UUID()
        requestID = attempt
        registry = .fallback
        loading = true
        unavailable = false
        let response: SpeechModelRegistry?
        // A visible page also needs to stop displaying ready at expiry. This
        // clock starts no later than the API TTL, before authorization.
        let deadline = ContinuousClock().now.advanced(by: .seconds(60))
        do {
            let client = try await api.authorizedSnapshot()
            guard requestID == attempt else { return }
            guard self.identity(store) == identity else { reset(); return }
            response = try await client.speechModels()
        } catch {
            response = nil
        }
        guard requestID == attempt else { return }
        guard self.identity(store) == identity else { reset(); return }
        loading = false
        requestID = nil
        guard let response, deadline > ContinuousClock().now else {
            unavailable = true
            return
        }
        registry = response
        validUntil = deadline
        expiryTask = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self, self.session == identity else { return }
            self.validUntil = nil
            self.registry = .fallback
            self.expiryTask = nil
            // Keep intent visible for revalidation. Never silently reroute.
        }
    }

    func choice(_ store: ReaderPodAppStore) -> SpeechModelSelection? {
        guard let session, session == identity(store) else { return nil }
        return selected
    }

    func clearChoice() { selected = nil }

    /// Direct text synthesis has no verified, revocable provider grant yet.
    /// Do not expose a choice that the current audio pipeline cannot honor.
    func canSelect(_ model: SpeechModel, in store: ReaderPodAppStore) -> Bool {
        model.operation == .stt && model.readiness == .ready && model.canRoute
            && !loading && !store.audioPlayer.isPlaying && !store.audioPlayer.isBuffering
            && !store.episodeTranscripts.hasActiveJob
            && effectiveRegistry(store).models.contains(model)
    }

    func select(_ model: SpeechModel, language: String, in store: ReaderPodAppStore) {
        guard canSelect(model, in: store),
              let verified = registry.selection(key: model.key, operation: .stt,
                                                language: language, voiceID: nil, isBusy: false) else { return }
        selected = verified
    }

    enum SelectionError: Error { case changed }

    /// A stale or revoked explicit choice never silently falls back to another provider.
    func verifiedTranscription(_ store: ReaderPodAppStore) async throws -> SpeechModelSelection? {
        guard let wanted = choice(store) else { return nil }
        await refresh(store)
        guard choice(store) == wanted, effectiveRegistry(store).selection(
            key: wanted.key, operation: .stt, language: wanted.language, voiceID: nil, isBusy: false
        ) == wanted else { throw SelectionError.changed }
        return wanted
    }
}

private enum SpeechCopy {
    static func localized(_ english: String, _ chinese: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
    }
    static var heading: String { localized("Additional Speech Models", "其他语音模型") }
}

private extension SpeechModel.Operation {
    var sectionTitle: String {
        switch self {
        case .tts: return SpeechCopy.localized("Narration (TTS)", "听读 (TTS)")
        case .stt: return SpeechCopy.localized("Transcription (STT)", "转写 (STT)")
        }
    }
}

private extension SpeechModel.Readiness {
    var localizedLabel: String {
        switch self {
        case .ready: return SpeechCopy.localized("Ready", "已就绪")
        case .notDeployed: return SpeechCopy.localized("Not deployed", "未部署")
        case .unverified: return SpeechCopy.localized("Not verified", "未验证")
        case .unavailable: return SpeechCopy.localized("Unavailable", "暂不可用")
        }
    }
}

/// The registry still decodes historical rows. Settings only advertises ready
/// options from the shipping provider policy, not an old deployment experiment.
enum SpeechModelSettingsPresentation {
    static func visibleModels(_ models: [SpeechModel]) -> [SpeechModel] {
        models.filter {
            $0.operation == .stt && $0.provider.lowercased() != "runpod" &&
                $0.readiness == .ready && $0.canRoute
        }
    }
}

struct SpeechModelSection: View {
    let store: ReaderPodAppStore
    @Environment(\.scenePhase) private var phase
    private var routing: SpeechModelRouting { store.speechModelRouting }
    private var session: SpeechModelRouting.Session? { phase == .active ? routing.identity(store) : nil }

    var body: some View {
        let available = SpeechModelSettingsPresentation.visibleModels(routing.effectiveRegistry(store).models)
        Section {
            if routing.loading {
                ProgressView(SpeechCopy.localized("Checking availability…", "正在核对可用性…"))
            } else if available.isEmpty {
                Text(routing.unavailable
                     ? SpeechCopy.localized("Couldn’t verify additional speech models.", "暂时无法确认其他语音模型的可用性。")
                     : SpeechCopy.localized("No additional speech models are available.", "暂无其他可用的语音模型。"))
                    .accessibilityIdentifier("speech.models.status")
            } else {
                NavigationLink {
                    SpeechModelList(store: store, operation: .stt)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(SpeechModel.Operation.stt.sectionTitle).font(.body)
                        Text(available.map(\.displayName).joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 3)
                }
                .accessibilityIdentifier("speech.models.stt")
            }
        } header: {
            Text(SpeechCopy.heading).textCase(nil)
        } footer: {
            Text(SpeechCopy.localized("Model availability doesn’t change your current voice, original recordings or saved transcripts.", "查看模型不会更改当前声音、原音或已保存的转写稿。"))
        }
        .task(id: session) {
            guard phase == .active else { return }
            await routing.checkForDisplay(store)
        }
    }

}

private struct SpeechModelList: View {
    let store: ReaderPodAppStore
    let operation: SpeechModel.Operation
    @Environment(\.scenePhase) private var phase
    private var routing: SpeechModelRouting { store.speechModelRouting }
    @State private var revisionShown: Set<String> = []

    var body: some View {
        List {
            Section {
                if store.isOfflineMode {
                    Text(SpeechCopy.localized("Go online to verify availability.", "请联网后查看可用状态。"))
                } else if routing.identity(store) == nil {
                    Text(SpeechCopy.localized("Sign in to check which models are available.", "请登录后查看模型的可用状态。"))
                } else if routing.loading {
                    ProgressView("Checking availability…")
                } else {
                    if routing.unavailable { Text(SpeechCopy.localized("Couldn’t verify model availability.", "暂时无法验证模型状态。")) }
                    Button(SpeechCopy.localized("Check Availability", "检查可用状态")) { Task { await routing.refresh(store) } }
                        .accessibilityIdentifier("speech.checkAvailability")
                }
                if operation == .stt, routing.choice(store) != nil {
                    Button(SpeechCopy.localized("Use Default Transcription", "使用默认转写")) { routing.clearChoice() }
                        .disabled(store.episodeTranscripts.hasActiveJob)
                }
            } header: {
                Text(SpeechCopy.heading).textCase(nil)
            } footer: {
                if operation == .stt {
                    Text(SpeechCopy.localized("Only eligible episodes without a transcript can be transcribed, and only when you ask.", "仅在确认没有可用稿件且符合条件时，才可手动生成转写。"))
                } else {
                    Text(SpeechCopy.localized("Original audio plays independently of narration. Unavailable models can’t be used for listening or previews.", "播放原音不依赖听读模型。未就绪的模型不能试音或朗读。"))
                }
            }
            ForEach(SpeechModelSettingsPresentation.visibleModels(routing.effectiveRegistry(store).models).filter {
                $0.operation == operation
            }) { model in
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.displayName).font(.headline)
                        Text(model.modelID).font(.subheadline).textSelection(.enabled)
                            .foregroundStyle(.secondary)
                        Text(model.readiness.localizedLabel)
                            .font(.subheadline.weight(.medium))
                            .accessibilityIdentifier("speech.status." + model.key)
                    }
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)

                    ForEach(model.languages, id: \.self) { language in
                        let name = languageLabel(language)
                        let voices = model.voices.filter { $0.language == language }
                        if routing.canSelect(model, in: store) {
                            Button {
                                routing.select(model, language: language, in: store)
                            } label: {
                                HStack {
                                    Text(name)
                                    if let active = routing.choice(store), active.key == model.id, active.language == language {
                                        Image(systemName: "checkmark").accessibilityLabel("Selected")
                                    }
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(name)
                                if !voices.isEmpty {
                                    Text(voices.map(\.name).joined(separator: ", "))
                                        .foregroundStyle(.secondary).font(.subheadline)
                                }
                            }
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    DisclosureGroup(isExpanded: Binding(
                        get: { revisionShown.contains(model.id) },
                        set: { if $0 { revisionShown.insert(model.id) } else { revisionShown.remove(model.id) } }
                    )) {
                        Text(model.revision).font(.footnote.monospaced()).textSelection(.enabled)
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    } label: { Text(SpeechCopy.localized("Model Revision", "模型版本")) }
                }
            }
        }
        .navigationTitle(operation.sectionTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            guard phase == .active, routing.identity(store) != nil else { return }
            await routing.checkForDisplay(store)
        }
    }

    private func languageLabel(_ code: String) -> String {
        switch code {
        case "cmn": return SpeechCopy.localized("Mandarin Chinese", "普通话")
        case "mul": return SpeechCopy.localized("Multilingual", "多语言")
        case "und": return SpeechCopy.localized("Detect Language", "自动识别语言")
        default: return Locale.current.localizedString(forIdentifier: code) ?? code
        }
    }
}
