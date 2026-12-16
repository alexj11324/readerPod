import Foundation
import Testing
@testable import ReaderPodCore

struct ProductAPIOriginTests {
    @Test func currentSessionCanBeAttachedOnlyToTheConfiguredAPIOrigin() throws {
        let base = try #require(URL(string: "https://readerpod.example/v1"))
        for accepted in ["/v1/library/items", "/v1/reader-audio/audio/synthesize", "/v1/discover/feed?refresh=1"] {
            #expect(ProductAPIOrigin.contains(URL(string: "https://readerpod.example" + accepted), base: base))
        }
        for rejected in [
            "http://readerpod.example/v1/library",
            "https://readerpod.example:8443/v1/library",
            "https://readerpod.example.evil.invalid/v1/library",
            "https://readerpod.example@publisher.invalid/v1/library",
            "https://readerpod.example/privacy",
            "https://readerpod.example/v10/library",
            "https://readerpod.example/v1/%2e%2e/privacy",
            "https://readerpod.example/v1/foreign%2frelative",
            "https://readerpod.example/v1/library#fragment",
        ] {
            let url = try #require(URL(string: rejected))
            #expect(!ProductAPIOrigin.contains(url, base: base))
        }
    }

    @Test func signedArtworkUsesOnlyExactFirstPartyContentAddressedRoutes() throws {
        let base = try #require(URL(string: "https://readerpod.example/v1"))
        let key = String(repeating: "a", count: 64) + ".png"
        for path in ["/v1/authors/avatar/" + key, "/v1/publishers/asset/" + key] {
            let artwork = try #require(URL(string: "https://readerpod.example" + path))
            #expect(ProductAPIOrigin.isManagedEditorialArtwork(artwork, base: base))
        }
        for url in [
            "https://cdn.example/v1/authors/avatar/" + key,
            "http://readerpod.example/v1/authors/avatar/" + key,
            "https://readerpod.example/v1/authors/avatar/" + key + "?destination=third-party",
            "https://readerpod.example/v1/authors/avatar/" + key + "/nested",
            "https://readerpod.example/v1/authors/avatar/image.png",
            "https://readerpod.example/v1/authors/avatar/%2e%2e/" + key,
            "https://readerpod.example/v1/library/" + key,
        ] {
            let candidate = try #require(URL(string: url))
            #expect(!ProductAPIOrigin.isManagedEditorialArtwork(candidate, base: base))
        }
    }
}


private actor BootstrapRequestFixture: HTTPTransport {
    private let status: Int
    private let ready: Bool
    private(set) var requests: [URLRequest] = []

    init(status: Int, ready: Bool = true) { self.status = status; self.ready = ready }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let destination = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: destination, statusCode: status,
            httpVersion: nil, headerFields: ["Cache-Control": "private, no-store", "Vary": "Authorization"]))
        let body = ready ? #"{"policy":"readerpod-account-v1","ready":true}"# :
            #"{"policy":"readerpod-account-v1","ready":false}"#
        return (Data(body.utf8), response)
    }
}

struct ProductAccountBootstrapTests {
    @Test func enrollingUsesAuthenticatedNativePostAndRequiresTheExactReadyReceipt() async throws {
        let base = try #require(URL(string: "https://readerpod.example/v1"))
        let transport = BootstrapRequestFixture(status: 200)
        let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-session"),
                                        transport: transport)
        try await client.initializeProductAccount()
        let requests = await transport.requests
        let request = try #require(requests.first)
        #expect(requests.count == 1)
        #expect(request.url?.path == "/v1/users/session/initialize")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-session")
        #expect(request.httpBody == Data("{}".utf8))

        let guestTransport = BootstrapRequestFixture(status: 200)
        let guest = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: nil),
                                       transport: guestTransport)
        await #expect(throws: ReaderPodAPIError.missingAuthToken) {
            try await guest.initializeProductAccount()
        }
        #expect(await guestTransport.requests.isEmpty)

        let unexpected = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-session"),
                                            transport: BootstrapRequestFixture(status: 200, ready: false))
        await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) {
            try await unexpected.initializeProductAccount()
        }
    }
}
