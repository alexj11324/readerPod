import Foundation
import ReaderPodCore
import UIKit

/// Consent is intentionally narrower than an account, a subscription, or the
/// general privacy policy. A new article, provider use or owner needs its own
/// decision. No grant or document identifier is persisted or sent to analytics.
@MainActor
final class ReaderCloudSharing {
    enum Purpose: CaseIterable, Hashable, Sendable {
        case translate, summarize, ask, askWithSources, narrate, previewVoice, transcribe

        var title: String {
            switch self {
            case .translate: "Translate this article with Gemini?"
            case .summarize: "Summarize this article with Gemini?"
            case .ask, .askWithSources: "Ask Gemini about this article?"
            case .narrate: "Share text for cloud narration?"
            case .previewVoice: "Play a cloud voice sample?"
            case .transcribe: "Allow one transcription?"
            }
        }

        var explanation: String {
            switch self {
            case .translate:
                "ReaderPod sends the title and text through Cloudflare to Google Gemini for translation."
                    + " Saved translations can still be available in your private library after this permission ends."
            case .summarize:
                "ReaderPod sends the title and article text through Cloudflare to Google Gemini for a summary."
            case .ask, .askWithSources:
                "ReaderPod sends your question, chat context and article text through Cloudflare to Google Gemini to answer you."
                    + (self == .askWithSources ? " Gemini may search the web for supporting sources." : "")
            case .narrate:
                "ReaderPod sends text through Cloudflare or Vercel to the selected voice service (Fish Audio, Xiaomi MiMo or Microsoft) to read aloud."
            case .previewVoice:
                "ReaderPod sends a short sample sentence, not your article, to the selected voice service."
            case .transcribe:
                "ReaderPod uses this episode’s audio address to fetch the recording. "
                    + "The recording, file type and original language go through Cloudflare and Vercel AI Gateway "
                    + "to Fish Audio to create this transcript. Permission applies only to this request."
            }
        }
    }

    struct Request: Hashable, Sendable {
        let purpose: Purpose
        let documentID: String
        let revision: Int
        let recipient: TTSProviderKind?

        var explanation: String {
            guard let recipient, purpose == .narrate || purpose == .previewVoice else {
                return purpose.explanation
            }
            let provider: String = switch recipient {
            case .fishAudio: "Fish Audio"
            case .edgeTTS: "Microsoft"
            case .xiaomiMiMo: "Xiaomi MiMo"
            }
            let source = purpose == .previewVoice
                ? "a short sample sentence, not your article,"
                : "this item’s text"
            return "ReaderPod sends \(source) through Cloudflare or Vercel to \(provider) to create audio."
        }

        init(_ purpose: Purpose, item: LibraryItemViewModel, recipient: TTSProviderKind? = nil) {
            self.init(purpose, documentID: item.articleID.isEmpty ? item.id : item.articleID,
                      revision: item.contentVersion, recipient: recipient)
        }

        init(_ purpose: Purpose, documentID: String, revision: Int, recipient: TTSProviderKind? = nil) {
            self.purpose = purpose
            self.documentID = documentID
            self.revision = revision
            self.recipient = recipient
        }
    }

    static let shared = ReaderCloudSharing(
        owner: { LiveServicesManager.currentUserID },
        present: { await ReaderCloudPrompt().ask($0) }
    )

    private let owner: @MainActor () -> String?
    private let present: @MainActor (Request) async -> Bool
    private var ownerID: String?
    private var generation = UUID()
    private var grants: Set<Request> = []
    private var pending: (request: Request, id: UUID, task: Task<Bool, Never>)?

    init(
        owner: @escaping @MainActor () -> String?,
        present: @escaping @MainActor (Request) async -> Bool
    ) {
        self.owner = owner
        self.present = present
        ownerID = owner()
    }

    func reset() {
        generation = UUID()
        pending?.task.cancel()
        pending = nil
        grants.removeAll()
        ownerID = owner()
    }

    var activeGeneration: UUID {
        if ownerID != owner() { reset() }
        return generation
    }

    func hasGrant(_ request: Request) -> Bool {
        if ownerID != owner() { reset() }
        return grants.contains(request)
    }

    /// The header attests only this active local decision. It never
    /// replaces independent server-side authorization or a revocation check.
    func attestedNarration(
        _ request: URLRequest, permission: Request, recipient: TTSProviderKind, actor: String
    ) -> URLRequest? {
        guard !actor.isEmpty, owner() == actor, permission.recipient == recipient,
              permission.purpose == .narrate || permission.purpose == .previewVoice,
              hasGrant(permission), !Task.isCancelled else { return nil }
        var attested = request
        attested.setValue("direct-tts-v1", forHTTPHeaderField: "X-ReaderPod-Audio-Consent")
        return attested
    }

    /// This local decision never enters reusable document grants. Even an
    /// affirmative answer is not server approval to dispatch a recording.
    func confirmSingleTranscription(_ request: Request) async -> Bool {
        guard request.purpose == .transcribe, request.recipient == nil,
              !Task.isCancelled, request.revision > 0,
              !request.documentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let lease = activeGeneration
        guard let actor = ownerID, !actor.isEmpty, pending == nil else { return false }
        let id = UUID()
        let task = Task { @MainActor [present] in
            guard !Task.isCancelled else { return false }
            return await present(request)
        }
        pending = (request, id, task)
        let accepted = await task.value
        guard pending?.id == id else { return false }
        pending = nil
        return accepted && !Task.isCancelled && !task.isCancelled
            && activeGeneration == lease && actor == owner()
    }

    func authorize(_ request: Request) async -> Bool {
        guard request.purpose != .transcribe else { return false }
        guard !Task.isCancelled, !request.documentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.revision > 0 else { return false }
        if hasGrant(request) { return true }
        let lease = generation
        let task: Task<Bool, Never>
        let id: UUID
        if let pending {
            // Re-entrant requests (e.g. repeated scroll translation) share one
            // answer, but a different purpose cannot inherit that answer.
            guard pending.request == request else { return false }
            (task, id) = (pending.task, pending.id)
        } else {
            id = UUID()
            task = Task { @MainActor [present] in
                guard !Task.isCancelled else { return false }
                return await present(request)
            }
            pending = (request, id, task)
        }
        let accepted = await task.value
        if pending?.id == id { pending = nil }
        guard accepted, generation == lease, ownerID == owner(),
              !Task.isCancelled, !task.isCancelled else { return false }
        grants.insert(request)
        return true
    }
}

/// Use the active presentation (including Reader sheets) and never choose a
/// different window by guess. A missing/ambiguous presenter is not consent.
@MainActor
private final class ReaderCloudPrompt {
    private var completion: CheckedContinuation<Bool, Never>?
    private weak var alert: UIAlertController?

    func ask(_ request: ReaderCloudSharing.Request) async -> Bool {
        guard !Task.isCancelled,
              let presenter = activePresenter() else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                completion = continuation
                let prompt = UIAlertController(
                    title: request.purpose.title,
                    message: request.purpose == .transcribe ? request.explanation
                        : request.explanation + "\n\nOnly for this item, until you quit or sign out.",
                    preferredStyle: .alert
                )
                prompt.addAction(UIAlertAction(title: "Don’t Allow", style: .cancel) { [weak self] _ in
                    self?.finish(false)
                })
                let allowTitle = request.purpose == .transcribe ? "Allow Once" : "Allow for This Item"
                prompt.addAction(UIAlertAction(title: allowTitle, style: .default) { [weak self] _ in
                    self?.finish(true)
                })
                alert = prompt
                presenter.present(prompt, animated: true)
                Task { @MainActor [weak self] in
                    // Refuse on presentation failure or a scene being closed.
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard let self, self.completion != nil else { return }
                        if self.alert?.presentingViewController == nil {
                            self.finish(false)
                            return
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.alert?.dismiss(animated: false)
                self?.finish(false)
            }
        }
    }

    private func finish(_ approved: Bool) {
        let continuation = completion
        completion = nil
        continuation?.resume(returning: approved)
    }

    private func activePresenter() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { scene -> UIWindow? in
            guard scene.activationState == .foregroundActive else { return nil }
            return (scene as? UIWindowScene)?.keyWindow
        }
        guard windows.count == 1, var controller = windows.first?.rootViewController else { return nil }
        while let presented = controller.presentedViewController {
            guard !presented.isBeingDismissed else { return nil }
            controller = presented
        }
        guard !(controller is UIAlertController), controller.viewIfLoaded?.window != nil else { return nil }
        return controller
    }
}
