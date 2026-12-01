/// Pan/tilt/zoom position of the gimbal.
///
/// - `pan`, `tilt`: degrees. Positive tilt points the camera up.
/// - `zoom`: UVC zoom units; 100 is 1x and 400 is 4x on the Pocket 3.
public struct PTZ: Equatable, Sendable, Codable {
    public var pan: Double
    public var tilt: Double
    public var zoom: Int

    public init(pan: Double = 0, tilt: Double = 0, zoom: Int = 100) {
        self.pan = pan
        self.tilt = tilt
        self.zoom = zoom
    }

    /// Magnification relative to the widest setting.
    public var zoomFactor: Double { Double(zoom) / 100 }
}

/// Mechanical/optical range a gimbal accepts.
public struct GimbalLimits: Equatable, Sendable {
    public var pan: ClosedRange<Double>
    public var tilt: ClosedRange<Double>
    public var zoom: ClosedRange<Int>

    public init(pan: ClosedRange<Double>, tilt: ClosedRange<Double>, zoom: ClosedRange<Int>) {
        self.pan = pan
        self.tilt = tilt
        self.zoom = zoom
    }

    /// Usable ranges of the Osmo Pocket 3 in webcam (UVC) mode, measured on
    /// hardware. The camera reports pan -35…215° but stops at 0°; ~180° faces
    /// forward, so it can turn 180° left but only 35° right from forward.
    public static let pocket3 = GimbalLimits(pan: 0...215, tilt: -90...90, zoom: 100...400)

    public func clamp(_ ptz: PTZ) -> PTZ {
        PTZ(
            pan: min(max(ptz.pan, pan.lowerBound), pan.upperBound),
            tilt: min(max(ptz.tilt, tilt.lowerBound), tilt.upperBound),
            zoom: min(max(ptz.zoom, zoom.lowerBound), zoom.upperBound)
        )
    }
}

/// Something that can point a camera: the real Pocket 3 over USB, or a simulation.
public protocol GimbalDriver: AnyObject {
    var limits: GimbalLimits { get }
    func position() throws -> PTZ
    /// Move to an absolute position. Out-of-range values are clamped.
    func move(to target: PTZ) throws
}

/// In-memory gimbal for development without hardware. Moves instantly.
public final class SimulatedGimbal: GimbalDriver {
    public let limits: GimbalLimits
    public private(set) var current: PTZ
    /// Every position the gimbal was commanded to, after clamping.
    public private(set) var history: [PTZ] = []

    public init(limits: GimbalLimits = .pocket3, start: PTZ = PTZ()) {
        self.limits = limits
        self.current = limits.clamp(start)
    }

    public func position() throws -> PTZ { current }

    public func move(to target: PTZ) throws {
        current = limits.clamp(target)
        history.append(current)
    }
}
