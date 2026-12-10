import Foundation
import ReaderPodCore

struct AuthorEssayRowModel: Identifiable, Equatable {
    let essay: DiscoverCardItem
    let rowDomain: String
    let rowSource: String
    let artworkURL: URL?
    let metadataLine: String
    let canonicalURLKey: String
    var id: String { essay.id }
}
