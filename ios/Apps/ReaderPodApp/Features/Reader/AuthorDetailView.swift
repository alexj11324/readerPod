import ReaderPodCore
import SwiftUI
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
    @State private var isFollowing: Bool = false
    @State private var notificationsEnabled: Bool = false
    @State private var toastMessage: String? = nil
    @State private var pushedArticle: LibraryItemViewModel? = nil

    public init(authorName: String, store: ReaderPodAppStore) {
        self.authorName = authorName
        self.store = store
    }

    private var initials: String {
        let parts = authorName.split(separator: " ")
        let chars = parts.prefix(2).compactMap { $0.first.map(String.init) }.joined()
        return chars.isEmpty ? "A" : chars.uppercased()
    }

    private var authorEssays: [DiscoverCardItem] {
        ArticleEditorialMetadata.authorEssays(for: authorName)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    // Centered Rounded-Square Author Avatar
                    ZStack {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color(red: 0.36, green: 0.49, blue: 0.62).opacity(0.22))
                            .frame(width: 82, height: 82)
                        Text(initials)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(Color(red: 0.24, green: 0.38, blue: 0.54))
                    }
                    .padding(.top, 12)

                    Text(authorName)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)

                    Button {
                        withAnimation(.snappy) {
                            isFollowing.toggle()
                        }
                        if isFollowing {
                            showToast("Following \(authorName)")
                        } else {
                            notificationsEnabled = false
                            showToast("Unfollowed \(authorName)")
                        }
                    } label: {
                        Text(isFollowing ? "Following" : "Follow")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isFollowing ? Color(.systemBackground) : Color.primary)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 9)
                            .background(
                                isFollowing ? Color.primary : Color(.secondarySystemFill),
                                in: Capsule()
                            )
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
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color(.secondarySystemGroupedBackground))
                                            .frame(width: 44, height: 44)
                                        Text(String(essay.sourceName.prefix(1)).uppercased())
                                            .font(.system(.title3, design: .serif).weight(.bold))
                                            .foregroundStyle(Color(red: 0.78, green: 0.14, blue: 0.16))
                                    }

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
                        isFollowing.toggle()
                        if !isFollowing {
                            notificationsEnabled = false
                        }
                        showToast(isFollowing ? "Following \(authorName)" : "Unfollowed \(authorName)")
                    } label: {
                        Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "person.badge.minus" : "person.badge.plus")
                    }

                    Button {
                        notificationsEnabled.toggle()
                        if notificationsEnabled {
                            isFollowing = true
                        }
                        showToast(notificationsEnabled ? "Notifications turned on" : "Notifications turned off")
                    } label: {
                        Label(
                            notificationsEnabled ? "Turn off Notifications" : "Get Notifications",
                            systemImage: notificationsEnabled ? "bell.slash" : "bell"
                        )
                    }

                    Divider()

                    Button {
                        showToast("Report submitted")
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

    private func showToast(_ message: String) {
        withAnimation(.snappy) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if toastMessage == message {
                withAnimation(.snappy) {
                    toastMessage = nil
                }
            }
        }
    }
}

