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

    @Test(arguments: [false, true])
    func productionAppAndShareStaySeparateFromInstalledDevelopmentLibrary(existingDevelopment: Bool) throws {
        // Intentional equal subject exercises physical isolation even if the inputs alias.
        let owner = try #require(ReadingProjection.ownerKey("synthetic-repeated-subject"))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-storage-environment-test-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let development = ReaderPodLocalStorage.development
        let production = ReaderPodLocalStorage.production
        #expect(development.databaseFilename == "readerpod.sqlite")
        #expect(development.directoryName == "ReaderPod")
        #expect(development.readingActivityDefaultsKey == "readerpod.readingActivity.lastReadAt.v1")
        #expect(production.databaseFilename != development.databaseFilename)
        #expect(production.directoryName != development.directoryName)
        #expect(production.readingActivityDefaultsKey != development.readingActivityDefaultsKey)
        #expect(development.canReadLegacyDevelopmentDefaults)
        #expect(!production.canReadLegacyDevelopmentDefaults)
        #expect(development.authorAvatarDefaultsKey == AuthorAvatarCacheStore.defaultStorageKey)
        #expect(production.authorAvatarDefaultsKey != development.authorAvatarDefaultsKey)
        #expect(development.integrationCredentialServiceName == "app.readerpod.integrations")
        #expect(production.integrationCredentialServiceName != development.integrationCredentialServiceName)
        #expect(development.gmailSessionExpiredDefaultsKey == "readerpod.gmail.sessionExpired")
        #expect(production.gmailSessionExpiredDefaultsKey != development.gmailSessionExpiredDefaultsKey)
        func open(_ storage: ReaderPodLocalStorage) throws -> ReaderPodDatabase {
            try ReaderPodDatabase.appGroup(identifier: "group.synthetic.readerpod",
                                          filename: storage.databaseFilename, containerURLProvider: { _ in root })
        }
        let devPDF = root.appendingPathComponent(development.directoryName)
            .appendingPathComponent("PDFs/fixture.pdf")
        let releasePDF = root.appendingPathComponent(production.directoryName)
            .appendingPathComponent("PDFs/fixture.pdf")
        let oldBytes = Data("synthetic existing original".utf8)
        let oldRecord = pending("https://fixture.invalid/old")
        let oldBody = "SyntheticOldPrivateBody"
        var oldOpening: ReaderPodDatabase.ShareAccountOpening?
        if existingDevelopment {
            try FileManager.default.createDirectory(at: devPDF.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try oldBytes.write(to: devPDF)
            let db = try open(development)
            let opening = try db.setSignedShareOpening(ownerKey: owner, session: UUID(), pairedScope: UUID(),
                                                        validThrough: Date().addingTimeInterval(120))
            oldOpening = opening
            let row = LocalLibraryRecord(id: "dev-item", articleID: "dev-story", canonicalURL: "https://fixture.invalid/dev-saved",
                                         title: "Development fixture", accessState: "authorized_full",
                                         readOwnerKey: owner, savedVia: "authorized_web", bodyCompleteness: "full")
            try LibraryStore(database: db).cacheLibraryBody(
                for: row, blocks: [ContentBlock(locatorID: "dev-content", position: 0,
                                               blockType: "paragraph", plainText: oldBody)], transcript: []
            )
            try db.storeAnnotations(Data("development annotations".utf8), scope: .account(owner))
            _ = try #require(try db.captureSharedImport(oldRecord, expected: nil, openingFor: owner,
                                                 capturedHTML: "<p>Development fixture only</p>", signedOpening: opening))
        }

        let app = try open(production)
        let share = try open(production)
        #expect(try share.signedShareOpening() == nil)
        #expect(try app.fetchPendingImports().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: releasePDF.path))
        let active = try app.setSignedShareOpening(ownerKey: owner, session: UUID(), pairedScope: UUID(),
                                                   validThrough: Date().addingTimeInterval(120))
        #expect(try share.signedShareOpening() == active)
        #expect(try app.scopedLibrary(.account(owner)).rows.isEmpty)
        #expect(try app.scopedAnnotations(.account(owner)) == nil)
        #expect(try app.searchOffline(query: oldBody, owner: owner).isEmpty)
        if let oldOpening {
            #expect(try share.captureSharedImport(oldRecord, expected: nil, openingFor: owner,
                                                signedOpening: oldOpening) == nil)
        }
        let releaseRecord = pending("https://fixture.invalid/new")
        let receipt = try #require(try share.captureSharedImport(releaseRecord, expected: nil, openingFor: owner,
                                                             capturedHTML: "<p>Production fixture only</p>",
                                                             signedOpening: active))
        #expect(receipt.recipient == owner)
        #expect(try app.fetchPendingImports().map(\.idempotencyKey) == [releaseRecord.idempotencyKey])
        try app.setShareRecipient(nil)
        #expect(try share.signedShareOpening() == nil)
        if existingDevelopment {
            let old = try open(development)
            #expect(try old.signedShareOpening() == oldOpening)
            #expect(try old.scopedLibrary(.account(owner)).rows.map(\.id) == ["dev-item"])
            #expect(try old.scopedAnnotations(.account(owner)) == Data("development annotations".utf8))
            #expect(try old.searchOffline(query: oldBody, owner: owner).map(\.id) == ["dev-item"])
            #expect(try old.fetchPendingImports().map(\.idempotencyKey) == [oldRecord.idempotencyKey])
            #expect(try Data(contentsOf: devPDF) == oldBytes)
        } else {
            #expect(!FileManager.default.fileExists(atPath: devPDF.path))
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Database")
                .appendingPathComponent(development.databaseFilename).path))
        }
    }

}
