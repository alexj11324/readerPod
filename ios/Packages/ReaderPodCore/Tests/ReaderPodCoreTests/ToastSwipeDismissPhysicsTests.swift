import CoreGraphics
import Foundation
import ReaderPodCore
import Testing

@Suite("ToastSwipeDismissPhysics & QueueMovedToReadDetector")
struct ToastSwipeDismissPhysicsTests {
    @Test("Downward drag tracks finger 1:1")
    func downwardTrackingIsOneToOne() {
        for height in [0.0, 6.0, 14.5, 28.0, 42.0, 95.0] {
            #expect(ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 0, height: height)) == height)
            #expect(ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 8, height: height)) == (height <= 12 && 8 > height * 1.5 ? 0 : height))
        }
        // Diagonal gesture committed downward (> 12pt) still tracks 1:1 vertically.
        #expect(ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 40, height: 15)) == 15.0)
    }

    @Test("Upward drag applies sublinear rubber-band resistance capped at -14pt")
    func upwardRubberBandIsSublinearAndCapped() {
        let small = ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 0, height: -10))
        let medium = ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 0, height: -40))
        let extreme = ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 0, height: -500))

        #expect(small < 0 && small > -10)
        #expect(medium < small && medium > -ToastSwipeDismissPhysics.maxUpwardRubberBandOffset)
        #expect(extreme == -ToastSwipeDismissPhysics.maxUpwardRubberBandOffset)
    }

    @Test("Primarily horizontal swipes are rejected so carousels and list actions are not hijacked")
    func horizontalSwipesAreRejected() {
        #expect(ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 40, height: 10)) == 0)
        #expect(ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: -60, height: 12)) == 0)
        #expect(ToastSwipeDismissPhysics.verticalOffset(for: CGSize(width: 24, height: -5)) == 0)
        #expect(ToastSwipeDismissPhysics.isPrimarilyHorizontal(width: 40, height: 10))
        #expect(!ToastSwipeDismissPhysics.isPrimarilyHorizontal(width: 40, height: 13))
        #expect(!ToastSwipeDismissPhysics.isPrimarilyHorizontal(width: 10, height: 10))
    }

    @Test("Dismissal triggers on deliberate downward drag (>= 28pt) OR quick flick (predictedEnd >= 64pt)")
    func dismissThresholdsCoverDragAndFlick() {
        // Deliberate slow drag past 28pt
        #expect(ToastSwipeDismissPhysics.shouldDismiss(translationHeight: 28.0, predictedEndHeight: 28.0))
        #expect(ToastSwipeDismissPhysics.shouldDismiss(translationHeight: 45.0, predictedEndHeight: 50.0))

        // Quick downward flick with small current displacement but strong predicted projection
        #expect(ToastSwipeDismissPhysics.shouldDismiss(translationHeight: 12.0, predictedEndHeight: 64.0))
        #expect(ToastSwipeDismissPhysics.shouldDismiss(translationHeight: 8.0, predictedEndHeight: 96.0))

        // Short accidental drag or upward drag must snap back
        #expect(!ToastSwipeDismissPhysics.shouldDismiss(translationHeight: 27.9, predictedEndHeight: 63.9))
        #expect(!ToastSwipeDismissPhysics.shouldDismiss(translationHeight: 0.0, predictedEndHeight: 10.0))
        #expect(!ToastSwipeDismissPhysics.shouldDismiss(translationHeight: -20.0, predictedEndHeight: -40.0))
    }

    @Test("Opacity, scale, and velocity stay cleanly bounded including non-finite inputs")
    func opacityScaleAndVelocityBounds() {
        #expect(ToastSwipeDismissPhysics.dragOpacity(for: -10) == 1.0)
        #expect(ToastSwipeDismissPhysics.dragOpacity(for: 0) == 1.0)
        #expect(abs(ToastSwipeDismissPhysics.dragOpacity(for: 80) - 0.5) < 0.0001)
        #expect(ToastSwipeDismissPhysics.dragOpacity(for: 400) == ToastSwipeDismissPhysics.minDragOpacity)

        #expect(ToastSwipeDismissPhysics.dragScale(for: -10) == 1.0)
        #expect(ToastSwipeDismissPhysics.dragScale(for: 0) == 1.0)
        #expect(ToastSwipeDismissPhysics.dragScale(for: 24) < 1.0)
        #expect(ToastSwipeDismissPhysics.dragScale(for: 400) == ToastSwipeDismissPhysics.minDragScale)

        let slowVelocity = ToastSwipeDismissPhysics.dismissVelocity(translationHeight: 30, predictedEndHeight: 30)
        let fastVelocity = ToastSwipeDismissPhysics.dismissVelocity(translationHeight: 16, predictedEndHeight: 120)
        let hugeVelocity = ToastSwipeDismissPhysics.dismissVelocity(translationHeight: 10, predictedEndHeight: 5000)
        #expect(slowVelocity == 0)
        #expect(fastVelocity > slowVelocity)
        #expect(hugeVelocity <= 18.0)

        #expect(ToastSwipeDismissPhysics.verticalOffset(width: .nan, height: 20) == 0)
        #expect(!ToastSwipeDismissPhysics.shouldDismiss(translationHeight: .nan, predictedEndHeight: 100))
        #expect(ToastSwipeDismissPhysics.dragOpacity(for: .infinity) == 1.0)
        #expect(ToastSwipeDismissPhysics.dragScale(for: .nan) == 1.0)
        #expect(ToastSwipeDismissPhysics.dismissVelocity(translationHeight: .nan, predictedEndHeight: 100) == 0)
    }

    @Test("QueueMovedToReadDetector triggers exclusively on unread-to-read transition within Queue")
    func queueMovedToReadCoreContract() {
        let session = QueueMovedToReadDetector.beginSession(
            itemID: "item-1",
            openedFromUnreadSegment: true,
            initialProgressRatio: 0.2
        )
        #expect(session != nil)
        #expect(
            QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: session,
                currentSegmentIsUnread: true,
                latestState: .queue,
                latestProgressRatio: 0.95
            )
        )
        #expect(
            !QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: session,
                currentSegmentIsUnread: true,
                latestState: .queue,
                latestProgressRatio: 0.949
            )
        )
        #expect(
            !QueueMovedToReadDetector.shouldShowMovedToReadToast(
                session: session,
                currentSegmentIsUnread: true,
                latestState: .archive,
                latestProgressRatio: 1.0
            )
        )
        #expect(
            QueueMovedToReadDetector.beginSession(
                itemID: "item-2",
                openedFromUnreadSegment: false,
                initialProgressRatio: 0.1
            ) == nil
        )
    }

    @Test("ToastSwipeLifecycleState invalidates stale dismiss completions on mid-exit toast replacement and disappear/reappear")
    func lifecycleResetsOnReplacementAndReappear() {
        var state = ToastSwipeLifecycleState()
        let beganA = state.beginDrag()
        #expect(beganA)
        let genA = state.beginDismiss()
        #expect(genA != nil)
        #expect(state.isDismissing)
        #expect(!state.canAcceptDrag)
        // Second dismiss attempt in same generation is blocked
        let duplicateDismiss = state.beginDismiss()
        #expect(duplicateDismiss == nil)

        // Toast B replaces Toast A mid-exit -> reset increments generation & clears exit state
        let interruptedDrag = state.resetForNewPresentation()
        #expect(interruptedDrag)
        #expect(!state.isDismissing)
        #expect(!state.hasTriggeredDismiss)
        #expect(state.canAcceptDrag)

        // Late completion callback from Toast A must NOT dismiss Toast B or corrupt Toast B's active drag
        let beganReplacementDrag = state.beginDrag()
        #expect(beganReplacementDrag)
        #expect(state.isDragging)
        let staleOutcome = state.consumeDismissCompletion(capturedGeneration: genA!)
        #expect(!staleOutcome.shouldInvokeDismiss)
        #expect(!staleOutcome.shouldNotifyDragEnded)
        #expect(state.isDragging)
        // Because Toast B's isDragging stayed intact, gesture cancellation recovery still works cleanly
        let cancelledReplacement = state.handleGestureCancelled()
        #expect(cancelledReplacement)
        #expect(!state.isDragging)

        // Mid-exit disappear -> reappear must also invalidate stale completion and restore interactivity
        let beganB = state.beginDrag()
        #expect(beganB)
        let genB = state.beginDismiss()!
        let disappearedWhileDragging = state.handleDisappear()
        #expect(disappearedWhileDragging)
        #expect(!state.isDismissing)
        #expect(!state.hasTriggeredDismiss)
        let resetAfterDisappear = state.resetForNewPresentation()
        #expect(!resetAfterDisappear)
        #expect(state.canAcceptDrag)
        let staleAfterReappear = state.consumeDismissCompletion(capturedGeneration: genB)
        #expect(!staleAfterReappear.shouldInvokeDismiss)
    }

    @Test("ToastSwipeLifecycleState recovers cleanly when DragGesture is cancelled without onEnded")
    func lifecycleRecoversOnCancelledDragGesture() {
        var state = ToastSwipeLifecycleState()
        let began = state.beginDrag()
        #expect(began)
        #expect(state.isDragging)

        // System gesture / parent scroll cancels DragGesture without invoking onEnded
        let recovered = state.handleGestureCancelled()
        #expect(recovered)
        #expect(!state.isDragging)
        #expect(state.canAcceptDrag)

        // Second cancel notification is a no-op
        let secondCancel = state.handleGestureCancelled()
        #expect(!secondCancel)

        // Normal dismissal after recovery completes cleanly once
        let beganAgain = state.beginDrag()
        #expect(beganAgain)
        let gen = state.beginDismiss()!
        let outcome = state.consumeDismissCompletion(capturedGeneration: gen)
        #expect(outcome.shouldInvokeDismiss)
        #expect(outcome.shouldNotifyDragEnded)
    }
}
