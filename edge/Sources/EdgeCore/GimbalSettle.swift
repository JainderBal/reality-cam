import Foundation

public struct SettleResult: Equatable, Sendable {
    /// True if the gimbal reached the target within the timeout.
    public var reached: Bool
    /// Seconds until it reached the target (or until timeout).
    public var elapsed: Double
    /// Last position read back.
    public var final: PTZ
    /// Every position read back, with its time.
    public var samples: [(t: Double, ptz: PTZ)]

    public static func == (a: SettleResult, b: SettleResult) -> Bool {
        a.reached == b.reached && a.elapsed == b.elapsed && a.final == b.final
            && a.samples.map(\.ptz) == b.samples.map(\.ptz)
    }
}

/// Reads the gimbal position every `interval` seconds for `duration` seconds.
/// Used to see whether something else (e.g. DJI ActiveTrack) moves it.
public func samplePositions(
    _ gimbal: GimbalDriver,
    for duration: Double,
    every interval: Double = 0.5,
    clock: () -> Double = { ProcessInfo.processInfo.systemUptime },
    sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }
) throws -> [(t: Double, ptz: PTZ)] {
    let start = clock()
    var samples: [(t: Double, ptz: PTZ)] = []
    while true {
        let t = clock() - start
        samples.append((t, try gimbal.position()))
        if t >= duration { return samples }
        sleep(interval)
    }
}

/// Polls a gimbal until it is within `tolerance` degrees of `target` on pan
/// and tilt (and at the target zoom), or `timeout` seconds pass. `clock` and
/// `sleep` are injectable for tests.
public func waitUntilSettled(
    _ gimbal: GimbalDriver,
    at target: PTZ,
    tolerance: Double = 1.0,
    timeout: Double = 3.0,
    pollInterval: Double = 0.05,
    clock: () -> Double = { ProcessInfo.processInfo.systemUptime },
    sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }
) throws -> SettleResult {
    let start = clock()
    var samples: [(t: Double, ptz: PTZ)] = []
    while true {
        let ptz = try gimbal.position()
        let t = clock() - start
        samples.append((t, ptz))
        let reached =
            abs(ptz.pan - target.pan) <= tolerance && abs(ptz.tilt - target.tilt) <= tolerance
            && ptz.zoom == target.zoom
        if reached || t >= timeout {
            return SettleResult(reached: reached, elapsed: t, final: ptz, samples: samples)
        }
        sleep(pollInterval)
    }
}
