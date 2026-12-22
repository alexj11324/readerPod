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
/// - Short drags and system-cancelled drags (`@GestureState`) snap back cleanly and restore
///   auto-dismiss timers / tap-to-dismiss without ever freezing mid-air.
/// - Generation-guarded dismissal + automatic reset on `.onAppear` / `resetID` change prevents
///   stale off-screen state or cross-toast deletion when consecutive toasts replace each other.
public struct ToastSwipeToDismissModifier: ViewModifier {
    private let isEnabled: Bool
    private let resetID: AnyHashable?
    private let onDragChanged: ((Bool) -> Void)?
    private let onDismiss: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isGestureTracking: Bool = false
    @State private var dragOffsetY: CGFloat = 0
    @State private var lifecycle = ToastSwipeLifecycleState()
    @State private var dismissHapticToken: Int = 0

    public init(
        isEnabled: Bool = true,
        resetID: AnyHashable? = nil,
        onDragChanged: ((Bool) -> Void)? = nil,
        onDismiss: (() -> Void)?
    ) {
        self.isEnabled = isEnabled
        self.resetID = resetID
        self.onDragChanged = onDragChanged
        self.onDismiss = onDismiss
    }

    private var canSwipeDismiss: Bool {
        isEnabled && onDismiss != nil && lifecycle.canAcceptDrag
    }

    private var currentOpacity: Double {
        lifecycle.isDismissing ? 0 : ToastSwipeDismissPhysics.dragOpacity(for: Double(dragOffsetY))
    }

    private var currentScale: Double {
        lifecycle.isDismissing
            ? ToastSwipeDismissPhysics.minDragScale
            : ToastSwipeDismissPhysics.dragScale(for: Double(dragOffsetY))
    }

    public func body(content: Content) -> some View {
        content
            .scaleEffect(currentScale)
            .opacity(currentOpacity)
            .offset(y: (reduceMotion && lifecycle.isDismissing) ? 0 : dragOffsetY)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .local)
                    .updating($isGestureTracking) { _, state, _ in
                        state = true
                    }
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
            .onChange(of: isGestureTracking) { wasTracking, isTracking in
                guard wasTracking, !isTracking else { return }
                handleDragCancelledIfNeeded()
            }
            .onChange(of: resetID) { _, _ in
                resetSwipeState(notifyDragEnded: true)
            }
            .onAppear {
                resetSwipeState(notifyDragEnded: false)
            }
            .onDisappear {
                let wasDragging = lifecycle.handleDisappear()
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    dragOffsetY = 0
                }
                if wasDragging {
                    onDragChanged?(false)
                }
            }
    }

    private func resetSwipeState(notifyDragEnded: Bool) {
        let wasDragging = lifecycle.resetForNewPresentation()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragOffsetY = 0
        }
        if notifyDragEnded, wasDragging {
            onDragChanged?(false)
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

        if lifecycle.beginDrag() {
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

            var capturedGeneration: UInt64?
            withAnimation(exitAnimation, completionCriteria: .logicallyComplete) {
                capturedGeneration = lifecycle.beginDismiss()
                if !reduceMotion {
                    dragOffsetY = CGFloat(ToastSwipeDismissPhysics.dismissExitOffset)
                }
            } completion: {
                guard let capturedGeneration else { return }
                let outcome = lifecycle.consumeDismissCompletion(capturedGeneration: capturedGeneration)
                if outcome.shouldNotifyDragEnded {
                    onDragChanged?(false)
                }
                if outcome.shouldInvokeDismiss {
                    onDismiss()
                }
            }
        } else {
            if lifecycle.endDragWithoutDismiss() {
                onDragChanged?(false)
            }
            snapBackToRest()
        }
    }

    private func handleDragCancelledIfNeeded() {
        guard lifecycle.handleGestureCancelled() else { return }
        onDragChanged?(false)
        snapBackToRest()
    }

    private func snapBackToRest() {
        if reduceMotion {
            dragOffsetY = 0
        } else {
            withAnimation(.spring(duration: 0.30, bounce: 0.22)) {
                dragOffsetY = 0
            }
        }
    }
}

public extension View {
    /// Enables native 1:1 swipe-down-to-dismiss interaction on bottom dark toast banners.
    func toastSwipeToDismiss(
        isEnabled: Bool = true,
        resetID: AnyHashable? = nil,
        onDragChanged: ((Bool) -> Void)? = nil,
        onDismiss: (() -> Void)?
    ) -> some View {
        modifier(
            ToastSwipeToDismissModifier(
                isEnabled: isEnabled,
                resetID: resetID,
                onDragChanged: onDragChanged,
                onDismiss: onDismiss
            )
        )
    }
}
