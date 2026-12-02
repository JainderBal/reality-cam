/// A rectangle in a video frame, normalized to 0...1 with the origin at the top-left.
public struct NormRect: Equatable, Sendable, Codable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Convert from Vision's normalized coordinates (origin bottom-left).
    public static func fromVision(x: Double, y: Double, width: Double, height: Double) -> NormRect {
        NormRect(x: x, y: 1 - y - height, width: width, height: height)
    }

    public var area: Double { width * height }
    public var center: FramePoint { FramePoint(x: x + width / 2, y: y + height / 2) }

    public func iou(_ other: NormRect) -> Double {
        let ix = max(0, min(x + width, other.x + other.width) - max(x, other.x))
        let iy = max(0, min(y + height, other.y + other.height) - max(y, other.y))
        let intersection = ix * iy
        let union = area + other.area - intersection
        return union > 0 ? intersection / union : 0
    }
}

/// One detected face in one frame.
public struct FaceDetection: Equatable, Sendable {
    public var box: NormRect
    public var confidence: Double
    /// How far the face is turned left/right, in degrees (nil if unknown).
    public var yaw: Double?

    public init(box: NormRect, confidence: Double, yaw: Double? = nil) {
        self.box = box
        self.confidence = confidence
        self.yaw = yaw
    }
}

/// A face observation sent to the backend: a detection tied to a track that
/// persists across frames while the face stays visible.
public struct FaceObservation: Equatable, Sendable, Codable {
    public var kind = "face"
    /// Seconds since the recording started.
    public var t: Double
    public var trackID: Int
    public var box: NormRect
    public var confidence: Double

    public init(t: Double, trackID: Int, box: NormRect, confidence: Double) {
        self.t = t
        self.trackID = trackID
        self.box = box
        self.confidence = confidence
    }
}

/// Gives each face a stable track ID across frames by box overlap (IoU).
///
/// Short-term only: a track is lost after `maxMissedFrames` without a match.
/// Who a track *is* (the permanent person ID) is decided later by face
/// embeddings against the backend registry.
public struct FaceTracker: Sendable {
    public var minIoU: Double
    public var maxMissedFrames: Int
    /// If boxes don't overlap enough (the camera moved, the face turned), a
    /// detection still continues a track whose face centre is this close
    /// (fraction of the frame), nearest first.
    public var maxJump: Double

    private var tracks: [Track] = []
    private var nextID = 1

    private struct Track: Sendable {
        var id: Int
        var box: NormRect
        var missed: Int
    }

    /// Faces often drop out of detection for a few frames (turned side-on,
    /// at the edge of the frame); keeping their track ~0.7 s keeps who is
    /// who (and their mouth history) steady.
    public init(minIoU: Double = 0.3, maxMissedFrames: Int = 20, maxJump: Double = 0.12) {
        self.minIoU = minIoU
        self.maxMissedFrames = maxMissedFrames
        self.maxJump = maxJump
    }

    /// Number of live tracks (including briefly missed ones).
    public var activeTrackCount: Int { tracks.count }

    /// Assign track IDs to this frame's detections (in input order).
    public mutating func update(_ detections: [FaceDetection]) -> [Int] {
        // All candidate pairs, best overlap first (greedy assignment).
        var pairs: [(track: Int, detection: Int, iou: Double)] = []
        for (ti, track) in tracks.enumerated() {
            for (di, detection) in detections.enumerated() {
                let overlap = track.box.iou(detection.box)
                if overlap >= minIoU { pairs.append((ti, di, overlap)) }
            }
        }
        pairs.sort { $0.iou > $1.iou }

        var ids = [Int?](repeating: nil, count: detections.count)
        var usedTracks = Set<Int>()
        for pair in pairs where ids[pair.detection] == nil && !usedTracks.contains(pair.track) {
            ids[pair.detection] = tracks[pair.track].id
            tracks[pair.track].box = detections[pair.detection].box
            tracks[pair.track].missed = 0
            usedTracks.insert(pair.track)
        }

        // Then by distance, for faces that moved too far to overlap.
        var near: [(track: Int, detection: Int, distance: Double)] = []
        for (ti, track) in tracks.enumerated() where !usedTracks.contains(ti) {
            for (di, detection) in detections.enumerated() where ids[di] == nil {
                let dx = track.box.center.x - detection.box.center.x
                let dy = track.box.center.y - detection.box.center.y
                let d = (dx * dx + dy * dy).squareRoot()
                if d <= maxJump { near.append((ti, di, d)) }
            }
        }
        near.sort { $0.distance < $1.distance }
        for pair in near where ids[pair.detection] == nil && !usedTracks.contains(pair.track) {
            ids[pair.detection] = tracks[pair.track].id
            tracks[pair.track].box = detections[pair.detection].box
            tracks[pair.track].missed = 0
            usedTracks.insert(pair.track)
        }

        for ti in tracks.indices where !usedTracks.contains(ti) {
            tracks[ti].missed += 1
        }
        tracks.removeAll { $0.missed > maxMissedFrames }

        return detections.enumerated().map { di, detection in
            if let id = ids[di] { return id }
            let id = nextID
            nextID += 1
            tracks.append(Track(id: id, box: detection.box, missed: 0))
            return id
        }
    }
}
