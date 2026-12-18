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
