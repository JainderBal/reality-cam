/// Per-frame perception + camera steering, independent of where frames come from.
///
/// Feed it each frame's face detections; it assigns track IDs, emits
/// observations, and steers the gimbal towards the followed face. It locks on
/// to one track and only switches when that track is lost, so the camera
/// doesn't jump between people. Not thread-safe: call from one queue.
public final class PerceptionPipeline {
    public let gimbal: GimbalDriver
    public var follow: FollowController
    /// Minimum seconds between gimbal commands.
    public var gimbalInterval: Double
    public var followingEnabled: Bool

    public private(set) var followedTrackID: Int?
    private var tracker: FaceTracker
    private var lastGimbalCommandAt: Double?

    public init(
        gimbal: GimbalDriver,
        follow: FollowController = FollowController(),
        tracker: FaceTracker = FaceTracker(),
        gimbalInterval: Double = 0.1,
        followingEnabled: Bool = true
    ) {
        self.gimbal = gimbal
        self.follow = follow
        self.tracker = tracker
        self.gimbalInterval = gimbalInterval
        self.followingEnabled = followingEnabled
    }

    public struct FrameResult: Equatable {
        public var observations: [FaceObservation]
        /// Position the gimbal was commanded to this frame, if any.
        public var gimbalMove: PTZ?
    }

    /// Process one frame. `t` is seconds since the recording started.
    public func process(_ detections: [FaceDetection], at t: Double) throws -> FrameResult {
        let ids = tracker.update(detections)
        let observations = zip(detections, ids).map { detection, id in
            FaceObservation(t: t, trackID: id, box: detection.box, confidence: detection.confidence)
        }

        guard followingEnabled, !observations.isEmpty else {
            if observations.isEmpty { followedTrackID = nil }
            return FrameResult(observations: observations, gimbalMove: nil)
        }

        // Keep following the same face while visible; otherwise pick the largest.
        let target =
            observations.first { $0.trackID == followedTrackID }
            ?? observations.max { $0.box.area < $1.box.area }!
        followedTrackID = target.trackID

        if let last = lastGimbalCommandAt, t - last < gimbalInterval {
            return FrameResult(observations: observations, gimbalMove: nil)
        }
        let current = try gimbal.position()
        guard let next = follow.next(current: current, target: target.box.center, limits: gimbal.limits)
        else {
            return FrameResult(observations: observations, gimbalMove: nil)
        }
        try gimbal.move(to: next)
        lastGimbalCommandAt = t
        return FrameResult(observations: observations, gimbalMove: next)
    }
}
