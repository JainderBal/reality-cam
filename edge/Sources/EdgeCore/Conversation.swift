import Foundation

/// How much each visible face's mouth is moving right now: the standard
/// deviation of its mouth openness (fraction of face height) over the last
/// `window` seconds. Talking is ~0.008-0.05, a still mouth ~0.0015-0.005
/// (measured on the Pocket 3 at ~2 m).
public struct MouthActivity: Sendable {
    public var window = 1.0
    /// Readings needed before a face's movement is judged.
    public var minimumSamples = 8
    private var samples: [Int: [(t: Double, open: Double)]] = [:]

    public init() {}

    public mutating func record(trackID: Int, openness: Double, at t: Double) {
        samples[trackID, default: []].append((t, openness))
        samples[trackID]!.removeAll { t - $0.t > window }
    }

    /// Forget faces not seen for a while.
    public mutating func prune(at t: Double) {
        samples = samples.filter { _, values in values.last.map { t - $0.t <= 3 * window } ?? false }
    }

    public func movement(of trackID: Int, at t: Double) -> Double? {
        guard let values = samples[trackID]?.filter({ t - $0.t <= window }), values.count >= minimumSamples
        else { return nil }
        let mean = values.map(\.open).reduce(0, +) / Double(values.count)
        return (values.map { ($0.open - mean) * ($0.open - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
    }

    public func movements(at t: Double) -> [Int: Double] {
        var out: [Int: Double] = [:]
        for id in samples.keys { out[id] = movement(of: id, at: t) }
        return out
    }
}

/// What the camera knows about the conversation in this frame.
public struct ConversationCues: Equatable, Sendable {
    /// Mouth movement per face track (see `MouthActivity`); missing = unknown.
    public var talking: [Int: Double]
    /// Speech is being heard right now (the recognizer is getting words).
    public var speechActive: Bool

    public init(talking: [Int: Double], speechActive: Bool) {
        self.talking = talking
        self.speechActive = speechActive
    }
}

/// Decides what auto mode should frame when people are talking, the way a
/// camera operator would: one person is simply followed; people who fit in
/// the frame together are framed together (leaning towards whoever is
/// talking); people too far apart to fit get the camera on whoever is
/// talking, switching only after the new speaker has talked for a moment
/// and the camera has stayed on the last one long enough not to ping-pong.
/// When speech is heard but nobody on screen is moving their lips, the
/// speaker is off camera.
public struct ConversationFocus: Sendable {
    public struct Config: Equatable, Sendable {
        /// Mouth movement that counts as talking, and below which a mouth is still.
        public var talking = 0.008
        public var still = 0.004
        /// The speaker's mouth must move this many times more than anyone else's.
        public var dominance = 1.5
        /// A new speaker must keep talking this long before the camera moves to them...
        public var switchAfter = 0.7
        /// ...and the camera stays at least this long on a speaker.
        public var minimumDwell = 2.0
        /// People whose faces span at most this fraction of the frame width are
        /// framed together; once framed together they stay so until they
        /// span more than `groupBreak` (so the framing doesn't flicker).
        public var groupFit = 0.6
        public var groupBreak = 0.8
        /// How far a group's framing leans towards the speaker (0 = centre).
        public var speakerLean = 0.3
        /// Speech with every visible mouth still for this long means the
        /// speaker is off camera.
        public var offScreenAfter = 1.5

        public init() {}
    }

    public enum Decision: Equatable, Sendable {
        case nobody
        /// Follow this face.
        case follow(Int)
        /// Frame everyone at this point; `speaker` is who is talking, if known.
        case group(FramePoint, speaker: Int?)
        /// Someone is talking off camera.
        case offScreenSpeaker
    }

    public var config: Config
    /// Who the camera currently counts as the speaker.
    public private(set) var speaker: Int?
    private var speakerSince: Double?
    private var candidate: (id: Int, since: Double)?
    private var stillSince: Double?
    private var grouped = false

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        speaker = nil
        speakerSince = nil
        candidate = nil
        stillSince = nil
        grouped = false
    }

    /// `faces` are visible now; `present` are people seen moments ago who
    /// are probably still there (where they'd be in the frame now, possibly
    /// outside it). `current` is the face the camera follows now, if any.
    public mutating func decide(
        _ faces: [FaceObservation], present: [FaceObservation] = [], cues: ConversationCues, current: Int?,
        at t: Double
    ) -> Decision {
        let visible = Set(faces.map(\.trackID))
        updateSpeaker(faces, cues, visible, t)

        // Speech, but nobody on screen is moving their lips: off camera. A
        // frame where a face isn't detected or its lips can't be read pauses
        // this judgement rather than restarting it (detectors drop faces often).
        let readable = faces.compactMap { cues.talking[$0.trackID] }
        if !cues.speechActive || readable.contains(where: { $0 >= config.still }) {
            stillSince = nil
        } else if readable.count == faces.count {
            stillSince = stillSince ?? t
            if t - stillSince! >= config.offScreenAfter { return .offScreenSpeaker }
        }

        guard !faces.isEmpty else { return .nobody }
        let everyone = faces + present
        if everyone.count == 1 {
            grouped = false
            return .follow(faces[0].trackID)
        }

        let left = everyone.map(\.box.x).min()!
        let right = everyone.map { $0.box.x + $0.box.width }.max()!
        let visibleSpeaker = speaker.flatMap { id in faces.first { $0.trackID == id } }
        grouped = right - left <= (grouped ? config.groupBreak : config.groupFit)
        if grouped {
            var x = (left + right) / 2
            if let s = visibleSpeaker {
                x += config.speakerLean * (s.box.center.x - x)
            }
            let y = everyone.map(\.box.center.y).reduce(0, +) / Double(everyone.count)
            return .group(FramePoint(x: x, y: y), speaker: visibleSpeaker?.trackID)
        }
        if let s = visibleSpeaker { return .follow(s.trackID) }
        if let current, visible.contains(current) { return .follow(current) }
        return .follow(faces.max { $0.box.area < $1.box.area }!.trackID)
    }

    private mutating func updateSpeaker(_ faces: [FaceObservation], _ cues: ConversationCues, _ visible: Set<Int>, _ t: Double) {
        let ranked = faces.compactMap { f in cues.talking[f.trackID].map { (id: f.trackID, m: $0) } }
            .sorted { $0.m > $1.m }
        guard let top = ranked.first, top.m >= config.talking,
              ranked.count == 1 || top.m >= config.dominance * ranked[1].m
        else {
            candidate = nil
            return
        }
        if top.id == speaker {
            candidate = nil
            return
        }
        if candidate?.id != top.id { candidate = (top.id, t) }
        let heldLongEnough = t - candidate!.since >= config.switchAfter
        let dwelled = speaker == nil || !visible.contains(speaker!)
            || t - (speakerSince ?? -.infinity) >= config.minimumDwell
        if heldLongEnough, dwelled {
            speaker = top.id
            speakerSince = t
            candidate = nil
        }
    }
}

/// Where people were last seen in the room (gimbal pan/tilt of their face),
/// so the camera can turn back to someone who is talking off camera.
public struct PeopleMemory: Sendable {
    /// Forget positions older than this.
    public var keepSeconds = 120.0
    /// Two positions closer than this (degrees) are the same person.
    public var samePlace = 12.0
    private var places: [Int: (pan: Double, tilt: Double, width: Double, t: Double)] = [:]

    public init() {}

    /// `width`: the face's width in degrees.
    public mutating func saw(trackID: Int, pan: Double, tilt: Double, width: Double = 4, at t: Double) {
        places[trackID] = (pan, tilt, width, t)
        places = places.filter { t - $0.value.t <= keepSeconds }
    }

    /// People seen in the last `within` seconds but not visible now (and not
    /// where a visible face is): still in the room, just missed by the
    /// detector or just outside the frame.
    public func recentlyPresent(visible: [Int: (pan: Double, tilt: Double)], within: Double, at t: Double)
        -> [(trackID: Int, pan: Double, tilt: Double, width: Double)]
    {
        places
            .filter { id, p in
                t - p.t <= within && visible[id] == nil
                    && !visible.values.contains { abs($0.pan - p.pan) < samePlace && abs($0.tilt - p.tilt) < samePlace }
            }
            .map { (trackID: $0.key, pan: $0.value.pan, tilt: $0.value.tilt, width: $0.value.width) }
            .sorted { $0.trackID < $1.trackID }
    }

    /// The most recently seen person who isn't on screen now: not one of the
    /// visible tracks, not where a visible face is, and (if `aim` is given)
    /// outside the current view, since a face inside it that the detector
    /// missed for a moment is still on screen.
    public func lastOffScreen(visible: [Int: (pan: Double, tilt: Double)], aim: Double? = nil, halfView: Double = 36)
        -> (pan: Double, tilt: Double)?
    {
        places
            .filter { id, p in
                visible[id] == nil
                    && !visible.values.contains { abs($0.pan - p.pan) < samePlace && abs($0.tilt - p.tilt) < samePlace }
                    && aim.map { abs(p.pan - $0) > halfView * 0.9 } ?? true
            }
            .max { $0.value.t < $1.value.t }
            .map { (pan: $0.value.pan, tilt: $0.value.tilt) }
    }
}
