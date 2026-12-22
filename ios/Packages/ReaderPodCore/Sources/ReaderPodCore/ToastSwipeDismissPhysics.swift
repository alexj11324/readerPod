import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pure gesture physics for native swipe-down-to-dismiss bottom toast banners.
///
/// Design targets:
/// - **1:1 finger tracking** downward so the toast feels physically attached to the thumb.
/// - **Physical rubber-band resistance** upward (smooth sublinear curve capped at `-14pt`)
///   so accidental upward movement feels taut rather than stuck or detached.
/// - **Horizontal swipe rejection** when movement is primarily horizontal and has not
///   committed downward, preventing hijacking of horizontal list/carousel gestures.
/// - **Distance OR velocity-projected dismissal**: deliberate drag (`>= 28pt`) or quick
///   downward flick (`predictedEnd >= 64pt`) dismisses effortlessly with velocity carry-through.
public enum ToastSwipeDismissPhysics: Sendable {
    public static let dismissDistanceThreshold: Double = 28.0
    public static let dismissPredictedEndThreshold: Double = 64.0
    public static let maxUpwardRubberBandOffset: Double = 14.0
    public static let horizontalRejectRatio: Double = 1.5
    public static let horizontalRejectMaxDownward: Double = 12.0
    public static let dismissExitOffset: Double = 120.0
    public static let minDragOpacity: Double = 0.35
    public static let minDragScale: Double = 0.96

    public static func isPrimarilyHorizontal(width: Double, height: Double) -> Bool {
        guard width.isFinite, height.isFinite else { return false }
        return abs(width) > abs(height) * horizontalRejectRatio && height <= horizontalRejectMaxDownward
    }

    public static func verticalOffset(width: Double, height: Double) -> Double {
        guard width.isFinite, height.isFinite else { return 0 }
        if isPrimarilyHorizontal(width: width, height: height) {
            return 0
        }
        if height >= 0 {
            return height
        }
        let resisted = log1p(abs(height) / maxUpwardRubberBandOffset) * 6.0
        return -min(maxUpwardRubberBandOffset, resisted)
    }

    #if canImport(CoreGraphics)
    public static func verticalOffset(for translation: CGSize) -> Double {
        verticalOffset(width: Double(translation.width), height: Double(translation.height))
    }
    #endif

    public static func shouldDismiss(
        translationHeight: Double,
        predictedEndHeight: Double
    ) -> Bool {
        guard translationHeight.isFinite, predictedEndHeight.isFinite else { return false }
        return translationHeight >= dismissDistanceThreshold
            || predictedEndHeight >= dismissPredictedEndThreshold
    }

    public static func dragOpacity(for offsetY: Double) -> Double {
        guard offsetY.isFinite, offsetY > 0 else { return 1.0 }
        return max(minDragOpacity, 1.0 - offsetY / 160.0)
    }

    public static func dragScale(for offsetY: Double) -> Double {
        guard offsetY.isFinite, offsetY > 0 else { return 1.0 }
        return max(minDragScale, 1.0 - offsetY / 1200.0)
    }

    /// Initial velocity (in units/sec) for SwiftUI's `.interpolatingSpring` so downward
    /// flicks carry momentum cleanly off-screen without stalling.
    public static func dismissVelocity(
        translationHeight: Double,
        predictedEndHeight: Double
    ) -> Double {
        guard translationHeight.isFinite, predictedEndHeight.isFinite else { return 0 }
        let projectedDelta = max(0, predictedEndHeight - translationHeight)
        let remaining = max(24.0, dismissExitOffset - max(0, translationHeight))
        let estimatedPointsPerSecond = projectedDelta * 3.5
        let normalized = estimatedPointsPerSecond / remaining
        return min(18.0, max(0.0, normalized))
    }
}
