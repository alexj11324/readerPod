import Foundation
import Testing
@testable import ReaderPodCore

struct PodcastRSSTranscriptTests {
    @Test func knownRecordingIsMandatoryAcrossAmbiguousTitles() {
        let known = "https://show.example.org/Season03.mp3?part=2"
        func accepts(_ value: String?, as artist: String = "The Author") -> Bool {
            PodcastRSSTranscript.matchesDirectoryEpisode(
                title: "Ten Episodes", author: "The Author", enclosure: known,
                candidateTitle: "Ten episodes", candidateAuthor: artist, candidateEnclosure: value
            )
        }
        #expect(accepts("https://SHOW.example.org:443/Season03.mp3?part=2#ignored"))
        #expect(!accepts("https://show.example.org/Season03.mp3?part=3"))
        #expect(!accepts("https://show.example.org/season03.mp3?part=2"))
        #expect(!accepts(nil))
        #expect(!accepts(known, as: "Other"))
    }

    @Test func genuineUntimedTextPreservesEveryLineAndDoesNotInventTiming() {
        let rows = (0..<2_013).map { "The recording continues \($0)." }
        let body = rows.joined(separator: "\n")
        let actual = PodcastRSSTranscript.parse(.init(text: body), format: .plainText)
        #expect(!actual.isEmpty && actual.count <= 2_000)
        #expect(actual.allSatisfy { $0.podcastCueTiming == nil })
        #expect(actual.map(\.plainText).joined(separator: "\n") == body)
        let chinese = "小船停在河边。"
        #expect(PodcastRSSTranscript.parse(.init(text: chinese), format: .plainText).first?.plainText == chinese)
        for bad in ["404 Not Found", "Service Unavailable", "Forbidden", "<html>Error</html>", "WEBVTT"] {
            #expect(PodcastRSSTranscript.parse(.init(text: bad), format: .plainText).isEmpty)
        }
        let long = "WEBVTT\n\n" + String(repeating: "00:00.120 --> 00:00.190\nA line\n\n", count: 10_001)
        #expect(PodcastRSSTranscript.parse(.init(text: long), format: .webVTT).isEmpty)
    }

    private static func entry(_ title: String, podcast: [String: Any]?) throws -> EdgeFeedEntryDTO {
        var wire: [String: Any] = [
            "url": "https://feed.example.test/work", "canonical_url":"https://feed.example.test/work",
            "title":title, "authors":[], "has_full_content":false, "body_completeness":"summary_only",
            "content_version":1, "media":[], "categories":[]
        ]
        if let podcast { wire["podcast"] = podcast }
        return try JSONDecoder().decode(EdgeFeedEntryDTO.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    @Test func matchingCanonicalEpisodeFallsBackAfterBrokenOriginalTrack() async throws {
        let other = try Self.entry("Unrelated", podcast: [
            "audio_url":"https://cdn.example.test/other.mp3", "transcript_inventory":"references",
            "transcripts":[["url":"https://feed.example.test/wrong.vtt","type":"text/vtt"]]
        ])
        let selected = try Self.entry("Original episode", podcast: [
            "audio_url":"https://cdn.example.test/episode.mp3", "audio_language":"en-US",
            "transcript_inventory":"references",
            "transcripts":[
                ["url":"https://feed.example.test/french.vtt","type":"text/vtt","language":"fr"],
                ["url":"https://feed.example.test/missing.vtt","type":"text/vtt","language":"en-US"],
                ["url":"https://feed.example.test/broken.vtt","type":"text/vtt","language":"en-US"],
                ["url":"https://feed.example.test/timed.srt","type":"application/x-subrip","language":"en-US"]
            ]
        ])
        let tracks = PodcastRSSTranscript.candidates(from: [other, selected],
            episodeAudioURL: "https://CDN.example.test:443/episode.mp3#player", episodeTitle: "Original episode")
        #expect(tracks.map(\.url.lastPathComponent) == ["missing.vtt", "broken.vtt", "timed.srt"])
        let blocks = await PodcastRSSTranscript.loadFirst(tracks) { track in
            switch track.url.lastPathComponent {
            case "missing.vtt": return nil
            case "broken.vtt": return .init(text: "<html>Not a transcript</html>", mediaType: "text/html")
            case "timed.srt": return .init(text: "1\n00:00:00,251 --> 00:00:00,900\nOriginal language cue")
            default: return nil
            }
        }
        #expect(blocks.map(\.plainText) == ["Original language cue"])
        #expect(blocks.first?.podcastCueTiming == PodcastCueTiming(startMS: 251, endMS: 900))
    }

    @Test func millisecondsAndGapSurviveBlockRoundTrip() throws {
        let doc = """
        WEBVTT

        NOTE ignored
        note text

        00:00.251 --> 00:00.900 align:start
        <v Host>First &amp; original

        cue2
        00:00.751 --> 00:01.001
        Second cue

        00:04.001 --> 00:09.876
        Later cue
        """
        let parsed = PodcastRSSTranscript.parse(.init(text: doc), format: .webVTT)
        let roundTrip = try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode(parsed))
        #expect(roundTrip.map(\.plainText) == ["Host: First & original", "Second cue", "Later cue"])
        #expect(roundTrip.compactMap { $0.podcastCueTiming?.startMS } == [251, 751, 4001])
        #expect(roundTrip.compactMap { $0.podcastCueTiming?.endMS } == [900, 1001, 9876])
        let plain = PodcastRSSTranscript.parse(.init(text: "This is approved publisher prose."), format: .plainText)
        #expect(plain.count == 1)
        #expect(plain.first?.podcastCueTiming == nil)
    }

    @Test func malformedAndConflictingLanguageNeverMasqueradeAsUnlabelled() throws {
        let unknown = try Self.entry("Episode", podcast: [
            "audio_language":"en-!", "transcript_inventory":"references",
            "transcripts":[
                ["url":"https://feed.example.test/invalid.vtt","type":"text/vtt","language":"en--US"],
                ["url":"https://feed.example.test/incomplete.vtt","type":"text/vtt","language":"en-x"],
                ["url":"https://feed.example.test/french.vtt","type":"text/vtt","language":"fr"],
                ["url":"https://feed.example.test/unknown.vtt","type":"text/vtt","language":"und"],
                ["url":"https://feed.example.test/unlabelled.vtt","type":"text/vtt"],
                ["url":"https://feed.example.test/english.vtt","type":"text/vtt","language":"en-US"]
            ]
        ])
        let tracks = PodcastRSSTranscript.candidates(from: [unknown], episodeAudioURL: nil, episodeTitle: "Episode")
        #expect(tracks.map(\.url.lastPathComponent) == ["unknown.vtt", "unlabelled.vtt"])
    }

    @Test func staleWireMissingAndAmbiguousEnclosuresAreNotAuthorization() throws {
        let legacy = try Self.entry("Old", podcast:nil)
        let stale = try Self.entry("Old", podcast:[
            "audio_url":"https://cdn.example.test/A.mp3", "transcript_inventory":"unverified"
        ])
        let valid = try Self.entry("Old", podcast:[
            "audio_url":"https://cdn.example.test/A.mp3", "transcript_inventory":"references",
            "transcripts":[["url":"https://feed.example.test/real.vtt","type":"text/vtt","language":"en"]]
        ])
        let duplicate = try Self.entry("Old", podcast:[
            "audio_url":"https://cdn.example.test/a.mp3", "transcript_inventory":"references",
            "transcripts":[["url":"https://feed.example.test/other.vtt","type":"text/vtt","language":"en"]]
        ])
        #expect(PodcastRSSTranscript.candidates(from: [legacy,stale], episodeAudioURL: nil, episodeTitle: "Old").isEmpty)
        #expect(PodcastRSSTranscript.candidates(from: [valid,duplicate], episodeAudioURL: nil, episodeTitle: "Old").isEmpty)
        #expect(PodcastRSSTranscript.candidates(from: [valid], episodeAudioURL: "https://cdn.example.test/a.mp3", episodeTitle: "Old").isEmpty)
        #expect(PodcastRSSTranscript.candidates(from: [valid,duplicate], episodeAudioURL: "https://cdn.example.test/A.mp3", episodeTitle: "Old").first?.url.lastPathComponent == "real.vtt")
    }
}
