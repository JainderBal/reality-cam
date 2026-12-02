/// Per-frame perception + camera steering, independent of where frames come from.
///
/// Feed it each frame's face detections; it assigns track IDs, emits
/// observations, and steers the gimbal according to the current
/// `FollowDirective` (set by the agent):
///
/// - `.auto`: follow the largest face, staying locked on it until it is lost,
///   so the camera doesn't jump between people. With conversation cues (who
///   is moving their lips, whether speech is heard), it frames people who fit
///   together, otherwise follows whoever is talking, and turns back to
///   someone talking off camera (see `ConversationFocus`).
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

    // Room mode.
    /// Named positions and learned seats (needed for room / goto / save).
    public var memory: RoomMemory?
    /// Without smooth following: go back home after nobody has been seen for
    /// this long. With smooth following the camera instead makes one full
    /// sweep of the room and goes home when it finds nobody.
    public var returnHomeAfter = 8.0
    /// Losing someone within this many degrees of the home position (the
    /// door) means they probably left: sweep away from the door first.
    public var doorRadius = 25.0
    /// Someone whose framing has moved less than `settleDegrees` for
    /// `settleSeconds` has settled (e.g. sat down); that spot is learned as a seat.
    public var settleSeconds = 3.0
    public var settleDegrees = 4.0
    /// Once seated, stay seated until the framing moves more than this
    /// (so small movements while sitting don't flicker the state).
    public var unsettleDegrees = 8.0
    /// Settling at the same seat again within this many seconds is the same
    /// visit, not a new one.
    public var seatRevisitSeconds = 120.0
    public private(set) var atHome = false
    private var steadySince: Double?
    private var steadyAnchor: PTZ?
    private var seated = false
    private var lastSeatLearned: (pan: Double, tilt: Double, t: Double)?
    private var lossHandled = false
    private var pendingSearch = false

    // Conversations (auto mode).
    public var focus = ConversationFocus()
    private var people = PeopleMemory()
    /// Someone missed by the detector (or just outside the frame) still counts
    /// as present for this long, so a brief dropout doesn't break up a group.
    public var presentSeconds = 2.5
    /// Look around for an unseen speaker at most this often.
    public var speakerSearchEvery = 15.0
    private var lastSpeakerSearch: Double?
    private var searchingForSpeaker = false
    private var offScreenTarget: (pan: Double, tilt: Double)?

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
        /// Set when room mode learned (or reinforced) a seat this frame.
        public var learnedSeat: Seat?
    }

    /// Forget motion state, e.g. after the camera was reconnected and its
    /// position may have changed. The directive is kept.
    public func resetMotion() {
        smooth?.reset()
        lastTargetPoint = nil
        lastGimbalCommandAt = nil
    }

    /// Change what the camera follows. `.wide` zooms out and `.goto` moves
    /// immediately; `.save` stores the current position and changes nothing else.
    public func setDirective(_ new: FollowDirective) throws {
        if case .save(let name) = new {
            guard let memory else { throw RoomError.noMemory }
            try memory.setPreset(name, to: try gimbal.position())
            return
        }
        if case .goto(let name) = new {
            guard let memory else { throw RoomError.noMemory }
            guard let position = memory.preset(name) else { throw RoomError.unknownPosition(name) }
            try gimbal.move(to: position)
        }
        if case .room(let home) = new {
            guard let memory else { throw RoomError.noMemory }
            guard memory.preset(home) != nil else { throw RoomError.unknownPosition(home) }
        }
        if new == .find {
            // Find = follow (auto) after sweeping the room for someone.
            directive = .auto
            followedTrackID = nil
            lastTargetPoint = nil
            lastTargetTime = nil
            smooth?.reset()
            pendingSearch = true
            return
        }
        directive = new
        focus.reset()
        searchingForSpeaker = false
        offScreenTarget = nil
        if !steers {
            smooth?.reset()
            lastTargetPoint = nil
        }
        atHome = false
        steadySince = nil
        switch new {
        case .auto, .room, .save, .find: break  // keep any current lock
        case .track(let id): followedTrackID = id
        case .hold, .goto: followedTrackID = nil
        case .wide:
            followedTrackID = nil
            var target = try gimbal.position()
            target.zoom = gimbal.limits.zoom.lowerBound
            try gimbal.move(to: target)
        }
    }

    /// Whether the current directive moves the camera to follow people.
    private var steers: Bool {
        switch directive {
        case .auto, .track, .room: true
        case .hold, .wide, .goto, .save, .find: false
        }
    }

    /// Process one frame. `t` is seconds since the recording started.
    /// `bodies` (upper-body boxes) let it keep following someone whose face
    /// isn't visible, e.g. turned away while walking.
    /// `cues` (who is talking) make auto mode follow the conversation.
    public func process(
        _ detections: [FaceDetection], bodies: [NormRect] = [], cues: ConversationCues? = nil, at t: Double
    ) throws -> FrameResult {
        let ids = tracker.update(detections)
        let observations = zip(detections, ids).map { detection, id in
            FaceObservation(t: t, trackID: id, box: detection.box, confidence: detection.confidence)
        }
        // Where each visible face is in the room (for turning back to someone
        // talking off camera).
        var visiblePlaces: [Int: (pan: Double, tilt: Double)] = [:]
        // People seen moments ago, placed where they'd be in this frame.
        var present: [FaceObservation] = []
        if let smooth, let aim = smooth.aim {
            let zoom = max(aim.zoomFactor, 1)
            let (hFOV, vFOV) = (smooth.config.horizontalFOV / zoom, smooth.config.verticalFOV / zoom)
            for o in observations {
                let place = (pan: aim.pan + (o.box.center.x - 0.5) * hFOV,
                             tilt: aim.tilt - (o.box.center.y - 0.5) * vFOV)
                visiblePlaces[o.trackID] = place
                people.saw(trackID: o.trackID, pan: place.pan, tilt: place.tilt, width: o.box.width * hFOV, at: t)
            }
            present = people.recentlyPresent(visible: visiblePlaces, within: presentSeconds, at: t).map { p in
                let width = p.width / hFOV
                let cx = 0.5 + (p.pan - aim.pan) / hFOV
                let cy = 0.5 - (p.tilt - aim.tilt) / vFOV
                return FaceObservation(t: t, trackID: p.trackID,
                                       box: NormRect(x: cx - width / 2, y: cy - width / 2, width: width, height: width),
                                       confidence: 0)
            }
        }
        if let seen = lastTargetTime, t - seen > memorySeconds { lastTargetPoint = nil }

        var point: FramePoint?
        var state: FollowState
        var group = false
        switch directive {
        case .hold, .wide, .goto, .save, .find:
            state = .idle
        case .room:
            if observations.count >= 2 {
                // Several people: frame them together (centre of all faces).
                group = true
                followedTrackID = nil
                let n = Double(observations.count)
                point = FramePoint(
                    x: observations.map(\.box.center.x).reduce(0, +) / n,
                    y: observations.map(\.box.center.y).reduce(0, +) / n)
            } else if let face = observations.first(where: { $0.trackID == followedTrackID }) ?? nearestFace(observations)
                ?? observations.first
            {
                followedTrackID = face.trackID
                point = face.box.center
            } else if let head = nearestBodyHead(bodies) {
                point = head
            } else {
                followedTrackID = nil
            }
            state = point == nil ? .idle : (group ? .group : .tracking)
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
            let decision = cues.map {
                focus.decide(observations, present: present, cues: $0, current: followedTrackID, at: t)
            }
            if decision != .offScreenSpeaker { offScreenTarget = nil }
            // Looking around for an unseen speaker: ignore quiet faces until
            // someone talking is in view (or the sweep ends).
            let talker = observations.first { (cues?.talking[$0.trackID] ?? 0) >= focus.config.talking }
            if searchingForSpeaker, talker == nil, smooth?.isSearching == true || pendingSearch {
                point = nil
                followedTrackID = nil
            } else if searchingForSpeaker, let talker {
                searchingForSpeaker = false
        offScreenTarget = nil
                followedTrackID = talker.trackID
                point = talker.box.center
            } else if case .group(let center, let speaker) = decision {
                group = true
                followedTrackID = speaker
                point = center
            } else if case .follow(let id) = decision, let face = observations.first(where: { $0.trackID == id }) {
                followedTrackID = id
                point = face.box.center
            } else if case .offScreenSpeaker = decision, let smooth, let aim = smooth.aim,
                      let place = offScreenTarget ?? people.lastOffScreen(
                          visible: visiblePlaces, aim: aim.pan,
                          halfView: smooth.config.horizontalFOV / max(aim.zoomFactor, 1) / 2)
            {
                // Keep the same target for the whole turn (on the way, the
                // person we turned away from becomes "off screen" too).
                offScreenTarget = place
                // Turn towards where the other person was last seen.
                followedTrackID = nil
                let zoom = max(aim.zoomFactor, 1)
                point = FramePoint(x: 0.5 + (place.pan - aim.pan) * zoom / smooth.config.horizontalFOV,
                                   y: 0.5 - (place.tilt - aim.tilt) * zoom / smooth.config.verticalFOV)
            } else if case .offScreenSpeaker = decision, smooth != nil,
                      t - (lastSpeakerSearch ?? -.infinity) >= speakerSearchEvery
            {
                // Someone we've never seen is talking: look around the room once.
                lastSpeakerSearch = t
                followedTrackID = nil
                lastTargetPoint = nil
                pendingSearch = true
                searchingForSpeaker = true
            } else if let face = observations.first(where: { $0.trackID == followedTrackID }) ?? nearestFace(observations) {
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
            state = point == nil ? .idle : (group ? .group : .tracking)
        }
        if let point {
            lastTargetPoint = point
            lastTargetTime = t
        }
        // The smooth follower sweeps the room when the subject is lost.
        if point == nil, steers, smooth?.isSearching == true {
            state = .searching
        }

        // Room mode: return home when the room has been empty for a while,
        // and notice when someone has settled.
        var goHome: PTZ?
        var learnedSeat: Seat?
        if case .room(let home) = directive {
            if point == nil {
                steadySince = nil
                seated = false
                let doorPosition = memory?.preset(home)
                if !lossHandled, lastTargetTime != nil, let smooth, let door = doorPosition, let aim = smooth.aim {
                    // Just lost them. Near the door: they probably left, so
                    // sweep the rest of the room (away from the door) first.
                    lossHandled = true
                    if abs(aim.pan - door.pan) <= doorRadius {
                        let limits = gimbal.limits
                        let away = aim.pan == door.pan
                            ? ((limits.pan.upperBound - aim.pan) >= (aim.pan - limits.pan.lowerBound) ? 1.0 : -1.0)
                            : (aim.pan > door.pan ? 1.0 : -1.0)
                        smooth.nextSearchDirection = away
                    }
                }
                let nobodyFound: Bool
                if lastTargetTime == nil {
                    nobodyFound = true  // nobody seen since room mode started
                } else if let smooth {
                    nobodyFound = smooth.searchFinished  // one full sweep, nobody
                } else {
                    nobodyFound = t - lastTargetTime! > returnHomeAfter
                }
                if atHome {
                    state = .watching
                } else if nobodyFound, let position = doorPosition {
                    goHome = position
                    atHome = true
                    state = .watching
                }
            } else {
                lossHandled = false
                atHome = false
                let aim = try smooth?.aim ?? gimbal.position()
                let moved = steadyAnchor.map { max(abs(aim.pan - $0.pan), abs(aim.tilt - $0.tilt)) } ?? .infinity
                if seated, moved <= unsettleDegrees {
                    // Still in the same seat: small movements don't count.
                    if !group { state = .seated }
                } else if !seated, steadySince != nil, moved <= settleDegrees {
                    if t - steadySince! >= settleSeconds, !group {
                        seated = true
                        state = .seated
                        let sameSeatRecently = lastSeatLearned.map {
                            t - $0.t < seatRevisitSeconds
                                && max(abs($0.pan - aim.pan), abs($0.tilt - aim.tilt)) <= (memory?.seatRadius ?? 8)
                        } ?? false
                        if !sameSeatRecently {
                            learnedSeat = try memory?.learnSeat(at: aim)
                        }
                        lastSeatLearned = (aim.pan, aim.tilt, t)
                    }
                } else {
                    seated = false
                    steadySince = t
                    steadyAnchor = aim
                }
            }
        }

        var result = FrameResult(observations: observations, gimbalMove: nil, status: nil, learnedSeat: learnedSeat)
        let status = FollowStatus(t: t, mode: directive.mode, target: directive.trackID ?? followedTrackID, state: state)
        if lastStatus.map({ ($0.mode, $0.target, $0.state) != (status.mode, status.target, status.state) }) ?? true {
            result.status = status
            lastStatus = status
        }

        if let goHome {
            smooth?.reset()
            try gimbal.move(to: goHome)
            result.gimbalMove = goHome
            return result
        }
        if atHome { return result }  // watching the door: hold still

        if let smooth {
            guard steers else { return result }
            if let aim = smooth.aim, t - (lastResyncCheck ?? -.infinity) >= resyncInterval {
                lastResyncCheck = t
                let actual = try gimbal.position()
                if abs(actual.pan - aim.pan) > resyncDegrees || abs(actual.tilt - aim.tilt) > resyncDegrees {
                    smooth.resync(to: actual)
                }
            }
            let current = try smooth.aim ?? gimbal.position()
            if pendingSearch {
                pendingSearch = false
                if point == nil {
                    // Sweep towards whichever side has more room to turn.
                    let limits = gimbal.limits
                    let direction = (limits.pan.upperBound - current.pan) >= (current.pan - limits.pan.lowerBound) ? 1.0 : -1.0
                    _ = smooth.update(at: t, target: nil, current: current, limits: limits)
                    smooth.beginSearch(at: t, direction: direction)
                }
            }
            if let next = smooth.update(at: t, target: point, current: current, limits: gimbal.limits) {
                try gimbal.move(to: next)
                result.gimbalMove = next
            }
            // Searching starts inside update(); report it on the same frame.
            if point == nil, smooth.isSearching, state != .searching, steers {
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

public enum RoomError: Error, Equatable, CustomStringConvertible {
    case noMemory
    case unknownPosition(String)

    public var description: String {
        switch self {
        case .noMemory: "no room memory file configured (needed for room / goto / save)"
        case .unknownPosition(let name): "no saved position named \"\(name)\"; save one first with: save \(name)"
        }
    }
}
