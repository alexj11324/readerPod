import Foundation
import UIKit
import XCTest

/// Supplemental test-only host proof. Never shipped or inserted into either PR.
@MainActor
final class HostedD2RuntimeProofTests: XCTestCase {
    func testActualIPadSimplifiedChineseAndAX3() {
        #if targetEnvironment(simulator)
        let idiom = UIDevice.current.userInterfaceIdiom
        let language = Bundle.main.preferredLocalizations.first
        let region = Locale.current.region?.identifier
        let size = UIApplication.shared.preferredContentSizeCategory
        let localized = String(localized: "You’re offline")
        XCTAssertEqual(idiom, .pad, "The actual native test host must be iPad, not a resized iPhone.")
        XCTAssertEqual(language, "zh-Hans", "The actual shipping resource lookup must use Simplified Chinese.")
        XCTAssertEqual(region, "CN", "The actual test locale must select the requested region.")
        XCTAssertEqual(localized, "当前离线", "The runtime resource lookup must not fall back to English.")
        XCTAssertEqual(size, .accessibilityExtraLarge, "The actual simulator must use AX3.")
        let receipt = "Host idiom=\(idiom.rawValue) iOS=\(UIDevice.current.systemVersion) " +
            "bundle=\(language ?? "missing") region=\(region ?? "missing") " +
            "contentSize=\(size.rawValue) localized=\(localized)"
        let attachment = XCTAttachment(string: receipt)
        attachment.name = "HostedD2ActualRuntimeIdentity"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("HostedD2ActualRuntimeIdentity: \(receipt)")
        #else
        XCTFail("This QA task must never execute on physical hardware.")
        #endif
    }
}
