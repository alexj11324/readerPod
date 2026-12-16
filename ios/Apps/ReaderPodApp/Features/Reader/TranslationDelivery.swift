import Foundation

/// Enforce the same translation envelope for JSON and SSE. Only a terminal
/// receipt for the precise requested locators makes a page complete.
struct TranslationDelivery: Sendable {
    struct Block: Decodable, Sendable {
        let locator_id: String
        let translated_text: String?
    }

    struct Response: Decodable, Sendable {
        let target_lang: String
        let validated_count: Int
        let status: String?
        let failed_locator_ids: [String]?
        let locator_revision: String?
        let unresolved_locator_ids: [String]?
        let blocks: [Block]
    }

    struct Event: Decodable, Sendable {
        let type: String?
        let locator_id: String?
        let translated_text: String?
        let validated_count: Int?
        let code: String?
        let status: String?
        let failed_locator_ids: [String]?
        let locator_revision: String?
        let unresolved_locator_ids: [String]?
    }

    enum Update: Sendable, Equatable {
        case preview(String, String)
        case commit([String: String])
        case failed
    }

    let source: [String: String]
    let language: String
    let revision: String?
    private(set) var accepted: Set<String> = []
    private(set) var isComplete = false
    private(set) var failed = false
    private var staged: [String: String] = [:]

    init?(batch: [(String, String)], language: String, revision: String? = nil) {
        guard !batch.isEmpty, batch.count <= 12, !language.isEmpty else { return nil }
        var source: [String: String] = [:]
        for (key, text) in batch {
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, source[key] == nil,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            source[key] = text
        }
        self.source = source
        if let revision {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
            guard ([revision] + Array(source.keys)).allSatisfy({ id in
                !id.isEmpty && id.utf8.count <= 160 && id.unicodeScalars.allSatisfy(allowed.contains)
            }) else { return nil }
        }
        self.revision = revision
        self.language = language
    }

    private func text(_ value: String?, for key: String) -> String? {
        guard let input = source[key],
              let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty, !cleaned.hasPrefix("[\(language)] ") else { return nil }
        return cleaned == "NO_TRANSLATION_NEEDED" ? input : cleaned
    }

    func decodeJSON(_ data: Data) -> (pairs: [(String, String)], complete: Bool) {
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.locator_revision == revision,
              revision == nil || response.unresolved_locator_ids?.isEmpty == true,
              response.target_lang == language, response.validated_count == response.blocks.count,
              response.blocks.count <= source.count else { return ([], false) }
        var seen = Set<String>()
        var result: [(String, String)] = []
        for item in response.blocks {
            guard let value = text(item.translated_text, for: item.locator_id),
                  seen.insert(item.locator_id).inserted else { return ([], false) }
            result.append((item.locator_id, value))
        }
        let missing = Set(source.keys).subtracting(seen)
        guard revision == nil || missing.isEmpty else { return ([], false) }
        if let failedIDs = response.failed_locator_ids {
            guard missing == Set(failedIDs), missing.count == failedIDs.count else { return ([], false) }
        }
        switch response.status {
        case "partial_failed" where !missing.isEmpty && response.failed_locator_ids != nil:
            return (result, false)
        case nil, "completed": return missing.isEmpty ? (result, true) : ([], false)
        default: return ([], false)
        }
    }

    mutating func ingest(_ data: Data, eventName: String?) -> Update? {
        guard !failed, !isComplete,
              let event = try? JSONDecoder().decode(Event.self, from: data),
              event.locator_revision == revision,
              revision == nil || eventName == nil || eventName == "message" || event.type == eventName else {
            return fail()
        }
        switch event.type ?? eventName {
        case "delta":
            guard revision == nil else { return fail() }
            guard let key = event.locator_id, source[key] != nil, !accepted.contains(key) else { return fail() }
            guard event.translated_text != "NO_TRANSLATION_NEEDED",
                  let delta = text(event.translated_text, for: key) else { return nil }
            return .preview(key, delta)
        case "block":
            guard let key = event.locator_id, let value = text(event.translated_text, for: key),
                  accepted.insert(key).inserted else { return fail() }
            // No cache/database writes before the provider's terminal receipt.
            // Even a complete-looking final block can be followed by an error.
            staged[key] = value
            return revision == nil ? .preview(key, value) : nil
        case "done":
            guard revision == nil || event.unresolved_locator_ids?.isEmpty == true,
                  event.validated_count == source.count, accepted.count == source.count,
                  event.code == nil, (event.status == nil || event.status == "completed"),
                  event.failed_locator_ids?.isEmpty != false else { return fail() }
            isComplete = true
            return .commit(staged)
        case "error":
            // Only a precise, explicit partial receipt can release a subset.
            // Drop any provisional block that the server subsequently rejected.
            guard revision == nil, event.code == "TRANSLATION_INCOMPLETE", event.status == "partial_failed",
                  let ids = event.failed_locator_ids, !ids.isEmpty else { return fail() }
            let rejected = Set(ids)
            let valid = staged.filter { !rejected.contains($0.key) }
            guard !valid.isEmpty, event.validated_count == valid.count,
                  rejected.count == ids.count,
                  Set(source.keys).subtracting(valid.keys) == rejected else { return fail() }
            failed = true
            staged.removeAll()
            return .commit(valid)
        default:
            return fail()
        }
    }

    private mutating func fail() -> Update {
        failed = true
        isComplete = false
        staged.removeAll()
        return .failed
    }
}
