import CryptoKit
import Foundation
import ReaderPodCore

/// One signed owner uses the existing document importer. The bearer never travels to object storage.
@MainActor
enum PrivateFileTransfer {
    private struct UploadSession: Decodable {
        let documentID: UUID
        let uploadURL: URL?
        enum CodingKeys: String, CodingKey {
            case documentID = "document_id", uploadURL = "upload_url"
        }
    }

    private struct DocumentStatus: Decodable {
        let documentID: UUID
        let articleID: UUID?
        let assetKind: String
        let status: String
        let drmStatus: String
        let errorCode: String?

        enum CodingKeys: String, CodingKey {
            case documentID = "document_id", articleID = "article_id", assetKind = "asset_kind"
            case status, drmStatus = "drm_status", errorCode = "error_code"
        }

        func isReadable(id: UUID, format: LibraryFileDocument.Format) -> Bool {
            documentID == id && articleID != nil && assetKind == format.rawValue
                && drmStatus == "drm_free"
                && (status == "ready" || (format == .pdf && status == "fallback_original_only"))
        }
    }

    private struct UploadRequest: Encodable {
        let assetKind: String
        let filename: String
        let fileSize: Int
        let sha256: String
        enum CodingKeys: String, CodingKey {
            case assetKind = "asset_kind", filename, fileSize = "file_size_bytes", sha256
        }
    }

    struct SavedFile {
        let documentID: UUID
        let articleID: UUID
        let newlySaved: Bool
    }

    static func format(for url: URL) -> LibraryFileDocument.Format? {
        LibraryFileDocument.Format(rawValue: url.pathExtension.lowercased())
    }

    private static func endpoint(_ components: String...) -> URL {
        components.reduce(
            LiveServicesManager.apiBaseURL.appendingPathComponent("extended").appendingPathComponent("documents")
        ) { $0.appendingPathComponent($1) }
    }

    private static func request<Value: Decodable>(
        _ request: URLRequest, lease: LiveServicesManager.ProductReadLease, status: Int, purpose: ReaderPodProductRequest.Purpose = .document, as _: Value.Type
    ) async throws -> Value {
        let (data, response) = try await LiveServicesManager.dataForProductRead(
            request, purpose: purpose, expectedLease: lease
        )
        guard (response as? HTTPURLResponse)?.statusCode == status else { throw URLError(.badServerResponse) }
        return try ReaderPodAPIClient.makeDecoder().decode(Value.self, from: data)
    }

    static func save(
        _ url: URL, format: LibraryFileDocument.Format, lease: LiveServicesManager.ProductReadLease
    ) async throws -> SavedFile {
        let filename = String(url.lastPathComponent.prefix(255))
        // detached-justification: Security-scoped file reads and SHA-256 up to 100 MiB cannot block the UI actor; cancellation is forwarded below.
        let read = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, let size = info.fileSize, size > 0 else {
                throw FileImportError.unreadableFile(filename)
            }
            guard size <= format.maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
            let data = try Data(contentsOf: url)
            guard data.count == size else { throw FileImportError.unreadableFile(filename) }
            try Task.checkCancellation()
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return (data, hash)
        }
        let source = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { throw CancellationError() }

        var start = URLRequest(url: endpoint("uploads"))
        start.httpMethod = "POST"
        start.setValue("application/json", forHTTPHeaderField: "Content-Type")
        start.setValue("file-" + source.1, forHTTPHeaderField: "Idempotency-Key")
        start.httpBody = try JSONEncoder().encode(UploadRequest(
            assetKind: format.rawValue, filename: filename, fileSize: source.0.count, sha256: source.1
        ))
        let session = try await request(start, lease: lease, status: 201, as: UploadSession.self)
        let id = session.documentID.uuidString.lowercased()
        let before = try await request(
            URLRequest(url: endpoint(id)), lease: lease, status: 200, as: DocumentStatus.self
        )
        guard before.documentID == session.documentID, before.assetKind == format.rawValue else {
            throw URLError(.badServerResponse)
        }
        if before.isReadable(id: session.documentID, format: format), let articleID = before.articleID {
            return SavedFile(documentID: session.documentID, articleID: articleID, newlySaved: false)
        }
        guard let target = session.uploadURL,
              LibraryFileDocument.permitsUpload(to: target, id: session.documentID, format: format)
        else { throw URLError(.badURL) }
        var put = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        put.httpMethod = "PUT"
        put.httpShouldHandleCookies = false
        guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { throw CancellationError() }
        let (_, response) = try await ReaderPodURLSessions.api.upload(for: put, from: source.0)
        guard response.url == target, let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { throw CancellationError() }
        var complete = URLRequest(url: endpoint(id, "complete"))
        complete.httpMethod = "POST"
        let document = try await request(complete, lease: lease, status: 202, as: DocumentStatus.self)
        if document.drmStatus == "drm_rejected" {
            if format == .epub { throw FileImportError.drmProtectedEPUB(filename) }
            throw FileImportError.lockedPDF(filename)
        }
        if format == .epub, document.errorCode == "epub_no_readable_text" {
            throw FileImportError.emptyFile(filename)
        }
        guard document.isReadable(id: session.documentID, format: format), let articleID = document.articleID else { throw URLError(.cannotDecodeContentData) }
        return SavedFile(documentID: session.documentID, articleID: articleID, newlySaved: true)
    }

    private static var libraryItems: URL {
        LiveServicesManager.apiBaseURL.appendingPathComponent("library").appendingPathComponent("items")
    }

    private static func listFileItems(
        format: LibraryFileDocument.Format, lease: LiveServicesManager.ProductReadLease,
        matching saved: SavedFile? = nil
    ) async throws -> [LibraryItemDTO] {
        var cursor: String?
        var readCursors = Set<String>()
        var matches: [LibraryItemDTO] = []
        repeat {
            guard var url = URLComponents(url: libraryItems, resolvingAgainstBaseURL: false) else {
                throw URLError(.badURL)
            }
            var query = [URLQueryItem(name: "source_type", value: format.rawValue),
                         URLQueryItem(name: "sort", value: "date_added")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            url.queryItems = query
            guard let target = url.url else { throw URLError(.badURL) }
            let page = try await request(URLRequest(url: target), lease: lease, status: 200,
                                         purpose: .documentLibrary, as: LibraryItemListResponseDTO.self)
            for item in page.items {
                guard let file = LibraryFileDocument(canonicalURL: item.article.canonicalURL,
                    sourceType: item.article.sourceType, savedVia: item.savedVia, access: item.article.accessState),
                    file.format == format else { continue }
                if let saved {
                    if UUID(uuidString: item.articleID) == saved.articleID, file.id == saved.documentID { return [item] }
                } else {
                    matches.append(item)
                }
            }
            cursor = page.nextCursor
            if let cursor, !readCursors.insert(cursor).inserted { throw URLError(.badServerResponse) }
        } while cursor != nil
        return matches
    }

    static func libraryItem(
        for saved: SavedFile, format: LibraryFileDocument.Format, lease: LiveServicesManager.ProductReadLease
    ) async throws -> LibraryItemDTO {
        guard let item = try await listFileItems(format: format, lease: lease, matching: saved).first else {
            throw URLError(.resourceUnavailable)
        }
        return item
    }

    static func libraryFiles(lease: LiveServicesManager.ProductReadLease) async throws -> [LibraryItemDTO] {
        let pdf = try await listFileItems(format: .pdf, lease: lease)
        let epub = try await listFileItems(format: .epub, lease: lease)
        return pdf + epub
    }

    static func content(for itemID: String, lease: LiveServicesManager.ProductReadLease) async throws -> ArticleContentPayload {
        guard UUID(uuidString: itemID) != nil else { throw URLError(.badURL) }
        let target = libraryItems.appendingPathComponent(itemID).appendingPathComponent("content")
        return try await request(URLRequest(url: target), lease: lease, status: 200,
                                 purpose: .documentLibrary, as: ArticleContentPayload.self)
    }

    static func original(
        _ document: LibraryFileDocument, lease: LiveServicesManager.ProductReadLease
    ) async throws -> Data {
        let id = document.id.uuidString.lowercased()
        let (data, response) = try await LiveServicesManager.dataForProductRead(
            URLRequest(url: endpoint(id, "download")), purpose: .document, expectedLease: lease
        )
        let contentType = document.format == .pdf ? "application/pdf" : "application/epub+zip"
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType == contentType,
              http.value(forHTTPHeaderField: "X-ReaderPod-Source-Type") == document.format.rawValue,
              !data.isEmpty, data.count <= document.format.maximumBytes else { throw URLError(.badServerResponse) }
        return data
    }
}
