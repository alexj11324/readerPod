import SwiftUI

/// Layout-stable remote image primitive enforced by `scripts/ios-architecture-guard.sh`.
///
/// Guarantees zero layout shift during loading and prevents decoded images from overflowing
/// parent bounds by anchoring geometry to an explicit `height` or `aspectRatio` before
/// rendering `AsyncImage` inside a clipped `Color.clear.overlay`.
public struct FixedAspectImage<Placeholder: View, Failure: View>: View {
    private let url: URL?
    private let fixedHeight: CGFloat?
    private let aspectRatioValue: CGFloat?
    private let cornerRadius: CGFloat
    private let contentMode: ContentMode
    private let placeholder: () -> Placeholder
    private let failure: () -> Failure

    public init(
        url: URL?,
        height: CGFloat,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fixedHeight = height
        self.aspectRatioValue = nil
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.placeholder = placeholder
        self.failure = failure
    }

    public init(
        url: URL?,
        aspectRatio: CGFloat,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fixedHeight = nil
        self.aspectRatioValue = aspectRatio
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.placeholder = placeholder
        self.failure = failure
    }

    /// Fills a caller-provided fixed `.frame(...)` without allowing the decoded image's intrinsic
    /// size to expand or overflow parent bounds.
    public init(
        url: URL?,
        fillsParentFrame: Bool,
        cornerRadius: CGFloat = 0,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fixedHeight = nil
        self.aspectRatioValue = nil
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.placeholder = placeholder
        self.failure = failure
    }

    public var body: some View {
        geometryContainer
            .overlay {
                if let url {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: contentMode)
                                .transition(.opacity.animation(.easeIn(duration: 0.18)))
                        case .failure:
                            failure()
                        case .empty:
                            placeholder()
                        @unknown default:
                            placeholder()
                        }
                    }
                } else {
                    failure()
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    @ViewBuilder
    private var geometryContainer: some View {
        if let fixedHeight {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: fixedHeight)
        } else if let aspectRatioValue {
            Color.clear
                .aspectRatio(aspectRatioValue, contentMode: .fit)
        } else {
            Color.clear
        }
    }
}
