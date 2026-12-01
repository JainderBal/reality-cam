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
    /// When set, steering uses smooth speed-based motion every frame instead
    /// of `follow` steps every `gimbalInterval`.
    public let smooth: SmoothFollower?
    /// How close (fraction of the frame) a face or body must be to where the
    /// subject was last seen to count as the same person.
    public var reacquireDistance = 0.2
    /// Forget where the subject was after this long without seeing them.
    public var memorySeconds = 2.0
    private var tracker: FaceTracker
    private var lastGimbalCommandAt: Double?
    private var lastStatus: FollowStatus?
    private var lastTargetPoint: FramePoint?
    private var lastTargetTime: Double?
    private var lastResyncCheck: Double?
    /// Re-read the real gimbal position this often (s) while following
    /// smoothly, and snap the aim to it if they differ by more than
    /// `resyncDegrees` (e.g. the camera ignored a command).
    public var resyncInterval = 0.5
    public var resyncDegrees = 8.0

    public init(
        gimbal: GimbalDriver,
        follow: FollowController = FollowController(),
        tracker: FaceTracker = FaceTracker(),
        gimbalInterval: Double = 0.1,
        directive: FollowDirective = .auto,
        smooth: SmoothFollower? = nil
    ) {
        self.gimbal = gimbal
        self.follow = follow
        self.tracker = tracker
        self.gimbalInterval = gimbalInterval
        self.directive = directive
        self.smooth = smooth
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

    /// Forget motion state, e.g. after the camera was reconnected and its
    /// position may have changed. The directive is kept.
    public func resetMotion() {
        smooth?.reset()
        lastTargetPoint = nil
        lastGimbalCommandAt = nil
    }

    /// Change what the camera follows. `.wide` zooms out immediately.
    public func setDirective(_ new: FollowDirective) throws {
        directive = new
        if new == .hold || new == .wide {
            smooth?.reset()
            lastTargetPoint = nil
        }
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
    /// `bodies` (upper-body boxes) let it keep following someone whose face
    /// isn't visible, e.g. turned away while walking.
    public func process(_ detections: [FaceDetection], bodies: [NormRect] = [], at t: Double) throws -> FrameResult {
        let ids = tracker.update(detections)
        let observations = zip(detections, ids).map { detection, id in
            FaceObservation(t: t, trackID: id, box: detection.box, confidence: detection.confidence)
        }
        if let seen = lastTargetTime, t - seen > memorySeconds { lastTargetPoint = nil }

        var point: FramePoint?
        var state: FollowState
        switch directive {
        case .hold, .wide:
            state = .idle
        case .track(let id):
            if let face = observations.first(where: { $0.trackID == id }) {
                point = face.box.center
            } else if let face = nearestFace(observations) {
                // Same person, new short-term ID (e.g. after turning away).
                directive = .track(face.trackID)
                point = face.box.center
            } else {
                point = nearestBodyHead(bodies)
            }
            followedTrackID = directive.trackID
            state = point == nil ? .lost : .tracking
        case .auto:
            if let face = observations.first(where: { $0.trackID == followedTrackID }) ?? nearestFace(observations) {
                followedTrackID = face.trackID
                point = face.box.center
            } else if let head = nearestBodyHead(bodies) {
                point = head
            } else if let face = observations.max(by: { $0.box.area < $1.box.area }) {
                followedTrackID = face.trackID
                point = face.box.center
            } else {
                followedTrackID = nil
            }
            state = point == nil ? .idle : .tracking
        }
        if let point {
            lastTargetPoint = point
            lastTargetTime = t
        }
        // The smooth follower sweeps the room when the subject is lost.
        if point == nil, directive != .hold, directive != .wide, smooth?.isSearching == true {
            state = .searching
        }

        var result = FrameResult(observations: observations, gimbalMove: nil, status: nil)
        let status = FollowStatus(t: t, mode: directive.mode, target: directive.trackID ?? followedTrackID, state: state)
        if lastStatus.map({ ($0.mode, $0.target, $0.state) != (status.mode, status.target, status.state) }) ?? true {
            result.status = status
            lastStatus = status
        }

        if let smooth {
            guard directive != .hold, directive != .wide else { return result }
            if let aim = smooth.aim, t - (lastResyncCheck ?? -.infinity) >= resyncInterval {
                lastResyncCheck = t
                let actual = try gimbal.position()
                if abs(actual.pan - aim.pan) > resyncDegrees || abs(actual.tilt - aim.tilt) > resyncDegrees {
                    smooth.resync(to: actual)
                }
            }
            let current = try smooth.aim ?? gimbal.position()
            if let next = smooth.update(at: t, target: point, current: current, limits: gimbal.limits) {
                try gimbal.move(to: next)
                result.gimbalMove = next
            }
            // Searching starts inside update(); report it on the same frame.
            if point == nil, smooth.isSearching, state != .searching, directive != .hold, directive != .wide {
                let searching = FollowStatus(t: t, mode: directive.mode, target: status.target, state: .searching)
                result.status = searching
                lastStatus = searching
            }
            return result
        }

        guard let point else { return result }
        if let last = lastGimbalCommandAt, t - last < gimbalInterval { return result }
        let current = try gimbal.position()
        guard let next = follow.next(current: current, target: point, limits: gimbal.limits) else {
            return result
        }
        try gimbal.move(to: next)
        lastGimbalCommandAt = t
        result.gimbalMove = next
        return result
    }

    private func distance(_ a: FramePoint, _ b: FramePoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    /// The face closest to where the subject was last seen, if close enough.
    private func nearestFace(_ faces: [FaceObservation]) -> FaceObservation? {
        guard let last = lastTargetPoint else { return nil }
        return faces
            .filter { distance($0.box.center, last) <= reacquireDistance }
            .min { distance($0.box.center, last) < distance($1.box.center, last) }
    }

    /// Head position of the upper body closest to where the subject was last seen.
    private func nearestBodyHead(_ bodies: [NormRect]) -> FramePoint? {
        guard let last = lastTargetPoint else { return nil }
        return bodies
            // Head: near the top of a body box (whole or upper body).
            .map { FramePoint(x: $0.x + $0.width / 2, y: $0.y + 0.1 * $0.height) }
            .filter { distance($0, last) <= reacquireDistance }
            .min { distance($0, last) < distance($1, last) }
    }
}
