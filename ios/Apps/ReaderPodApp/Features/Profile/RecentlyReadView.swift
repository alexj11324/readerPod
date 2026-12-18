import ReaderPodCore
import SwiftUI

/// This is a path back to a reader, not a second Queue.
struct RecentlyReadView: View {
    private struct Destination: Hashable {
        let scope: String
        let id: String
        let articleID: String
    }

    let store: ReaderPodAppStore
    @State private var confirmingClear = false
    private var history: RecentlyReadHistory { store.readHistory }

    var body: some View {
        Group {
            if let error = history.errorMessage {
                ContentUnavailableView {
                    Label("Reading History Unavailable", systemImage: "clock.badge.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { history.reload() }
                }
            } else if history.entries.isEmpty {
                ContentUnavailableView {
                    Label("No Recent Articles", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text("Articles you read on this device appear here, even if you don’t save them.")
                }
                .accessibilityIdentifier("recentlyRead.empty")
            } else {
                List(history.entries) { visit in
                    NavigationLink(value: Destination(scope: visit.scope, id: visit.id, articleID: visit.articleID)) {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(visit.title)
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(subtitle(for: visit))
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                    .accessibilityIdentifier("recentlyRead.article")
                    .swipeActions {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            store.dismissUndo()
                            history.replace([visit])
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Recently Read")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Destination.self) { route in
            if history.scope == route.scope,
               let visit = history.entries.first(where: { $0.matches(id: route.id, articleID: route.articleID) }),
               let item = store.itemForRecentRead(visit) {
                ArticleReaderView(item: item, store: store)
            } else {
                ContentUnavailableView("Article Unavailable", systemImage: "doc")
            }
        }
        .toolbar {
            if !history.entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear") { confirmingClear = true }
                        .accessibilityIdentifier("recentlyRead.clear")
                        .confirmationDialog(
                            "Clear reading history on this device?",
                            isPresented: $confirmingClear, titleVisibility: .visible
                        ) {
                            Button("Clear History", role: .destructive) {
                                store.dismissUndo()
                                history.clear()
                            }
                            .accessibilityIdentifier("recentlyRead.confirmClear")
                        } message: {
                            Text("Saved articles and reading progress won’t change. These articles may appear in Discover again.")
                        }
                }
            }
        }
    }

    private func subtitle(for visit: LocalRecentRead) -> String {
        let when = Date(timeIntervalSince1970: visit.readAt).formatted(date: .abbreviated, time: .shortened)
        return visit.sourceDomain.isEmpty ? when : "\(visit.sourceDomain) · \(when)"
    }
}
