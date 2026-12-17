import Foundation
@testable import ReaderPodCore
import Testing

struct LocalStorageEnvironmentTests {
    @Test
    func selectsTheCompiledConfiguration() {
        #if DEBUG
        #expect(ReaderPodLocalStorage.current == .development)
        #else
        #expect(ReaderPodLocalStorage.current == .production)
        #endif
    }

    @Test(arguments: [false, true])
    func productionAppAndShareDoNotOpenOrWipeDevelopmentStorage(existingDevelopment: Bool) throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-environment-test-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let development = ReaderPodLocalStorage.development
        let production = ReaderPodLocalStorage.production
        #expect(development.databaseFilename == "readerpod.sqlite")
        #expect(development.directoryName == "ReaderPod")
        #expect(development.integrationCredentialServiceName == "app.readerpod.integrations")
        #expect(production.integrationCredentialServiceName != development.integrationCredentialServiceName)
        #expect(development.spotlightIndexName == nil)
        #expect(production.spotlightIndexName == "ReaderPod Production")
        #expect(development.clerkKeychainServiceName == nil)
        #expect(production.clerkKeychainServiceName == "app.readerpod.ios.clerk.production")
        #expect(production.gmailSessionExpiredDefaultsKey != development.gmailSessionExpiredDefaultsKey)
        #expect(!production.canReadLegacyDevelopmentDefaults)
        let oldKey = "readerpod.persisted.annotations.v1"
        let productionKey = production.privateDefaultsKey(oldKey)
        #expect(development.privateDefaultsKey(oldKey) == oldKey)
        #expect(!production.ownsPrivateDefaultsKey(oldKey))
        #expect(!development.ownsPrivateDefaultsKey(productionKey))
        #expect(production.ownsPrivateDefaultsKey(productionKey))

        func open(_ configuration: ReaderPodLocalStorage) throws -> ReaderPodDatabase {
            try ReaderPodDatabase.appGroup(identifier: "group.synthetic.readerpod",
                                          filename: configuration.databaseFilename,
                                          containerURLProvider: { _ in container })
        }
        let devDB = container.appendingPathComponent("Database")
            .appendingPathComponent(development.databaseFilename)
        let devAttachment = container.appendingPathComponent(development.directoryName)
            .appendingPathComponent("PDFs/original.pdf")
        let originalBytes = Data("synthetic original".utf8)
        let oldItem = LocalLibraryRecord(id: "old", articleID: "same-article",
                                         canonicalURL: "https://fixture.invalid/old", title: "Development")
        let oldBlock = ContentBlock(locatorID: "old-line", position: 0,
                                    blockType: "paragraph", plainText: "Development private body")
        let shareImport = PendingImportRecord(idempotencyKey: "same-job",
                                              submittedURL: "https://fixture.invalid/new")
        if existingDevelopment {
            let db = try open(development)
            try db.upsert(oldItem)
            try db.saveContentBlocks(articleID: oldItem.articleID, blocks: [oldBlock])
            try db.enqueuePendingImport(PendingImportRecord(idempotencyKey: shareImport.idempotencyKey,
                                                              submittedURL: oldItem.canonicalURL))
            try FileManager.default.createDirectory(at: devAttachment.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try originalBytes.write(to: devAttachment)
        }

        let app = try open(production)
        let share = try open(production)
        #expect(try app.fetchItem(id: oldItem.id) == nil)
        #expect(try app.fetchContentBlocks(articleID: oldItem.articleID).isEmpty)
        #expect(try share.fetchPendingImports().isEmpty)
        try share.enqueuePendingImport(shareImport)
        #expect(try app.fetchPendingImports().map(\.submittedURL) == [shareImport.submittedURL])
        try app.wipeAllTables()
        #expect(try share.fetchPendingImports().isEmpty)

        if existingDevelopment {
            let old = try open(development)
            #expect(try old.fetchItem(id: oldItem.id)?.title == oldItem.title)
            #expect(try old.fetchContentBlocks(articleID: oldItem.articleID).map(\.plainText) == [oldBlock.plainText])
            #expect(try old.fetchPendingImports().map(\.submittedURL) == [oldItem.canonicalURL])
            #expect(try Data(contentsOf: devAttachment) == originalBytes)
        } else {
            #expect(!FileManager.default.fileExists(atPath: devDB.path))
            #expect(!FileManager.default.fileExists(atPath: devAttachment.path))
        }
    }
}
