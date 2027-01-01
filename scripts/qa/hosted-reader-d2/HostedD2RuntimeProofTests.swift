import Foundation
import UIKit
import SwiftUI
import ReaderPodCore
@testable import ReaderPod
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
    /// Synthetic typed server decisions feed the actual shipping SwiftUI
    /// alert modifier. No account, purchase, provider, or synthesis request.
    func testAudioAdmissionNativeAlertsActualChinese() throws {
        #if targetEnvironment(simulator)
        XCTAssertEqual(UIDevice.current.userInterfaceIdiom, .pad)
        XCTAssertEqual(Bundle.main.preferredLocalizations.first, "zh-Hans")
        XCTAssertEqual(UIApplication.shared.preferredContentSizeCategory, .accessibilityExtraLarge)
        let isolated = ["CLERK_PUBLISHABLE_KEY", "REVENUECAT_PUBLIC_API_KEY", "POSTHOG_PROJECT_TOKEN", "API_BASE_URL"]
            .allSatisfy { (Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "").isEmpty }
        guard isolated, LiveServicesManager.productReadLease == nil,
              LiveServicesManager.apiBaseURL.scheme == "readerpod-unconfigured" else {
            XCTFail("Native audio QA requires an isolated, unconfigured product host.")
            return
        }
        let database = try ReaderPodDatabase.inMemory()
        let oldStore = ReaderPodAppStore.current
        let store = ReaderPodAppStore(database: database, seedItems: [], apiBaseURL: nil,
                                      overrideOnboardingCompleted: true)
        ReaderPodAppStore.current = store
        defer { ReaderPodAppStore.current = oldStore }
        XCTAssertNil(store.subscriptionVerification)
        XCTAssertFalse(store.isConfirmedFree)
        XCTAssertFalse(store.hasStandardTTSAccess)

        func frontier(_ current: QuotaEffectiveTier, _ recommended: SubscriptionTier?) -> AudioPlaybackFailure {
            .admission(.quotaExceeded(currentTier: current, recommendedUpgradeTier: recommended,
                resetAt: nil, retryAfterSeconds: nil, code: "FRONTIER_TTS_DURATION_EXCEEDED", serverMessage: nil))
        }
        let cases: [(String, AudioPlaybackFailure, String, Set<String>)] = [
            ("sign-in", .signInRequired(reauthenticate: true), "需要登录", ["登录", "取消"]),
            ("membership-pending", .membershipChecking, "正在验证会员状态", ["重试", "取消"]),
            ("membership-unavailable", .membershipCheckUnavailable, "暂时无法验证会员状态", ["重试", "取消"]),
            ("opaque-refusal", .voiceRequestDeclined, "音色请求被拒绝", ["取消"]),
            ("free-standard", .admission(.tierRequired(requiredTier: .plus, currentTier: .free,
                  code: "STANDARD_TTS_REQUIRES_PLUS", serverMessage: nil)),
                  "AI 语音朗读需要 ReaderPod Plus 或 Pro。升级至 Plus 享不限量标准 AI 语音，或升级至 Pro 享前沿 AI 语音。", ["升级", "取消"]),
            ("plus-frontier", .admission(.tierRequired(requiredTier: .pro, currentTier: .plus,
                  code: "FRONTIER_TTS_REQUIRES_PRO", serverMessage: nil)),
                  "此音色需要 ReaderPod Pro。请升级至 Pro，或改选标准 AI 语音。", ["升级", "取消"]),
            ("trial-frontier", frontier(.trial, .pro), "试用 Frontier 音色额度已用完", ["升级", "取消"]),
            ("pro-frontier", frontier(.pro, nil), "本月 Frontier 音色额度已用完", ["取消"])
        ]
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let oldWindow = scene.windows.first(where: \.isKeyWindow)
        let controller = AudioPlayerController()
        var chooseCount = 0
        var upgradeCount = 0
        let root = UIHostingController(rootView: Color(uiColor: .systemBackground).audioPlaybackFailureAlert(
            controller: controller, onChooseVoice: { chooseCount += 1 }, onUpgrade: { _ in upgradeCount += 1 }))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            controller.dismissPlaybackAlert()
            window.isHidden = true
            window.rootViewController = nil
            oldWindow?.makeKey()
            controller.stop()
        }
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(root.traitCollection.userInterfaceStyle, .dark)

        func displayedAlert(in viewController: UIViewController) -> UIAlertController? {
            if let presented = viewController.presentedViewController {
                if let alert = presented as? UIAlertController { return alert }
                if let alert = displayedAlert(in: presented) { return alert }
            }
            for child in viewController.children {
                if let alert = displayedAlert(in: child) { return alert }
            }
            return nil
        }
        func awaitCondition(_ condition: () -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            while ProcessInfo.processInfo.systemUptime < deadline {
                if condition() { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            return condition()
        }
        for (name, failure, message, actions) in cases {
            XCTAssertEqual(failure.message, message, "Shipping copy must resolve actual Simplified Chinese.")
            controller.presentedPlaybackAlert = failure
            guard awaitCondition({ displayedAlert(in: root)?.viewIfLoaded?.window != nil }),
                  let alert = displayedAlert(in: root) else {
                XCTFail("Shipping audio modifier did not present a real native alert: \(name)")
                return
            }
            XCTAssertEqual(alert.title, failure.alertTitle)
            XCTAssertEqual(alert.message, message)
            XCTAssertEqual(Set(alert.actions.compactMap(\.title)), actions)
            XCTAssertEqual(alert.actions.count, actions.count)
            XCTAssertFalse(alert.actions.contains { $0.title == "选择标准音色" },
                           "Unverified local account must not present a Standard action.")
            // Draw the actual presented native alert hierarchy, not a mock view.
            let format = UIGraphicsImageRendererFormat()
            format.scale = scene.screen.scale
            let screenshot = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let png = try XCTUnwrap(screenshot.pngData())
            XCTAssertGreaterThan(png.count, 12_000)
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "AudioAdmissionActualNativeAlert-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
            print("AudioAdmissionNativeAlertReceipt: \(name) title=\(alert.title ?? "") message=\(message) actions=\(actions.sorted().joined(separator: ","))")
            controller.dismissPlaybackAlert()
            guard awaitCondition({ displayedAlert(in: root) == nil }) else {
                XCTFail("Previous native alert failed to dismiss: \(name)")
                return
            }
        }
        XCTAssertEqual(chooseCount, 0)
        XCTAssertEqual(upgradeCount, 0)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.isBuffering)
        XCTAssertNil(LiveServicesManager.productReadLease)
        #else
        XCTFail("This QA task must never execute on physical hardware.")
        #endif
    }

}
