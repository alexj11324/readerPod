import Foundation
import ReaderPodCore

/// Locators identify paragraphs *within* a work; they are not a global
/// content ID. A receipt is usable only for this principal, edition, text
/// and output language. Namespaces never contain plaintext credentials.
public struct ReaderTextScope: Hashable, Sendable {
    private let ownerKey: String?
    var requiresSignedAccess: Bool { ownerKey != nil }
    let namespace: String

    init(articleID: String, contentVersion: Int, ownerKey: String?) {
        self.ownerKey = ownerKey
        namespace = Self.digest(["readerpod.text.v2", ownerKey ?? "device", articleID, String(contentVersion)])
    }

    @MainActor static func current(articleID: String, contentVersion: Int) -> Self {
        .init(articleID: articleID, contentVersion: contentVersion,
              ownerKey: ReadingProjection.ownerKey(LiveServicesManager.currentUserID))
    }

    @MainActor var isCurrent: Bool {
        ownerKey == ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
    }

    func key(locatorID: String, source: String, targetLanguage: SupportedLanguage) -> String {
        Self.digest([namespace, targetLanguage.rawValue, locatorID, source])
    }

    func key(block: ContentBlock, targetLanguage: SupportedLanguage) -> String {
        key(locatorID: block.locatorID, source: block.plainText, targetLanguage: targetLanguage)
    }

    private static func digest(_ fields: [String]) -> String {
        LocatorBuilder.sha256Hex(fields.map { "\($0.utf8.count):\($0)" }.joined())
    }
}

extension LibraryItemViewModel {
    @MainActor var textScope: ReaderTextScope {
        .init(articleID: articleID.isEmpty ? id : articleID, contentVersion: contentVersion,
              ownerKey: readOwnerKey ?? ReadingProjection.ownerKey(LiveServicesManager.currentUserID))
    }
}

/// Capturing a grant generation matters even if a user switches A → B → A.
/// An old response must not inherit fresh approval for the same document.
struct ReaderTextLease: Equatable, Sendable {
    let scope: ReaderTextScope
    let permission: ReaderCloudSharing.Request
    private let generation: UUID

    @MainActor init(
        scope: ReaderTextScope, permission: ReaderCloudSharing.Request, sharing: ReaderCloudSharing
    ) {
        self.scope = scope
        self.permission = permission
        self.generation = sharing.activeGeneration
    }

    @MainActor func isValid(for current: ReaderTextScope, sharing: ReaderCloudSharing) -> Bool {
        current == scope && generation == sharing.activeGeneration && sharing.hasGrant(permission)
    }

    @MainActor var isAuthorized: Bool {
        scope.isCurrent && isValid(for: scope, sharing: .shared)
    }
}
