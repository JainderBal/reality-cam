import Testing

@testable import EdgeCore

@Suite struct FollowControllerTests {
    let controller = FollowController()
    let limits = GimbalLimits.pocket3
    /// The Pocket 3 faces forward at pan ~180°.
    let forward = PTZ(pan: 180)

    @Test func centredTargetNeedsNoMove() {
        #expect(controller.next(current: forward, target: .center, limits: limits) == nil)
    }

    @Test func insideDeadzoneNeedsNoMove() {
        let target = FramePoint(x: 0.55, y: 0.45)
        #expect(controller.next(current: forward, target: target, limits: limits) == nil)
    }

    @Test func targetRightPansRight() throws {
        // 0.1 of frame right of centre = 8 degrees error at 80° FOV, 0.6 gain -> 4.8°.
        let next = try #require(controller.next(current: forward, target: FramePoint(x: 0.6, y: 0.5), limits: limits))
        #expect(abs(next.pan - 184.8) < 1e-9)
        #expect(next.tilt == 0)
    }

    @Test func targetLeftPansLeft() throws {
        let next = try #require(controller.next(current: forward, target: FramePoint(x: 0.4, y: 0.5), limits: limits))
        #expect(next.pan < 180)
    }

    @Test func targetAboveTiltsUp() throws {
        let next = try #require(controller.next(current: forward, target: FramePoint(x: 0.5, y: 0.2), limits: limits))
        #expect(next.tilt > 0)
        #expect(next.pan == 180)
    }

    @Test func stepIsCapped() throws {
        let next = try #require(controller.next(current: forward, target: FramePoint(x: 1.0, y: 0.5), limits: limits))
        #expect(next.pan == 188)  // 40° error * 0.6 = 24°, capped at 8°
    }

    @Test func zoomedInMakesSmallerCorrections() throws {
        let wide = try #require(controller.next(current: PTZ(zoom: 100), target: FramePoint(x: 0.6, y: 0.5), limits: limits))
        let tight = try #require(controller.next(current: PTZ(zoom: 400), target: FramePoint(x: 0.6, y: 0.5), limits: limits))
        #expect(abs(tight.pan - wide.pan / 4) < 1e-9)
    }

    @Test func atLimitReturnsNil() {
        let current = PTZ(pan: 215)
        #expect(controller.next(current: current, target: FramePoint(x: 0.9, y: 0.5), limits: limits) == nil)
    }

    @Test func signsCanBeFlipped() throws {
        var config = FollowConfig()
        config.panSign = -1
        config.tiltSign = -1
        let flipped = FollowController(config: config)
        let next = try #require(flipped.next(current: forward, target: FramePoint(x: 0.6, y: 0.2), limits: limits))
        #expect(next.pan < 180)
        #expect(next.tilt < 0)
    }

    @Test func zoomIsNeverChanged() throws {
        let next = try #require(controller.next(current: PTZ(zoom: 250), target: FramePoint(x: 0.9, y: 0.9), limits: limits))
        #expect(next.zoom == 250)
    }
}
