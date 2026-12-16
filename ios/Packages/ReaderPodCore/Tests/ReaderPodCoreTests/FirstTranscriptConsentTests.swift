import Foundation
import Testing
@testable import ReaderPodCore

@MainActor
private final class PermissionFixture {
    typealias Job = FirstTranscriptConsent
    typealias Exchange = Job.Exchange
    typealias Binding = Job.Binding

    var clock = Date(timeIntervalSince1970: 1_797_354_000)
    let active = Binding(
        owner: "synthetic-profile", epoch: UUID(),
        subject: .init(itemID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
                       articleID: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, version: 1),
        audioURL: "https://media.example.org/firm.mp3"
    )
    lazy var current: Binding? = active
    var policy = String(repeating: "7e", count: 32)
    var token = Data(repeating: 42, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
    var expiry: String { ISO8601DateFormatter().string(from: clock.addingTimeInterval(300)) }
    var actions: [Job.Operation] = []
    var commands: [Data] = []

    func payload(_ alter: (inout [String: Any], inout [String: Any]) -> Void = { _, _ in }) throws
        -> ArticleContentPayload {
        var content: [String: Any] = [
            "article_id": active.subject.articleID.uuidString.lowercased(), "content_version": 1,
            "detected_language": "en", "blocks": [], "transcript_status": "none",
            "generation_allowed": false, "allowed_stt_model_keys": [String]()
        ]
        var offer: [String: Any] = [
            "version": 1, "provider": "fish_audio", "via": "cloudflare_vercel", "model_key": NSNull(),
            "policy_version": policy, "token": token, "expires_at": expiry
        ]
        alter(&content, &offer)
        content["transcription_offer"] = offer
        return try JSONDecoder().decode(ArticleContentPayload.self, from: JSONSerialization.data(withJSONObject: content))
    }

    func job(_ payload: ArticleContentPayload, _ responder: @escaping Exchange) -> Job? {
        Job(payload: payload, binding: active, reviewedPolicy: policy, current: { [weak self] in self?.current },
            now: { [weak self] in self?.clock ?? .distantFuture }) { [weak self] action, data, check in
            guard let self, check() else { throw CancellationError() }
            self.actions.append(action)
            self.commands.append(data)
            return try await responder(action, data, check)
        }
    }

    func acknowledgment(_ data: Data, revoked: Bool = false, wrongID: Bool = false,
                        extend: Bool = false) throws -> (Int, Data) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == ["audio_url", "library_item_id", "article_id", "content_version", "transcription_consent"],
              root["audio_url"] as? String == active.audioURL, root["content_version"] as? Int == 1,
              root["library_item_id"] as? String == active.subject.itemID.uuidString.lowercased(),
              root["article_id"] as? String == active.subject.articleID.uuidString.lowercased(),
              let consent = root["transcription_consent"] as? [String: Any],
              Set(consent.keys) == ["version", "policy_version", "token", "approval_id"],
              consent["policy_version"] as? String == policy, consent["token"] as? String == token,
              consent["version"] as? Int == 1, let id = consent["approval_id"] as? String,
              let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
              uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2
        else { throw InvalidFixture(line: #line) }
        var receipt: [String: Any] = [
            "version": 1, "approval_id": wrongID ? UUID().uuidString.lowercased() : id,
            "state": revoked ? "revoked" : "approved"
        ]
        if !revoked {
            receipt["expires_at"] = extend ? ISO8601DateFormatter().string(from: clock.addingTimeInterval(301)) : expiry
        }
        return (200, try JSONSerialization.data(withJSONObject: receipt))
    }
}

private struct InvalidFixture: Error { let line: Int }

@MainActor
private enum FirstTranscriptControls {
    typealias Job = FirstTranscriptConsent
    static func check(_ condition: Bool, line: Int = #line) throws {
        guard condition else { throw InvalidFixture(line: line) }
    }

    static func approval() async throws {
        let env = PermissionFixture()
        let payload = try env.payload()
        let data = try JSONEncoder().encode(payload)
        let roundTrip = try JSONDecoder().decode(ArticleContentPayload.self, from: data)
        try check(roundTrip.transcriptionOffer == nil)
        try check(!String(decoding: data, as: UTF8.self).contains("transcription_offer"))
        try check(!String(reflecting: payload).contains(env.token))
        let job = env.job(payload) { action, data, _ in
            if action == .approve { return try env.acknowledgment(data) }
            return (200, Data())
        }
        try check(job?.canOffer == true && env.commands.isEmpty)
        try check(await job?.submit(current: { true }) == .checkContent)
        try check(await job?.submit(current: { true }) == .checkContent)
        try check(await job?.withdraw() == .checkContent)
        try check(env.actions == [.approve, .create] && Set(env.commands).count == 1)
        try check(job?.canOffer == false)
    }

    static func guards() async throws {
        let env = PermissionFixture()
        let never: Job.Exchange = { _, _, _ in throw InvalidFixture(line: #line) }
        let invalidOffers: [[String: Any]] = [
            ["version": 2], ["provider": "other"], ["via": "direct"], ["model_key": "any"],
            ["endpoint": "not-a-field"], ["token": "!"], ["token": String(repeating: "0", count: 43) + "="],
            ["policy_version": String(repeating: "a", count: 64)],
            ["expires_at": ISO8601DateFormatter().string(from: env.clock)],
            ["expires_at": ISO8601DateFormatter().string(from: env.clock.addingTimeInterval(301))],
            ["expires_at": "2026-12-15T17:04:59+00:00"]
        ]
        for change in invalidOffers {
            let payload = try env.payload { _, offer in offer.merge(change) { _, newer in newer } }
            try check(env.job(payload, never) == nil)
        }
        for field in ["version", "provider", "via", "model_key", "token", "policy_version", "expires_at"] {
            let payload = try env.payload { _, offer in offer[field] = nil }
            try check(env.job(payload, never) == nil)
        }
        for key in ["transcript_status", "generation_allowed", "allowed_stt_model_keys"] {
            let payload = try env.payload { data, _ in data[key] = nil }
            try check(env.job(payload, never) == nil)
        }
        for change: [String: Any] in [
            ["transcript_status": "unavailable"], ["transcript_status": "ready"], ["transcript_status": "processing"],
            ["generation_allowed": true], ["allowed_stt_model_keys": ["test"]], ["article_id": "wrong"],
            ["content_version": 2], ["transcript": [
                "audio_language": "en", "transcript_language": "en", "source_kind": "rss_transcript",
                "is_translated_track": false, "segments": [["locator_id": "x", "start_ms": 0, "end_ms": 500, "text": "Read me"]]
            ]]
        ] {
            let payload = try env.payload { data, _ in data.merge(change) { _, newer in newer } }
            try check(env.job(payload, never) == nil)
        }
        let before = try env.payload()
        let denied = env.job(before, never)
        try check(await denied?.submit(current: { false }) == .declined)
        let expired = env.job(before, never)
        env.clock = env.clock.addingTimeInterval(300)
        try check(expired?.canOffer == false)
        try check(await expired?.submit(current: { true }) == .declined)
        try check(env.actions.isEmpty)
    }

    static func revocation() async throws {
        for reason in ["early", "same-task", "lost", "wrong", "extended", "before-attachment", "revocation-lost",
                       "revocation-wrong", "after-dispatch", "denied-before-send"] {
            let env = PermissionFixture()
            let payload = try env.payload()
            var job: Job?
            var stillAllowed = true
            job = env.job(payload) { action, body, allowed in
                switch action {
                case .approve:
                    if ["lost", "revocation-lost", "revocation-wrong"].contains(reason) { throw URLError(.timedOut) }
                    if reason == "same-task" {
                        try check(await job?.submit(current: { true }) == .unconfirmed)
                        try check(await job?.withdraw() == .withdrawn)
                        try check(!allowed())
                    }
                    if reason == "denied-before-send" { stillAllowed = false }
                    return try env.acknowledgment(body, wrongID: reason == "wrong", extend: reason == "extended")
                case .create:
                    if reason == "after-dispatch" {
                        try check(await job?.withdraw() == .unconfirmed)
                        try check(!allowed())
                    }
                    return (200, Data())
                case .revoke:
                    if reason == "revocation-lost" { throw URLError(.networkConnectionLost) }
                    if reason == "after-dispatch" { return (409, Data(#"{"code":"transcript_dispatch_unknown"}"#.utf8)) }
                    return try env.acknowledgment(body, revoked: true, wrongID: reason == "revocation-wrong")
                }
            }
            if reason == "early" || reason == "before-attachment" {
                try check(await job?.withdraw() == .declined)
                try check(await job?.submit(current: { true }) == .declined)
                try check(env.actions.isEmpty)
            } else {
                let expected: Job.Result = ["revocation-lost", "revocation-wrong", "after-dispatch"].contains(reason)
                    ? .unconfirmed : .withdrawn
                try check(await job?.submit(current: { stillAllowed }) == expected)
                try check(await job?.submit(current: { true }) == expected)
                try check(env.actions == (reason == "after-dispatch" ? [.approve, .create, .revoke] : [.approve, .revoke]))
                try check(Set(env.commands).count == 1)
            }
            job = nil
        }
    }

    static func stale() async throws {
        for swap in ["owner", "epoch", "article", "item", "edition", "source", "logout"] {
            let env = PermissionFixture()
            let job = env.job(try env.payload()) { _, data, current in
                let a = env.active
                let subject = CloudSTTClient.Subject(
                    itemID: swap == "item" ? UUID() : a.subject.itemID,
                    articleID: swap == "article" ? UUID() : a.subject.articleID,
                    version: swap == "edition" ? 2 : a.subject.version
                )
                env.current = swap == "logout" ? nil : .init(
                    owner: swap == "owner" ? "synthetic-b" : a.owner, epoch: swap == "epoch" ? UUID() : a.epoch,
                    subject: subject, audioURL: swap == "source" ? a.audioURL + "?different" : a.audioURL
                )
                try check(!current())
                return try env.acknowledgment(data)
            }
            try check(await job?.submit(current: { true }) == .unconfirmed)
            try check(env.actions == [.approve], line: #line)
        }
    }

    static func delivery() async throws {
        let cases: [(Int, String, Job.Result)] = [
            (409, "transcript_processing", .checkContent), (409, "transcript_exists", .checkContent),
            (409, "transcript_changed", .changed), (409, "transcript_dispatch_unknown", .unconfirmed),
            (409, "transcript_unverified", .unconfirmed), (409, "transcript_consent_invalid", .unconfirmed),
            (403, "account_unavailable", .unconfirmed), (503, "transcript_unavailable", .unconfirmed),
            (0, "response_lost", .unconfirmed)
        ]
        for (code, name, expected) in cases {
            let env = PermissionFixture()
            let job = env.job(try env.payload()) { action, data, _ in
                if action == .approve { return try env.acknowledgment(data) }
                if code == 0 { throw URLError(.networkConnectionLost) }
                return (code, try JSONSerialization.data(withJSONObject: ["code": name]))
            }
            try check(await job?.submit(current: { true }) == expected)
            try check(await job?.submit(current: { true }) == expected)
            try check(env.actions == [.approve, .create])
            try check(Set(env.commands).count == 1)
        }
    }
}

@Suite("Consent is bound to one verified episode and may never be guessed or replayed")
@MainActor
struct FirstTranscriptConsentTests {
    @Test func approval() async throws { try await FirstTranscriptControls.approval() }
    @Test func wrongOrMissingEvidence() async throws { try await FirstTranscriptControls.guards() }
    @Test func withdrawal() async throws { try await FirstTranscriptControls.revocation() }
    @Test func oldOwnerOrEdition() async throws { try await FirstTranscriptControls.stale() }
    @Test func lostOrDuplicateDelivery() async throws { try await FirstTranscriptControls.delivery() }
}
