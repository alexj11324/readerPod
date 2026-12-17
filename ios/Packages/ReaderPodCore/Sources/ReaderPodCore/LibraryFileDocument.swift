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
}
