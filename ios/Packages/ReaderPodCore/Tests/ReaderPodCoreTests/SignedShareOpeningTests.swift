import Foundation
import Testing
@testable import ReaderPodCore

@Suite struct SignedShareOpeningTests {
    private func pending(_ url: String = "https://fixture.invalid/article") -> PendingImportRecord {
        .init(idempotencyKey: UUID().uuidString.lowercased(), submittedURL: url,
              savedVia: SavedVia.shareExtension.rawValue, note: "isolated note")
    }

    @Test func deviceOnlyOrLegacyRecipientCannotOpenSignedShare() throws {
        let db = try ReaderPodDatabase.inMemory()
        #expect(try db.signedShareOpening() == nil)
        try db.setShareRecipient("guest-v1")
        #expect(try db.signedShareOpening() == nil)
        let owner = try #require(ReadingProjection.ownerKey("synthetic-a"))
        try db.setShareRecipient(owner) // old marker is no proof on upgrade
        #expect(try db.signedShareOpening() == nil)
        // Prior app builds could record an SDK-only opening before paired setup.
        try db.dbWriter.write { db in
            try db.execute(sql: "UPDATE share_recipient SET ownerSession=?, validThrough=? WHERE slot=1",
                           arguments: [UUID().uuidString, Date().addingTimeInterval(60).timeIntervalSince1970])
        }
        #expect(try db.signedShareOpening() == nil)
        #expect(try db.fetchPendingImports().isEmpty)
    }

    @Test func firstSignedShareThenSameOwnerNewSessionCannotContinuePriorOpening() throws {
        let db = try ReaderPodDatabase.inMemory()
        let owner = try #require(ReadingProjection.ownerKey("synthetic-a"))
        try db.setSignedShareOpening(ownerKey: owner, session: UUID(), pairedScope: UUID(), validThrough: Date().addingTimeInterval(120))
        let a = try #require(try db.signedShareOpening())
        let record = pending()
        let initial = try db.captureSharedImport(record, expected: nil, openingFor: owner, signedOpening: a)
        #expect(initial?.recipient == owner)
        #expect(try db.fetchPendingImports().count == 1)

        // Renewing the same account with a new sign-in poisons the old app
        // extension's pending edit and delete handles, not its stored data.
        try db.setSignedShareOpening(ownerKey: owner, session: UUID(), pairedScope: UUID(), validThrough: Date().addingTimeInterval(120))
        let renewed = try #require(try db.signedShareOpening())
        #expect(renewed.session != a.session)
        #expect(try db.captureSharedImport(record, expected: owner, openingFor: owner, signedOpening: a) == nil)
        #expect(throws: (any Error).self) {
            try db.removeSharedImport(record.idempotencyKey, recipient: owner, signedOpening: a)
        }
        #expect(try db.fetchPendingImports().count == 1)
    }

    @Test func signOutAndOwnerSwitchRejectLateShareAndKeepBothQueuesSeparate() throws {
        let db = try ReaderPodDatabase.inMemory()
        let ownerA = try #require(ReadingProjection.ownerKey("synthetic-a"))
        let ownerB = try #require(ReadingProjection.ownerKey("synthetic-b"))
        try db.setSignedShareOpening(ownerKey: ownerA, session: UUID(), pairedScope: UUID(), validThrough: Date().addingTimeInterval(120))
        let a = try #require(try db.signedShareOpening())
        try db.setShareRecipient(nil)
        #expect(try db.signedShareOpening() == nil)
        #expect(try db.captureSharedImport(pending(), expected: nil, openingFor: ownerA, signedOpening: a) == nil)

        try db.setSignedShareOpening(ownerKey: ownerB, session: UUID(), pairedScope: UUID(), validThrough: Date().addingTimeInterval(120))
        let b = try #require(try db.signedShareOpening())
        #expect(try db.captureSharedImport(pending(), expected: nil, openingFor: ownerB, signedOpening: a) == nil)
        #expect(try db.captureSharedImport(pending(), expected: nil, openingFor: ownerB, signedOpening: b)?.recipient == ownerB)
        #expect(try db.fetchPendingImports().map(\.ownerKey) == [Optional(ownerB)])
    }

    @Test func expiredKnownAccountCannotBeAValidOpening() throws {
        let db = try ReaderPodDatabase.inMemory()
        let owner = try #require(ReadingProjection.ownerKey("synthetic-a"))
        #expect(throws: (any Error).self) {
            try db.setSignedShareOpening(ownerKey: owner, session: UUID(), pairedScope: UUID(), validThrough: .distantPast)
        }
        try db.setSignedShareOpening(ownerKey: owner, session: UUID(), pairedScope: UUID(), validThrough: Date().addingTimeInterval(120))
        let beforeExpiry = try #require(try db.signedShareOpening())
        try db.dbWriter.write { db in
            try db.execute(sql: "UPDATE share_recipient SET validThrough=0 WHERE slot=1")
        }
        #expect(try db.signedShareOpening() == nil)
        #expect(try db.captureSharedImport(pending(), expected: nil, openingFor: owner, signedOpening: beforeExpiry) == nil)
    }
}
