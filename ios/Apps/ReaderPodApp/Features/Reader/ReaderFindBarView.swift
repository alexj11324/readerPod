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
    static let nextArticleThreshold: CGFloat = 84
    var isNearArticleEnd: Bool = false
    var bottomOverscroll: CGFloat = 0
    var isArmedForNextArticle: Bool = false

    func reset() {
        isNearArticleEnd = false
        bottomOverscroll = 0
        isArmedForNextArticle = false
    }
}

/// Move the pill's anchor and its position together so a label change stays centered in one layout pass.
private struct ReaderPullPillLayout: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let fraction = progress / 2
        subviews.first?.place(
            at: CGPoint(x: bounds.minX + bounds.width * fraction, y: bounds.midY),
            anchor: UnitPoint(x: fraction, y: 0.5),
            proposal: ProposedViewSize(bounds.size)
        )
    }
}

/// Bottom floating reader controls (`More like this` + continuous spring `Next` pill).
/// Note: Custom `ReaderFindBarView` was retired in ADR-0047 in favor of Apple's native
/// `UIFindInteraction` + custom `ReaderFindSession` (`ReaderNativeFindHost.swift`).
struct ReaderBottomFloatingPills: View {
    let state: ReaderBottomPillState
    let onMoreLikeThis: () -> Void
    let onNextArticle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        let linearProgress = reduceMotion ? 0 : bottomOverscroll / ReaderBottomPillState.nextArticleThreshold
        let easedProgress = 1.0 - pow(1.0 - linearProgress, 2.0)
        let liftScale = 1.0 + (0.04 * easedProgress)

        return ReaderPullPillLayout(progress: easedProgress) {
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
                        Text(isArmedForNextArticle ? "Release for next" : "More like this")
                            .font(.subheadline.weight(.medium))
                    }
                    .contentTransition(.identity)
                    .transaction { $0.animation = nil }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, isArmedForNextArticle ? 20 : 16)
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(.readerPodGlassCapsule)
                .scaleEffect(liftScale)
                .transition(reduceMotion ? AnyTransition.identity : .move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(isArmedForNextArticle ? "Release for next article" : "More like this")
            }
        }
        .padding(.horizontal, 16)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: isNearArticleEnd)
    }
}
