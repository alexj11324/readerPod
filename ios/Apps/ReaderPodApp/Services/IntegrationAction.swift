import Foundation
import ReaderPodCore
import Security

/// A secret belongs to one ReaderPod account (or the separate device library).
/// The non-secret marker is published only after the same action has re-checked
/// authorization. A late Keychain add therefore cannot reconnect after sign out.
enum IntegrationTarget: String, Sendable {
    case readwise

    func key(in scope: LibraryScope) -> String {
        "readerpod.connection.v2." + scope.recipient + "." + rawValue
    }
}

struct IntegrationSecret: Codable, Equatable, Sendable {
    let token: String
}

actor IntegrationVault {
    static let shared = IntegrationVault()
    private let service = "app.readerpod.connections.v2"

    private func query(_ handle: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: handle]
    }

    func insert(_ value: IntegrationSecret, handle: String) throws {
        var properties = query(handle)
        properties[kSecValueData as String] = try JSONEncoder().encode(value)
        properties[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(properties as CFDictionary, nil) == errSecSuccess else {
            throw IntegrationActionError.secureStorage
        }
    }

    func value(_ handle: String) -> IntegrationSecret? {
        var properties = query(handle)
        properties[kSecMatchLimit as String] = kSecMatchLimitOne
        properties[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(properties as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(IntegrationSecret.self, from: data)
    }

    func remove(_ handle: String) {
        SecItemDelete(query(handle) as CFDictionary)
    }
}

enum IntegrationActionError: LocalizedError, Sendable {
    case changed
    case secureStorage
    case unavailable
    case unconfirmed

    var errorDescription: String? {
        switch self {
        case .changed: "The account or connection changed. Check the destination before sending again."
        case .secureStorage: "Couldn’t save this connection securely. Check that this device is unlocked."
        case .unavailable: "The account or connection is unavailable. Check your connection settings."
        case .unconfirmed: "Couldn’t confirm this request. Check the destination before sending again."
        }
    }
}

struct IntegrationAction: Sendable {
    let target: IntegrationTarget
    let scope: LibraryScope
    let current: @MainActor @Sendable () -> Bool
    let credential: @MainActor @Sendable (URL) async throws -> String?

    @MainActor func isCurrent() -> Bool { !Task.isCancelled && current() }

    @MainActor static func capture(
        _ store: ReaderPodAppStore, for target: IntegrationTarget,
        matching: @escaping @MainActor @Sendable () -> Bool = { true }
    ) -> Self? {
        guard let scope = store.localLibraryScope, let session = store.relatedSession,
              ReadingProjection.ownerKey(session.scope.ownerID) == scope.owner,
              let stillSigned = LiveServicesManager.connectionVerifier(for: session.scope.ownerID)
        else { return nil }
        let stamp = store.connectionGenerations[target]
        let marker = UserDefaults.standard.string(forKey: target.key(in: scope))
        let leased = Self(target: target, scope: scope, current: { [weak store] in
            guard let store, store.relatedSession == session, store.localLibraryScope == scope,
                  store.connectionGenerations[target] == stamp,
                  UserDefaults.standard.string(forKey: target.key(in: scope)) == marker,
                  stillSigned() else { return false }
            return matching()
        }, credential: { url in
            guard let owner = session.scope.ownerID else { return nil }
            return try await LiveServicesManager.connectionCredential(endpoint: url, owner: owner)
        })
        return leased.isCurrent() ? leased : nil
    }

    @MainActor private var handle: String? {
        guard let id = UserDefaults.standard.string(forKey: target.key(in: scope)),
              UUID(uuidString: id) != nil else { return nil }
        return target.key(in: scope) + "." + id
    }

    @MainActor func savedSecret() async -> IntegrationSecret? {
        guard isCurrent(), let handle else { return nil }
        let value = await IntegrationVault.shared.value(handle)
        return isCurrent() ? value : nil
    }

    @MainActor func install(_ secret: IntegrationSecret, in store: ReaderPodAppStore) async throws -> UUID {
        guard !secret.token.isEmpty, isCurrent() else { throw IntegrationActionError.changed }
        let old = handle
        let id = UUID().uuidString
        let key = target.key(in: scope)
        let next = key + "." + id
        try await IntegrationVault.shared.insert(secret, handle: next)
        guard isCurrent() else {
            await IntegrationVault.shared.remove(next)
            throw IntegrationActionError.changed
        }
        UserDefaults.standard.set(id, forKey: key)
        let installed = UUID()
        store.connectionGenerations[target] = installed
        if let old { Task { await IntegrationVault.shared.remove(old) } }
        return installed
    }
}

extension ReaderPodAppStore {
    /// Rotate before the first suspension in sign-out, disconnect or deletion.
    /// Cancelled operations may not publish success to the next owner.
    func disconnectConnection(_ target: IntegrationTarget, in scope: LibraryScope) {
        let key = target.key(in: scope)
        let id = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        connectionGenerations[target] = UUID()
        if let id, UUID(uuidString: id) != nil {
            Task { await IntegrationVault.shared.remove(key + "." + id) }
        }
    }

    func closeConnections(in scope: LibraryScope) {
        disconnectConnection(.readwise, in: scope)
    }
}

extension ReaderPodAppStore {
    func integrationConfigured(_ target: IntegrationTarget) -> Bool {
        _ = connectionGenerations[target]
        guard let scope = localLibraryScope,
              let value = UserDefaults.standard.string(forKey: target.key(in: scope)) else { return false }
        return UUID(uuidString: value) != nil
    }
}
