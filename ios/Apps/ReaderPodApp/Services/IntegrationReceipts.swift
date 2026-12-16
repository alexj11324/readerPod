import Foundation
import ReaderPodCore

/// What is actually confirmed by the specific service, not what we sent.
/// Never use a 2xx response or the size of the outgoing batch as a receipt.
enum IntegrationReceipt {
    private struct Ack: Decodable {
        let ok: Bool
        let provider: String
        let receipt_version: Int
        let error: String?
        let code: String?
    }

    private static func verified<T: Decodable>(_ type: T.Type, provider: String, data: Data) throws -> T {
        let decoder = JSONDecoder()
        guard let ack = try? decoder.decode(Ack.self, from: data), ack.ok,
              ack.provider == provider, ack.receipt_version == 1,
              ack.error == nil, ack.code == nil, let proof = try? decoder.decode(type, from: data)
        else { throw IntegrationsError.invalidResponse }
        return proof
    }

    static func readwise(_ data: Data, submitted: Int) throws -> ReadwiseReceipt {
        struct Changes: Decodable {
            let synced_count: Int
            let book_ids: [Int]
        }
        let proof = try verified(Changes.self, provider: "readwise", data: data)
        guard submitted > 0, proof.synced_count >= 0, proof.synced_count <= submitted,
              proof.book_ids.allSatisfy({ $0 > 0 }), Set(proof.book_ids).count == proof.book_ids.count,
              proof.synced_count == 0 || !proof.book_ids.isEmpty
        else { throw IntegrationsError.invalidResponse }
        return .init(changedHighlights: proof.synced_count)
    }
}

struct ReadwiseReceipt: Sendable, Equatable {
    let changedHighlights: Int
}
