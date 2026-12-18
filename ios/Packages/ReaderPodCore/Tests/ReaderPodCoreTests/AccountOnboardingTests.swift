import Testing
@testable import ReaderPodCore

@Test func reinstallAndAccountSwitchUseOnlyTheCurrentCloudOnboardingRecord() {
    var routing = AccountOnboarding<String>()
    #expect(routing.route(for: nil) == .signedOut)
    routing.select("returning")
    #expect(routing.route(for: "returning") == .checking)
    #expect(routing.begin(for: "returning", completing: false))
    routing.receive(required: false, for: "returning", completing: false)
    #expect(routing.route(for: "returning") == .completed)

    // The first frame after an identity switch cannot inherit the other reader's shell.
    #expect(routing.route(for: "new") == .checking)
    routing.select("new")
    routing.receive(required: false, for: "returning", completing: false)
    routing.receive(required: nil, for: "new", completing: false)
    #expect(routing.route(for: "new") == .lookupUnavailable)
    #expect(routing.begin(for: "new", completing: false))
    routing.receive(required: true, for: "new", completing: false)
    #expect(routing.route(for: "new") == .required)

    #expect(routing.begin(for: "new", completing: true))
    routing.receive(required: nil, for: "new", completing: true)
    #expect(routing.route(for: "new") == .saveUnavailable)
    #expect(routing.begin(for: "new", completing: true))
    routing.receive(required: false, for: "new", completing: true)
    #expect(routing.route(for: "new") == .completed)
    routing.select(nil)
    routing.receive(required: true, for: "new", completing: false)
    #expect(routing.route(for: nil) == .signedOut)
}
