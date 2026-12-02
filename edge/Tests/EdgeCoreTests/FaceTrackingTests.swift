import Foundation
import Testing

@testable import EdgeCore

private func face(_ x: Double, _ y: Double, size: Double = 0.2) -> FaceDetection {
    FaceDetection(box: NormRect(x: x, y: y, width: size, height: size), confidence: 0.9)
}

@Suite struct NormRectTests {
    @Test func visionCoordinatesAreFlipped() {
        // Vision: origin bottom-left. A box at the bottom of the frame...
        let rect = NormRect.fromVision(x: 0.1, y: 0.0, width: 0.2, height: 0.3)
        // ...is at the bottom in top-left coordinates too.
        #expect(rect == NormRect(x: 0.1, y: 0.7, width: 0.2, height: 0.3))
    }

    @Test func iou() {
        let a = NormRect(x: 0, y: 0, width: 0.2, height: 0.2)
        #expect(a.iou(a) == 1)
        #expect(a.iou(NormRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)) == 0)
        let half = NormRect(x: 0.1, y: 0, width: 0.2, height: 0.2)
        #expect(abs(a.iou(half) - 1.0 / 3.0) < 1e-9)
    }

    @Test func center() {
        let center = NormRect(x: 0.2, y: 0.4, width: 0.2, height: 0.2).center
        #expect(abs(center.x - 0.3) < 1e-9)
        #expect(abs(center.y - 0.5) < 1e-9)
    }
}

@Suite struct FaceTrackerTests {
    @Test func sameFaceKeepsItsID() {
        var tracker = FaceTracker()
        let first = tracker.update([face(0.1, 0.1)])
        let second = tracker.update([face(0.12, 0.11)])
        #expect(first == second)
    }

    @Test func newFaceGetsNewID() {
        var tracker = FaceTracker()
        let a = tracker.update([face(0.1, 0.1)])
        let both = tracker.update([face(0.1, 0.1), face(0.6, 0.6)])
        #expect(both[0] == a[0])
        #expect(both[1] != a[0])
    }

    @Test func idsFollowFacesRegardlessOfOrder() {
        var tracker = FaceTracker()
        let ids = tracker.update([face(0.1, 0.1), face(0.6, 0.6)])
        let swapped = tracker.update([face(0.61, 0.6), face(0.11, 0.1)])
        #expect(swapped == [ids[1], ids[0]])
    }

    @Test func briefDropoutKeepsID() {
        var tracker = FaceTracker(maxMissedFrames: 3)
        let id = tracker.update([face(0.1, 0.1)])
        for _ in 0..<3 { _ = tracker.update([]) }
        #expect(tracker.update([face(0.1, 0.1)]) == id)
    }

    @Test func longDropoutStartsNewTrack() {
        var tracker = FaceTracker(maxMissedFrames: 3)
        let id = tracker.update([face(0.1, 0.1)])
        for _ in 0..<4 { _ = tracker.update([]) }
        #expect(tracker.activeTrackCount == 0)
        #expect(tracker.update([face(0.1, 0.1)]) != id)
    }

    @Test func twoDetectionsNeverShareATrack() {
        var tracker = FaceTracker()
        _ = tracker.update([face(0.1, 0.1)])
        let ids = tracker.update([face(0.1, 0.1), face(0.11, 0.1)])
        #expect(Set(ids).count == 2)
    }

    @Test func observationJSONShape() throws {
        let obs = FaceObservation(t: 1.5, trackID: 3, box: NormRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), confidence: 0.9)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(obs), as: UTF8.self)
        #expect(json == #"{"box":{"height":0.4,"width":0.3,"x":0.1,"y":0.2},"confidence":0.9,"kind":"face","t":1.5,"trackID":3}"#)
    }

    @Test func faceThatMovedTooFarToOverlapKeepsItsID() {
        // The camera turned: the box jumped 0.1 to the side (no overlap).
        var tracker = FaceTracker()
        let id = tracker.update([face(0.3, 0.3)])
        #expect(tracker.update([face(0.4, 0.3)]) == id)
        #expect(tracker.update([face(0.75, 0.3)]) != id)  // too far: someone else
    }

    @Test func nearbyFacesDontSwapIDs() {
        var tracker = FaceTracker()
        let ids = tracker.update([face(0.3, 0.3), face(0.45, 0.3)])
        #expect(tracker.update([face(0.32, 0.3), face(0.47, 0.3)]) == ids)
    }

    @Test func detectorDropoutsKeepTheSameIDs() {
        // A face missed 6 of every 15 frames (as seen live) keeps one ID.
        var tracker = FaceTracker()
        var seen = Set<Int>()
        for i in 0..<150 where i % 15 >= 6 {
            seen.formUnion(tracker.update([face(0.6, 0.3)]))
            if i % 15 == 14 { for _ in 0..<6 { _ = tracker.update([]) } }
        }
        #expect(seen.count == 1)
    }
}
