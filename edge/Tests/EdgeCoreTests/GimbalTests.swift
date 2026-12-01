import Foundation
import Testing

@testable import EdgeCore

@Suite struct GimbalTests {
    @Test func pocket3LimitsClamp() {
        let clamped = GimbalLimits.pocket3.clamp(PTZ(pan: 300, tilt: -120, zoom: 50))
        #expect(clamped == PTZ(pan: 215, tilt: -90, zoom: 100))
    }

    @Test func inRangeIsUnchanged() {
        let ptz = PTZ(pan: 10, tilt: 5, zoom: 200)
        #expect(GimbalLimits.pocket3.clamp(ptz) == ptz)
    }

    @Test func zoomFactor() {
        #expect(PTZ(zoom: 100).zoomFactor == 1)
        #expect(PTZ(zoom: 400).zoomFactor == 4)
    }

    @Test func simulatedGimbalClampsAndRecords() throws {
        let gimbal = SimulatedGimbal()
        try gimbal.move(to: PTZ(pan: 20, tilt: 0, zoom: 150))
        try gimbal.move(to: PTZ(pan: 999, tilt: 0, zoom: 150))
        #expect(try gimbal.position() == PTZ(pan: 215, tilt: 0, zoom: 150))
        #expect(gimbal.history.count == 2)
    }

    @Test func simulatedGimbalClampsStart() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: -100))
        #expect(try gimbal.position().pan == 0)  // Pocket 3 pan stops at 0°
    }
}

@Suite struct VideoFormatChoiceTests {
    typealias C = VideoFormatChoice.Candidate
    typealias S = VideoFormatChoice.Size
    let v420: FourCharCode = 0x3432_3076, yuvs: FourCharCode = 0x3276_7579
    // The formats the Pocket 3 lists in webcam mode (2026-12-01).
    var pocket3: [C] {
        [C(size: S(width: 1080, height: 1920), pixelFormat: v420, maxFrameRate: 30),
         C(size: S(width: 1080, height: 1920), pixelFormat: yuvs, maxFrameRate: 30),
         C(size: S(width: 1920, height: 1080), pixelFormat: v420, maxFrameRate: 30),
         C(size: S(width: 1920, height: 1080), pixelFormat: yuvs, maxFrameRate: 30),
         C(size: S(width: 3840, height: 2160), pixelFormat: v420, maxFrameRate: 30),
         C(size: S(width: 3840, height: 2160), pixelFormat: yuvs, maxFrameRate: 60)]
    }

    @Test func picksLandscapeNotPortrait() {
        #expect(VideoFormatChoice.best(among: pocket3, wanted: S(width: 1920, height: 1080)) == 2)
    }

    @Test func prefers420vOverFaster2vuy() {
        #expect(VideoFormatChoice.best(among: pocket3, wanted: S(width: 3840, height: 2160)) == 4)
    }

    @Test func noExactSizeIsNil() {
        #expect(VideoFormatChoice.best(among: pocket3, wanted: S(width: 640, height: 480)) == nil)
    }
}
