import Foundation
import Testing
@testable import ReaderPodCore

@Test func mountedProductRequestPathsReceiveOnlyTheScopedBearer() throws {
    let base = try #require(URL(string: "https://readerpod.invalid/v1"))
    let scope = ReaderPodProductRequest(baseURL: base)
    let examples: [(String, String, ReaderPodProductRequest.Purpose)] = [
        ("POST", "authors/batch", .author),
        ("GET", "authors/by-test", .author),
        ("GET", "authors/by-test/articles", .author),
        ("GET", "authors/resolve?author=Fixture", .author),
        ("GET", "publishers/brand?domain=fixture.invalid", .publisher),
        ("GET", "authors/avatar/fixture.png", .artwork),
        ("GET", "publishers/asset/fixture.png", .artwork),
        ("GET", "reader-audio/audio/voices?lang=en", .voices),
        ("POST", "reader-audio/audio/synthesize", .synthesis),
        ("POST", "feeds/fetch", .feed)
    ]
    for (method, path, purpose) in examples {
        let url = try #require(URL(string: path, relativeTo: URL(string: base.absoluteString + "/"))?.absoluteURL)
        var original = URLRequest(url: url)
        original.httpMethod = method
        original.setValue("https://publisher.invalid/", forHTTPHeaderField: "Referer")
        original.setValue("fixture-cookie=absent", forHTTPHeaderField: "Cookie")
        let request = try scope.authorize(original, purpose: purpose, with: "synthetic-only")
        #expect(request.url == url)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-only")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Referer") == nil)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(!request.httpShouldHandleCookies)
        #expect(throws: URLError.self) {
            try scope.authorize(original, purpose: purpose, with: "")
        }
    }
}

@Test func protectedProductCredentialCannotMoveToAnotherOriginOrOperation() async throws {
    let fixtureBase = try #require(URL(string: "https://readerpod.invalid/v1"))
    let scope = ReaderPodProductRequest(baseURL: fixtureBase)
    for address in [
        "https://external.invalid/v1/authors/avatar/fixture.png",
        "https://readerpod.invalid.invalid/v1/authors/avatar/fixture.png",
        "http://readerpod.invalid/v1/authors/avatar/fixture.png",
        "https://readerpod.invalid:8443/v1/authors/avatar/fixture.png",
        "https://readerpod.invalid/v1/authors/avatar/fixture.png#fragment",
        "https://readerpod.invalid/v1/authors/resolve"
    ] {
        let url = try #require(URL(string: address))
        let request = URLRequest(url: url)
        #expect(throws: URLError.self) {
            try scope.authorize(request, purpose: .artwork, with: "synthetic-only")
        }
    }
    let publicLink = try #require(URL(string: "https://publisher.invalid/ordinary-public-cover.png"))
    let author = try #require(URL(string: "https://readerpod.invalid/v1/authors/by-test"))
    let signed = try scope.authorize(URLRequest(url: author), purpose: .author, with: "synthetic-only")
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: signed)
    let redirect = try #require(HTTPURLResponse(url: author, statusCode: 302, httpVersion: nil, headerFields: nil))
    for target in [publicLink, author] {
        let location = await awaitRedirect(for: URLRequest(url: target), task: task, session: session, response: redirect)
        #expect(location == nil)
    }
}

private func awaitRedirect(
    for proposed: URLRequest, task: URLSessionTask, session: URLSession, response: HTTPURLResponse
) async -> URLRequest? {
    await withCheckedContinuation { continuation in
        ReaderPodURLSessions.RejectRedirects().urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: proposed
        ) { continuation.resume(returning: $0) }
    }
}
