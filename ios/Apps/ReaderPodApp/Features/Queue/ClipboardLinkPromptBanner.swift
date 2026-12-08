import OSLog
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
private enum ClipboardPatternDetector {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "ClipboardLinkPrompt")

    nonisolated static func detectProbableWebURL() async -> Bool? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
            UIPasteboard.general.detectPatterns(for: [\.probableWebURL]) { result in
                switch result {
                case .success(let detected):
                    continuation.resume(returning: detected.contains(\.probableWebURL))
                case .failure(let error):
                    Self.logger.debug("Clipboard URL pattern check skipped: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
#endif

/// Privacy-first clipboard URL quick-add prompt.
///
/// Uses `UIPasteboard.general.detectPatterns(for: [.probableWebURL])` on foreground activation
/// so iOS NEVER shows an unsolicited system paste permission alert. Reading the URL only happens
/// when the user explicitly taps the native SwiftUI `PasteButton(payloadType: URL.self)`.
public struct ClipboardLinkPromptBanner: View {
    private static let changeCountKey = "readerpod.clipboard.lastHandledChangeCount"
    private static let autoPromptEnabledKey = "readerpod.clipboard.autoPromptEnabled"

    @Bindable var store: ReaderPodAppStore

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(Self.autoPromptEnabledKey) private var isAutoPromptEnabled: Bool = true

    @State private var isPromptVisible: Bool = false
    @State private var pendingChangeCount: Int = 0

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        Group {
            if isPromptVisible {
                bannerCard
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: isPromptVisible)
        .task {
            await checkClipboardForProbableURL()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            Task {
                await checkClipboardForProbableURL()
            }
        }
    }

    private var bannerCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                    .frame(width: 36, height: 36)
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Add copied link to Queue?")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("Detected a web link on your clipboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            PasteButton(payloadType: URL.self) { urls in
                handlePastedURLs(urls)
            }
            .labelStyle(.titleAndIcon)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(.primary)

            Button {
                dismissPrompt()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, -10)
            .accessibilityLabel("Not Now")
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                    lineWidth: 0.5
                )
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08),
            radius: 12,
            x: 0,
            y: 4
        )
        .accessibilityElement(children: .contain)
    }

    @MainActor
    private func checkClipboardForProbableURL() async {
        #if canImport(UIKit)
        guard isAutoPromptEnabled else {
            isPromptVisible = false
            return
        }
        let currentCount = UIPasteboard.general.changeCount
        let lastHandled = UserDefaults.standard.integer(forKey: Self.changeCountKey)
        guard currentCount > 0, currentCount != lastHandled else {
            return
        }

        if let hasProbableWebURL = await ClipboardPatternDetector.detectProbableWebURL() {
            if hasProbableWebURL {
                pendingChangeCount = currentCount
                isPromptVisible = true
            } else {
                UserDefaults.standard.set(currentCount, forKey: Self.changeCountKey)
                isPromptVisible = false
            }
        }
        #endif
    }

    @MainActor
    private func handlePastedURLs(_ urls: [URL]) {
        markCurrentClipboardHandled()
        isPromptVisible = false

        guard let validURL = urls.first(where: { url in
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host,
                  !host.isEmpty else {
                return false
            }
            return true
        }) else {
            store.bannerMessage = "Clipboard does not contain a valid web link."
            return
        }

        if let saved = store.saveURL(validURL.absoluteString, savedVia: .manual) {
            if saved.item.accessState == .paywallPreview
                || LiveWebArticleExtractor.isNonAllowlistedPaywallURL(validURL) {
                store.pendingPaywallNoticeItem = saved.item
            }
        }
    }

    @MainActor
    private func dismissPrompt() {
        markCurrentClipboardHandled()
        isPromptVisible = false
    }

    @MainActor
    private func markCurrentClipboardHandled() {
        #if canImport(UIKit)
        let current = max(pendingChangeCount, UIPasteboard.general.changeCount)
        if current > 0 {
            UserDefaults.standard.set(current, forKey: Self.changeCountKey)
        }
        #endif
    }
}
