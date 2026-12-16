import Foundation
import Testing
@testable import ReaderPodCore

@Test func narrationPreservesCJKEmojiAndParagraphAcrossProviderBoundaries() throws {
    for text in [String(repeating: "中", count: 4000), String(repeating: "中", count: 4001),
                 String(repeating: "an interesting idea. ", count: 570),
                 String(repeating: "e\u{301}🇨🇦👨‍👩‍👧‍👦新的一天。", count: 930)] {
        let plan = try NarrationPlan(text)
        #expect(plan.segments.map(\.text).joined().utf8.elementsEqual(text.utf8))
        var delivered = 0
        for segment in plan.segments {
            #expect(segment.utf16Offset == delivered)
            #expect((1...4000).contains(segment.text.unicodeScalars.count))
            #expect(segment.text.utf8.count <= 16_000)
            delivered += segment.text.utf16.count
        }
    }
    #expect(throws: NarrationPlan.PlanError.emptyPassage) { try NarrationPlan("   ") }
    #expect(throws: NarrationPlan.PlanError.unsplittableCharacter) {
        try NarrationPlan("a" + String(repeating: "\u{0301}", count: 4_000))
    }
}

@Test func narrationRequiresOwnerBearerEvenIfPublicRoutesAllowGuests() async throws {
    let endpoint = try #require(URL(string: "https://fixture.invalid/v1"))
    let client = ReaderPodAPIClient(baseURL: endpoint, tokenProvider: StaticAuthTokenProvider(token: "qa-only"))
    let text = String(repeating: "朗", count: 4000)
    let request = try await client.narrationRequest(text: text, provider: "fish_audio", voiceID: "local", language: "zh")
    #expect(request.url?.path == "/v1/reader-audio/audio/synthesize")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer qa-only")
    #expect(request.value(forHTTPHeaderField: "Accept") == "audio/mpeg")
    #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    let body = try #require(request.httpBody)
    let fields = try JSONDecoder().decode([String:String].self, from: body)
    #expect(fields["text"] == text && fields["voice_id"] == "local")
    await #expect(throws: NarrationPlan.PlanError.oversizedPayload) {
        try await client.narrationRequest(text: text + "尾", provider: "fish_audio", voiceID: "local", language: nil)
    }
    let guest = ReaderPodAPIClient(baseURL: endpoint, tokenProvider: StaticAuthTokenProvider(token: ""), requireAuthToken: false)
    await #expect(throws: ReaderPodAPIError.missingAuthToken) {
        try await guest.narrationRequest(text: "private", provider: "edge_tts", voiceID: "local", language: "en")
    }
}
