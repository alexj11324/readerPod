import Foundation
import RevenueCat

/// One catalog for the subscription page, transaction observer, restore, and purchase.
/// These are ReaderPod's two auto-renewable App Store products. Verify the existing
/// "pro" RevenueCat mapping against both IDs before a build leaves release validation.
enum ReaderPodProPolicy {
    static let entitlementID = "pro"
    static let annual = "app.readerpod.pro.annual"
    static let monthly = "app.readerpod.pro.monthly"

    enum Failure: Error { case unverified }

    static func validTerm(
        product: String, purchased: Date?, expires: Date?, at now: Date
    ) -> Bool {
        guard product == annual || product == monthly, let purchased, let expires,
              purchased.timeIntervalSince1970.isFinite, purchased.timeIntervalSince1970 > 0,
              expires.timeIntervalSince1970.isFinite else { return false }
        return purchased <= now && now < expires
    }

    static func accepts(
        entitlement: String, product: String, verified: Bool, activeInCurrentEnvironment: Bool,
        appStore: Bool, purchased: Date?, expires: Date?, at now: Date
    ) -> Bool {
        entitlement == entitlementID && verified && activeInCurrentEnvironment && appStore
            && validTerm(product: product, purchased: purchased, expires: expires, at: now)
    }

    /// Distinguish a failed/missing verification from a confirmed absence of Pro.
    static func entitlement(in info: CustomerInfo, at now: Date = Date()) throws -> EntitlementInfo? {
        switch info.entitlements.verification {
        case .verified, .verifiedOnDevice: break
        default: throw Failure.unverified
        }
        guard let candidate = info.entitlements.all[entitlementID] else { return nil }
        guard candidate.isActiveInCurrentEnvironment else { return nil }
        guard accepts(
            entitlement: candidate.identifier, product: candidate.productIdentifier,
            verified: true, activeInCurrentEnvironment: candidate.isActiveInCurrentEnvironment,
            appStore: candidate.store == .appStore, purchased: candidate.latestPurchaseDate,
            expires: candidate.expirationDate, at: now
        ) else { throw Failure.unverified }
        return candidate
    }

    static func matchesPlan(
        product: String, yearly: Bool, months: Int, localizedPrice: String, details: String
    ) -> Bool {
        product == (yearly ? annual : monthly)
            && months == (yearly ? 12 : 1)
            && !localizedPrice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A package alias alone does not prove which product is being offered.
    static func canOffer(_ package: Package) -> Bool {
        let yearly: Bool
        switch package.packageType {
        case .annual: yearly = true
        case .monthly: yearly = false
        default: return false
        }
        let product = package.storeProduct
        guard let period = product.subscriptionPeriod, product.price > 0,
              product.productType == .autoRenewableSubscription else { return false }
        let months: Int
        switch period.unit {
        case .year where period.value == 1: months = 12
        case .month: months = period.value
        default: return false
        }
        return matchesPlan(
            product: product.productIdentifier, yearly: yearly, months: months,
            localizedPrice: product.localizedPriceString, details: product.localizedDescription
        )
    }
}
