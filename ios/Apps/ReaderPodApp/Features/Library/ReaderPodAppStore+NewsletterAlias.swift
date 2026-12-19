import Foundation
import os

public extension ReaderPodAppStore {
    private nonisolated static let newsletterAliasLogger = Logger(
        subsystem: "app.readerpod.ios",
        category: "NewsletterAlias"
    )
    private nonisolated static let serverNewsletterAliasDefaultsKey = "readerpod.forwarding.inboxAlias"
    private nonisolated static let serverNewsletterAliasOwnerIDDefaultsKey = "readerpod.forwarding.inboxAliasOwnerID"

    /// Returns the cached server-provisioned `rp-*@mail.getreaderpod.app` address for `userID`,
    /// or `nil` when signed out, uncached, mismatched, or when only a legacy `reader-*` value exists.
    nonisolated static func cachedServerNewsletterForwardingAddress(forUserID userID: String?) -> String? {
        guard let cleanUserID = userID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleanUserID.isEmpty else {
            return nil
        }
        let defaults = UserDefaults.standard
        let storedOwner = defaults.string(forKey: serverNewsletterAliasOwnerIDDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard storedOwner == cleanUserID else {
            return nil
        }
        let storedAddress = defaults.string(forKey: serverNewsletterAliasDefaultsKey)
        return IntegrationsService.normalizedAuthoritativeForwardingAddress(storedAddress)
    }

    /// Returns the authoritative server-provisioned `rp-*@...` address for the currently signed-in
    /// account, or `nil` when signed out or not yet fetched from the server.
    /// Never returns fabricated local `reader-*` addresses.
    var authoritativeNewsletterForwardingAddress: String? {
        guard let userID = LiveServicesManager.currentUserID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userID.isEmpty else {
            return nil
        }
        if let live = IntegrationsService.normalizedAuthoritativeForwardingAddress(newsletterForwardingAddress) {
            return live
        }
        return Self.cachedServerNewsletterForwardingAddress(forUserID: userID)
    }

    /// Hydrates `newsletterForwardingAddress` from the per-user `UserDefaults` cache when signed in,
    /// or clears any stale/legacy `reader-*` value so unprovisioned addresses are never displayed.
    @discardableResult
    func hydrateCachedServerNewsletterForwardingAddress() -> String? {
        guard let userID = LiveServicesManager.currentUserID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userID.isEmpty else {
            clearCachedServerNewsletterForwardingAddress()
            return nil
        }
        if let cached = Self.cachedServerNewsletterForwardingAddress(forUserID: userID) {
            if newsletterForwardingAddress != cached {
                newsletterForwardingAddress = cached
            }
            return cached
        }
        if !IntegrationsService.isAuthoritativeForwardingAddress(newsletterForwardingAddress) {
            newsletterForwardingAddress = ""
        }
        return IntegrationsService.normalizedAuthoritativeForwardingAddress(newsletterForwardingAddress)
    }

    /// Clears the in-memory and `UserDefaults`-cached server forwarding alias.
    func clearCachedServerNewsletterForwardingAddress() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.serverNewsletterAliasDefaultsKey)
        defaults.removeObject(forKey: Self.serverNewsletterAliasOwnerIDDefaultsKey)
        if !newsletterForwardingAddress.isEmpty {
            newsletterForwardingAddress = ""
        }
    }

    /// Fetches (or provisions) the signed-in user's authoritative `rp-*@mail.getreaderpod.app` alias
    /// via `GET /v1/extended/newsletters/alias`, updating both `newsletterForwardingAddress` and cache.
    @discardableResult
    func loadServerNewsletterAlias() async throws -> NewsletterAliasDTO {
        guard let userID = LiveServicesManager.currentUserID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userID.isEmpty else {
            clearCachedServerNewsletterForwardingAddress()
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to get your personal forwarding email address.")
            )
        }

        // Immediately strip any legacy fake `reader-*` value before waiting on the network.
        if !IntegrationsService.isAuthoritativeForwardingAddress(newsletterForwardingAddress) {
            newsletterForwardingAddress = Self.cachedServerNewsletterForwardingAddress(forUserID: userID) ?? ""
        }

        let alias: NewsletterAliasDTO
        do {
            alias = try await IntegrationsService.shared.fetchNewsletterAlias()
        } catch let error as IntegrationsError {
            if case .readerPodSignInRequired = error {
                clearCachedServerNewsletterForwardingAddress()
            }
            throw error
        }

        // Guard against sign-out or account switch while the network request was in flight.
        guard LiveServicesManager.currentUserID?.trimmingCharacters(in: .whitespacesAndNewlines) == userID else {
            clearCachedServerNewsletterForwardingAddress()
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to get your personal forwarding email address.")
            )
        }

        applyServerNewsletterAlias(alias, forUserID: userID)
        return alias
    }

    /// Rotates the signed-in user's authoritative `rp-*@mail.getreaderpod.app` alias via
    /// `POST /v1/extended/newsletters/alias`, persisting the newly minted active alias.
    @discardableResult
    func rotateServerNewsletterAlias() async throws -> NewsletterAliasDTO {
        guard let userID = LiveServicesManager.currentUserID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userID.isEmpty else {
            clearCachedServerNewsletterForwardingAddress()
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to rotate your forwarding email address.")
            )
        }

        let alias = try await IntegrationsService.shared.rotateNewsletterAlias()

        guard LiveServicesManager.currentUserID?.trimmingCharacters(in: .whitespacesAndNewlines) == userID else {
            clearCachedServerNewsletterForwardingAddress()
            throw IntegrationsError.readerPodSignInRequired(
                String(localized: "Sign in to your ReaderPod account to rotate your forwarding email address.")
            )
        }

        applyServerNewsletterAlias(alias, forUserID: userID)
        if alias.isUsableAuthoritativeAddress {
            bannerMessage = String(localized: "Newsletter forwarding address rotated.")
        }
        return alias
    }

    /// Refreshes the authoritative `rp-*@mail.getreaderpod.app` forwarding address from the server,
    /// caching it in `UserDefaults`. Returns `nil` when signed out, disabled, or unavailable.
    @discardableResult
    func refreshServerNewsletterForwardingAddress() async -> String? {
        do {
            let alias = try await loadServerNewsletterAlias()
            return alias.isUsableAuthoritativeAddress ? alias.address : nil
        } catch IntegrationsError.readerPodSignInRequired {
            clearCachedServerNewsletterForwardingAddress()
            return nil
        } catch {
            Self.newsletterAliasLogger.warning(
                "Failed to refresh server newsletter alias: \(error.localizedDescription, privacy: .public)"
            )
            return authoritativeNewsletterForwardingAddress
        }
    }

    /// Rotates the signed-in user's authoritative `rp-*@mail.getreaderpod.app` forwarding address
    /// on the server, caching the newly minted address in `UserDefaults`. Returns `nil` on failure.
    @discardableResult
    func rotateServerNewsletterForwardingAddress() async -> String? {
        do {
            let alias = try await rotateServerNewsletterAlias()
            return alias.isUsableAuthoritativeAddress ? alias.address : nil
        } catch IntegrationsError.readerPodSignInRequired {
            clearCachedServerNewsletterForwardingAddress()
            return nil
        } catch {
            Self.newsletterAliasLogger.warning(
                "Failed to rotate server newsletter alias: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private func applyServerNewsletterAlias(_ alias: NewsletterAliasDTO, forUserID userID: String) {
        if alias.isUsableAuthoritativeAddress,
           let normalized = IntegrationsService.normalizedAuthoritativeForwardingAddress(alias.address) {
            let defaults = UserDefaults.standard
            defaults.set(normalized, forKey: Self.serverNewsletterAliasDefaultsKey)
            defaults.set(userID, forKey: Self.serverNewsletterAliasOwnerIDDefaultsKey)
            newsletterForwardingAddress = normalized
        } else {
            clearCachedServerNewsletterForwardingAddress()
        }
    }
}
