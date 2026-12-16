import ReaderPodCore
import SwiftUI

struct RecentReadingList: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isSignedOut: Bool {
        !store.isAuthenticated && LiveServicesManager.currentUserID == nil && !AppleSessionBoundary.shared.locked
    }

    private func reload() async {
        guard !AppleSessionBoundary.shared.locked, !isSignedOut,
              let owner = store.signedReadingOwner else { return }
        await store.flushReading()
        guard !Task.isCancelled, !AppleSessionBoundary.shared.locked,
              !isSignedOut, owner == store.signedReadingOwner else { return }
        await store.reloadRecentReading()
    }

    private func retryOwner() async {
        guard !AppleSessionBoundary.shared.locked, !isSignedOut else { return }
        store.reconcileAuthenticationState()
        guard !Task.isCancelled, !AppleSessionBoundary.shared.locked, !isSignedOut else { return }
        if store.signedReadingOwner != nil {
            await reload()
        } else {
            NotificationCenter.default.post(
                name: Notification.Name("app.readerpod.presentSignIn"), object: nil,
                userInfo: ["reauthenticate": true]
            )
        }
    }

    var body: some View {
        List {
            if AppleSessionBoundary.shared.locked {
                Text("Sign in with the original account to unlock your library.")
            } else if isSignedOut {
                Section {
                    Button {
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    } label: {
                        Label("Sign In", systemImage: "person.crop.circle.badge.plus")
                    }
                    .accessibilityIdentifier("recentlyRead.signIn")
                } footer: {
                    Text("Sign in to see reading history across your devices.")
                }
            } else if store.signedReadingOwner == nil {
                Section {
                    Text("Your reading history isn’t available yet.")
                    Button("Try Again") { Task { await retryOwner() } }
                        .accessibilityIdentifier("recentlyRead.retryOwner")
                        .disabled(store.isLoadingRecentReading)
                }
            } else {
                if store.readingConfirmationNeeded {
                    Section {
                        Text("An older read change needs confirmation. Open the item in your library and choose Mark as Read or Mark as Unread again.")
                    }
                }
                if store.readingSyncPending {
                    Section {
                        Text("Some reading changes are waiting to sync.")
                        Button("Retry sync") { Task { await reload() } }
                    }
                }
                if let error = store.recentReadingError {
                    Text(error)
                    Button("Try again") { Task { await reload() } }
                } else if store.recentReadingRows.isEmpty && !store.isLoadingRecentReading {
                    Text("Articles you spend time reading will appear here, even if you don’t save them.")
                }
                ForEach(store.recentReadingRows) { row in
                    if let saved = store.recentItem(for: row) {
                        NavigationLink {
                            ReaderContentDestination(item: saved, store: store)
                        } label: {
                            label(saved.title, row: row, confirmedLink: store.isConfirmedLibraryLink(saved))
                        }
                    } else if row.libraryItemID == nil, let raw = row.canonicalURL,
                              let url = URL(string: raw), url.scheme?.lowercased() == "https",
                              url.host != nil, url.user == nil, url.password == nil {
                        Link(destination: url) {
                            label(row.title ?? url.host ?? "Open at publisher", row: row, atPublisher: true)
                        }
                    } else {
                        label(row.libraryItemID == nil ? "Article no longer available" : "Refresh Library to open",
                              row: row)
                            .foregroundStyle(.secondary)
                    }
                }
                if store.isLoadingRecentReading {
                    ProgressView("Updating reading history…")
                } else if store.hasMoreRecentReading {
                    Button("Show earlier reading") { Task { await store.reloadRecentReading(next: true) } }
                }
            }
        }
        .navigationTitle("Recently read")
        .task(id: store.readingEpoch) { await reload() }
        .refreshable { await reload() }
    }

    private func label(_ title: String, row: RecentReadEntry, atPublisher: Bool = false, confirmedLink: Bool = false) -> some View {
        let metadataLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))

        return VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)

            metadataLayout {
                Text(row.occurredAt, style: .date)
                Text(row.occurredAt, style: .time)
                if confirmedLink { Label("Link only", systemImage: "link") }
                if atPublisher { Label("Opens at publisher", systemImage: "arrow.up.right") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
