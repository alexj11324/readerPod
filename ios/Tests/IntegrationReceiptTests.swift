#if DEBUG
import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

/// Captured Readwise responses from the mounted Worker with synthetic records.
private let readwiseReceipts = #"""
[
  {
    "endpoint": "sync/readwise",
    "status": 200,
    "json": {
      "ok": true,
      "provider": "readwise",
      "receipt_version": 1,
      "synced_count": 1,
      "book_ids": [
        88
      ]
    }
  },
  {
    "endpoint": "sync/readwise",
    "status": 200,
    "json": {
      "ok": true,
      "provider": "readwise",
      "receipt_version": 1,
      "synced_count": 0,
      "book_ids": [
        88
      ]
    }
  },
  {
    "endpoint": "sync/readwise",
    "status": 200,
    "json": {
      "ok": true,
      "provider": "readwise",
      "receipt_version": 1,
      "synced_count": 0,
      "book_ids": []
    }
  },
  {
    "endpoint": "sync/readwise",
    "status": 502,
    "json": {
      "ok": false,
      "code": "READWISE_RECEIPT_UNCONFIRMED",
      "message": "No delivery confirmation. Check the destination before sending again."
    }
  }
]
"""#

private struct Wire: Sendable {
    var code: Int
    var data: Data
    var mime = "application/json"
    static func fixtures(_ json: String) throws -> [Self] {
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        return try rows.map {
            let code = try XCTUnwrap($0["status"] as? Int)
            let obj = try XCTUnwrap($0["json"] as? [String: Any])
            return Wire(code: code, data: try JSONSerialization.data(withJSONObject: obj))
        }
    }
}

private actor ReceiptTransport: HTTPTransport {
    let fixtures: [Wire]
    let onResponse: @MainActor @Sendable () -> Void
    private(set) var requests: [URLRequest] = []
    init(_ fixtures: [Wire], onResponse: @escaping @MainActor @Sendable () -> Void = {}) {
        self.fixtures = fixtures
        self.onResponse = onResponse
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let index = requests.count
        requests.append(request)
        guard fixtures.indices.contains(index) else { throw URLError(.networkConnectionLost) }
        let wire = fixtures[index]
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: wire.code,
            httpVersion: nil, headerFields: ["Content-Type": wire.mime]))
        await onResponse()
        return (wire.data, response)
    }
}

@MainActor
private final class ReceiptLease {
    var valid = true
    func action(_ target: IntegrationTarget, becomeStaleDuringCredential: Bool = false) -> IntegrationAction {
        IntegrationAction(target: target, scope: .account("qa"), current: { self.valid }, credential: { _ in
            if becomeStaleDuringCredential { self.valid = false }
            return "fixture-only"
        })
    }
}

@MainActor
final class IntegrationReceiptTests: XCTestCase {
    private func service(_ transport: ReceiptTransport) -> IntegrationsService {
        IntegrationsService(receiptTestClient: .init(configuration: .init(maxRetries: 3),
            transport: transport, sleeper: { _ in }))
    }

    private func send(_ transport: ReceiptTransport, _ action: IntegrationAction) async throws -> ReadwiseReceipt {
        try await service(transport).syncToReadwise(action: action, token: "local-fixture", highlights: [
            .init(text: "First highlight", title: "Public article"),
            .init(text: "Second highlight", title: "Another article")
        ])
    }

    func testOnlyReadwiseReceiptsProveHighlightChanges() throws {
        let rows = try Wire.fixtures(readwiseReceipts)
        XCTAssertEqual(rows.count, 4)
        for (index, row) in rows.prefix(3).enumerated() {
            XCTAssertEqual(try IntegrationReceipt.readwise(row.data, submitted: 2).changedHighlights, index == 0 ? 1 : 0)
        }
        XCTAssertEqual(rows[3].code, 502)
        XCTAssertThrowsError(try IntegrationReceipt.readwise(rows[3].data, submitted: 2))
        for malformed in ["{}", "<html>ok</html>", #"{"ok":true}"#,
            #"{"ok":true,"provider":"readwise","synced_count":2,"book_ids":[42]}"#,
            #"{"ok":true,"provider":"readwise","receipt_version":1,"synced_count":2,"book_ids":[]}"#,
            #"{"ok":true,"provider":"other","receipt_version":1,"changed_count":0,"submitted_count":2}"#] {
            XCTAssertThrowsError(try IntegrationReceipt.readwise(Data(malformed.utf8), submitted: 2))
        }
    }

    func testUnconfirmedWritesAreNeverRetriedAndScopeIsCheckedBothSides() async throws {
        let rows = try Wire.fixtures(readwiseReceipts)
        let action = ReceiptLease().action(.readwise)
        for plan: [Wire] in [[], [rows[3]], [Wire(code: 503, data: rows[0].data)],
                [Wire(code: 200, data: Data("{}".utf8))], [Wire(code: 200, data: rows[0].data, mime: "text/html")]] {
            let transport = ReceiptTransport(plan)
            do { _ = try await send(transport, action); XCTFail("Ambiguous write reported success") } catch {}
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.url?.host, "receipts.readerpod.invalid")
            XCTAssertEqual(requests.first?.url?.path, "/v1/integrations/sync/readwise")
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
        }
        let before = ReceiptTransport([rows[0]])
        do {
            _ = try await send(before, ReceiptLease().action(.readwise, becomeStaleDuringCredential: true))
            XCTFail("Dispatched a stale request")
        } catch IntegrationActionError.changed {}
        let preflight = await before.requests
        XCTAssertTrue(preflight.isEmpty)
        let owner = ReceiptLease()
        let after = ReceiptTransport([rows[0]], onResponse: { owner.valid = false })
        do { _ = try await send(after, owner.action(.readwise)); XCTFail("Published a stale receipt") }
        catch IntegrationActionError.changed {}
        let postflight = await after.requests
        XCTAssertEqual(postflight.count, 1)
        let positive = try await send(ReceiptTransport([rows[0]]), action)
        XCTAssertEqual(positive.changedHighlights, 1)
    }
}
#endif
