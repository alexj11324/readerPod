import ReaderPodCore
import SwiftUI

/// Single canonical swipe-down-to-dismiss interaction modifier for all ReaderPod bottom dark toasts.
///
/// Uses `.simultaneousGesture(DragGesture(minimumDistance: 6, coordinateSpace: .local))` attached
/// outside `.offset(y:)` so:
/// - Inner action buttons (`Undo`, `View`, `xmark`) keep crisp zero-delay tap hit-testing.
/// - Downward drags track 1:1 with the finger with zero coordinate-space feedback jitter.
/// - Upward drags apply physical rubber-band resistance capped at `-14pt`.
/// - Deliberate downward drags (`>= 28pt`) or flicks (`predictedEnd >= 64pt`) dismiss with
///   velocity-carrying spring motion and a subtle haptic tick (honoring Reduce Motion).
/// - Short drags snap back smoothly and stay fully interruptible if grabbed mid-flight.
public struct ToastSwipeToDismissModifier: ViewModifier {
    private let isEnabled: Bool
    private let onDragChanged: ((Bool) -> Void)?
    private let onDismiss: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffsetY: CGFloat = 0
    @State private var isDragging: Bool = false
    @State private var hasTriggeredDismiss: Bool = false
    @State private var isDismissing: Bool = false
    @State private var isDisappeared: Bool = false
    @State private var dismissHapticToken: Int = 0

    public init(
        isEnabled: Bool = true,
        onDragChanged: ((Bool) -> Void)? = nil,
        onDismiss: (() -> Void)?
    ) {
        self.isEnabled = isEnabled
        self.onDragChanged = onDragChanged
        self.onDismiss = onDismiss
    }

    private var canSwipeDismiss: Bool {
        isEnabled && onDismiss != nil && !hasTriggeredDismiss
    }

    private var currentOpacity: Double {
        isDismissing ? 0 : ToastSwipeDismissPhysics.dragOpacity(for: Double(dragOffsetY))
    }

    private var currentScale: Double {
        isDismissing ? ToastSwipeDismissPhysics.minDragScale : ToastSwipeDismissPhysics.dragScale(for: Double(dragOffsetY))
    }

    public func body(content: Content) -> some View {
        content
            .scaleEffect(currentScale)
            .opacity(currentOpacity)
            .offset(y: (reduceMotion && isDismissing) ? 0 : dragOffsetY)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .local)
                    .onChanged { value in
                        handleDragChanged(value)
                    }
                    .onEnded { value in
                        handleDragEnded(value)
                    },
                isEnabled: canSwipeDismiss
            )
            .sensoryFeedback(
                .impact(weight: .light, intensity: 0.65),
                trigger: dismissHapticToken
            )
            .onAppear {
                isDisappeared = false
            }
            .onDisappear {
                isDisappeared = true
                if isDragging {
                    isDragging = false
                    onDragChanged?(false)
                }
            }
    }

    private func handleDragChanged(_ value: DragGesture.Value) {
        guard canSwipeDismiss else { return }
        if ToastSwipeDismissPhysics.isPrimarilyHorizontal(
            width: Double(value.translation.width),
            height: Double(value.translation.height)
        ) {
            if dragOffsetY != 0 {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    dragOffsetY = 0
                }
            }
            return
        }

        if !isDragging {
            isDragging = true
            onDragChanged?(true)
        }

        let nextOffset = ToastSwipeDismissPhysics.verticalOffset(for: value.translation)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragOffsetY = CGFloat(nextOffset)
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value) {
        guard canSwipeDismiss, let onDismiss else { return }
        let horizontalRejected = ToastSwipeDismissPhysics.isPrimarilyHorizontal(
            width: Double(value.translation.width),
            height: Double(value.translation.height)
        )
        let shouldDismiss = !horizontalRejected && ToastSwipeDismissPhysics.shouldDismiss(
            translationHeight: Double(value.translation.height),
            predictedEndHeight: Double(value.predictedEndTranslation.height)
        )

        if shouldDismiss {
            hasTriggeredDismiss = true
            dismissHapticToken += 1

            let exitAnimation: Animation
            if reduceMotion {
                exitAnimation = .easeOut(duration: 0.14)
            } else {
                let velocity = ToastSwipeDismissPhysics.dismissVelocity(
                    translationHeight: Double(value.translation.height),
                    predictedEndHeight: Double(value.predictedEndTranslation.height)
                )
                exitAnimation = .interpolatingSpring(
                    stiffness: 350,
                    damping: 32,
                    initialVelocity: velocity
                )
            }

            withAnimation(exitAnimation, completionCriteria: .logicallyComplete) {
                isDismissing = true
                if !reduceMotion {
                    dragOffsetY = CGFloat(ToastSwipeDismissPhysics.dismissExitOffset)
                }
            } completion: {
                if isDragging {
                    isDragging = false
                    onDragChanged?(false)
                }
                guard !isDisappeared else { return }
                onDismiss()
            }
        } else {
            if isDragging {
                isDragging = false
                onDragChanged?(false)
            }
            if reduceMotion {
                dragOffsetY = 0
            } else {
                withAnimation(.spring(duration: 0.30, bounce: 0.22)) {
                    dragOffsetY = 0
                }
            }
        }
    }
}

public extension View {
    /// Enables native 1:1 swipe-down-to-dismiss interaction on bottom dark toast banners.
    func toastSwipeToDismiss(
        isEnabled: Bool = true,
        onDragChanged: ((Bool) -> Void)? = nil,
        onDismiss: (() -> Void)?
    ) -> some View {
        modifier(
            ToastSwipeToDismissModifier(
                isEnabled: isEnabled,
                onDragChanged: onDragChanged,
                onDismiss: onDismiss
            )
        )
    }
}
