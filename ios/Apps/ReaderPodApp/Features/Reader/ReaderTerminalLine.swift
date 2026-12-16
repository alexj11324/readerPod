import Foundation
import ReaderPodCore
import SwiftUI

extension ContentBlock {
    var representsReadingText: Bool {
        !["image", "cover", "video", "heading"].contains(blockType) &&
            !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension ReaderEndScrollSnapshot {
    static func measure(_ geo: ScrollGeometry) -> Self {
        let minOffsetY = -geo.contentInsets.top
        let maxOffsetY = max(minOffsetY, geo.contentSize.height + geo.contentInsets.bottom - geo.containerSize.height)
        let scrollRange = max(0, maxOffsetY - minOffsetY)
        let scrollProgress = scrollRange > 80 ? (geo.contentOffset.y - minOffsetY) / scrollRange : 1.0
        let isNearEnd = geo.contentSize.height > 0 && scrollProgress >= 0.90
        let overscroll = max(0, geo.contentOffset.y - maxOffsetY)
        return ReaderEndScrollSnapshot(
            isNearEnd: isNearEnd,
            overscroll: (overscroll * 2).rounded() / 2,
            isScrolledPastTop: (geo.contentOffset.y - minOffsetY) >= 48,
            viewportHeight: (geo.containerSize.height / 10).rounded() * 10,
            progressBand: scrollProgress.isFinite ? Int((min(1, max(0, scrollProgress)) * 100).rounded()) : 0,
            fits: geo.containerSize.height > 0 && geo.contentSize.height > 0 && scrollRange <= 80
        )
    }
}

/// Only the final prose block reports. Measure its lower edge rather than
/// requiring a whole paragraph to fit on a large-type or split-view screen.
struct ReaderTerminalLine: ViewModifier {
    let isLast: Bool
    let covered: CGFloat
    let report: (Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isLast {
            let inset = covered
            content.onGeometryChange(for: Bool.self) { geometry in
                guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                let end = geometry.size.height
                return end.isFinite && end > 0 && end > viewport.minY &&
                    end <= viewport.maxY - inset
            } action: { report($0) }
        } else {
            content
        }
    }
}
