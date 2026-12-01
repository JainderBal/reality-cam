/// Per-frame perception + camera steering, independent of where frames come from.
///
/// Feed it each frame's face detections; it assigns track IDs, emits
/// observations, and steers the gimbal according to the current
/// `FollowDirective` (set by the agent):
///
/// - `.auto`: follow the largest face, staying locked on it until it is lost,
///   so the camera doesn't jump between people.
/// - `.track(id)`: follow that face only; if it leaves the frame, hold.
/// - `.hold` / `.wide`: don't move (wide zooms out first).
///
/// Not thread-safe: call from one queue.
public final class PerceptionPipeline {
    public let gimbal: GimbalDriver
    public var follow: FollowController
    /// Minimum seconds between gimbal commands.
    public var gimbalInterval: Double

    public private(set) var directive: FollowDirective
    public private(set) var followedTrackID: Int?
    private var tracker: FaceTracker
    private var lastGimbalCommandAt: Double?
    private var lastStatus: FollowStatus?

    public init(
        gimbal: GimbalDriver,
        follow: FollowController = FollowController(),
        tracker: FaceTracker = FaceTracker(),
        gimbalInterval: Double = 0.1,
        directive: FollowDirective = .auto
    ) {
        self.gimbal = gimbal
        self.follow = follow
        self.tracker = tracker
        self.gimbalInterval = gimbalInterval
        self.directive = directive
    }

    /// Convenience for callers that only want following on or off.
    public convenience init(
        gimbal: GimbalDriver,
        follow: FollowController = FollowController(),
        tracker: FaceTracker = FaceTracker(),
        gimbalInterval: Double = 0.1,
        followingEnabled: Bool
    ) {
        self.init(gimbal: gimbal, follow: follow, tracker: tracker, gimbalInterval: gimbalInterval,
                  directive: followingEnabled ? .auto : .hold)
    }

    public struct FrameResult: Equatable {
        public var observations: [FaceObservation]
        /// Position the gimbal was commanded to this frame, if any.
        public var gimbalMove: PTZ?
        /// Set when the mode, target or state changed this frame.
        public var status: FollowStatus?
    }

    /// Change what the camera follows. `.wide` zooms out immediately.
    public func setDirective(_ new: FollowDirective) throws {
        directive = new
        switch new {
        case .auto: break  // keep any current lock
        case .track(let id): followedTrackID = id
        case .hold: followedTrackID = nil
        case .wide:
            followedTrackID = nil
            var target = try gimbal.position()
            target.zoom = gimbal.limits.zoom.lowerBound
            try gimbal.move(to: target)
        }
    }

    /// Process one frame. `t` is seconds since the recording started.
    public func process(_ detections: [FaceDetection], at t: Double) throws -> FrameResult {
        let ids = tracker.update(detections)
        let observations = zip(detections, ids).map { detection, id in
            FaceObservation(t: t, trackID: id, box: detection.box, confidence: detection.confidence)
        }

        let target: FaceObservation?
        let state: FollowState
        switch directive {
        case .hold, .wide:
            target = nil
            state = .idle
        case .track(let id):
            target = observations.first { $0.trackID == id }
            state = target == nil ? .lost : .tracking
        case .auto:
            // Keep following the same face while visible; otherwise pick the largest.
            target =
                observations.first { $0.trackID == followedTrackID }
                ?? observations.max { $0.box.area < $1.box.area }
            followedTrackID = target?.trackID
            state = target == nil ? .idle : .tracking
        }

        var result = FrameResult(observations: observations, gimbalMove: nil, status: nil)
        let status = FollowStatus(t: t, mode: directive.mode, target: directive.trackID ?? followedTrackID, state: state)
        if lastStatus.map({ ($0.mode, $0.target, $0.state) != (status.mode, status.target, status.state) }) ?? true {
            result.status = status
            lastStatus = status
        }

        guard let target else { return result }
        if let last = lastGimbalCommandAt, t - last < gimbalInterval { return result }
        let current = try gimbal.position()
        guard let next = follow.next(current: current, target: target.box.center, limits: gimbal.limits) else {
            return result
        }
        try gimbal.move(to: next)
        lastGimbalCommandAt = t
        result.gimbalMove = next
        return result
    }
}
