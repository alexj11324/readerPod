import Foundation
import Testing
@testable import ReaderPodCore

private actor AccountSetupTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    let configuredStatus: Int
    let headers: [String: String]
    let raw: String

    init(status: Int = 200, headers: [String: String] = [
        "Cache-Control": "private, no-store", "Vary": "Authorization"
    ], raw: String = """
       {"policy":"readerpod-account-v1","ready":true}
       """) {
        configuredStatus = status
        self.headers = headers
        self.raw = raw
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let reply = try #require(HTTPURLResponse(
            url: url, statusCode: configuredStatus, httpVersion: nil, headerFields: headers
        ))
        return (Data(raw.utf8), reply)
    }
}

@Test func accountSetupOnlyAcceptsPrivateExactReadyReceipt() async throws {
    let base = try #require(URL(string: "https://fixture.invalid/v1"))
    let success = AccountSetupTransport()
    let client = ReaderPodAPIClient(
        baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-only"), transport: success
    )
    try await client.initializeProductAccount()
    let calls = await success.requests
    let request = try #require(calls.first)
    #expect(calls.count == 1)
    #expect(request.value(forHTTPHeaderField: "X-ReaderPod-Onboarding") == "account-v1")
    #expect(request.url?.absoluteString == "https://fixture.invalid/v1/users/session/initialize")
    #expect(request.httpMethod == "POST")
    #expect(request.httpBody == Data("{}".utf8))
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-only")
    #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    #expect(!request.httpShouldHandleCookies)

    let negatives = [
        AccountSetupTransport(headers: ["Cache-Control": "private, no-store"]),
        AccountSetupTransport(headers: ["Cache-Control": "public, private, no-store", "Vary": "Authorization"]),
        AccountSetupTransport(raw: """
           {"policy":"readerpod-account-v1","ready":false}
           """),
        AccountSetupTransport(raw: """
           {"policy":"other","ready":true}
           """),
        AccountSetupTransport(status: 503)
    ]
    for transport in negatives {
        let candidate = ReaderPodAPIClient(
            baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-only"), transport: transport
        )
        do {
            try await candidate.initializeProductAccount()
            Issue.record("A held setup must not start signed library sync")
        } catch let error as ReaderPodAPIError {
            switch error {
            case .invalidHTTPResponse, .unexpectedStatusCode(503, _): break
            default: throw error
            }
        }
        #expect(await transport.requests.count == 1)
    }
}
