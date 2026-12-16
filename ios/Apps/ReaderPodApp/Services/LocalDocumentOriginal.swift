import Foundation

/// A Files selection is not ownership. Its original stays temporary until the
/// signed account's Library write commits. Dropped/cancelled selections clean up.
final class LocalDocumentOriginal: Sendable, Equatable {
    enum Failure: Error { case invalidLocation }

    private let staged: URL

    init(_ data: Data, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        staged = temporaryDirectory.appendingPathComponent("readerpod-original-" + UUID().uuidString)
        try data.write(to: staged, options: .atomic)
    }

    deinit { try? FileManager.default.removeItem(at: staged) }

    static func == (lhs: LocalDocumentOriginal, rhs: LocalDocumentOriginal) -> Bool { lhs.staged == rhs.staged }

    private static func directory(owner: String, root: URL) throws -> URL {
        // The signed ReadingProjection owner key, never a filename-derived owner.
        guard owner.utf8.count == 64,
              owner.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw Failure.invalidLocation }
        return root.appendingPathComponent("owners-v1", isDirectory: true)
            .appendingPathComponent(owner, isDirectory: true)
    }

    static func url(for canonicalURL: String, owner: String, root: URL) throws -> URL {
        guard let url = URL(string: canonicalURL, encodingInvalidCharacters: false),
              url.scheme == "readerpod",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { throw Failure.invalidLocation }
        let name = url.lastPathComponent
        let expectedPath: String
        switch (url.host ?? "", url.pathExtension) {
        case ("local-pdf", "pdf"): expectedPath = "/" + name
        case ("local", "epub"): expectedPath = "/epub/" + name
        default: throw Failure.invalidLocation
        }
        guard url.path == expectedPath, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\")
        else { throw Failure.invalidLocation }
        return try directory(owner: owner, root: root).appendingPathComponent(name)
    }

    func commit(canonicalURL: String, owner: String, root: URL) throws {
        let target = try Self.url(for: canonicalURL, owner: owner, root: root)
        let files = FileManager.default
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !files.fileExists(atPath: target.path) {
            try files.moveItem(at: staged, to: target)
        }
    }

    static func erase(owner: String, root: URL) throws {
        let folder = try directory(owner: owner, root: root)
        let pending = folder.deletingLastPathComponent().appendingPathComponent(".erasing-" + owner, isDirectory: true)
        try removeIfPresent(pending)
        do {
            // A denied rename cannot partially remove the active original. If
            // later removal fails, the existing receipt can retry this exact path.
            try FileManager.default.moveItem(at: folder, to: pending)
        } catch let error as NSError where missing(error) {
            return
        }
        try removeIfPresent(pending)
    }

    private static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where missing(error) {
            // Idempotent retry; never treat permission or I/O failures as success.
        }
    }

    private static func missing(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
    }
}
