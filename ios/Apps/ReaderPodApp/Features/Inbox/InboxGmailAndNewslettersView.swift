import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Sync Your Newsletters Dark Mosaic Screen (Figma 32:4527)

struct SyncNewslettersView: View {
    let onConnectGmail: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.08, green: 0.08, blue: 0.09)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 60)

                // Publisher Icon Mosaic matching Figma 32:4527
                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        brandMosaicTile(assetName: "BrandWSJ", size: 80, cornerRadius: 20)

                        brandMosaicTile(assetName: "BrandEconomist", size: 66, cornerRadius: 16)
                            .offset(y: 6)
                    }

                    HStack(spacing: 14) {
                        brandMosaicTile(assetName: "BrandNYT", size: 80, cornerRadius: 20)

                        // Central Gmail Hero Tile
                        brandMosaicTile(assetName: "BrandGmail", size: 106, cornerRadius: 24)

                        brandMosaicTile(assetName: "BrandSubstack", size: 80, cornerRadius: 20)
                    }

                    HStack(spacing: 14) {
                        brandMosaicTile(assetName: "BrandNewYorker", size: 64, cornerRadius: 16)
                            .offset(y: -8)

                        brandMosaicTile(assetName: "BrandAtlantic", size: 80, cornerRadius: 20)

                        brandMosaicTile(assetName: "BrandBloomberg", size: 64, cornerRadius: 16)
                            .offset(y: -6)
                    }
                }
                .padding(.horizontal, 24)

                Spacer()

                VStack(spacing: 12) {
                    Text("Sync your newsletters")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)

                    Text("Import your newsletters with our\nsecure Gmail integration")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 32)

                Button(action: onConnectGmail) {
                    Text("Connect Gmail")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .readerPodGlassCapsule(prominent: true)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .readerPodGlassCircle()
            }
            .buttonStyle(.plain)
            .padding(.leading, 16)
            .padding(.top, 12)
            .accessibilityLabel("Back")
        }
        .preferredColorScheme(.dark)
    }

    private func brandMosaicTile(
        assetName: String,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        Image(assetName)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
    }
}

struct GmailBrandIcon: View {
    let size: CGFloat

    var body: some View {
        Image("BrandGmail")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

// MARK: - Manage Gmail Sync Sheet (Figma 32:4584 – 32:5165)

struct ManageGmailSyncView: View {
    @Bindable var store: ReaderPodAppStore
    let startsSyncing: Bool
    let onDisconnected: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var syncProgress: Double
    @State private var identifiedCount: Int
    @State private var isShowingDisconnectAlert: Bool = false

    struct GmailSender: Identifiable {
        let id: String
        let name: String
        let email: String
        let feedURL: String
    }

    static let defaultSenders: [GmailSender] = [
        GmailSender(id: "gm-1", name: "Stratechery", email: "email@stratechery.com", feedURL: "https://stratechery.com/feed/"),
        GmailSender(id: "gm-2", name: "SemiAnalysis", email: "semianalysis@substack.com", feedURL: "https://semianalysis.com/feed"),
        GmailSender(id: "gm-3", name: "Works in Progress", email: "editors@worksinprogress.co", feedURL: "https://worksinprogress.co/feed/"),
        GmailSender(id: "gm-4", name: "Simon Willison's Newsletter", email: "simon@simonwillison.net", feedURL: "https://simonwillison.net/atom/everything/"),
        GmailSender(id: "gm-5", name: "Ben Evans", email: "list@ben-evans.com", feedURL: "https://www.ben-evans.com/benedictevans?format=rss"),
        GmailSender(id: "gm-6", name: "Import AI", email: "jack@importai.net", feedURL: "https://importai.substack.com/feed"),
        GmailSender(id: "gm-7", name: "Substack Reads", email: "no-reply@substack.com", feedURL: "https://read.substack.com/feed"),
        GmailSender(id: "gm-8", name: "The Diff", email: "byrne@thediff.co", feedURL: "https://www.thediff.co/feed"),
        GmailSender(id: "gm-9", name: "Pragmatic Engineer", email: "gergely@pragmaticengineer.com", feedURL: "https://newsletter.pragmaticengineer.com/feed"),
        GmailSender(id: "gm-10", name: "Asimov Press", email: "press@asimov.com", feedURL: "https://press.asimov.com/feed")
    ]

    private var senders: [GmailSender] { Self.defaultSenders }

    init(store: ReaderPodAppStore, startsSyncing: Bool = false, onDisconnected: @escaping () -> Void) {
        self.store = store
        self.startsSyncing = startsSyncing
        self.onDisconnected = onDisconnected
        _syncProgress = State(initialValue: startsSyncing ? 0.0 : 1.0)
        _identifiedCount = State(initialValue: startsSyncing ? 0 : Self.defaultSenders.count)
    }

    private func matchingSubscription(for sender: GmailSender) -> FeedSubscriptionItem? {
        store.subscriptions.first {
            $0.feedURL.caseInsensitiveCompare(sender.feedURL) == .orderedSame
                || $0.title.caseInsensitiveCompare(sender.name) == .orderedSame
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var visibleSenders: [GmailSender] {
        if syncProgress >= 1.0 { return senders }
        return Array(senders.prefix(identifiedCount))
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 16) {
                syncStatusCard

                LazyVStack(spacing: 14) {
                    ForEach(visibleSenders) { sender in
                        let isFollowed = matchingSubscription(for: sender) != nil
                        HStack(spacing: 12) {
                            SourceFaviconView(
                                domain: sender.feedURL,
                                fallbackTitle: sender.name,
                                size: 44,
                                cornerRadius: 10
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(sender.name)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(sender.email)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            Button {
                                toggleFollow(sender)
                            } label: {
                                Text(isFollowed ? "Following" : "Follow")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(isFollowed ? Color.primary : Color.blue)
                                    .padding(.horizontal, 16)
                                    .frame(height: 36)
                                    .readerPodGlassCapsule(prominent: !isFollowed)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(surfaceBackground.ignoresSafeArea())
        .navigationTitle("Manage Gmail Sync")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("Back")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        isShowingDisconnectAlert = true
                    } label: {
                        Label("Disconnect Gmail", systemImage: "xmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("Gmail sync options")
            }
        }
        .alert("Disconnect Gmail?", isPresented: $isShowingDisconnectAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) {
                dismiss()
                onDisconnected()
            }
        } message: {
            Text("Your Gmail newsletters will no longer sync to ReaderPod.")
        }
        .task {
            guard startsSyncing else { return }
            try? await Task.sleep(for: .milliseconds(550))
            withAnimation(.easeInOut(duration: 0.45)) {
                syncProgress = 0.62
                identifiedCount = 7
            }
            try? await Task.sleep(for: .milliseconds(1100))
            withAnimation(.easeInOut(duration: 0.45)) {
                syncProgress = 1.0
                identifiedCount = senders.count
            }
        }
    }

    private var syncStatusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if syncProgress < 1.0 {
                HStack(spacing: 10) {
                    GmailBrandIcon(size: 22)
                    Text("Gmail is syncing...")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.12))
                            .frame(height: 7)
                        Capsule()
                            .fill(Color.primary)
                            .frame(width: max(8, proxy.size.width * syncProgress), height: 7)
                    }
                }
                .frame(height: 7)

                Text("\(identifiedCount) newsletters identified")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Gmail sync complete")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(red: 0.87, green: 0.27, blue: 0.34))
                            .frame(width: 40, height: 40)
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    Text("\(senders.count) newsletters")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 10, y: 3)
    }

    private func toggleFollow(_ sender: GmailSender) {
        if let existing = matchingSubscription(for: sender) {
            store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
        } else {
            _ = store.subscribeFeed(urlString: sender.feedURL, title: sender.name)
        }
    }
}

// MARK: - Forward Newsletters Sheet (Figma 32:5343)

struct ForwardNewslettersView: View {
    let forwardingAddress: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var copiedAddress: Bool = false
    @State private var isShowingInstructions: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // Top visual half
            ZStack(alignment: .topLeading) {
                ReaderPodPalette.surfaceBackground(for: colorScheme)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .readerPodGlassCircle()
                }
                .buttonStyle(.plain)
                .padding(.leading, 16)
                .padding(.top, 16)
                .accessibilityLabel("Back")

                VStack {
                    Spacer()
                    ZStack {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color(red: 0.30, green: 0.54, blue: 0.43))
                            .frame(width: 88, height: 88)
                            .shadow(color: Color(red: 0.30, green: 0.54, blue: 0.43).opacity(0.28), radius: 14, y: 6)

                        Image(systemName: "envelope.arrow.triangle.branch")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)

            // Bottom card half
            VStack(alignment: .leading, spacing: 14) {
                Text("Forward newsletters to your ReaderPod email")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("It takes about five minutes to set up forwarding rules")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                VStack(spacing: 10) {
                    Text(copiedAddress ? "Copied to clipboard!" : "Tap to copy your ReaderPod email")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.blue)

                    Button {
                        UIPasteboard.general.string = forwardingAddress
                        withAnimation(.easeInOut(duration: 0.2)) {
                            copiedAddress = true
                        }
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.0))
                            withAnimation(.easeInOut(duration: 0.2)) {
                                copiedAddress = false
                            }
                        }
                    } label: {
                        Text(forwardingAddress)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.blue.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(
                                        Color.blue.opacity(0.65),
                                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 6)

                Text("Follow the instructions from your desktop")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 6)

                Button {
                    isShowingInstructions = true
                } label: {
                    Text("View instructions")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .readerPodGlassCapsule(prominent: true)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 24)
            .background(
                (colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground))
                    .ignoresSafeArea(edges: .bottom)
            )
        }
        .sheet(isPresented: $isShowingInstructions) {
            NavigationStack {
                List {
                    Section("1. Copy Your Address") {
                        Text(forwardingAddress)
                            .font(.subheadline.monospaced())
                            .textSelection(.enabled)
                    }
                    Section("2. Add a Forwarding Filter") {
                        Text("In Gmail, Fastmail, or iCloud Mail settings on desktop, create a rule that forwards incoming newsletters to your ReaderPod address.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Section("3. Read Calmly in Inbox") {
                        Text("Every forwarded issue arrives cleanly formatted in your ReaderPod Inbox, ready for Queue triage, translation, or AI audio.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Forwarding Setup")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { isShowingInstructions = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }
}

#Preview {
    NavigationStack {
        InboxListView(store: ReaderPodAppStore.previewStore())
    }
}
