import Foundation
import XCTest
@testable import ReaderPod

final class GoogleSignInSessionTests: XCTestCase {
    @MainActor func testGoogleCompletionRequiresExactUnexpiredActiveSessionForUser() throws {
        let now = Date(timeIntervalSince1970: 100)
        let future = now.addingTimeInterval(1)
        typealias Receipt = LiveServicesManager.GoogleSignInReceipt
        func receipt(subject: String? = "a", sessionSubject: String? = "a", session: String? = "session-a",
                     isActive: Bool = true, expires: Date? = nil) -> Receipt? {
            Receipt(subject: subject, sessionSubject: sessionSubject, sessionID: session,
                    isActive: isActive, expiresAt: expires ?? future, now: now)
        }
        let active = try XCTUnwrap(receipt())
        XCTAssertTrue(active.confirms(createdSessionID: "session-a"))
        XCTAssertFalse(active.confirms(createdSessionID: nil))
        XCTAssertFalse(active.confirms(createdSessionID: ""))
        XCTAssertFalse(active.confirms(createdSessionID: "session-b"))
        XCTAssertTrue(active.matches(.init(subject: "a", session: "session-a", epoch: 1)))
        XCTAssertFalse(active.matches(.init(subject: "a", session: "session-b", epoch: 1)))
        XCTAssertFalse(active.matches(.init(subject: "b", session: "session-a", epoch: 1)))
        XCTAssertFalse(active.matches(nil))
        XCTAssertNil(receipt(subject: nil))
        XCTAssertNil(receipt(sessionSubject: "b"))
        XCTAssertNil(receipt(session: ""))
        XCTAssertNil(receipt(isActive: false))
        XCTAssertNil(receipt(expires: now))
        XCTAssertNotEqual(receipt(session: "session-b"), active)
        XCTAssertNotEqual(receipt(subject: "b", sessionSubject: "b"), active)
    }
}
