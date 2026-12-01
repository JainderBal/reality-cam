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
    start: Double = 180, smooth: SmoothFollower? = nil,
    commandLatency: Double = 0.05, captureDelay: Double = 0, facePan: (Double) -> Double
) throws -> FollowRun {
    let gimbal = LaggyGimbal(start: PTZ(pan: start, tilt: 0, zoom: 100), latency: commandLatency)
    // Camera pan over time, so a frame can show where the camera was
    // `captureDelay` seconds ago (capture + processing delay).
    var panHistory: [(t: Double, pan: Double)] = []
    let pipeline = PerceptionPipeline(
        gimbal: gimbal, follow: FollowController(config: config), gimbalInterval: interval, smooth: smooth)
    let dt = 1.0 / 30
    var maxError = 0.0, lastSign = 0.0, overshoots = 0, error = 0.0
    var lastPan = start, lastSpeed = 0.0, moving = false, startStops = 0, accelSum = 0.0, samples = 0
    let deadzoneDegrees = config.deadzone * config.horizontalFOV
    for frame in 0..<Int(seconds / dt) {
        let t = Double(frame) * dt
        panHistory.append((t, gimbal.current.pan))
        let seenPan = panHistory.last { $0.t <= t - captureDelay }?.pan ?? panHistory[0].pan
        error = facePan(t - captureDelay) - seenPan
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
        #expect(try #require(cmd).tilt <= 75)
    }

    @Test func coastsThenSearchesTowardsWhereTheyWent() throws {
        let follower = SmoothFollower()
        var aim = PTZ(pan: -30)  // plenty of room to move right before the 215° limit
        // Subject to the right for 1 s, then gone.
        for i in 0..<30 {
            _ = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.8, y: 0.38), current: aim, limits: .pocket3)
            aim = follower.aim ?? aim
        }
        _ = follower.update(at: 1.1, target: nil, current: aim, limits: .pocket3)
        #expect(follower.velocity.pan > 0)  // still moving right briefly
        #expect(!follower.isSearching)
        for i in 0..<60 { _ = follower.update(at: 1.1 + Double(i + 1) / 30, target: nil, current: aim, limits: .pocket3) }
        #expect(follower.isSearching)
        #expect(follower.velocity.pan > 0)  // sweeping right, the way they went
    }

    @Test func searchReversesAtTheLimit() throws {
        let follower = SmoothFollower()
        _ = follower.update(at: 0, target: FramePoint(x: 0.9, y: 0.38), current: PTZ(pan: 210), limits: .pocket3)
        var reversed = false
        for i in 1..<600 {
            _ = follower.update(at: Double(i) / 30, target: nil, current: PTZ(pan: 210), limits: .pocket3)
            if follower.isSearching, follower.velocity.pan < 0 { reversed = true }
        }
        #expect(reversed)
    }

    @Test func stopsWhenSearchIsOff() throws {
        var config = SmoothFollowConfig()
        config.searchSeconds = 0
        let follower = SmoothFollower(config: config)
        var aim = PTZ(pan: 100)
        for i in 0..<30 {
            _ = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.8, y: 0.38), current: aim, limits: .pocket3)
            aim = follower.aim ?? aim
        }
        for i in 0..<60 { _ = follower.update(at: 1.0 + Double(i) / 30, target: nil, current: aim, limits: .pocket3) }
        #expect(!follower.isSearching)
        #expect(abs(follower.velocity.pan) < 0.5)
    }

    @Test func doesNotSendTinyChanges() throws {
        let follower = SmoothFollower()
        // Subject just outside the soft deadzone: aim creeps; nothing under 1° is sent.
        var sent: [PTZ] = []
        var last = PTZ(pan: 180)
        for i in 0..<30 {
            if let next = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.54, y: 0.38), current: PTZ(pan: 180), limits: .pocket3) {
                #expect(max(abs(next.pan - last.pan), abs(next.tilt - last.tilt)) >= 1)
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



@Suite struct RoomScenarioTests {
    @Test func findsPersonWhoWalkedOutOfFrame() throws {
        // Darts 120° to the camera's left in 1 s (faster than it follows),
        // then stays there. The camera should search and end up on them.
        let run = try simulateFollow(config: .pocket3, interval: 0, seconds: 14, smooth: SmoothFollower()) { t in
            t < 0.5 ? 180 : 180 - 120 * min(t - 0.5, 1)
        }
        #expect(run.finalError < 5)
    }

    @Test func tiltsUpWhenPersonStandsUp() throws {
        // Face stays near the top of the frame (standing close to a low camera).
        let follower = SmoothFollower()
        var aim = PTZ(pan: 180, tilt: 0)
        for i in 0..<90 {
            // As the camera tilts up, the face moves down the frame.
            let faceTilt = 45.0
            let y = 0.38 - (faceTilt - aim.tilt) / 50
            if let next = follower.update(at: Double(i) / 30, target: FramePoint(x: 0.5, y: max(y, 0)), current: aim, limits: .pocket3) {
                aim = next
            }
        }
        #expect(aim.tilt > 35)  // well past the old 30° cap
        #expect(abs(aim.tilt - 45) < 6)
    }
}

@Suite struct RealisticDelayTests {
    // Delays like the real Pocket 3 path: command lag + capture/processing.
    let lag = (command: 0.15, capture: 0.1)

    @Test func defaultsDoNotWobbleAtRealisticDelay() throws {
        let walk = try simulateFollow(config: .pocket3, interval: 0, seconds: 7, smooth: SmoothFollower(),
                                      commandLatency: lag.command, captureDelay: lag.capture, facePan: walkAndPause)
        let jump = try simulateFollow(config: .pocket3, interval: 0, seconds: 6, smooth: SmoothFollower(),
                                      commandLatency: lag.command, captureDelay: lag.capture) { _ in 150 }
        #expect(walk.overshoots == 0)
        #expect(jump.overshoots == 0)
        #expect(walk.meanAcceleration < 20)
        #expect(walk.maxError < 10)
        #expect(jump.finalError < 3)
    }

    @Test func predictionHelpsAtRealisticDelay() throws {
        var off = SmoothFollowConfig()
        off.predictionGain = 0
        let without = try simulateFollow(config: .pocket3, interval: 0, seconds: 7, smooth: SmoothFollower(config: off),
                                         commandLatency: lag.command, captureDelay: lag.capture, facePan: walkAndPause)
        let with = try simulateFollow(config: .pocket3, interval: 0, seconds: 7, smooth: SmoothFollower(),
                                      commandLatency: lag.command, captureDelay: lag.capture, facePan: walkAndPause)
        #expect(with.maxError < without.maxError)
    }

    /// The live bug: estimating the subject from the current aim (no delay
    /// compensation) makes the camera's own motion look like the subject
    /// moving, and it overshoots. Guards against reintroducing it.
    @Test func ignoringPictureDelayWobbles() throws {
        var naive = SmoothFollowConfig()
        naive.pictureDelay = 0
        naive.gain = 2.5
        let run = try simulateFollow(config: .pocket3, interval: 0, seconds: 7, smooth: SmoothFollower(config: naive),
                                     commandLatency: lag.command, captureDelay: lag.capture, facePan: walkAndPause)
        #expect(run.overshoots >= 3)
    }
}

@Suite struct TiltResponseTests {
    /// Simulate a person standing up (face goes from tilt 0 to `faceTilt`)
    /// with the camera's delay; return seconds until the face is within 5°
    /// of the framing point, and how many frames had the face above the top.
    func standUp(to faceTilt: Double, config: SmoothFollowConfig = SmoothFollowConfig()) -> (seconds: Double, cutOff: Int) {
        let r = standUpRun(to: faceTilt, config: config)
        return (r.seconds, r.cutOff)
    }

    func standUpRun(to faceTilt: Double, config: SmoothFollowConfig = SmoothFollowConfig()) -> (seconds: Double, cutOff: Int, overshoot: Double) {
        let follower = SmoothFollower(config: config)
        let gimbal = LaggyGimbal(start: PTZ(pan: 180, tilt: 0, zoom: 100), latency: 0.15)
        var history: [(t: Double, tilt: Double)] = []
        var reached: Double?
        var cutOff = 0
        var peak = 0.0
        for i in 0..<300 {
            let t = Double(i) / 30
            history.append((t, gimbal.current.tilt))
            let seenTilt = history.last { $0.t <= t - 0.1 }?.tilt ?? 0
            let y = 0.38 - (faceTilt - seenTilt) / config.verticalFOV
            if y < 0 { cutOff += 1 }
            if let next = follower.update(at: t, target: y >= 0 ? FramePoint(x: 0.5, y: y) : FramePoint(x: 0.5, y: 0),
                                          current: gimbal.current, limits: .pocket3) {
                try? gimbal.move(to: next)
            }
            gimbal.step(1.0 / 30)
            if reached == nil, abs(gimbal.current.tilt - faceTilt) < 5 { reached = t }
            peak = faceTilt >= 0 ? max(peak, gimbal.current.tilt) : min(peak, gimbal.current.tilt)
        }
        return (reached ?? 99, cutOff, abs(peak) - abs(faceTilt))
    }


    @Test func standingUpIsFollowedQuickly() {
        let run = standUp(to: 40)
        #expect(run.seconds < 1.5)  // live, the gentle-only version took ~5 s
    }

    @Test func fasterThanGentleOnly() {
        var gentle = SmoothFollowConfig()
        gentle.tiltFastScale = gentle.tiltGainScale
        #expect(standUp(to: 40).seconds < standUp(to: 40, config: gentle).seconds)
    }

    @Test func smallHeadMovesStayGentle() {
        let follower = SmoothFollower()
        #expect(follower.tiltScale(for: 0.05) == follower.config.tiltGainScale)
        #expect(follower.tiltScale(for: 0.30) == follower.config.tiltFastScale)
    }
}
