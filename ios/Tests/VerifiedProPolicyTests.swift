import Foundation
import Testing
@testable import ReaderPod

@Suite("ReaderPod Pro requires an exact verified App Store entitlement")
@MainActor
struct VerifiedProPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("An unrelated, unverified, out-of-environment or unsupported grant does not activate Pro")
    func exactEntitlementOnly() {
        func active(_ name: String = "pro", _ product: String = "app.readerpod.pro.annual",
                    verified: Bool = true, current: Bool = true, store: Bool = true) -> Bool {
            ReaderPodProPolicy.accepts(
                entitlement: name, product: product, verified: verified,
                activeInCurrentEnvironment: current, appStore: store,
                purchased: now.addingTimeInterval(-60), expires: now.addingTimeInterval(60), at: now
            )
        }
        #expect(active())
        #expect(active("pro", "app.readerpod.pro.monthly"))
        for name in ["", "pro ", "Pro", "another", "premium"] {
            #expect(!active(name))
        }
        for product in ["", "pro", "app.readerpod.pro", "app.readerpod.pro.weekly", "app.readerpod.pro.monthly "] {
            #expect(!active("pro", product))
        }
        #expect(!active(verified: false))
        #expect(!active(current: false))
        #expect(!active(store: false))
    }

    @Test("Open-ended, malformed, future and expired terms fail closed")
    func verifiedWindowOnly() {
        func allow(_ start: Date?, _ end: Date?) -> Bool {
            ReaderPodProPolicy.validTerm(product: ReaderPodProPolicy.monthly, purchased: start, expires: end, at: now)
        }
        let before = now.addingTimeInterval(-1)
        let after = now.addingTimeInterval(1)
        #expect(allow(now, after))
        #expect(!allow(before, now))
        #expect(!allow(before, before))
        #expect(!allow(after, after.addingTimeInterval(1)))
        #expect(!allow(nil, after))
        #expect(!allow(before, nil))
        #expect(!allow(Date(timeIntervalSince1970: 0), after))
        #expect(!allow(before, Date(timeIntervalSince1970: .infinity)))
    }

    @Test("The displayed billing period and the selected product must match")
    func productPeriods() {
        func available(_ id: String, yearly: Bool, months: Int, price: String = "display price", details: String = "display details") -> Bool {
            ReaderPodProPolicy.matchesPlan(product: id, yearly: yearly, months: months, localizedPrice: price, details: details)
        }
        #expect(available(ReaderPodProPolicy.monthly, yearly: false, months: 1))
        #expect(available(ReaderPodProPolicy.annual, yearly: true, months: 12))
        #expect(!available(ReaderPodProPolicy.monthly, yearly: true, months: 12))
        #expect(!available(ReaderPodProPolicy.annual, yearly: true, months: 1))
        #expect(!available(ReaderPodProPolicy.monthly, yearly: false, months: 1, price: ""))
        #expect(!available(ReaderPodProPolicy.monthly, yearly: false, months: 1, details: " "))
        #expect(!available("unrelated", yearly: false, months: 1))
    }
}
