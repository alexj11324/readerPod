import ReaderPodCore
import SwiftUI

/// Explicit 4-Class leading media descriptor for article rows across Inbox, Queue, Search, and Notebook.
public enum EntityRowImageDescriptor: Equatable, Sendable {
    case articleArtwork(URL)
    case writerPortrait(authorID: String?, authorName: String, domain: String, avatarURL: URL?)
    case newsletterSender(senderName: String, domain: String, iconURL: URL?)
    case publisherLogo(domain: String, title: String)
}

/// Strict 4-Class renderer dispatching each article/source row to its exact semantic image class.
public struct EntityLeadingArtworkView: View {
    public let descriptor: EntityRowImageDescriptor
    public let artworkRefererURL: URL?
    public let allowPersonalSiteIconFallback: Bool
    public let size: CGFloat
    public let cornerRadius: CGFloat
    @Environment(\.redactionReasons) private var redactionReasons

    public init(
        descriptor: EntityRowImageDescriptor,
        artworkRefererURL: URL? = nil,
        allowPersonalSiteIconFallback: Bool = false,
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10
    ) {
        self.descriptor = descriptor
        self.artworkRefererURL = artworkRefererURL
        self.allowPersonalSiteIconFallback = allowPersonalSiteIconFallback
        self.size = size
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        if redactionReasons.contains(.placeholder) {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color.primary.opacity(0.08))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            artwork
        }
    }

    @ViewBuilder
    private var artwork: some View {
        switch descriptor {
        case .articleArtwork(let url):
            SourceFaviconView(
                domain: "",
                fallbackTitle: "",
                artworkURL: url,
                artworkRefererURL: artworkRefererURL,
                size: size,
                cornerRadius: cornerRadius,
                isCircular: false
            )
        case .writerPortrait(let authorID, let authorName, let domain, let avatarURL):
            AuthorPortraitAvatarView(
                authorName: authorName,
                domain: domain,
                avatarURL: avatarURL,
                authorID: authorID,
                allowPersonalSiteIconFallback: allowPersonalSiteIconFallback,
                size: size,
                cornerRadius: size / 2,
                isCircular: true
            )
        case .newsletterSender(let senderName, let domain, let iconURL):
            NewsletterSenderBadgeView(
                senderName: senderName,
                domain: domain,
                iconURL: iconURL,
                size: size,
                cornerRadius: cornerRadius
            )
        case .publisherLogo(let domain, let title):
            SourceFaviconView(
                domain: domain,
                fallbackTitle: title,
                artworkURL: nil,
                size: size,
                cornerRadius: cornerRadius,
                isCircular: false,
                preferSiteIconOnly: true
            )
        }
    }
}


struct PlayingArticleThumbnail: View {
    let item: LibraryItemViewModel
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        Group {
            if let imageURL = ArticleEditorialMetadata.heroImageURL(for: item) {
                FixedAspectImage(
                    url: imageURL,
                    refererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                    fillsParentFrame: true,
                    cornerRadius: cornerRadius, contentMode: .fill,
                    placeholder: { Color.secondary.opacity(0.12) },
                    failure: { publicationMark }
                )
            } else {
                publicationMark
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var publicationMark: some View {
        SourceFaviconView(
            domain: item.sourceDomain, fallbackTitle: item.sourceDomain,
            size: size, cornerRadius: cornerRadius
        )
    }
}

/// Source marks use the publisher's own favicon without calling a public favicon service.
struct LibrarySourceIcon: View {
    let source: LibrarySource
    let size: CGFloat
    @State private var resolution: Resolution?

    private struct Resolution {
        let domain: String
        let image: UIImage?
    }

    private var bundledAsset: String? {
        SourceFaviconView.bundledBrandAssetName(for: source.domain)
    }

    var body: some View {
        Group {
            if let bundledAsset {
                Image(bundledAsset).resizable().scaledToFit()
            } else if let icon = RemoteImageCache.shared.cachedPublisherIcon(for: source.domain)
                        ?? (resolution?.domain == source.domain ? resolution?.image : nil) {
                Image(uiImage: icon).resizable().scaledToFit()
            } else if resolution?.domain == source.domain {
                Image(systemName: "globe").resizable().scaledToFit()
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            } else {
                RoundedRectangle(cornerRadius: size / 4)
                    .fill(Color.primary.opacity(0.08))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size / 4))
        .accessibilityHidden(true)
        .task(id: source.domain) {
            guard bundledAsset == nil else { return }
            let domain = source.domain
            let image = await PublisherFaviconLoader.shared.image(for: domain)
            guard !Task.isCancelled else { return }
            resolution = Resolution(domain: domain, image: image)
        }
    }
}
