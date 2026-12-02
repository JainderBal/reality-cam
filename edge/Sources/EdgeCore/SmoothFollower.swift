import Foundation

/// Settings for `SmoothFollower`.
public struct SmoothFollowConfig: Equatable, Sendable {
    /// Field of view at 1x zoom, in degrees. The Pocket 3's 80° is diagonal;
    /// in a 16:9 frame that is ~72° wide and ~45° tall.
    public var horizontalFOV: Double = 72
    public var verticalFOV: Double = 45
    /// Speed command per degree of error (1/s). Higher reacts faster; tuned
    /// with prediction at the Pocket 3's measured delay so it doesn't wobble.
    public var gain: Double = 2.0
    /// How much of the subject's own estimated speed to add, so the camera
    /// leads a walking person instead of always catching up (0 = off).
    public var predictionGain: Double = 0.8
    /// Top speed, deg/s (the Pocket 3 can do 180).
    public var maxSpeed: Double = 90
    /// How quickly speed may change, deg/s². Lower is smoother.
    public var maxAcceleration: Double = 180
    /// Error (fraction of the frame from the framing point) treated as
    /// "close enough"; speed ramps up smoothly beyond it.
    public var softDeadzone: Double = 0.03
    /// Tilt is gentler than pan: sitting and standing are quick, short moves
    /// that prediction overshoots, and small head bobs shouldn't move it.
    public var tiltGainScale: Double = 0.85
    /// ...but big vertical errors (standing up, sitting down) get a faster
    /// response: the tilt gain ramps from `tiltGainScale` at `tiltCalmError`
    /// (fraction of the frame) up to `tiltFastScale` at `tiltFastError`.
    public var tiltFastScale: Double = 1.3
    public var tiltCalmError: Double = 0.12
    public var tiltFastError: Double = 0.25
    public var tiltPredictionScale: Double = 0.4
    public var tiltDeadzone: Double = 0.03
    /// Where the subject's face should sit in the frame (0…1 from the left /
    /// top). 0.38 down leaves headroom, as a camera operator would.
    public var framing = FramePoint(x: 0.5, y: 0.38)
    /// Smoothing of the subject's position between frames (0…1; 1 = none).
    public var positionSmoothing: Double = 0.6
    /// Smallest change worth sending; the Pocket 3 ignores less than 1°.
    public var minimumStep: Double = 1.0
    /// Tilt range allowed while following (the camera itself allows ±90°).
    public var followTilt: ClosedRange<Double> = -75...75
    /// Keep moving at a decaying speed for this long after losing the subject.
    public var coastSeconds: Double = 0.6
    /// Then sweep the room once looking for anyone: to one end of the pan
    /// range and back to the other. This caps how long that may take (0 =
    /// never search).
    public var searchSeconds: Double = 40
    /// Pan speed while sweeping, deg/s.
    public var searchSpeed: Double = 40
    /// How far behind its aim the camera's picture is (command delay plus
    /// capture/processing delay), in seconds. The subject's position in the
    /// room is estimated from where the camera was aimed this long ago;
    /// using the current aim makes the camera's own motion look like the
    /// subject moving, which overshoots.
    public var pictureDelay: Double = 0.25

    public init() {}
}

/// Follows a subject the way a camera operator does: steers a moving aim
/// point at a controlled speed that ramps up and down, leads a moving subject,
/// and sends small position updates every frame. When the subject is lost it
/// keeps going briefly, then makes exactly one sweep of the room: to one end
/// of the pan range (towards where they went, unless told otherwise) and back
/// to the other end. Then it stops and reports `searchFinished`.
///
/// The error is measured from the image (where the subject is in the frame),
/// so lag between the aim point and the real camera is corrected naturally.
public final class SmoothFollower {
    public var config: SmoothFollowConfig
    public private(set) var aim: PTZ?
    public private(set) var velocity = (pan: 0.0, tilt: 0.0)
    /// True while sweeping the room for a lost subject.
    public private(set) var isSearching = false
    /// True once a full sweep found nobody (until someone is seen again).
    public private(set) var searchFinished = false
    /// Direction (+1 right, -1 left) for the next sweep, overriding the
    /// subject's last direction, e.g. away from the door after an exit.
    public var nextSearchDirection: Double?
    /// 0 = not sweeping, 1 = first leg, 2 = back across to the other end.
    private var searchLeg = 0
    private var lastSent: PTZ?
    private var lastTime: Double?
    private var lastSeen: Double?
    private var filtered: FramePoint?
    private var subjectWorld: (pan: Double, tilt: Double)?
    private var subjectVelocity = (pan: 0.0, tilt: 0.0)
    private var searchDirection = 1.0
    private var aimHistory: [(t: Double, pan: Double, tilt: Double)] = []

    public init(config: SmoothFollowConfig = SmoothFollowConfig()) {
        self.config = config
    }

    /// Forget motion state (after hold/wide or a manual move).
    public func reset() {
        aim = nil
        velocity = (0, 0)
        lastSent = nil
        lastTime = nil
        lastSeen = nil
        filtered = nil
        subjectWorld = nil
        subjectVelocity = (0, 0)
        isSearching = false
        searchFinished = false
        searchLeg = 0
        nextSearchDirection = nil
        aimHistory = []
    }

    /// Start sweeping the room now, as if the subject had just been lost:
    /// used to find someone who hasn't been seen yet.
    public func beginSearch(at t: Double, direction: Double = 1) {
        lastSeen = t - config.coastSeconds
        lastTime = lastTime ?? t
        searchDirection = direction >= 0 ? 1 : -1
        nextSearchDirection = searchDirection
        searchLeg = 0
        searchFinished = false
        velocity = (0, 0)
    }

    /// Snap the aim to where the camera really is (if they drifted apart,
    /// e.g. the camera ignored a command).
    public func resync(to actual: PTZ) {
        aim = actual
        lastSent = actual
        aimHistory = []
    }

    /// Where the camera was aimed `pictureDelay` seconds before `t`.
    private func aimSeen(at t: Double, fallback: PTZ) -> (pan: Double, tilt: Double) {
        let then = t - config.pictureDelay
        if let past = aimHistory.last(where: { $0.t <= then }) { return (past.pan, past.tilt) }
        if let oldest = aimHistory.first { return (oldest.pan, oldest.tilt) }
        return (fallback.pan, fallback.tilt)
    }

    /// One frame. `target` is the subject's face position in the frame, or nil
    /// if not visible. Returns a position to send, or nil if nothing changed
    /// enough to send.
    public func update(at t: Double, target: FramePoint?, current: PTZ, limits: GimbalLimits) -> PTZ? {
        let dt = min(max(t - (lastTime ?? t), 0), 0.2)
        lastTime = t
        if aim == nil {
            aim = current
            lastSent = current
        }
        guard var aim else { return nil }
        let zoom = max(current.zoomFactor, 1)
        let tiltRange =
            max(config.followTilt.lowerBound, limits.tilt.lowerBound)...min(config.followTilt.upperBound, limits.tilt.upperBound)

        var desired = (pan: 0.0, tilt: 0.0)
        isSearching = false
        if let target {
            let a = config.positionSmoothing
            let point = filtered.map { FramePoint(x: $0.x + a * (target.x - $0.x), y: $0.y + a * (target.y - $0.y)) } ?? target
            filtered = point
            lastSeen = t
            searchLeg = 0
            searchFinished = false
            let rawX = (point.x - config.framing.x) * config.horizontalFOV / zoom
            let rawY = -(point.y - config.framing.y) * config.verticalFOV / zoom

            // Where the subject is in the room, and how fast that is changing,
            // judged from where the camera was when this picture was taken.
            let seen = aimSeen(at: t, fallback: aim)
            let world = (pan: seen.pan + rawX, tilt: seen.tilt + rawY)
            if let previous = subjectWorld, dt > 0 {
                let b = 0.3
                subjectVelocity.pan += b * ((world.pan - previous.pan) / dt - subjectVelocity.pan)
                subjectVelocity.tilt += b * ((world.tilt - previous.tilt) / dt - subjectVelocity.tilt)
            }
            subjectWorld = world
            if abs(rawX) > 1 { searchDirection = rawX > 0 ? 1 : -1 }

            let ex = softened(point.x - config.framing.x, config.softDeadzone) * config.horizontalFOV / zoom
            let ey = -softened(point.y - config.framing.y, config.tiltDeadzone) * config.verticalFOV / zoom
            desired = (
                clampSpeed(config.gain * ex + config.predictionGain * subjectVelocity.pan),
                clampSpeed(config.gain * tiltScale(for: abs(point.y - config.framing.y)) * ey
                    + config.predictionGain * config.tiltPredictionScale * subjectVelocity.tilt)
            )
        } else if let seen = lastSeen, t - seen < config.coastSeconds {
            // Briefly keep going the way the subject was heading, slowing down.
            let keep = 1 - (t - seen) / config.coastSeconds
            desired = (velocity.pan * keep, velocity.tilt * keep)
            if abs(subjectVelocity.pan) > 5 { searchDirection = subjectVelocity.pan > 0 ? 1 : -1 }
        } else if let seen = lastSeen, !searchFinished, t - seen < config.coastSeconds + config.searchSeconds {
            // One sweep of the room: to one end, then back to the other end,
            // drifting tilt back to level. Then stop.
            if searchLeg == 0 {
                searchLeg = 1
                if let direction = nextSearchDirection { searchDirection = direction >= 0 ? 1 : -1 }
                nextSearchDirection = nil
            }
            filtered = nil
            subjectWorld = nil
            subjectVelocity = (0, 0)
            let atEnd = searchDirection > 0
                ? aim.pan >= limits.pan.upperBound - 1
                : aim.pan <= limits.pan.lowerBound + 1
            if atEnd {
                if searchLeg == 1 {
                    searchLeg = 2
                    searchDirection = -searchDirection
                } else {
                    searchFinished = true
                    searchLeg = 0
                }
            }
            if !searchFinished {
                isSearching = true
                desired = (config.searchSpeed * searchDirection, clampSpeed(-config.gain * aim.tilt * 0.5))
            }
        } else {
            if let seen = lastSeen, t - seen >= config.coastSeconds + config.searchSeconds, config.searchSeconds > 0 {
                searchFinished = true  // ran out of time
            }
            filtered = nil
            subjectWorld = nil
            subjectVelocity = (0, 0)
        }

        let maxChange = config.maxAcceleration * dt
        velocity.pan += max(-maxChange, min(maxChange, desired.pan - velocity.pan))
        velocity.tilt += max(-maxChange, min(maxChange, desired.tilt - velocity.tilt))

        aim.pan += velocity.pan * dt
        aim.tilt += velocity.tilt * dt
        aim.zoom = current.zoom
        if aim.pan < limits.pan.lowerBound || aim.pan > limits.pan.upperBound {
            aim.pan = min(max(aim.pan, limits.pan.lowerBound), limits.pan.upperBound)
            velocity.pan = 0
        }
        if aim.tilt < tiltRange.lowerBound || aim.tilt > tiltRange.upperBound {
            aim.tilt = min(max(aim.tilt, tiltRange.lowerBound), tiltRange.upperBound)
            velocity.tilt = 0
        }
        self.aim = aim
        aimHistory.append((t, aim.pan, aim.tilt))
        aimHistory.removeAll { $0.t < t - 2 * config.pictureDelay - 0.5 }

        guard let sent = lastSent,
              abs(aim.pan - sent.pan) >= config.minimumStep || abs(aim.tilt - sent.tilt) >= config.minimumStep
        else { return nil }
        lastSent = aim
        return aim
    }

    /// Tilt gain for a vertical error (fraction of the frame): gentle for
    /// small errors, faster for large ones.
    func tiltScale(for error: Double) -> Double {
        let span = max(config.tiltFastError - config.tiltCalmError, 1e-6)
        let f = min(max((error - config.tiltCalmError) / span, 0), 1)
        return config.tiltGainScale + f * (config.tiltFastScale - config.tiltGainScale)
    }

    /// Zero within the soft deadzone, then grows linearly from its edge.
    private func softened(_ e: Double, _ d: Double) -> Double {
        return abs(e) <= d ? 0 : (e > 0 ? e - d : e + d)
    }

    private func clampSpeed(_ v: Double) -> Double {
        min(max(v, -config.maxSpeed), config.maxSpeed)
    }
}
