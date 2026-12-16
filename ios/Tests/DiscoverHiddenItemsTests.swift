#if DEBUG
import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

private actor CommandFixtureTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    let after: @MainActor @Sendable () -> Void
    let status: Int
    init(status: Int, after: @escaping @MainActor @Sendable () -> Void = {}) {
        self.status = status
        self.after = after
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        await after()
        let body = status == 503 ? #"{"code":"preference_commands_unavailable"}"#
            : #"{"policy":"owner-preferences-v1","revision":0,"reset_epoch":"00000000-0000-0000-0000-000000000000"}"#
        let headers = ["Cache-Control":"private, no-store", "Vary":"Authorization", "Content-Type":"application/json"]
        let http = try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: status, httpVersion:"HTTP/1.1", headerFields:headers
        ))
        return (Data(body.utf8),http)
    }
}

@MainActor
private final class CommandScope {
    var session: DiscoverSignalSession? = DiscoverSignalSession(ownerID:"fixture", epoch:UUID())
    func invalidate() { session = DiscoverSignalSession(ownerID:"fixture", epoch:UUID()) }
}

final class DiscoverHiddenItemsTests: XCTestCase {
    private let canonical = "https://mag-0.example.org/research/story-0"
    private let boot = "00000000-0000-0000-0000-000000000000"

    private func version(_ revision: Int = 0) throws -> DiscoverPreferenceVersion {
        let bytes = Data("""
        {"policy":"owner-preferences-v1","revision":\(revision),"reset_epoch":"\(boot)"}
        """.utf8)
        return try XCTUnwrap(.verified(bytes))
    }

    func testDisabledUnsignedAndStaleEpochCannotAcquireOrApply() throws {
        var items = DiscoverHiddenItems()
        let guest = DiscoverSignalSession(ownerID:nil,epoch:UUID())
        XCTAssertNil(items.check(guest))
        let owner = DiscoverSignalSession(ownerID:"fixture", epoch:UUID())
        let replacement = DiscoverSignalSession(ownerID:"fixture", epoch:UUID())
        let request = try XCTUnwrap(items.check(owner))
        XCTAssertNil(items.check(owner))
        let v = try version()
        items.checked(v, request:request,session:replacement)
        XCTAssertNil(items.version)
        items.checked(v, request:request,session:owner)
        XCTAssertNil(items.check(owner))
        let write = try XCTUnwrap(items.makeWrite { .hide(canonicalURL:canonical,expected:$0) })
        XCTAssertTrue(items.begin(write))
        XCTAssertFalse(items.begin(write))
        items = DiscoverHiddenItems()
        let next = try XCTUnwrap(items.check(replacement))
        items.checked(nil, request:next,session:replacement)
        _ = items.finish(.committed(try version(1)), write:write)
        XCTAssertFalse(items.contains(canonical))
        XCTAssertNil(items.lastHidden)
        XCTAssertNil(items.makeWrite { .resetDismissals(expected:$0) })
    }

    func testUnknownConfirmedUndoAndOlderFeedRemainDistinct() throws {
        var items = DiscoverHiddenItems()
        let owner = DiscoverSignalSession(ownerID:"fixture",epoch:UUID())
        let request = try XCTUnwrap(items.check(owner))
        items.checked(try version(),request:request,session:owner)
        let hide = try XCTUnwrap(items.makeWrite { .hide(canonicalURL:canonical,expected:$0) })
        let oldWindow = items.confirmed
        XCTAssertEqual(hide.command.urlDigest,"e9377641331dc0ad37271350e5cc4caf59ef4519867a7b9395e7954a03b2244d")
        XCTAssertTrue(items.begin(hide))
        _ = items.finish(.unknown,write:hide)
        XCTAssertNil(items.lastHidden)
        XCTAssertFalse(items.contains(canonical))
        XCTAssertEqual(items.uncertain?.command.body,hide.command.body)
        XCTAssertNil(items.makeWrite { .resetDismissals(expected:$0) })
        XCTAssertTrue(items.begin(hide))
        _ = items.finish(.committed(try version(1)),write:hide)
        items.replacePublishedWindow(preceding:oldWindow)
        XCTAssertTrue(items.contains(canonical))
        XCTAssertFalse(items.contains(canonical+"-sibling"))
        let undo = try XCTUnwrap(items.undo(hide))
        XCTAssertEqual(undo.command.intent,.undoHide(hide.id))
        XCTAssertTrue(items.begin(undo))
        _ = items.finish(.committed(try version(2)),write:undo)
        XCTAssertFalse(items.contains(canonical))
        XCTAssertFalse(items.begin(hide))
        XCTAssertNil(items.undo(hide))
    }

    @MainActor
    func testOnlyUnavailableGETDisablesChangesAndPOSTRetainsExactRetry() async throws {
        let state = CommandScope()
        let owner = try XCTUnwrap(state.session)
        let transport = CommandFixtureTransport(status:503)
        let service = LiveDiscoverService(httpClient:ResilientHTTPClient(transport:transport))
        let write = try XCTUnwrap(DiscoverPreferenceAction.hide(canonicalURL:canonical,expected:version()))
        let reply = await service.preferenceCommand(write, expected:owner, current:{state.session}, authorize:{"synthetic-only"})
        XCTAssertEqual(reply,.unknown)
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count,1)
        XCTAssertEqual(request.httpMethod,"POST")
        XCTAssertTrue(request.url?.path.hasSuffix("/discover/preferences/commands-v1")==true)
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.httpBody,write.body)
        XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer synthetic-only")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let disabled = await service.preferenceCommand(nil, expected:owner, current:{state.session}, authorize:{"synthetic-only"})
        XCTAssertEqual(disabled,.unsupported)
        let allRequests = await transport.requests
        XCTAssertEqual(allRequests.map(\.httpMethod),["POST","GET"])
    }

    func testUncertainHideTwiceThenSameCommandReplayRestoresOnlyConfirmedUndo() throws {
        let owner = DiscoverSignalSession(ownerID:"fixture",epoch:UUID())
        let start = try version()
        var ledger = DiscoverHiddenItems()
        let check = try XCTUnwrap(ledger.check(owner))
        ledger.checked(start,request:check,session:owner)
        let write = try XCTUnwrap(ledger.makeWrite { .hide(canonicalURL:canonical,expected:$0) })
        let url = try XCTUnwrap(URL(string:"https://example.org/discover/preferences/commands-v1"))
        let headers = ["Cache-Control":"private, no-store","Vary":"Authorization","Content-Type":"application/json"]
        func result(_ code:Int,_ text:String) throws -> DiscoverCommandReply {
            let reply = try XCTUnwrap(HTTPURLResponse(url:url,statusCode:code,httpVersion:nil,headerFields:headers))
            return .decode(Data(text.utf8),response:reply,command:write.command)
        }
        for status in [503,503,404] {
            let retry = ledger.uncertain ?? write
            XCTAssertEqual(retry.command.body,write.command.body)
            XCTAssertTrue(ledger.begin(retry))
            let unconfirmed = try result(status,#"{"code":"preference_commands_unavailable"}"#)
            XCTAssertEqual(unconfirmed,.unknown)
            _ = ledger.finish(unconfirmed,write:retry)
            XCTAssertEqual(ledger.uncertain,write)
            XCTAssertEqual(ledger.version,start)
            XCTAssertNil(ledger.lastHidden)
            XCTAssertFalse(ledger.contains(canonical))
            XCTAssertNil(ledger.makeWrite { .resetDismissals(expected:$0) })
        }
        let replay = try result(200, """
        {"policy":"owner-preferences-v1","command_id":"\(write.id.uuidString.lowercased())","outcome":"replayed",
         "applied_revision":1,"applied_reset_epoch":"\(boot)","current_revision":1,"current_reset_epoch":"\(boot)"}
        """)
        let same = try XCTUnwrap(ledger.uncertain)
        XCTAssertTrue(ledger.begin(same))
        _ = ledger.finish(replay,write:same)
        XCTAssertTrue(ledger.contains(canonical))
        XCTAssertNil(ledger.uncertain)
        XCTAssertEqual(ledger.version,try version(1))
        XCTAssertEqual(ledger.lastHidden,write)
        XCTAssertNotNil(ledger.undo(write))
        XCTAssertFalse(ledger.begin(write))
    }

    @MainActor
    func testNewLeaseBeforeSendOrAfterReplyDoesNotIssueOrPublish() async throws {
        let state = CommandScope()
        let before = try XCTUnwrap(state.session)
        let transport = CommandFixtureTransport(status:200,after:{state.invalidate()})
        let service = LiveDiscoverService(httpClient:ResilientHTTPClient(transport:transport))
        let early = await service.preferenceCommand(nil,expected:before,current:{state.session},authorize:{
            await state.invalidate()
            return "synthetic-only"
        })
        XCTAssertEqual(early,.cancelled)
        let count = await transport.requests.count
        XCTAssertEqual(count,0)
        let after = try XCTUnwrap(state.session)
        let late = await service.preferenceCommand(nil,expected:after,current:{state.session},authorize:{"synthetic-only"})
        XCTAssertEqual(late,.cancelled)
        let all = await transport.requests
        XCTAssertEqual(all.count,1)
        XCTAssertEqual(all.first?.httpMethod,"GET")
    }

    func testNoReplayOrPublishOnCrossedEpochAndMalformedOrPublicResponse() throws {
        let command = try XCTUnwrap(DiscoverPreferenceAction.hide(canonicalURL:canonical,expected:version()))
        let endpoint = try XCTUnwrap(URL(string:"https://fixture.example.org/v1/discover/preferences/commands-v1"))
        let fields = ["Cache-Control":"private, no-store","Vary":"Authorization"]
        func classify(_ status:Int,_ body: String,_ headers: [String:String]) throws -> DiscoverCommandReply {
            let reply = try XCTUnwrap(HTTPURLResponse(url:endpoint,statusCode:status,httpVersion:nil,headerFields:headers))
            return DiscoverCommandReply.decode(Data(body.utf8),response:reply,command:command)
        }
        XCTAssertEqual(try classify(401,"{}",fields),.expired)
        XCTAssertEqual(try classify(403,"{}",fields),.denied)
        XCTAssertEqual(try classify(409,#"{"code":"preference_epoch_changed"}"#,fields),.conflict)
        XCTAssertEqual(try classify(409,#"{"detail":"other"}"#,fields),.unknown)
        XCTAssertEqual(try classify(503,#"{"code":"service_unavailable"}"#,fields),.unknown)
        XCTAssertEqual(try classify(200,#"{"applied":true}"#,fields),.unknown)
        let receipt = """
        {"policy":"owner-preferences-v1","command_id":"\(command.id.uuidString.lowercased())","outcome":"applied",
         "applied_revision":1,"applied_reset_epoch":"\(boot)","current_revision":1,"current_reset_epoch":"\(boot)"}
        """
        XCTAssertEqual(try classify(200,receipt,fields),.committed(try version(1)))
        XCTAssertEqual(try classify(200,receipt,[:]),.unknown)
    }
}
#endif
