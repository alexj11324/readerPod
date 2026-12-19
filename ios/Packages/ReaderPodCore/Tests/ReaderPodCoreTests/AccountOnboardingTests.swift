import Foundation
import Testing
@testable import ReaderPodCore

@Test func reinstallAndAccountSwitchUseOnlyTheCurrentCloudOnboardingRecord() {
    var routing = AccountOnboarding<String>()
    #expect(routing.route(for: nil) == .signedOut)
    routing.select("returning")
    #expect(routing.route(for: "returning") == .checking)
    let returned = routing.begin(for: "returning", completing: false)
    #expect(returned)
    routing.receive(required: false, for: "returning", completing: false)
    #expect(routing.route(for: "returning") == .completed)

    // The first frame after an identity switch cannot inherit the other reader's shell.
    #expect(routing.route(for: "new") == .checking)
    routing.select("new")
    routing.receive(required: false, for: "returning", completing: false)
    routing.receive(required: nil, for: "new", completing: false)
    #expect(routing.route(for: "new") == .lookupUnavailable)
    let retryLookup = routing.begin(for: "new", completing: false)
    #expect(retryLookup)
    routing.receive(required: true, for: "new", completing: false)
    #expect(routing.route(for: "new") == .required)

    let saving = routing.begin(for: "new", completing: true)
    #expect(saving)
    routing.receive(required: nil, for: "new", completing: true)
    #expect(routing.route(for: "new") == .saveUnavailable)
    let retrySave = routing.begin(for: "new", completing: true)
    #expect(retrySave)
    routing.receive(required: false, for: "new", completing: true)
    #expect(routing.route(for: "new") == .completed)
    routing.select(nil)
    routing.receive(required: true, for: "new", completing: false)
    #expect(routing.route(for: nil) == .signedOut)
}

@Test func returningReaderOpensImmediatelyWhileCloudRefreshesOnlyForTheVerifiedSession() throws {
    let suite = "readerpod.onboarding.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let owner = CloudOnboardingCompletion(service: "production", subject: "A", session: "S")
    owner.save(in: defaults) // prior HTTP response said required: false
    let afterRelaunch = try #require(UserDefaults(suiteName: suite))
    #expect(owner.matches(in: afterRelaunch))
    #expect(!CloudOnboardingCompletion(service: "test", subject: "A", session: "S").matches(in: afterRelaunch))
    #expect(!CloudOnboardingCompletion(service: "production", subject: "A", session: "new").matches(in: afterRelaunch))
    #expect(!CloudOnboardingCompletion(service: "production", subject: "B", session: "S").matches(in: afterRelaunch))

    var restored = AccountOnboarding<String>()
    restored.select("A:S", cachedCompletion: owner.matches(in: afterRelaunch))
    #expect(restored.route(for: "A:S") == .cachedCompleted)
    let refresh = restored.begin(for: "A:S", completing: false)
    #expect(refresh)
    #expect(restored.route(for: "A:S") == .cachedCompleted) // Slow cloud request never blocks entry.
    restored.select("A:S") // Foreground reconciliation for the same lease is a no-op.
    restored.receive(required: nil, for: "A:S", completing: false)
    #expect(restored.route(for: "A:S") == .cachedCompleted)
    #expect(restored.route(for: nil) == .signedOut)
    #expect(restored.route(for: "B:T") == .checking)
    _ = restored.begin(for: "A:S", completing: false)
    restored.receive(required: true, for: "A:S", completing: false)
    #expect(restored.route(for: "A:S") == .required)
    owner.revoke(in: afterRelaunch)
    #expect(!owner.matches(in: defaults))

    var refused = AccountOnboarding<String>()
    refused.select("A:S")
    refused.receive(required: nil, for: "A:S", completing: false)
    #expect(refused.route(for: "A:S") == .lookupUnavailable)
}

@Test func cachedOnboardingCannotMaskAnExplicitAuthorizationRejection() {
    var routing = AccountOnboarding<String>()
    routing.select("A:S", cachedCompletion: true)
    let refresh = routing.begin(for: "A:S", completing: false)
    #expect(refresh)
    routing.receive(required: nil, for: "A:S", completing: false, authorizationRejected: true)
    #expect(routing.route(for: "A:S") == .lookupUnavailable)
    let retry = routing.begin(for: "A:S", completing: false)
    #expect(retry)
    routing.receive(required: false, for: "A:S", completing: false)
    #expect(routing.route(for: "A:S") == .completed)
    routing.select("B:T")
    routing.receive(required: false, for: "A:S", completing: false)
    #expect(routing.route(for: "B:T") == .checking)
}
