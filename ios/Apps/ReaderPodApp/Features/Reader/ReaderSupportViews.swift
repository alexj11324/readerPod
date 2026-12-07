import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import SafariServices
import UIKit
#endif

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
        case .partialExtraction: return .orange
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
        case .unsupportedFormat: return "Unsupported Format"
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
            store: ReaderPodAppStore.previewStore()
        )
    }
}
