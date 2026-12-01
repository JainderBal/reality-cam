import Foundation

/// Decides when the camera's video has stalled and a recovery should be
/// attempted, with a cap on attempts so a dead camera doesn't loop forever.
///
/// Feed it the frame rate measured over each check period. Pure logic, so it
/// is unit-tested; the agent performs the actual recovery.
public struct StallWatchdog: Sendable {
    /// Below this many frames per second counts as stalled.
    public var minimumFPS: Double = 5
    /// Consecutive stalled periods before acting.
    public var periodsToAct = 3
    /// At most this many recoveries within `attemptWindow` seconds.
    public var maxAttempts = 3
    public var attemptWindow: Double = 600

    private var slowPeriods = 0
    private var attempts: [Double] = []

    public init() {}

    public enum Decision: Equatable, Sendable {
        /// Video is fine (or not stalled long enough yet).
        case ok
        /// Stalled: try to recover now.
        case recover
        /// Stalled, but too many recent attempts: give up and alert.
        case giveUp
    }

    /// Record one period's frame rate at time `now` (seconds).
    public mutating func observe(fps: Double, at now: Double) -> Decision {
        guard fps < minimumFPS else {
            slowPeriods = 0
            return .ok
        }
        slowPeriods += 1
        guard slowPeriods >= periodsToAct else { return .ok }
        slowPeriods = 0
        attempts.removeAll { now - $0 > attemptWindow }
        guard attempts.count < maxAttempts else { return .giveUp }
        attempts.append(now)
        return .recover
    }
}

/// A gimbal whose underlying driver can be swapped, so the pipeline keeps
/// working after the camera is reconnected (the old USB handle is invalid).
public final class SwappableGimbal: GimbalDriver, @unchecked Sendable {
    private var inner: GimbalDriver
    private let lock = NSLock()

    public init(_ inner: GimbalDriver) {
        self.inner = inner
    }

    public func replace(with new: GimbalDriver) {
        lock.lock()
        inner = new
        lock.unlock()
    }

    private var current: GimbalDriver {
        lock.lock()
        defer { lock.unlock() }
        return inner
    }

    public var limits: GimbalLimits { current.limits }
    public func position() throws -> PTZ { try current.position() }
    public func move(to target: PTZ) throws { try current.move(to: target) }
}
