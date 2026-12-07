import ReaderPodCore
import SafariServices
import SwiftUI

/// Clean vertical block reader (`ContentBlock` + `locatorID` scroll tracking),
/// explicit `AccessState` lock/warning banner, and `SFSafariViewController` fallback.
public struct ArticleReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @State private var isPresentingSafari: Bool = false
    @State private var activeLocatorID: String?

    public init(item: LibraryItemViewModel, store: ReaderPodAppStore) {
        self.item = item
        self.store = store
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    articleHeader

                    if item.accessState != .publicFull && item.accessState != .authorizedFull {
                        AccessStateBannerView(
                            accessState: item.accessState,
                            fallbackReason: item.fallbackReason,
                            onOpenOriginal: { isPresentingSafari = true }
                        )
                    }

                    if item.blocks.isEmpty {
                        ContentUnavailableView {
                            Label("Original Page Available", systemImage: "safari")
                        } description: {
                            Text("Structured text blocks could not be extracted for this page.")
                        } actions: {
                            Button("Open in Safari") {
                                isPresentingSafari = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 24)
                    } else {
                        ForEach(item.blocks) { block in
                            ContentBlockRowView(
                                block: block,
                                isActiveLocator: activeLocatorID == block.locatorID
                            )
                            .id(block.locatorID)
                            .onAppear {
                                updateProgress(for: block)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                if let savedLocator = item.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationTitle(item.sourceDomain)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    store.toggleFavorite(item.id)
                } label: {
                    Label(
                        item.isFavorite ? "Remove Favorite" : "Favorite",
                        systemImage: item.isFavorite ? "star.fill" : "star"
                    )
                }

                Button {
                    isPresentingSafari = true
                } label: {
                    Label("Open Original", systemImage: "safari")
                }

                Button {
                    store.moveItem(item.id, to: item.state == .archive ? .queue : .archive)
                } label: {
                    Label(
                        item.state == .archive ? "Move to Queue" : "Archive",
                        systemImage: item.state == .archive ? "books.vertical" : "archivebox"
                    )
                }
            }
        }
        .sheet(isPresented: $isPresentingSafari) {
            if let url = URL(string: item.canonicalURL) {
                SafariFallbackView(url: url)
                    .ignoresSafeArea()
            }
        }
    }

    private var articleHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(item.title)
                .font(.title.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 8) {
                Text(item.authorsDisplay)
                Text("·")
                    .accessibilityHidden(true)
                Text("\(item.estimatedMinutes) min read")
                if let activeLocatorID {
                    Text("·")
                        .accessibilityHidden(true)
                    Text(activeLocatorID)
                        .font(.caption2.monospaced())
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if !item.tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.tags, id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                }
            }

            Divider()
                .padding(.top, 4)
        }
    }

    private func updateProgress(for block: ContentBlock) {
        activeLocatorID = block.locatorID
        let total = max(item.blocks.count, 1)
        let ratio = Double(block.position + 1) / Double(total)
        if ratio > item.progressRatio {
            store.updateReadingProgress(itemID: item.id, locatorID: block.locatorID, ratio: ratio)
        }
    }
}

// MARK: - Structured ContentBlock Renderer

private struct ContentBlockRowView: View {
    let block: ContentBlock
    let isActiveLocator: Bool

    var body: some View {
        switch block.blockType {
        case "heading":
            Text(block.plainText)
                .font(headingFont(level: block.level ?? 2))
                .foregroundStyle(.primary)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)

        case "blockquote":
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.6))
                    .frame(width: 3)
                Text(block.plainText)
                    .font(.body.italic())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

        case "code":
            ScrollView(.horizontal, showsIndicators: false) {
                Text(block.plainText)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .padding(12)
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

        case "list_item":
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(block.plainText)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case "divider":
            Divider()
                .padding(.vertical, 6)

        case "image":
            VStack(alignment: .leading, spacing: 6) {
                if let mediaRef = block.mediaRef, let url = URL(string: mediaRef) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        case .failure:
                            Label("Image unavailable offline", systemImage: "photo")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        case .empty:
                            ProgressView()
                        @unknown default:
                            EmptyView()
                        }
                    }
                }
                if !block.plainText.isEmpty {
                    Text(block.plainText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        default:
            Text(block.plainText)
                .font(.body)
                .foregroundStyle(.primary)
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .leading) {
                    if isActiveLocator {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.35))
                            .frame(width: 2)
                            .offset(x: -10)
                    }
                }
        }
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.bold)
        case 2: return .title3.weight(.semibold)
        default: return .headline
        }
    }
}

// MARK: - Explicit Access State Lock / Warning Banner

public struct AccessStateBannerView: View {
    public let accessState: AccessState
    public let fallbackReason: String?
    public let onOpenOriginal: () -> Void

    public init(
        accessState: AccessState,
        fallbackReason: String? = nil,
        onOpenOriginal: @escaping () -> Void
    ) {
        self.accessState = accessState
        self.fallbackReason = fallbackReason
        self.onOpenOriginal = onOpenOriginal
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(tintColor)
                    .accessibilityHidden(true)

                Text(titleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Text(detailText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                onOpenOriginal()
            } label: {
                Label("Open Original in Safari", systemImage: "safari")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var iconName: String {
        switch accessState {
        case .paywallPreview: return "lock.fill"
        case .partialExtraction: return "exclamationmark.triangle.fill"
        case .fetchFailed: return "wifi.exclamationmark"
        case .unsupportedFormat: return "doc.questionmark"
        case .publicFull, .authorizedFull: return "checkmark.shield"
        }
    }

    private var tintColor: Color {
        switch accessState {
        case .paywallPreview: return .orange
        case .partialExtraction: return .yellow
        case .fetchFailed: return .red
        case .unsupportedFormat: return .secondary
        case .publicFull, .authorizedFull: return .green
        }
    }

    private var titleText: String {
        switch accessState {
        case .paywallPreview: return "Publisher Paywall — Preview Only"
        case .partialExtraction: return "Partial Extraction Detected"
        case .fetchFailed: return "Could Not Extract Full Text"
        case .unsupportedFormat: return "Format Not Yet Supported in P0"
        case .publicFull, .authorizedFull: return "Full Text Available"
        }
    }

    private var detailText: String {
        switch accessState {
        case .paywallPreview:
            return "ReaderPod respects publisher paywalls and never bypasses access controls. Open the original page in Safari to sign in with your own subscription."
        case .partialExtraction:
            return "The page returned incomplete content\(fallbackReason.map { " (\($0))" } ?? ""). View the original website in Safari for the full text."
        case .fetchFailed:
            return "Extraction failed\(fallbackReason.map { " (\($0))" } ?? ""). You can still read the original page directly in Safari."
        case .unsupportedFormat:
            return "PDF and EPUB imports arrive in a later milestone. Open the link directly in Safari."
        case .publicFull, .authorizedFull:
            return ""
        }
    }
}

// MARK: - SFSafariViewController Wrapper

public struct SafariFallbackView: UIViewControllerRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        let controller = SFSafariViewController(url: url, configuration: config)
        controller.dismissButtonStyle = .close
        return controller
    }

    public func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        ArticleReaderView(
            item: ReaderPodAppStore.sampleItems[0],
            store: ReaderPodAppStore()
        )
    }
}
