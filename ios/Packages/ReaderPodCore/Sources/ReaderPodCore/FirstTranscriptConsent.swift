import Foundation

/// An in-memory capability on the authenticated item-content response, not an
/// authorization to send. Deliberately not Encodable or part of a body cache.
public struct FirstTranscriptOffer: Decodable, Sendable, Equatable,
                                    CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let policy: String
    fileprivate let token: String
    fileprivate let expiry: String
    fileprivate let deadline: Date
    public var description: String { "FirstTranscriptOffer(redacted)" }
    public var debugDescription: String { description }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, provider, via, token
        case model = "model_key"
        case policy = "policy_version"
        case expiry = "expires_at"
    }

    public init(from decoder: Decoder) throws {
        try exactKeys(decoder, CodingKeys.self)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        policy = try fields.decode(String.self, forKey: .policy)
        token = try fields.decode(String.self, forKey: .token)
        expiry = try fields.decode(String.self, forKey: .expiry)
        let dates = ISO8601DateFormatter()
        let encoded = token.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        guard try fields.decode(Int.self, forKey: .version) == 1,
              try fields.decode(String.self, forKey: .provider) == "fish_audio",
              try fields.decode(String.self, forKey: .via) == "cloudflare_vercel",
              try fields.decodeNil(forKey: .model),
              policy.utf8.count == 64,
              policy.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              token.utf8.count == 43, !token.contains("+"), !token.contains("/"),
              let binary = Data(base64Encoded: encoded), binary.count == 32, binary.base64EncodedString() == encoded,
              expiry.utf8.count == 20, expiry.hasSuffix("Z"),
              let parsed = dates.date(from: expiry), dates.string(from: parsed) == expiry
        else { throw TranscriptionError.unsupported }
        deadline = parsed
    }
}

private enum TranscriptionError: Error { case unsupported }

private struct AnyField: CodingKey {
    let stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { return nil }
}

private func exactKeys<K: CodingKey & CaseIterable>(_ decoder: Decoder, _ fields: K.Type) throws {
    let keys = try decoder.container(keyedBy: AnyField.self).allKeys
    guard Set(keys.map(\.stringValue)) == Set(fields.allCases.map(\.stringValue)) else {
        throw TranscriptionError.unsupported
    }
}

/// One interactive transaction. It has no network adapter or default policy
/// installed. An adapter must pin first-party authorization and call the check
/// immediately before each HTTP send, after any suspension acquiring a token.
/// Never pass the body to logging, analytics, background jobs or retry logic.
@MainActor
public final class FirstTranscriptConsent {
    public enum Operation: String, Sendable {
        case approve = "reader-audio/audio/transcribe/approve"
        case create = "reader-audio/audio/transcribe"
        case revoke = "reader-audio/audio/transcribe/revoke"
    }

    public enum Result: Equatable, Sendable {
        case checkContent, changed, withdrawn, unconfirmed, declined
    }

    public struct Binding: Equatable, Sendable {
        public let owner: String
        public let epoch: UUID
        public let subject: CloudSTTClient.Subject
        public let audioURL: String

        public init(owner: String, epoch: UUID, subject: CloudSTTClient.Subject, audioURL: String) {
            self.owner = owner
            self.epoch = epoch
            self.subject = subject
            self.audioURL = audioURL
        }
    }

    public typealias Check = @MainActor () -> Bool
    public typealias Exchange = @MainActor (
        Operation, Data, @escaping Check
    ) async throws -> (status: Int, data: Data)

    private enum Stage: Equatable {
        case idle, approving, creating, revoking, terminal(Result)
    }
    private struct Body: Encodable {
        struct Decision: Encodable {
            let version = 1
            let token, policy_version, approval_id: String
        }
        let library_item_id, article_id: String
        let content_version: Int
        let audio_url: String
        let transcription_consent: Decision
    }
    private struct Approval: Decodable {
        enum Fields: String, CodingKey, CaseIterable { case version, approval_id, state, expires_at }
        let id, expiry: String
        init(from decoder: Decoder) throws {
            try exactKeys(decoder, Fields.self)
            let fields = try decoder.container(keyedBy: Fields.self)
            guard try fields.decode(Int.self, forKey: .version) == 1,
                  try fields.decode(String.self, forKey: .state) == "approved" else {
                throw TranscriptionError.unsupported
            }
            id = try fields.decode(String.self, forKey: .approval_id)
            expiry = try fields.decode(String.self, forKey: .expires_at)
        }
    }
    private struct Revocation: Decodable {
        enum Fields: String, CodingKey, CaseIterable { case version, approval_id, state }
        let id: String
        init(from decoder: Decoder) throws {
            try exactKeys(decoder, Fields.self)
            let fields = try decoder.container(keyedBy: Fields.self)
            guard try fields.decode(Int.self, forKey: .version) == 1,
                  try fields.decode(String.self, forKey: .state) == "revoked" else {
                throw TranscriptionError.unsupported
            }
            id = try fields.decode(String.self, forKey: .approval_id)
        }
    }
    private struct Refusal: Decodable { let code: String }

    public let expires: Date
    private let approvalID: String
    private let expiry: String
    private let observed: Date
    private let deadline: ContinuousClock.Instant
    private let binding: Binding
    private let currentBinding: @MainActor () -> Binding?
    private let now: @MainActor () -> Date
    private let exchange: Exchange
    private var body: Data?
    private var stage: Stage = .idle

    public init?(
        payload: ArticleContentPayload, binding: Binding,
        reviewedPolicy: String, current: @escaping @MainActor () -> Binding?,
        now: @escaping @MainActor () -> Date = Date.init, exchange: @escaping Exchange
    ) {
        let at = now()
        guard let offer = payload.transcriptionOffer,
              offer.policy == reviewedPolicy, at < offer.deadline, offer.deadline.timeIntervalSince(at) <= 300,
              !binding.owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, current() == binding,
              binding.subject.version > 0, payload.articleID == binding.subject.articleID.uuidString.lowercased(),
              payload.contentVersion == binding.subject.version, payload.transcriptStatus == "none",
              payload.transcript == nil, payload.generationAllowed == false, payload.allowedSTTModelKeys == [],
              let url = URLComponents(string: binding.audioURL), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil, url.string == binding.audioURL
        else { return nil }
        let id = UUID().uuidString.lowercased()
        let request = Body(library_item_id: binding.subject.itemID.uuidString.lowercased(),
                           article_id: payload.articleID, content_version: payload.contentVersion,
                           audio_url: binding.audioURL, transcription_consent: .init(
                            token: offer.token, policy_version: reviewedPolicy, approval_id: id))
        guard let body = try? JSONEncoder().encode(request) else { return nil }
        self.body = body
        approvalID = id
        expires = offer.deadline
        expiry = offer.expiry
        observed = at
        deadline = ContinuousClock.now.advanced(by: .seconds(offer.deadline.timeIntervalSince(at)))
        self.binding = binding
        self.now = now
        self.exchange = exchange
        currentBinding = current
    }

    public var canOffer: Bool { stage == .idle && isCurrent && inTime }

    private var isCurrent: Bool { currentBinding() == binding && !Task.isCancelled }
    private var inTime: Bool {
        let point = now()
        return point >= observed && point < expires && ContinuousClock.now < deadline
    }

    private var settled: Result {
        if case .terminal(let result) = stage { return result }
        return .unconfirmed
    }

    private func finish(_ result: Result) -> Result {
        stage = .terminal(result)
        body = nil
        return result
    }

    /// Only after explicit affirmative consent. No second consume, even if
    /// the server or local observer loses the response. A job's output is not
    /// authority to show text: always read the winner from item content.
    public func submit(current: @escaping Check) async -> Result {
        guard stage == .idle else { return settled }
        guard canOffer, current(), let body else { return finish(.declined) }
        stage = .approving
        let admission: Check = { [weak self] in
            guard let self else { return false }
            return self.stage == .approving && self.isCurrent && self.inTime && current()
        }
        let approval = try? await exchange(.approve, body, admission)
        guard stage == .approving else { return settled }
        guard admission(), let approval, approval.status == 200, approval.data.count <= 1024,
              let receipt = try? JSONDecoder().decode(Approval.self, from: approval.data),
              receipt.id == approvalID, receipt.expiry == expiry else {
            // Revoke the original identifier, including after a lost approval
            // response. Never attempt this under a replacement owner/session.
            return await withdraw()
        }

        stage = .creating
        let dispatch: Check = { [weak self] in
            guard let self else { return false }
            return self.stage == .creating && self.isCurrent && self.inTime && current()
        }
        guard dispatch() else { return await withdraw() }
        let reply = try? await exchange(.create, body, dispatch)
        guard stage == .creating else { return settled }
        guard isCurrent, let reply else { return finish(.unconfirmed) }
        if (200...299).contains(reply.status) { return finish(.checkContent) }
        guard reply.status == 409, reply.data.count <= 4096,
              let error = try? JSONDecoder().decode(Refusal.self, from: reply.data) else {
            return finish(.unconfirmed)
        }
        switch error.code {
        case "transcript_changed": return finish(.changed)
        case "transcript_exists", "transcript_processing": return finish(.checkContent)
        default: return finish(.unconfirmed)
        }
    }

    /// A positive, bound revocation receipt is the only evidence of recall.
    /// An owner change, 409, transport loss, or malformed response is not one.
    public func withdraw() async -> Result {
        switch stage {
        case .idle: return finish(.declined)
        case .revoking, .terminal: return settled
        case .approving, .creating: break
        }
        stage = .revoking
        let allowed: Check = { [weak self] in
            guard let self else { return false }
            return self.stage == .revoking && self.isCurrent
        }
        guard allowed(), let body, let reply = try? await exchange(.revoke, body, allowed),
              allowed(), reply.status == 200, reply.data.count <= 1024,
              let proof = try? JSONDecoder().decode(Revocation.self, from: reply.data),
              proof.id == approvalID else { return finish(.unconfirmed) }
        return finish(.withdrawn)
    }
}
