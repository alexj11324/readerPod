import ReaderPodCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import SafariServices
import UIKit
#endif

// MARK: - Author Detail View (Figma `03C_author_detail`)

public struct AuthorDetailView: View {
    public let authorName: String
    @Bindable var store: ReaderPodAppStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var notificationsEnabled: Bool = false
    @State private var toastMessage: String? = nil
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var isPresentingNotificationDeniedAlert: Bool = false
    @State private var isPresentingMailFallbackAlert: Bool = false

    public init(authorName: String, store: ReaderPodAppStore) {
        self.authorName = authorName
        self.store = store
    }

    private var authorEssays: [DiscoverCardItem] {
        ArticleEditorialMetadata.authorEssays(for: authorName)
    }

    private var primaryDomain: String {
        if let essayDomain = authorEssays.first?.sourceDomain, !essayDomain.isEmpty {
            return essayDomain
        }
        if let libraryDomain = store.items.first(where: {
            $0.authorsDisplay.caseInsensitiveCompare(authorName) == .orderedSame
        })?.sourceDomain, !libraryDomain.isEmpty {
            return libraryDomain
        }
        return ""
    }

    private var normalizedDomain: String {
        primaryDomain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private var notificationDefaultsKey: String {
        let domainKey = normalizedDomain.isEmpty
            ? authorName.lowercased().replacingOccurrences(of: " ", with: "-")
            : normalizedDomain
        return "readerpod.notifications.feed.\(domainKey)"
    }

    private var resolvedFeedURL: String {
        if !normalizedDomain.isEmpty {
            return "https://\(normalizedDomain)/feed"
        }
        if let firstURLString = authorEssays.first?.canonicalURL,
           let url = URL(string: firstURLString),
           let host = url.host?.lowercased(), !host.isEmpty {
            return "https://\(host)/feed"
        }
        let slug = authorName
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return "https://\(slug.isEmpty ? "getreaderpod.app" : "\(slug).substack.com")/feed"
    }

    private var existingSubscription: FeedSubscriptionItem? {
        store.subscriptions.first { sub in
            let subDomain = sub.siteDomain
                .replacingOccurrences(of: "www.", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !normalizedDomain.isEmpty && subDomain == normalizedDomain {
                return true
            }
            if sub.feedURL.caseInsensitiveCompare(resolvedFeedURL) == .orderedSame {
                return true
            }
            return sub.title.caseInsensitiveCompare(authorName) == .orderedSame
        }
    }

    private var isFollowing: Bool {
        existingSubscription != nil
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    // Centered Rounded-Square Author / Publication Avatar
                    SourceFaviconView(
                        domain: primaryDomain,
                        fallbackTitle: authorName,
                        size: 82,
                        cornerRadius: 22
                    )
                    .padding(.top, 12)

                    Text(authorName)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)

                    Button {
                        toggleFollow()
                    } label: {
                        Text(isFollowing ? "Following" : "Follow")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isFollowing ? Color.black : Color.primary)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                            .readerPodGlassCapsule(prominent: isFollowing)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 12)

                    // Author's Essays List
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(authorEssays) { essay in
                            Button {
                                pushedArticle = store.saveDiscoverCard(essay)
                            } label: {
                                HStack(alignment: .top, spacing: 14) {
                                    SourceFaviconView(
                                        domain: essay.sourceDomain,
                                        fallbackTitle: essay.sourceName,
                                        size: 44,
                                        cornerRadius: 10
                                    )

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(essay.title)
                                            .font(.headline.weight(.bold))
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)

                                        Text(essay.summary)
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                            .multilineTextAlignment(.leading)

                                        Text("\(essay.sourceName) · \(essay.readingTimeMinutes) min")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.top, 2)
                                    }

                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 40)
                }
            }

            if let toastMessage {
                DiscoverDarkToastBar(message: toastMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationBarBackButtonHidden(true)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
        .onAppear {
            notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)
        }
        .alert("Notifications Disabled", isPresented: $isPresentingNotificationDeniedAlert) {
            #if canImport(UIKit)
            Button("Open Settings") {
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    openURL(settingsURL)
                }
            }
            #endif
            Button("OK", role: .cancel) {}
        } message: {
            Text("Enable notifications for ReaderPod in Settings to get alerts when \(authorName) publishes.")
        }
        .alert("Mail Unavailable", isPresented: $isPresentingMailFallbackAlert) {
            Button("Copy Email") {
                #if canImport(UIKit)
                UIPasteboard.general.string = "support@getreaderpod.app"
                #endif
                showToast("Copied support@getreaderpod.app")
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Please email support@getreaderpod.app to report an issue with \(authorName).")
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("Back")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        toggleFollow()
                    } label: {
                        Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "person.badge.minus" : "person.badge.plus")
                    }

                    Button {
                        toggleNotifications()
                    } label: {
                        Label(
                            notificationsEnabled ? "Turn off Notifications" : "Get Notifications",
                            systemImage: notificationsEnabled ? "bell.slash" : "bell"
                        )
                    }

                    Divider()

                    Button {
                        reportAuthorIssue()
                    } label: {
                        Label("Report issue", systemImage: "exclamationmark.bubble")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("Author options")
            }
        }
    }

    private func toggleFollow() {
        withAnimation(.snappy) {
            if let existing = existingSubscription {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                notificationsEnabled = false
                UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                showToast("Unfollowed \(authorName)")
            } else if store.subscribeFeed(urlString: resolvedFeedURL, title: authorName) {
                showToast("Following \(authorName)")
            }
        }
    }

    private func toggleNotifications() {
        if notificationsEnabled {
            notificationsEnabled = false
            UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
            showToast("Notifications turned off")
            return
        }

        Task { @MainActor in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                if granted {
                    if !isFollowing {
                        _ = store.subscribeFeed(urlString: resolvedFeedURL, title: authorName)
                    }
                    notificationsEnabled = true
                    UserDefaults.standard.set(true, forKey: notificationDefaultsKey)
                    showToast("Notifications turned on")
                } else {
                    notificationsEnabled = false
                    UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                    isPresentingNotificationDeniedAlert = true
                }
            } catch {
                notificationsEnabled = false
                UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                isPresentingNotificationDeniedAlert = true
            }
        }
    }

    private func reportAuthorIssue() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@getreaderpod.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ReaderPod Author Issue: \(authorName)"),
            URLQueryItem(name: "body", value: "Author: \(authorName)\nDomain: \(normalizedDomain)\n\nDescribe the issue:\n")
        ]
        guard let mailURL = components.url else {
            isPresentingMailFallbackAlert = true
            return
        }
        openURL(mailURL) { accepted in
            if !accepted {
                isPresentingMailFallbackAlert = true
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.snappy) {
            toastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            if toastMessage == message {
                withAnimation(.snappy) {
                    toastMessage = nil
                }
            }
        }
    }
}

