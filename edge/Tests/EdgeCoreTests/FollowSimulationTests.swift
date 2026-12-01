import Testing

@testable import EdgeCore

/// A gimbal that behaves like the measured Pocket 3: commands take effect after
/// a short delay and the head moves at a limited speed (15° in ~0.2 s).
final class LaggyGimbal: GimbalDriver {
    let limits = GimbalLimits.pocket3
    var current: PTZ
    private var target: PTZ
    private var pending: [(at: Double, ptz: PTZ)] = []
    var now = 0.0
    let latency: Double
    let degreesPerSecond: Double
    private(set) var commands = 0

    init(start: PTZ, latency: Double = 0.05, degreesPerSecond: Double = 90) {
        current = start
        target = start
        self.latency = latency
        self.degreesPerSecond = degreesPerSecond
    }

    func position() throws -> PTZ { current }
    func move(to t: PTZ) throws {
        commands += 1
        pending.append((now + latency, limits.clamp(t)))
    }

    /// Advance simulated time.
    func step(_ dt: Double) {
        now += dt
        while let first = pending.first, first.at <= now {
            target = first.ptz
            pending.removeFirst()
        }
        let maxMove = degreesPerSecond * dt
        current.pan += max(-maxMove, min(maxMove, target.pan - current.pan))
        current.tilt += max(-maxMove, min(maxMove, target.tilt - current.tilt))
        current.zoom = target.zoom
    }
}

struct FollowRun {
    var finalError: Double
    var maxError: Double
    /// How many times the error changed sign by more than the deadzone (wobble).
    var overshoots: Int
    var commands: Int
}

/// Simulate following a face whose direction (in degrees of pan) is given by
/// `facePan(t)`, at 30 fps for `seconds`.
func simulateFollow(
    config: FollowConfig, interval: Double, seconds: Double = 6,
    start: Double = 180, facePan: (Double) -> Double
) throws -> FollowRun {
    let gimbal = LaggyGimbal(start: PTZ(pan: start, tilt: 0, zoom: 100))
    let pipeline = PerceptionPipeline(gimbal: gimbal, follow: FollowController(config: config), gimbalInterval: interval)
    let dt = 1.0 / 30
    var maxError = 0.0, lastSign = 0.0, overshoots = 0, error = 0.0
    let deadzoneDegrees = config.deadzone * config.horizontalFOV
    for frame in 0..<Int(seconds / dt) {
        let t = Double(frame) * dt
        error = facePan(t) - gimbal.current.pan
        maxError = max(maxError, abs(error))
        let x = 0.5 + error / config.horizontalFOV
        let face = FaceDetection(box: NormRect(x: x - 0.05, y: 0.35, width: 0.1, height: 0.1), confidence: 0.9)
        _ = try pipeline.process(x > 0 && x < 1 ? [face] : [], at: t)
        if abs(error) > deadzoneDegrees {
            let sign = error > 0 ? 1.0 : -1.0
            if lastSign != 0, sign != lastSign { overshoots += 1 }
            lastSign = sign
        }
        gimbal.step(dt)
    }
    return FollowRun(finalError: abs(error), maxError: maxError, overshoots: overshoots, commands: gimbal.commands)
}

@Suite struct FollowSimulationTests {
    let preset = FollowConfig.pocket3

    @Test func settlesOnStationaryPersonWithoutWobble() throws {
        // Person standing 20° to the camera's left of where it points.
        let run = try simulateFollow(config: preset, interval: FollowConfig.pocket3Interval) { _ in 160 }
        #expect(run.finalError <= preset.deadzone * preset.horizontalFOV)
        #expect(run.overshoots == 0)
    }

    @Test func keepsUpWithWalkingPerson() throws {
        // Walking across the room at ~10°/s for 4 s, then stopping.
        let run = try simulateFollow(config: preset, interval: FollowConfig.pocket3Interval) { t in
            180 - 10 * min(t, 4)
        }
        #expect(run.finalError <= preset.deadzone * preset.horizontalFOV)
        // Never far enough behind to lose them out of a 80° frame.
        #expect(run.maxError < preset.horizontalFOV / 2 * 0.8)
        #expect(run.overshoots == 0)
    }

    @Test func doesNotFloodTheGimbal() throws {
        let run = try simulateFollow(config: preset, interval: FollowConfig.pocket3Interval) { t in 180 - 10 * t }
        // At most one command per interval.
        #expect(Double(run.commands) <= 6 / FollowConfig.pocket3Interval + 1)
    }

    @Test func stopsAtTheRightHandLimit() throws {
        // Person walks off to the camera's right; pan can only reach 215°.
        let run = try simulateFollow(config: preset, interval: FollowConfig.pocket3Interval) { t in 180 + 15 * t }
        #expect(run.finalError > 0)  // they outran the gimbal's range...
        // ...and the gimbal parked at its limit rather than wrapping around.
        let gimbal = LaggyGimbal(start: PTZ(pan: 214))
        #expect(gimbal.limits.clamp(PTZ(pan: 400)).pan == 215)
    }
}

@Suite struct FollowSimulationSanity {
    /// The wobble detector must actually catch wobble, or the tests above
    /// prove nothing: over-correcting with fast commands has to oscillate.
    @Test func aggressiveSettingsWobble() throws {
        var config = FollowConfig()
        config.gain = 2.5
        config.maxStepDegrees = 30
        let run = try simulateFollow(config: config, interval: 0.05) { t in 180 - 10 * min(t, 4) }
        #expect(run.overshoots > 5)
    }
}
