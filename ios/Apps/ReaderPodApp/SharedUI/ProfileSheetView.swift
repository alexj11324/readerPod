import ReaderPodCore
import SwiftUI

/// Profile, Subscriptions, Pro membership, Archive, and Onboarding Replay sheet
/// presented from the top-right Liquid Glass person header button.
public struct ProfileSheetView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var erroredFeedCount: Int {
        store.subscriptions.filter { $0.status == .error }.count
    }

    private var archivedCount: Int {
        store.items.filter { $0.state == .archive }.count
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(0.14))
                                .frame(width: 48, height: 48)
                            Image(systemName: "person.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                        }
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("ReaderPod Member")
                                .font(.headline)
                            Text(store.isProEntitled ? "ReaderPod Pro Active" : "Free Plan · Offline GRDB Sync")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Membership") {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            store.isPresentingProPaywall = true
                        }
                    } label: {
                        Label {
                            HStack {
                                Text(store.isProEntitled ? "Manage ReaderPod Pro" : "Upgrade to ReaderPod Pro")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if store.isProEntitled {
                                    Text("Active")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.green)
                                }
                            }
                        } icon: {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.tint)
                        }
                    }
                }

                Section("Library & Feeds") {
                    NavigationLink {
                        SubscriptionsView(store: store)
                    } label: {
                        HStack {
                            Label("Subscriptions", systemImage: "dot.radiowaves.up.forward")
                            Spacer()
                            if erroredFeedCount > 0 {
                                Label("\(erroredFeedCount)", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                            } else {
                                Text("\(store.subscriptions.count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink {
                        ArchiveListView(store: store)
                    } label: {
                        HStack {
                            Label("Archive", systemImage: "archivebox")
                            Spacer()
                            Text("\(archivedCount)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Experience") {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            store.replayOnboarding()
                        }
                    } label: {
                        Label("Replay Onboarding", systemImage: "wand.and.sparkles")
                    }
                    .accessibilityHint("Opens the welcome screen with the procedural Bayer dithering Metal shader")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

#Preview {
    ProfileSheetView(store: ReaderPodAppStore.previewStore())
}
