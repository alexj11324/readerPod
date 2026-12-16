import Foundation
import Testing
@testable import ReaderPodCore

@Test func terminalVoiceExpiryIsNotATransientServerFailure() throws {
    func answer(_ path: String, status: Int = 503, reason: String? = "promo_expired") throws -> Bool {
        let url = try #require(URL(string: "https://fixture.invalid" + path))
        let result = try #require(HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil,
            headerFields: reason.map { ["x-readerpod-tts-unavailable": $0] }
        ))
        return result.readerPodVoiceUnavailable
    }
    for route in ["/v1/tts", "/v1/reader-audio/audio/synthesize"] {
        #expect(try answer(route))
        #expect(try answer(route, reason: "provider_unavailable"))
        #expect(try !answer(route, status: 403, reason: "consent_required"))
        #expect(try !answer(route, status: 200))
        #expect(try !answer(route, reason: nil))
        #expect(try !answer(route, reason: "temporary"))
    }
    #expect(try !answer("/v1/discover/feed"))
}
