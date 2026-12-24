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

/// Native iOS center `.alert` modifier for quick-adding a copied web link.
///
/// Flow (strictly ordered):
/// 1. Fast zero-permission pre-filter (`hasURLs` or `detectPatterns([.probableWebURL])`) so normal
///    text never triggers a paste check.
/// 2. Read & strictly validate the actual clipboard URL FIRST (triggering iOS's native `Allow Paste`
///    sheet before any in-app dialog). Multi-line text, code/CSS snippets, and prose containing
///    tokens like `.me` or `uv.y` are rejected silently.
/// 3. ONLY when a verified `http(s)` web URL is confirmed (and not already in the library),
///    present the native alert displaying the actual website host and URL.
public struct ClipboardLinkPromptModifier: ViewModifier {
    private static let changeCountKey = "readerpod.clipboard.lastHandledChangeCount"
    private static let autoPromptEnabledKey = "readerpod.clipboard.autoPromptEnabled"

    @Bindable var store: ReaderPodAppStore

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Self.autoPromptEnabledKey) private var isAutoPromptEnabled: Bool = true

    @State private var isPromptVisible: Bool = false
    @State private var pendingChangeCount: Int = 0
    @State private var pendingURL: URL?
    @State private var isCheckingClipboard: Bool = false

    public static func markInternalCopyHandled() {
        #if canImport(UIKit)
        let current = UIPasteboard.general.changeCount
        if current > 0 {
            UserDefaults.standard.set(current, forKey: Self.changeCountKey)
        }
        #endif
    }

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public func body(content: Content) -> some View {
        content
            .alert(alertTitle, isPresented: $isPromptVisible, presenting: pendingURL) { url in
                Button("Not Now", role: .cancel) {
                    dismissPrompt()
                }
                Button("Add") {
                    acceptClipboardLink(url)
                }
            } message: { url in
                Text(Self.formattedPromptMessage(for: url))
            }
            .task {
                await checkClipboardForVerifiedWebURL()
            }
            .onChange(of: store.isPresentingSaveLinkSheet) { _, isPresenting in
                if isPresenting {
                    isPromptVisible = false
                    pendingURL = nil
                }
            }
            .onChange(of: store.activeReaderDepth) { _, depth in
                if depth > 0 {
                    isPromptVisible = false
                    pendingURL = nil
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else { return }
                Task {
                    await checkClipboardForVerifiedWebURL()
                }
            }
    }

    private var alertTitle: String {
        if let host = pendingURL?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression),
           !host.isEmpty {
            return "Add link from \(host)?"
        }
        return "Add copied link to Queue?"
    }

    private static func formattedPromptMessage(for url: URL) -> String {
        let raw = url.absoluteString
        if raw.count <= 140 {
            return raw
        }
        return String(raw.prefix(137)) + "…"
    }

    @MainActor
    private func checkClipboardForVerifiedWebURL() async {
        #if canImport(UIKit)
        guard !isCheckingClipboard else { return }
        isCheckingClipboard = true
        defer { isCheckingClipboard = false }

        guard isAutoPromptEnabled, !store.isPresentingSaveLinkSheet, store.activeReaderDepth == 0 else {
            isPromptVisible = false
            pendingURL = nil
            return
        }
        let currentCount = UIPasteboard.general.changeCount
        let lastHandled = UserDefaults.standard.integer(forKey: Self.changeCountKey)
        guard currentCount > 0, currentCount != lastHandled else {
            return
        }

        // Step 1: Fast zero-permission pre-filter so plain non-URL text never triggers Allow Paste.
        let mightContainURL: Bool
        if UIPasteboard.general.hasURLs {
            mightContainURL = true
        } else {
            guard let detected = await ClipboardPatternDetector.detectProbableWebURL() else {
                return
            }
            mightContainURL = detected
        }

        guard !Task.isCancelled, isAutoPromptEnabled, !store.isPresentingSaveLinkSheet, store.activeReaderDepth == 0 else {
            isPromptVisible = false
            pendingURL = nil
            return
        }

        guard mightContainURL else {
            UserDefaults.standard.set(currentCount, forKey: Self.changeCountKey)
            isPromptVisible = false
            pendingURL = nil
            return
        }

        // Step 2: Read & strictly validate the real clipboard content FIRST (triggers iOS Allow Paste).
        // Mark this changeCount handled regardless of outcome so prose/code never re-prompts.
        UserDefaults.standard.set(currentCount, forKey: Self.changeCountKey)
        guard let validURL = Self.extractStrictClipboardWebURL() else {
            isPromptVisible = false
            pendingURL = nil
            return
        }

        // Skip if already saved in the user's library.
        guard !store.items.contains(where: {
            $0.canonicalURL.caseInsensitiveCompare(validURL.absoluteString) == .orderedSame
        }) else {
            isPromptVisible = false
            pendingURL = nil
            return
        }

        // Step 3: Present native alert with the verified website host & URL.
        pendingChangeCount = currentCount
        pendingURL = validURL
        isPromptVisible = true
        #endif
    }

    @MainActor
    private func acceptClipboardLink(_ validURL: URL) {
        markCurrentClipboardHandled()
        isPromptVisible = false
        pendingURL = nil

        guard !store.items.contains(where: {
            $0.canonicalURL.caseInsensitiveCompare(validURL.absoluteString) == .orderedSame
        }) else { return }

        _ = store.saveURL(validURL.absoluteString, savedVia: .manual)
    }

    #if canImport(UIKit)
    @MainActor
    private static func extractStrictClipboardWebURL() -> URL? {
        if let pasteboardURL = UIPasteboard.general.url,
           isValidArticleWebURL(pasteboardURL) {
            return pasteboardURL
        }
        guard let rawString = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawString.isEmpty,
              rawString.count <= 2048,
              !rawString.contains(where: \.isWhitespace) else {
            return nil
        }
        // Require explicit http:// or https:// scheme so CSS/code tokens like ".me" or "uv.y"
        // are NEVER misclassified as web links.
        let lower = rawString.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://"),
              let parsed = URL(string: rawString),
              isValidArticleWebURL(parsed) else {
            return nil
        }
        return parsed
    }

    private static func isValidArticleWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix(".") else {
            return false
        }
        let labels = host.split(separator: ".")
        guard labels.count >= 2,
              labels.allSatisfy({ !$0.isEmpty }),
              let tld = labels.last,
              tld.count >= 2,
              tld.allSatisfy(\.isLetter) else {
            return false
        }
        return true
    }
    #endif

    @MainActor
    private func dismissPrompt() {
        markCurrentClipboardHandled()
        isPromptVisible = false
        pendingURL = nil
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

public extension View {
    func clipboardLinkPrompt(store: ReaderPodAppStore) -> some View {
        modifier(ClipboardLinkPromptModifier(store: store))
    }
}
