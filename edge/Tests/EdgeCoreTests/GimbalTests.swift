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
