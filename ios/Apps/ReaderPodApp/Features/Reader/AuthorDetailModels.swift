import Foundation
import ReaderPodCore

struct AuthorEssayRowModel: Identifiable, Equatable {
    let essay: DiscoverCardItem
    let metadataLine: String
    let canonicalURLKey: String
    var id: String { essay.id }
}
