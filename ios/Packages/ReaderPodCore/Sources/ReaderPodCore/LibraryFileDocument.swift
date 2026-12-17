import Foundation

/// Typed identity of a private original exported by the existing Library API.
public struct LibraryFileDocument: Equatable, Sendable {
    public enum Format: String, Sendable {
        case pdf
        case epub

        public var maximumBytes: Int { (self == .pdf ? 50 : 100) * 1024 * 1024 }
    }

    public let format: Format
    public let id: UUID

    public init?(canonicalURL: String, sourceType: SourceType, savedVia: SavedVia, access: AccessState) {
        guard savedVia == .fileImport, access == .authorizedFull,
              let format = Format(rawValue: sourceType.rawValue),
              let url = URLComponents(string: canonicalURL),
              url.scheme == "document", url.host == format.rawValue,
              url.query == nil, url.fragment == nil, url.user == nil,
              url.password == nil, url.port == nil,
              url.percentEncodedPath.count == 37, url.percentEncodedPath.hasPrefix("/"),
              let id = UUID(uuidString: String(url.percentEncodedPath.dropFirst()))
        else { return nil }
        self.format = format
        self.id = id
    }

    /// Only the scoped intake object can be used for a client PUT. Originals remain server-written.
    public static func permitsUpload(to target: URL, id: UUID, format: Format) -> Bool {
        guard let location = URLComponents(url: target, resolvingAgainstBaseURL: false),
              location.scheme == "https", location.host?.hasSuffix(".r2.cloudflarestorage.com") == true,
              location.user == nil, location.password == nil, location.port == nil, location.fragment == nil
        else { return false }
        let stage = "/document-uploads/\(id.uuidString.lowercased()).\(format.rawValue)"
        return location.percentEncodedPath.hasSuffix(stage)
            && location.queryItems?.contains(where: { $0.name == "X-Amz-Signature" && !($0.value ?? "").isEmpty }) == true
    }

}
