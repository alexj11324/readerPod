import SwiftUI

/// RSS & Author Subscriptions management view with add-feed sheet,
/// non-blocking feed health warning badges, and safe unsubscribe preserving Queue/Archive.
public struct SubscriptionsView: View {
    @Bindable var store: ReaderPodAppStore

    @State private var isShowingAddFeedSheet: Bool = false
    @State private var pendingUnsubscribe: FeedSubscriptionItem?

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        Group {
            if store.subscriptions.isEmpty {
                ContentUnavailableView {
                    Label("No Subscriptions Yet", systemImage: "dot.radiowaves.up.forward")
                } description: {
                    Text("Subscribe to RSS or Atom feeds to receive new articles calmly in your Inbox.")
                } actions: {
                    Button("Add RSS Feed") {
                        isShowingAddFeedSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    ForEach(store.subscriptions) { subscription in
                        SubscriptionRowView(subscription: subscription)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingUnsubscribe = subscription
                                } label: {
                                    Label("Unsubscribe", systemImage: "minus.circle")
                                }
                            }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Subscriptions")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isShowingAddFeedSheet = true
                } label: {
                    Label("Add Feed", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $isShowingAddFeedSheet) {
            AddFeedSheet(store: store)
        }
        .confirmationDialog(
            "Unsubscribe from \(pendingUnsubscribe?.title ?? "Feed")?",
            isPresented: Binding(
                get: { pendingUnsubscribe != nil },
                set: { if !$0 { pendingUnsubscribe = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let sub = pendingUnsubscribe {
                Button("Unsubscribe (Keep Unread Inbox Items)", role: .destructive) {
                    store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                    pendingUnsubscribe = nil
                }
                Button("Unsubscribe & Clear Unread Inbox", role: .destructive) {
                    store.unsubscribeFeed(sub.id, clearUnreadInbox: true)
                    pendingUnsubscribe = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingUnsubscribe = nil
            }
        } message: {
            Text("Items already triaged to your Queue or Archive (or containing notes) are always preserved.")
        }
    }
}

private struct SubscriptionRowView: View {
    let subscription: FeedSubscriptionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(subscription.title)
                    .font(.headline)
                    .foregroundStyle(.primary)

                Spacer()

                statusBadge
            }

            Text(subscription.feedURL)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if subscription.status == .error, let errorCode = subscription.lastErrorCode {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("Feed health warning: \(errorCode) · \(subscription.consecutiveFailures) failed polls")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch subscription.status {
        case .active:
            Label("Healthy", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        case .paused:
            Label("Paused", systemImage: "pause.circle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        case .error:
            Label("Error", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
        }
    }
}

private struct AddFeedSheet: View {
    @Bindable var store: ReaderPodAppStore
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
                    Button("Subscribe") {
                        if store.subscribeFeed(urlString: feedURL, title: customTitle) {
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
        SubscriptionsView(store: ReaderPodAppStore())
    }
}
