import Foundation
import Testing
@testable import ReaderPod

@Suite("Permission before sharing content with external AI")
@MainActor
struct CloudSharingTests {
    @MainActor final class Probe {
        var owner: String? = "account-1"
        var approval = false
        var prompts = 0
        lazy var policy = ReaderCloudSharing(
            owner: { [weak self] in self?.owner },
            present: { [weak self] _ in
                guard let self else { return false }
                prompts += 1
                return approval
            }
        )
    }

    @Test("No acceptance inferred from dismissal, sign-in or other requests")
    func granularity() async {
        let probe = Probe(), request = ReaderCloudSharing.Request(.translate, documentID: "a", revision: 1)
        let policy = probe.policy
        #expect(!(await policy.authorize(request)))
        #expect(!policy.hasGrant(request))
        probe.approval = true
        #expect(await policy.authorize(request))
        #expect(await policy.authorize(request))
        #expect(probe.prompts == 2)
        #expect(!policy.hasGrant(.init(.translate, documentID: "b", revision: 1)))
        #expect(!policy.hasGrant(.init(.translate, documentID: "a", revision: 2)))
        for other in ReaderCloudSharing.Purpose.allCases where other != .translate {
            #expect(!policy.hasGrant(.init(other, documentID: "a", revision: 1)))
            #expect(!other.explanation.isEmpty && !other.title.isEmpty)
        }
        probe.owner = "account-2"
        #expect(!policy.hasGrant(request))
        probe.owner = "account-1"
        #expect(!policy.hasGrant(request))
        #expect(await policy.authorize(request))
        policy.reset()
        #expect(!policy.hasGrant(request))
    }

    @Test("Transcription is a new, explicitly disclosed request every time, never a cached grant")
    func oneTimeEpisodePermission() async {
        let probe = Probe()
        let request = ReaderCloudSharing.Request(.transcribe, documentID: "episode", revision: 2)
        #expect(request.explanation.contains("Cloudflare"))
        #expect(request.explanation.contains("Vercel AI Gateway"))
        #expect(request.explanation.contains("Fish Audio"))
        #expect(!probe.policy.hasGrant(request))
        #expect(!(await probe.policy.authorize(request)))
        #expect(probe.prompts == 0)
        #expect(!(await probe.policy.confirmSingleTranscription(request)))
        probe.approval = true
        #expect(await probe.policy.confirmSingleTranscription(request))
        #expect(await probe.policy.confirmSingleTranscription(request))
        #expect(!probe.policy.hasGrant(request))
        #expect(probe.prompts == 3)
        probe.owner = nil
        #expect(!(await probe.policy.confirmSingleTranscription(request)))
        #expect(probe.prompts == 3)
    }

    @Test("Invalid requests fail closed before presenting")
    func invalid() async {
        let probe = Probe()
        probe.approval = true
        #expect(!(await probe.policy.authorize(.init(.ask, documentID: " ", revision: 1))))
        #expect(!(await probe.policy.authorize(.init(.ask, documentID: "a", revision: 0))))
        #expect(probe.prompts == 0)
    }

    @Test("Identity changes while the prompt is open cannot grant permission")
    func accountChange() async {
        let probe = Probe()
        let policy = ReaderCloudSharing(owner: { probe.owner }, present: { _ in
            probe.owner = nil
            return true
        })
        let request = ReaderCloudSharing.Request(.narrate, documentID: "a", revision: 1)
        #expect(!(await policy.authorize(request)))
        #expect(!policy.hasGrant(request))
    }

    @Test("Direct speech requires a fresh, matching item, purpose, recipient and signed owner")
    func recipientScope() async {
        let probe = Probe()
        probe.approval = true
        let policy = probe.policy
        let request = URLRequest(url: URL(string: "https://readerpod.invalid/v1/tts")!)
        let grant = ReaderCloudSharing.Request(.narrate, documentID: "a", revision: 1, recipient: .fishAudio)
        func header(_ actor: String = "account-1", _ recipient: TTSProviderKind = .fishAudio) -> String? {
            policy.attestedNarration(request, permission: grant, recipient: recipient, actor: actor)?
                .value(forHTTPHeaderField: "X-ReaderPod-Audio-Consent")
        }
        #expect(header() == nil)
        #expect(await policy.authorize(grant))
        #expect(header() == "direct-tts-v1")
        #expect(header("account-1", .xiaomiMiMo) == nil)
        #expect(header("account-2") == nil)
        #expect(grant.explanation.contains("Fish Audio"))
        #expect(!policy.hasGrant(.init(.previewVoice, documentID: "a", revision: 1, recipient: .fishAudio)))
        #expect(!policy.hasGrant(.init(.narrate, documentID: "a", revision: 2, recipient: .fishAudio)))
        policy.reset()
        #expect(header() == nil)
    }

    @Test("A bundled voice, an old catalog, and a provider name do not confer permission")
    func explicitCatalogPolicy() throws {
        let fixture = #"{"id":"test","display_name":"Sample","provider":"fish_audio","provider_voice_id":"test","language_codes":["en"],"language_tag":"en","subtitle":"Synthetic","primary_rgb":[0,0,0],"secondary_rgb":[0,0,0],"accent_rgb":[0,0,0]}"#
        func read(_ active: Bool?, _ configured: Bool?) throws -> (disabled: Bool, voices: [TTSVoiceOption]) {
            var item = try #require(JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: Any])
            item["configured"] = configured
            var response: [String: Any] = ["voices": [item]]
            response["direct_synthesis_available"] = active
            return try RemoteVoiceCatalog.decodeAvailability(JSONSerialization.data(withJSONObject: response), language: "en")
        }
        #expect(try read(false, true).disabled)
        #expect(try read(nil, true).voices.isEmpty)
        #expect(try read(true, nil).voices.isEmpty)
        #expect(try read(true, false).voices.isEmpty)
        #expect(try read(true, true).voices.count == 1)
    }
}
