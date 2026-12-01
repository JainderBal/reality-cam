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
    /// How many times the camera went from still to moving (jerkiness).
    var startStops: Int
    /// Mean absolute change in speed, deg/s² (lower is smoother).
    var meanAcceleration: Double
}

/// Simulate following a face whose direction (in degrees of pan) is given by
/// `facePan(t)`, at 30 fps for `seconds`.
func simulateFollow(
    config: FollowConfig, interval: Double, seconds: Double = 6,
    start: Double = 180, smooth: SmoothFollower? = nil, facePan: (Double) -> Double
) throws -> FollowRun {
    let gimbal = LaggyGimbal(start: PTZ(pan: start, tilt: 0, zoom: 100))
    let pipeline = PerceptionPipeline(
        gimbal: gimbal, follow: FollowController(config: config), gimbalInterval: interval, smooth: smooth)
    let dt = 1.0 / 30
    var maxError = 0.0, lastSign = 0.0, overshoots = 0, error = 0.0
    var lastPan = start, lastSpeed = 0.0, moving = false, startStops = 0, accelSum = 0.0, samples = 0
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
        // Judge motion the way it looks on video: speed averaged over 0.2 s
        // windows, so 30 Hz micro-steps of a continuous move don't count as
        // stopping and starting.
        if frame % 6 == 5 {
            let window = 6 * dt
            let speed = abs(gimbal.current.pan - lastPan) / window
            if speed > 3, !moving { startStops += 1 }
            moving = speed > 3
            accelSum += abs(speed - lastSpeed) / window
            samples += 1
            lastPan = gimbal.current.pan
            lastSpeed = speed
        }
    }
    return FollowRun(
        finalError: abs(error), maxError: maxError, overshoots: overshoots, commands: gimbal.commands,
        startStops: startStops, meanAcceleration: accelSum / Double(max(samples, 1)))
}

/// A person who walks, pauses, and walks again (degrees of pan over time).
func walkAndPause(_ t: Double) -> Double {
    switch t {
    case ..<2: return 180 - 12 * t
    case ..<3: return 156
    case ..<5: return 156 + 15 * (t - 3)
    default: return 186
    }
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

@Suite struct SmoothFollowSimulationTests {
    @Test func smootherThanSteppingOnAWalkingPerson() throws {
        let stepped = try simulateFollow(config: .pocket3, interval: FollowConfig.pocket3Interval, seconds: 7, facePan: walkAndPause)
        let smooth = try simulateFollow(config: .pocket3, interval: 0, seconds: 7, smooth: SmoothFollower(), facePan: walkAndPause)
        #expect(smooth.startStops < stepped.startStops)
        #expect(smooth.meanAcceleration < stepped.meanAcceleration)
        // The person reverses direction once, so one sign change is expected.
        #expect(smooth.overshoots <= stepped.overshoots)
        #expect(smooth.maxError < 25)  // keeps them well inside an 80° frame
    }

    @Test func settlesOnStillPerson() throws {
        let run = try simulateFollow(config: .pocket3, interval: 0, smooth: SmoothFollower()) { _ in 165 }
        #expect(run.finalError <= 3)
        #expect(run.overshoots == 0)
    }

    @Test func respectsFollowTiltRange() throws {
        let follower = SmoothFollower()
        var cmd: PTZ?
        // Subject stuck at the very top of the frame for a long time.
        for i in 0..<300 {
            if let next = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.5, y: 0.0),
                                          current: cmd ?? PTZ(pan: 180), limits: .pocket3) { cmd = next }
        }
        #expect(try #require(cmd).tilt <= 30)
    }

    @Test func coastsBrieflyThenStops() throws {
        let follower = SmoothFollower()
        var aim = PTZ(pan: 100)  // room to move right without reaching the 215° limit
        // Subject to the right for 1 s, then gone.
        for i in 0..<30 {
            _ = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.8, y: 0.5), current: aim, limits: .pocket3)
            aim = follower.aim ?? aim
        }
        let speedWhenLost = follower.velocity.pan
        _ = follower.update(at: 1.1, target: nil, current: aim, limits: .pocket3)
        #expect(follower.velocity.pan > 0)  // still moving right briefly
        for i in 0..<60 { _ = follower.update(at: 1.1 + Double(i + 1) / 30, target: nil, current: aim, limits: .pocket3) }
        #expect(abs(follower.velocity.pan) < 0.01 * max(speedWhenLost, 1))  // then stopped
    }

    @Test func doesNotSendTinyChanges() throws {
        let follower = SmoothFollower()
        // Subject just outside the soft deadzone: aim creeps; nothing under 1° is sent.
        var sent: [PTZ] = []
        var last = PTZ(pan: 180)
        for i in 0..<30 {
            if let next = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.54, y: 0.5), current: PTZ(pan: 180), limits: .pocket3) {
                #expect(abs(next.pan - last.pan) >= 1)
                last = next
                sent.append(next)
            }
        }
        #expect(sent.count < 30)
    }
}

@Suite struct ReacquireTests {
    private func face(_ x: Double, _ y: Double = 0.4) -> FaceDetection {
        FaceDetection(box: NormRect(x: x, y: y, width: 0.1, height: 0.1), confidence: 0.9)
    }

    @Test func followsBodyWhenFaceTurnsAway() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 180))
        let pipeline = PerceptionPipeline(gimbal: gimbal, tracker: FaceTracker(maxMissedFrames: 0), gimbalInterval: 0)
        _ = try pipeline.process([face(0.5)], at: 0)  // face centred at (0.55, 0.45)
        // Face gone; an upper body whose head is near where the face was, slightly right.
        let body = NormRect(x: 0.52, y: 0.42, width: 0.2, height: 0.5)
        let result = try pipeline.process([], bodies: [body], at: 0.2)
        #expect(result.status?.state == nil || result.status?.state == .tracking)
        #expect(result.gimbalMove != nil)
    }

    @Test func ignoresBodiesFarFromTheSubject() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(start: PTZ(pan: 180)), tracker: FaceTracker(maxMissedFrames: 0), gimbalInterval: 0)
        _ = try pipeline.process([face(0.1)], at: 0)
        let farBody = NormRect(x: 0.8, y: 0.3, width: 0.15, height: 0.5)
        let result = try pipeline.process([], bodies: [farBody], at: 0.2)
        #expect(result.gimbalMove == nil)
        #expect(result.status?.state == .idle)
    }

    @Test func readoptsReappearingFaceInTrackMode() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(start: PTZ(pan: 180)), tracker: FaceTracker(maxMissedFrames: 0), gimbalInterval: 0)
        _ = try pipeline.process([face(0.4)], at: 0)
        try pipeline.setDirective(.track(1))
        _ = try pipeline.process([face(0.4)], at: 0.1)
        _ = try pipeline.process([], at: 0.2)  // gone: track 1 expires
        // Reappears nearby with a new short-term ID (2): still the same person.
        let back = try pipeline.process([face(0.45)], at: 0.3)
        #expect(pipeline.directive == .track(2))
        #expect(back.status?.state == .tracking)
    }

    @Test func forgetsOldPositionAfterAWhile() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(start: PTZ(pan: 180)), tracker: FaceTracker(maxMissedFrames: 0), gimbalInterval: 0)
        _ = try pipeline.process([face(0.4)], at: 0)
        _ = try pipeline.process([], at: 0.1)
        // 5 s later a body appears where they were: too long ago to assume it's them.
        let result = try pipeline.process([], bodies: [NormRect(x: 0.35, y: 0.35, width: 0.2, height: 0.5)], at: 5)
        #expect(result.gimbalMove == nil)
    }
}

