import Observation
import SwiftUI

/// Isolated high-frequency bottom pull / overscroll state for `ReaderBottomFloatingPills`.
///
/// Architecture Rule (Leaf-Only Observation):
/// `ArticleReaderView` updates this state inside scroll callbacks without reading any of its
/// properties in `body`. Only `ReaderBottomFloatingPills` observes it so 120Hz bottom-pull
/// overscroll never invalidates the parent `ArticleReaderView` or its `LazyVStack` paragraphs.
@MainActor
@Observable
final class ReaderBottomPillState {
    var isNearArticleEnd: Bool = false
    var bottomOverscroll: CGFloat = 0
    var isArmedForNextArticle: Bool = false

    func reset() {
        isNearArticleEnd = false
        bottomOverscroll = 0
        isArmedForNextArticle = false
    }
}

/// Bottom floating reader controls (`More like this` + continuous spring `Next` pill).
/// Note: Custom `ReaderFindBarView` was retired in ADR-0047 in favor of Apple's native
/// `UIFindInteraction` + custom `ReaderFindSession` (`ReaderNativeFindHost.swift`).
struct ReaderBottomFloatingPills: View {
    let state: ReaderBottomPillState
    let onMoreLikeThis: () -> Void
    let onNextArticle: () -> Void

    @State private var containerWidth: CGFloat = 0
    @State private var pillWidth: CGFloat = 0

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 16) {
                    pillsRow
                }
            } else {
                pillsRow
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: state.isArmedForNextArticle) { _, newValue in
            newValue
        }
    }

    private var pillsRow: some View {
        let isNearArticleEnd = state.isNearArticleEnd
        let bottomOverscroll = state.bottomOverscroll
        let isArmedForNextArticle = state.isArmedForNextArticle

        // Continuous 1:1 rubber-band progress (0 = bottom-left "More like this", 1 = dead center "Release for next")
        let linearProgress = min(max(bottomOverscroll / 84.0, 0), 1.0)
        let easedProgress = 1.0 - pow(1.0 - linearProgress, 2.0)
        let maxCenterOffset = max(0, (containerWidth - pillWidth) / 2.0 - 16.0)
        let horizontalOffset = isArmedForNextArticle ? maxCenterOffset : (maxCenterOffset * easedProgress)
        let liftScale = 1.0 + (0.04 * easedProgress)

        return HStack(spacing: 0) {
            if isNearArticleEnd || bottomOverscroll > 0 || isArmedForNextArticle {
                Button {
                    if isArmedForNextArticle {
                        onNextArticle()
                    } else {
                        onMoreLikeThis()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isArmedForNextArticle ? "arrow.down" : "square.stack")
                            .font(.subheadline.weight(.semibold))
                            .contentTransition(.symbolEffect(.replace))
                        Text(isArmedForNextArticle ? "Release for next" : "More like this")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, isArmedForNextArticle ? 20 : 16)
                    .frame(minHeight: 44)
                    .readerPodGlassCapsule()
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.width
                } action: { newWidth in
                    pillWidth = newWidth
                }
                .scaleEffect(liftScale)
                .offset(x: horizontalOffset)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(isArmedForNextArticle ? "Release for next article" : "More like this")
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .onGeometryChange(for: CGFloat.self) { geo in
            geo.size.width
        } action: { newWidth in
            containerWidth = newWidth
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isArmedForNextArticle)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isNearArticleEnd)
    }
}
