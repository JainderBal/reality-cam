import Foundation

/// Settings for `SmoothFollower`.
public struct SmoothFollowConfig: Equatable, Sendable {
    /// Field of view at 1x zoom, in degrees (placeholders until calibrated).
    public var horizontalFOV: Double = 80
    public var verticalFOV: Double = 50
    /// Speed command per degree of error (1/s). Higher reacts faster.
    public var gain: Double = 2.5
    /// Top speed, deg/s.
    public var maxSpeed: Double = 60
    /// How quickly speed may change, deg/s². Lower is smoother.
    public var maxAcceleration: Double = 150
    /// Error (fraction of the frame from centre) treated as "close enough";
    /// speed ramps up smoothly beyond it instead of switching on.
    public var softDeadzone: Double = 0.03
    /// Smoothing of the subject's position between frames (0…1; 1 = none).
    public var positionSmoothing: Double = 0.35
    /// Smallest change worth sending; the Pocket 3 ignores less than 1°.
    public var minimumStep: Double = 1.0
    /// Tilt range allowed while following, so it never ends up on the ceiling.
    public var followTilt: ClosedRange<Double> = -30...30
    /// Keep moving at a decaying speed for this long after losing the subject.
    public var coastSeconds: Double = 0.6

    public init() {}
}

/// Follows a subject the way a camera operator does: steers a moving aim
/// point at a controlled speed that ramps up and down, and sends small
/// position updates every frame. This avoids the stop-start motion of
/// sending a large jump a few times a second.
///
/// The error is measured from the image (where the subject is in the frame),
/// so lag between the aim point and the real camera is corrected naturally.
public final class SmoothFollower {
    public var config: SmoothFollowConfig
    public private(set) var aim: PTZ?
    public private(set) var velocity = (pan: 0.0, tilt: 0.0)
    private var lastSent: PTZ?
    private var lastTime: Double?
    private var lastSeen: Double?
    private var filtered: FramePoint?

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
    }

    /// One frame. `target` is the subject's position in the frame, or nil if
    /// not visible. Returns a position to send, or nil if nothing changed enough.
    public func update(at t: Double, target: FramePoint?, current: PTZ, limits: GimbalLimits) -> PTZ? {
        let dt = min(max(t - (lastTime ?? t), 0), 0.2)
        lastTime = t
        if aim == nil {
            aim = current
            lastSent = current
        }
        guard var aim else { return nil }
        let zoom = max(current.zoomFactor, 1)

        var desired = (pan: 0.0, tilt: 0.0)
        if let target {
            let a = config.positionSmoothing
            let point = filtered.map { FramePoint(x: $0.x + a * (target.x - $0.x), y: $0.y + a * (target.y - $0.y)) } ?? target
            filtered = point
            lastSeen = t
            let ex = softened(point.x - 0.5) * config.horizontalFOV / zoom
            let ey = -softened(point.y - 0.5) * config.verticalFOV / zoom
            desired = (clampSpeed(config.gain * ex), clampSpeed(config.gain * ey))
        } else if let seen = lastSeen, t - seen < config.coastSeconds {
            // Briefly keep going the way the subject was heading, slowing down.
            let keep = 1 - (t - seen) / config.coastSeconds
            desired = (velocity.pan * keep, velocity.tilt * keep)
        } else {
            filtered = nil
        }

        let maxChange = config.maxAcceleration * dt
        velocity.pan += max(-maxChange, min(maxChange, desired.pan - velocity.pan))
        velocity.tilt += max(-maxChange, min(maxChange, desired.tilt - velocity.tilt))

        aim.pan += velocity.pan * dt
        aim.tilt += velocity.tilt * dt
        aim.zoom = current.zoom
        let tiltRange = max(config.followTilt.lowerBound, limits.tilt.lowerBound)...min(config.followTilt.upperBound, limits.tilt.upperBound)
        if aim.pan < limits.pan.lowerBound || aim.pan > limits.pan.upperBound {
            aim.pan = min(max(aim.pan, limits.pan.lowerBound), limits.pan.upperBound)
            velocity.pan = 0
        }
        if aim.tilt < tiltRange.lowerBound || aim.tilt > tiltRange.upperBound {
            aim.tilt = min(max(aim.tilt, tiltRange.lowerBound), tiltRange.upperBound)
            velocity.tilt = 0
        }
        self.aim = aim

        guard let sent = lastSent,
              abs(aim.pan - sent.pan) >= config.minimumStep || abs(aim.tilt - sent.tilt) >= config.minimumStep
        else { return nil }
        lastSent = aim
        return aim
    }

    /// Zero within the soft deadzone, then grows linearly from its edge.
    private func softened(_ e: Double) -> Double {
        let d = config.softDeadzone
        return abs(e) <= d ? 0 : (e > 0 ? e - d : e + d)
    }

    private func clampSpeed(_ v: Double) -> Double {
        min(max(v, -config.maxSpeed), config.maxSpeed)
    }
}
