import SwiftUI
import XCTest
@testable import SeatApp

final class HomeCarouselMotionTests: XCTestCase {
    func testCoverNavigationOnlySettlesAnActiveOrChangedSlide() {
        var motion = HomeCarouselMotion()
        XCTAssertTrue(motion.needsSettlement(at: "one"))
        motion.reset(to: "one")
        XCTAssertFalse(motion.needsSettlement(at: "one"))
        XCTAssertTrue(motion.needsSettlement(at: nil))
        XCTAssertTrue(motion.needsSettlement(at: "two"))
        motion.request(id: "two", direction: 1, animated: true)
        let token = motion.generation
        XCTAssertTrue(motion.needsSettlement(at: "two"))
        motion.reset(to: "two")
        XCTAssertFalse(motion.finish(generation: token))
        XCTAssertFalse(motion.needsSettlement(at: "two"))
    }

    func testReversalKeepsBothPostersAndThePhysicalBlendAtTheSamePosition() {
        let ids = ["a", "b", "c", "d"]
        for direction in [1, -1] {
            for progress in [0, 0.35, 0.8, 1] {
                var motion = HomeCarouselMotion()
                motion.reset(to: "a")
                let destination = direction == 1 ? "b" : "d"
                motion.request(id: destination, direction: direction, animated: true, input: .automatic)
                XCTAssertEqual(motion.travel.animation, SeatMotion.posterDissolve)
                let original = motion.generation
                motion.setProgress(progress, generation: original)
                if progress > 0.5 { motion.prepareArrival(generation: original) }
                let mounted = motion.renderedIDs(in: ids)
                let offsets = ids.map { motion.offset(for: $0) }
                for (id, step) in [("a", -direction), (destination, direction)] {
                    let stale = motion.generation
                    XCTAssertTrue(motion.request(id: id, direction: step, animated: true))
                    XCTAssertFalse(motion.finish(generation: stale))
                    XCTAssertEqual(motion.currentID, id)
                    XCTAssertEqual(motion.originID, "a")
                    XCTAssertEqual(motion.progress, progress)
                    XCTAssertEqual(motion.target, id == "a" ? 0 : 1)
                    XCTAssertEqual(motion.travel, progress == 0 && id == destination ? .automatic : .redirect)
                    XCTAssertEqual(motion.renderedIDs(in: ids), mounted)
                    for (index, id) in ids.enumerated() {
                        XCTAssertEqual(motion.offset(for: id), offsets[index], accuracy: 1e-9)
                    }
                }
            }
        }
    }

    func testSameDirectionLapQueuesButSelectingTheOriginRedirectsImmediately() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "a")
        motion.request(id: "b", direction: 1, animated: true)
        XCTAssertEqual(motion.travel, .manual)
        XCTAssertFalse(motion.request(id: "a", direction: 1, animated: true))
        XCTAssertEqual(motion.pendingID, "a")
        XCTAssertTrue(motion.request(id: "a", direction: 1, animated: true, input: .selection))
        XCTAssertNil(motion.pendingID)
        XCTAssertEqual(motion.direction, -1)
        let back = motion.generation
        motion.drive(generation: back)
        XCTAssertEqual(motion.progress, 0)
        motion.request(id: "d", direction: -1, animated: true)
        motion.completeDrive(back)
        XCTAssertEqual(motion.travel, .manual)
        XCTAssertEqual(motion.currentID, "d")
        XCTAssertEqual(motion.originID, "a")
        XCTAssertEqual(motion.target, 1)
        XCTAssertEqual(motion.offset(for: "d"), -1)
    }

    func testDoubleReversalWithinOneUpdateWaitsForTheOriginalCompletion() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "a")
        motion.request(id: "b", direction: 1, animated: true)
        let original = motion.generation
        motion.drive(generation: original)
        XCTAssertFalse(motion.canDrive(original))
        motion.request(id: "a", direction: -1, animated: true)
        motion.request(id: "b", direction: 1, animated: true)
        let latest = motion.generation
        XCTAssertFalse(motion.canDrive(latest))
        motion.drive(generation: latest)
        motion.completeDrive(latest)
        XCTAssertTrue(motion.isTransitioning)
        motion.completeDrive(original)
        XCTAssertFalse(motion.isTransitioning)
        XCTAssertEqual(motion.currentID, "b")
    }

    func testReversingTwiceBeforeLayoutKeepsTheInitialFullTrip() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "a")
        motion.request(id: "b", direction: 1, animated: true)
        let original = motion.generation
        motion.request(id: "a", direction: -1, animated: true)
        motion.request(id: "b", direction: 1, animated: true)
        XCTAssertFalse(motion.canDrive(original))
        XCTAssertTrue(motion.canDrive(motion.generation))
        XCTAssertTrue(motion.needsLayout)
        XCTAssertEqual(motion.travel, .manual)
        motion.drive(generation: motion.generation)
        motion.completeDrive(motion.generation)
        XCTAssertEqual(motion.currentID, "b")
        XCTAssertFalse(motion.isTransitioning)
    }

    func testInterruptedCompletionCannotSettleAReversedOrResetPair() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "a")
        motion.request(id: "b", direction: 1, animated: true)
        let first = motion.generation
        motion.drive(generation: first)
        motion.request(id: "a", direction: -1, animated: true)
        let second = motion.generation
        motion.drive(generation: second)
        motion.completeDrive(first)
        XCTAssertTrue(motion.isTransitioning)
        XCTAssertEqual(motion.progress, 0)
        motion.request(id: "a", direction: -1, animated: false)
        XCTAssertFalse(motion.isTransitioning)
        motion.request(id: "c", direction: 1, animated: true)
        motion.drive(generation: motion.generation)
        motion.completeDrive(second)
        XCTAssertTrue(motion.isTransitioning)
        XCTAssertEqual(motion.currentID, "c")
    }

    func testPosterDissolveIsSymmetricAndSpreadsContrastAcrossTheSlide() {
        let curve = SeatMotion.posterCurve
        let duration = SeatMotion.posterDuration
        XCTAssertEqual(SeatMotion.posterDissolve, .timingCurve(curve, duration: duration))
        // At a fixed 40 ms sampling interval even the fastest part of the
        // transition should cover less than a tenth of the colour difference.
        let interval = 0.04 / duration
        for step in 0...100 {
            let t = Double(step) / 100
            let progress = curve.value(at: t)
            XCTAssertEqual(progress, 1 - curve.value(at: 1 - t), accuracy: 0.001)
            let next = curve.value(at: min(1, t + interval))
            XCTAssertGreaterThanOrEqual(next, progress)
            XCTAssertLessThan(next - progress, 0.1)
        }
    }

    func testForwardAndBackwardSlidesKeepBothSurfacesTogether() {
        for direction in [-1, 1] {
            var motion = HomeCarouselMotion()
            motion.reset(to: "old")
            XCTAssertTrue(motion.request(id: "new", direction: direction, animated: true))
            let token = motion.generation
            XCTAssertEqual(motion.offset(for: "old"), 0)
            XCTAssertEqual(motion.offset(for: "new"), Double(direction))
            motion.setProgress(0.5, generation: token)
            XCTAssertEqual(motion.offset(for: "old"), -Double(direction) * 0.5)
            XCTAssertEqual(motion.offset(for: "new"), Double(direction) * 0.5)
            XCTAssertTrue(motion.isVisible("old"))
            XCTAssertFalse(motion.isInteractive("old"))
            XCTAssertTrue(motion.isInteractive("new"))
            XCTAssertFalse(motion.isVisible("neighbor"))
            motion.setProgress(1, generation: token)
            XCTAssertEqual(motion.offset(for: "old"), -Double(direction))
            XCTAssertEqual(motion.offset(for: "new"), 0)
            XCTAssertFalse(motion.finish(generation: token))
            XCTAssertFalse(motion.isTransitioning)
            XCTAssertNil(motion.outgoingID)
            XCTAssertEqual(motion.currentID, "new")
        }
    }

    func testWraparoundUsesInputDirectionInsteadOfArrayIndexOrder() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "last")
        XCTAssertTrue(motion.request(id: "first", direction: 1, animated: true))
        XCTAssertEqual(motion.offset(for: "first"), 1)
        let forward = motion.generation
        motion.setProgress(1, generation: forward)
        motion.finish(generation: forward)
        XCTAssertTrue(motion.request(id: "last", direction: -1, animated: true))
        XCTAssertEqual(motion.offset(for: "last"), -1)
    }

    func testRapidRequestsCoalesceAndDoNotChangeVisibleActionsEarly() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "one")
        motion.request(id: "two", direction: 1, animated: true)
        let selectedTwo = motion.selectionID
        XCTAssertNotNil(selectedTwo)
        let first = motion.generation
        motion.setProgress(0.4, generation: first)
        XCTAssertFalse(motion.request(id: "three", direction: 1, animated: true))
        XCTAssertFalse(motion.request(id: "four", direction: 1, animated: true))
        XCTAssertEqual(motion.currentID, "two")
        XCTAssertEqual(motion.pendingID, "four")
        XCTAssertEqual(motion.selectionID, selectedTwo, "A queued recommendation cannot claim the visible poster color")
        XCTAssertEqual(motion.progress, 0.4)
        XCTAssertFalse(motion.isInteractive("four"))
        XCTAssertTrue(motion.finish(generation: first))
        let second = motion.generation
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(motion.outgoingID, "two")
        XCTAssertEqual(motion.currentID, "four")
        XCTAssertNotEqual(motion.selectionID, selectedTwo)
        XCTAssertEqual(motion.progress, 0)
        XCTAssertFalse(motion.finish(generation: first), "A late completion cannot finish the queued slide")
        motion.setProgress(1, generation: first)
        XCTAssertEqual(motion.progress, 0)
        motion.request(id: "one", direction: -1, animated: true)
        XCTAssertTrue(motion.finish(generation: second))
        XCTAssertEqual(motion.currentID, "one")
        XCTAssertEqual(motion.direction, -1)
        let selectedOne = motion.selectionID
        motion.reset(to: "one")
        XCTAssertEqual(motion.selectionID, selectedOne, "Restoring the same slide is a duplicate presentation")
    }

    func testReturningToArrivingSlideCancelsPendingJump() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "one")
        motion.request(id: "two", direction: 1, animated: true)
        let token = motion.generation
        motion.request(id: "three", direction: 1, animated: true)
        motion.request(id: "two", direction: -1, animated: true)
        XCTAssertNil(motion.pendingID)
        XCTAssertFalse(motion.finish(generation: token))
        XCTAssertEqual(motion.currentID, "two")
    }

    func testResetAndReducedMotionInvalidateCallbacksAndClearQueue() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "one")
        motion.request(id: "two", direction: 1, animated: true)
        let token = motion.generation
        motion.request(id: "three", direction: 1, animated: true)
        XCTAssertFalse(motion.request(id: "four", direction: 1, animated: false))
        XCTAssertEqual(motion.currentID, "four")
        XCTAssertNil(motion.pendingID)
        XCTAssertNil(motion.outgoingID)
        XCTAssertEqual(motion.progress, 1)
        XCTAssertFalse(motion.finish(generation: token))
        motion.setProgress(0, generation: token)
        XCTAssertEqual(motion.progress, 1)
        motion.reset(to: nil)
        XCTAssertNil(motion.currentID)
        XCTAssertEqual(motion.renderedIDs(in: ["one", "two"]), [])
    }

    func testInputFrameKeepsPreparedNeighborsButNeverPostponesAnExplicitDestination() {
        let ids = ["a", "b", "c", "d", "e", "f"]
        var motion = HomeCarouselMotion()
        motion.reset(to: "a")
        let warm = motion.renderedIDs(in: ids)
        XCTAssertTrue(motion.request(id: "b", direction: 1, animated: true))
        XCTAssertEqual(motion.renderedIDs(in: ids), warm)
        let first = motion.generation
        motion.prepareArrival(generation: first)
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), ["a", "b", "c"])
        XCTAssertFalse(motion.request(id: "e", direction: 1, animated: true))
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), ["a", "b", "c", "e"])
        XCTAssertTrue(motion.finish(generation: motion.generation))
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), ["a", "b", "c", "e"])
        motion.prepareArrival(generation: first)
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), ["a", "b", "c", "e"])
        motion.prepareArrival(generation: motion.generation)
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), ["b", "d", "e", "f"])
        motion.reset(to: "c")
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), ["b", "c", "d"])
    }

    func testRapidInputsKeepAnExplicitlyRequestedNeighborMountedAcrossPrefetch() {
        let ids = ["a", "b", "c", "d", "e", "f"]
        var motion = HomeCarouselMotion()
        motion.reset(to: "a")
        motion.request(id: "b", direction: 1, animated: true)
        for id in ["c", "d", "b"] {
            motion.request(id: id, direction: 1, animated: true)
            XCTAssertTrue(motion.renderedIDs(in: ids).contains("c"))
            XCTAssertTrue(motion.renderedIDs(in: ids).contains(id))
        }
        let mounted = motion.renderedIDs(in: ids)
        motion.prepareArrival(generation: motion.generation)
        XCTAssertEqual(motion.renderedIDs(in: ids), mounted)
    }

    func testRenderedSlidesAreUniqueFilteredAndBoundedForSmallAndLargeCatalogs() {
        var motion = HomeCarouselMotion()
        XCTAssertFalse(motion.request(id: "one", direction: 1, animated: true), "Initial appearance must not slide in from an empty home")
        XCTAssertFalse(motion.request(id: "one", direction: 1, animated: true))
        XCTAssertEqual(motion.renderedIDs(in: []), [])
        XCTAssertEqual(motion.renderedIDs(in: ["one"]), ["one"])
        XCTAssertEqual(motion.renderedIDs(in: ["one", "two"]), ["one", "two"])
        let ids = (1...10).map(String.init)
        motion.reset(to: "1")
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), Set(["1", "10", "2"]))
        motion.request(id: "5", direction: 1, animated: true)
        motion.request(id: "9", direction: 1, animated: true)
        XCTAssertEqual(Set(motion.renderedIDs(in: ids)), Set(["1", "4", "5", "6", "9"]))
        XCTAssertEqual(motion.renderedIDs(in: ids).count, 5)
        XCTAssertEqual(motion.renderedIDs(in: ["5", "5", "6"]), ["5", "6"])
        XCTAssertEqual(motion.renderedIDs(in: ["unrelated"]), [])
    }

    func testProgressRejectsInvalidValuesAndClampsToViewport() {
        var motion = HomeCarouselMotion()
        motion.reset(to: "one")
        motion.request(id: "two", direction: Int.min, animated: true)
        let token = motion.generation
        XCTAssertEqual(motion.direction, -1)
        motion.setProgress(.nan, generation: token)
        motion.setProgress(.infinity, generation: token)
        XCTAssertEqual(motion.progress, 0)
        motion.setProgress(-1, generation: token)
        XCTAssertEqual(motion.progress, 0)
        motion.setProgress(2, generation: token)
        XCTAssertEqual(motion.progress, 1)
        XCTAssertFalse(motion.request(id: "", direction: 1, animated: true))
        XCTAssertEqual(motion.currentID, "two")
    }
}
