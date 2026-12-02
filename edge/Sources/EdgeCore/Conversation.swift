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
        /// framed together.
        public var groupFit = 0.6
        /// How far a group's framing leans towards the speaker (0 = centre).
        public var speakerLean = 0.3
        /// Speech with every visible mouth still for this long means the
        /// speaker is off camera.
        public var offScreenAfter = 2.0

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

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        speaker = nil
        speakerSince = nil
        candidate = nil
        stillSince = nil
    }

    /// `current` is the face the camera follows now, if any.
    public mutating func decide(_ faces: [FaceObservation], cues: ConversationCues, current: Int?, at t: Double) -> Decision {
        let visible = Set(faces.map(\.trackID))
        updateSpeaker(faces, cues, visible, t)

        // Speech, but every visible mouth we can read is still: off camera.
        let readable = faces.compactMap { cues.talking[$0.trackID] }
        if cues.speechActive, !faces.isEmpty, readable.count == faces.count,
           readable.allSatisfy({ $0 < config.still })
        {
            stillSince = stillSince ?? t
            if t - stillSince! >= config.offScreenAfter { return .offScreenSpeaker }
        } else {
            stillSince = nil
        }

        guard !faces.isEmpty else { return .nobody }
        if faces.count == 1 { return .follow(faces[0].trackID) }

        let left = faces.map(\.box.x).min()!
        let right = faces.map { $0.box.x + $0.box.width }.max()!
        let visibleSpeaker = speaker.flatMap { id in faces.first { $0.trackID == id } }
        if right - left <= config.groupFit {
            var x = (left + right) / 2
            if let s = visibleSpeaker {
                x += config.speakerLean * (s.box.center.x - x)
            }
            let y = faces.map(\.box.center.y).reduce(0, +) / Double(faces.count)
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
    private var places: [Int: (pan: Double, tilt: Double, t: Double)] = [:]

    public init() {}

    public mutating func saw(trackID: Int, pan: Double, tilt: Double, at t: Double) {
        places[trackID] = (pan, tilt, t)
        places = places.filter { t - $0.value.t <= keepSeconds }
    }

    /// The most recently seen person who isn't on screen now (not one of the
    /// visible tracks, and not where a visible face is).
    public func lastOffScreen(visible: [Int: (pan: Double, tilt: Double)]) -> (pan: Double, tilt: Double)? {
        places
            .filter { id, p in
                visible[id] == nil
                    && !visible.values.contains { abs($0.pan - p.pan) < samePlace && abs($0.tilt - p.tilt) < samePlace }
            }
            .max { $0.value.t < $1.value.t }
            .map { ($0.value.pan, $0.value.tilt) }
    }
}
