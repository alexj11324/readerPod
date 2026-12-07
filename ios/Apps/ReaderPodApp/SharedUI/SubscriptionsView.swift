import SwiftUI

/// Figma 04B · Following, Feeds & Writers:
/// Clean Following list with colorful writer/publication monograms, search bar,
/// "Discover Writers" / "Popular on ReaderPod" section with one-tap Follow / Following pills,
/// and a clean Feed Detail sheet.
public struct SubscriptionsView: View {
    @Bindable var store: ReaderPodAppStore

    @State private var searchText: String = ""
    @State private var isShowingAddFeedSheet: Bool = false
    @State private var selectedFeedForDetail: FeedDetailTarget?
    @State private var pendingUnsubscribe: FeedSubscriptionItem?
    @State private var toastMessage: String?

    private let popularWriters: [SuggestedWriter] = [
        SuggestedWriter(
            id: "writer-pg",
            name: "Paul Graham",
            domain: "paulgraham.com",
            feedURL: "https://paulgraham.com/rss.html",
            tagline: "Essays on startups, programming, and independent thinking.",
            recentTitles: ["How to Do Great Work", "The Right Kind of Stubborn", "Superlinear Returns"]
        ),
        SuggestedWriter(
            id: "writer-stratechery",
            name: "Stratechery",
            domain: "stratechery.com",
            feedURL: "https://stratechery.com/feed/",
            tagline: "Ben Thompson on the business, strategy, and impact of technology.",
            recentTitles: ["Aggregation Theory Revisited", "The End of the Beginning", "Platforms and Publishers"]
        ),
        SuggestedWriter(
            id: "writer-wip",
            name: "Works in Progress",
            domain: "worksinprogress.co",
            feedURL: "https://worksinprogress.co/feed/",
            tagline: "Illustrated essays on new and underrated ideas to improve the world.",
            recentTitles: ["The Making of Modern Cities", "How Print Changed Science", "Energy and Abundance"]
        ),
        SuggestedWriter(
            id: "writer-inkandswitch",
            name: "Ink & Switch",
            domain: "inkandswitch.com",
            feedURL: "https://inkandswitch.com/index.xml",
            tagline: "Independent research lab exploring tools for thought and local-first software.",
            recentTitles: ["Local-First Software", "Embargo & Malleable Tools", "Potluck: Dynamic Documents"]
        ),
        SuggestedWriter(
            id: "writer-craigmod",
            name: "Craig Mod",
            domain: "craigmod.com",
            feedURL: "https://craigmod.com/essays/index.xml",
            tagline: "Walking, books, photography, and quiet software design from Japan.",
            recentTitles: ["Fast Software, the Best Software", "Kissa by Kissa", "Subcompact Publishing"]
        )
    ]

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var filteredFollowing: [FeedSubscriptionItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.subscriptions }
        return store.subscriptions.filter { sub in
            sub.title.lowercased().contains(query)
                || sub.siteDomain.lowercased().contains(query)
                || sub.feedURL.lowercased().contains(query)
        }
    }

    private var filteredPopularWriters: [SuggestedWriter] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return popularWriters }
        return popularWriters.filter { writer in
            writer.name.lowercased().contains(query)
                || writer.domain.lowercased().contains(query)
                || writer.tagline.lowercased().contains(query)
        }
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            List {
                // Following Section
                Section {
                    if filteredFollowing.isEmpty {
                        VStack(spacing: 8) {
                            Text(searchText.isEmpty ? "No feeds followed yet" : "No matching feeds")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(searchText.isEmpty ? "Follow writers below or add any RSS feed to receive new essays in your Inbox." : "Try a different name or add a new feed URL.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    } else {
                        ForEach(filteredFollowing) { subscription in
                            Button {
                                selectedFeedForDetail = .subscription(subscription)
                            } label: {
                                FollowingFeedRow(subscription: subscription)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingUnsubscribe = subscription
                                } label: {
                                    Label("Unfollow", systemImage: "minus.circle")
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Following")
                        Spacer()
                        Text("\(store.subscriptions.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                // Discover Writers / Popular on ReaderPod Section
                if !filteredPopularWriters.isEmpty {
                    Section("Discover Writers · Popular on ReaderPod") {
                        ForEach(filteredPopularWriters) { writer in
                            let existingSub = matchingSubscription(for: writer)
                            HStack(spacing: 12) {
                                Button {
                                    if let existingSub {
                                        selectedFeedForDetail = .subscription(existingSub)
                                    } else {
                                        selectedFeedForDetail = .suggested(writer)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        WriterMonogramBadge(title: writer.name, domain: writer.domain)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(writer.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text(writer.tagline)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Spacer(minLength: 8)

                                Button {
                                    if let existingSub {
                                        pendingUnsubscribe = existingSub
                                    } else {
                                        if store.subscribeFeed(urlString: writer.feedURL, title: writer.name) {
                                            showToast("Following \(writer.name)")
                                        }
                                    }
                                } label: {
                                    Text(existingSub != nil ? "Following" : "Follow")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(existingSub != nil ? Color.primary : Color(.systemBackground))
                                        .padding(.horizontal, 14)
                                        .frame(height: 30)
                                        .background(
                                            existingSub != nil ? Color(.tertiarySystemFill) : Color.primary,
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchText, prompt: "Search writers, feeds, or URLs")

            if let toastMessage {
                Text(toastMessage)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.86), in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Following")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isShowingAddFeedSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("Add Feed")
            }
        }
        .sheet(isPresented: $isShowingAddFeedSheet) {
            AddFeedSheet(store: store) { addedName in
                showToast("Following \(addedName)")
            }
        }
        .sheet(item: $selectedFeedForDetail) { target in
            FeedDetailSheet(
                store: store,
                target: target,
                isFollowing: isFollowing(target),
                onFollow: { name, url in
                    if store.subscribeFeed(urlString: url, title: name) {
                        showToast("Following \(name)")
                    }
                },
                onRequestUnfollow: { sub in
                    selectedFeedForDetail = nil
                    pendingUnsubscribe = sub
                }
            )
        }
        .confirmationDialog(
            "Unfollow \(pendingUnsubscribe?.title ?? "Feed")?",
            isPresented: Binding(
                get: { pendingUnsubscribe != nil },
                set: { if !$0 { pendingUnsubscribe = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let sub = pendingUnsubscribe {
                Button("Unfollow (Keep Inbox Items)", role: .destructive) {
                    store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                    showToast("Unfollowed \(sub.title)")
                    pendingUnsubscribe = nil
                }
                Button("Unfollow & Clear Unread Inbox", role: .destructive) {
                    store.unsubscribeFeed(sub.id, clearUnreadInbox: true)
                    showToast("Unfollowed \(sub.title)")
                    pendingUnsubscribe = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingUnsubscribe = nil
            }
        } message: {
            Text("Articles already saved to your Queue, Archive, or with highlights are always preserved.")
        }
    }

    private func matchingSubscription(for writer: SuggestedWriter) -> FeedSubscriptionItem? {
        store.subscriptions.first { sub in
            sub.siteDomain.caseInsensitiveCompare(writer.domain) == .orderedSame
                || sub.title.caseInsensitiveCompare(writer.name) == .orderedSame
                || sub.feedURL.caseInsensitiveCompare(writer.feedURL) == .orderedSame
        }
    }

    private func isFollowing(_ target: FeedDetailTarget) -> Bool {
        switch target {
        case .subscription(let sub):
            return store.subscriptions.contains(where: { $0.id == sub.id })
        case .suggested(let writer):
            return matchingSubscription(for: writer) != nil
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastMessage == message {
                    toastMessage = nil
                }
            }
        }
    }
}

// MARK: - Supporting Models & Row Views

private struct SuggestedWriter: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let domain: String
    let feedURL: String
    let tagline: String
    let recentTitles: [String]
}

private enum FeedDetailTarget: Identifiable, Hashable, Sendable {
    case subscription(FeedSubscriptionItem)
    case suggested(SuggestedWriter)

    var id: String {
        switch self {
        case .subscription(let sub): return "sub-\(sub.id)"
        case .suggested(let writer): return "writer-\(writer.id)"
        }
    }

    var title: String {
        switch self {
        case .subscription(let sub): return sub.title
        case .suggested(let writer): return writer.name
        }
    }

    var domain: String {
        switch self {
        case .subscription(let sub): return sub.siteDomain
        case .suggested(let writer): return writer.domain
        }
    }

    var feedURL: String {
        switch self {
        case .subscription(let sub): return sub.feedURL
        case .suggested(let writer): return writer.feedURL
        }
    }

    var tagline: String {
        switch self {
        case .subscription: return "New essays and issues delivered directly to your ReaderPod Inbox."
        case .suggested(let writer): return writer.tagline
        }
    }

    var recentTitles: [String] {
        switch self {
        case .subscription(let sub):
            return [
                "Latest issue from \(sub.title)",
                "Notes & long-form essays on \(sub.siteDomain)"
            ]
        case .suggested(let writer):
            return writer.recentTitles
        }
    }
}

private struct WriterMonogramBadge: View {
    let title: String
    let domain: String

    private static let palette: [Color] = [
        Color(red: 0.28, green: 0.44, blue: 0.88),
        Color(red: 0.78, green: 0.32, blue: 0.48),
        Color(red: 0.18, green: 0.56, blue: 0.48),
        Color(red: 0.82, green: 0.48, blue: 0.22),
        Color(red: 0.48, green: 0.34, blue: 0.82),
        Color(red: 0.24, green: 0.52, blue: 0.72)
    ]

    private var initials: String {
        let words = title.split(whereSeparator: { $0.isWhitespace })
        if words.count >= 2, let first = words[0].first, let second = words[1].first {
            return "\(first)\(second)".uppercased()
        }
        return String(title.prefix(2)).uppercased()
    }

    private var color: Color {
        let seed = (title + domain).unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Self.palette[abs(seed) % Self.palette.count]
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color.gradient)
                .frame(width: 40, height: 40)
            Text(initials)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
        }
        .accessibilityHidden(true)
    }
}

private struct FollowingFeedRow: View {
    let subscription: FeedSubscriptionItem

    var body: some View {
        HStack(spacing: 12) {
            WriterMonogramBadge(title: subscription.title, domain: subscription.siteDomain)

            VStack(alignment: .leading, spacing: 3) {
                Text(subscription.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                HStack(spacing: 6) {
                    Text(subscription.siteDomain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if subscription.status == .paused || subscription.status == .error {
                        Text("· Refresh paused")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer(minLength: 8)

            if subscription.unreadInboxCount > 0 {
                Text("\(subscription.unreadInboxCount)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Feed Detail Sheet

private struct FeedDetailSheet: View {
    @Bindable var store: ReaderPodAppStore
    let target: FeedDetailTarget
    let isFollowing: Bool
    let onFollow: (String, String) -> Void
    let onRequestUnfollow: (FeedSubscriptionItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var notifyOnNewPosts: Bool = true

    private var activeSubscription: FeedSubscriptionItem? {
        switch target {
        case .subscription(let sub):
            return store.subscriptions.first(where: { $0.id == sub.id }) ?? sub
        case .suggested(let writer):
            return store.subscriptions.first {
                $0.siteDomain.caseInsensitiveCompare(writer.domain) == .orderedSame
                    || $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 14) {
                        WriterMonogramBadge(title: target.title, domain: target.domain)
                            .scaleEffect(1.35)
                            .padding(.top, 8)

                        VStack(spacing: 4) {
                            Text(target.title)
                                .font(.title3.weight(.bold))
                            Text(target.domain)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }

                        Text(target.tagline)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)

                        Button {
                            if let sub = activeSubscription {
                                onRequestUnfollow(sub)
                            } else {
                                onFollow(target.title, target.feedURL)
                                dismiss()
                            }
                        } label: {
                            Text(isFollowing ? "Following" : "Follow")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isFollowing ? Color.primary : Color(.systemBackground))
                                .frame(minWidth: 140)
                                .frame(height: 40)
                                .background(
                                    isFollowing ? Color(.tertiarySystemFill) : Color.primary,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }

                if isFollowing {
                    Section("Delivery") {
                        Toggle("Notify for New Essays", isOn: $notifyOnNewPosts)
                    }
                }

                Section("Recent from \(target.title)") {
                    ForEach(target.recentTitles, id: \.self) { title in
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(title)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Feed Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Add Feed Sheet

private struct AddFeedSheet: View {
    @Bindable var store: ReaderPodAppStore
    let onSubscribed: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var feedURL: String = ""
    @State private var customTitle: String = ""
    @State private var validationError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("RSS or Atom Feed URL") {
                    TextField("https://example.com/feed.xml", text: $feedURL)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Optional Display Name", text: $customTitle)

                    if let validationError {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Add Feed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Follow") {
                        if store.subscribeFeed(urlString: feedURL, title: customTitle) {
                            let label = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            onSubscribed(label.isEmpty ? (URL(string: feedURL)?.host ?? "Feed") : label)
                            dismiss()
                        } else {
                            validationError = "Enter a valid http:// or https:// RSS or Atom feed URL."
                        }
                    }
                    .disabled(feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        SubscriptionsView(store: ReaderPodAppStore.previewStore())
    }
}
