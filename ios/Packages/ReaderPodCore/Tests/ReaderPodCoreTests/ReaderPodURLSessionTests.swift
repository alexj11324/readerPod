import Foundation
import Testing
@testable import ReaderPodCore

@Test func accountHTTPRequestsNeverShareCookiesOrCacheBetweenOwners() {
    for session in [ReaderPodURLSessions.api, ReaderPodURLSessions.general(ReaderPodURLSessions.transientConfiguration())] {
        let configuration = session.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }
}

@Test func onlyUnauthenticatedPublisherReadsMayFollowSecureRedirects() throws {
    let api = ReaderPodURLSessions.Redirects(allowPublicLinks: false)
    let shared = ReaderPodURLSessions.Redirects(allowPublicLinks: true)
    let read = URLRequest(url: try #require(URL(string: "https://news.example.org/story")))
    let next = URLRequest(url: try #require(URL(string: "https://site.example.org/story")))
    #expect(shared.permittedRedirect(original: read, proposed: next) == next)
    #expect(api.permittedRedirect(original: read, proposed: next) == nil)
    #expect(shared.permittedRedirect(original: nil, proposed: next) == nil)
    for key in ["Authorization", "Cookie", "Proxy-Authorization", "X-ReaderPod-Discover-Viewport"] {
        var scoped = read
        scoped.setValue("fixture", forHTTPHeaderField: key)
        #expect(shared.permittedRedirect(original: scoped, proposed: next) == nil)
        #expect(shared.permittedRedirect(original: next, proposed: scoped) == nil)
    }
    var save = read
    save.httpMethod = "POST"
    #expect(shared.permittedRedirect(original: save, proposed: next) == nil)
    let insecure = URLRequest(url: try #require(URL(string: "http://example.org/")))
    #expect(shared.permittedRedirect(original: read, proposed: insecure) == nil)
}
