/// A point in a video frame, normalized to 0...1 with the origin at the top-left.
public struct FramePoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let center = FramePoint(x: 0.5, y: 0.5)
}

public struct FollowConfig: Equatable, Sendable {
    /// Horizontal / vertical field of view at 1x zoom, in degrees. The
    /// Pocket 3's 80° is diagonal: ~72° wide, ~45° tall in 16:9.
    public var horizontalFOV: Double = 72
    public var verticalFOV: Double = 45
    /// No correction while the target is within this fraction of the frame
    /// from the centre, so the camera doesn't hunt.
    public var deadzone: Double = 0.08
    /// Fraction of the angular error corrected per update (0...1).
    public var gain: Double = 0.6
    /// Largest correction per update, in degrees, to keep motion smooth.
    public var maxStepDegrees: Double = 8
    /// Axis directions (+1 or -1). Verified on a Pocket 3 over UVC: positive
    /// pan turns right and positive tilt points up, so both are +1.
    public var panSign: Double = 1
    public var tiltSign: Double = 1

    public init() {}

    /// Settings for the real Pocket 3, tuned in a simulation using its
    /// measured response (moves settle in ~0.2 s). Placeholder field of view
    /// until calibrated.
    public static var pocket3: FollowConfig {
        var config = FollowConfig()
        config.gain = 0.8
        config.maxStepDegrees = 8
        return config
    }

    /// Seconds between gimbal commands for the Pocket 3: no faster than the
    /// head completes a move, so it doesn't chase its own lag.
    public static let pocket3Interval = 0.2
}

/// Turns "where is the subject in the frame" into the next gimbal position.
///
/// Proportional control with a deadzone and a per-step cap. Pure logic, so
/// it is unit-tested without hardware and shared by the simulated and real
/// gimbals.
public struct FollowController: Sendable {
    public var config: FollowConfig

    public init(config: FollowConfig = FollowConfig()) {
        self.config = config
    }

    /// Next position that moves `target` towards the frame centre, or nil if
    /// no move is needed (inside the deadzone, or already at the limit).
    public func next(current: PTZ, target: FramePoint, limits: GimbalLimits) -> PTZ? {
        let dx = target.x - 0.5
        let dy = target.y - 0.5
        let zoom = max(current.zoomFactor, 1)

        var next = current
        if abs(dx) > config.deadzone {
            // Subject right of centre -> pan right (positive, before panSign).
            let error = dx * config.horizontalFOV / zoom
            next.pan += config.panSign * step(for: error)
        }
        if abs(dy) > config.deadzone {
            // Subject above centre (dy < 0) -> tilt up (positive).
            let error = -dy * config.verticalFOV / zoom
            next.tilt += config.tiltSign * step(for: error)
        }
        let clamped = limits.clamp(next)
        return clamped == current ? nil : clamped
    }

    private func step(for errorDegrees: Double) -> Double {
        let raw = errorDegrees * config.gain
        return min(max(raw, -config.maxStepDegrees), config.maxStepDegrees)
    }
}
