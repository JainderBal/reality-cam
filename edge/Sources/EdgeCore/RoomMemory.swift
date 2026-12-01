import Foundation

/// A place in the room where people tend to settle, learned over time.
public struct Seat: Codable, Equatable, Sendable {
    public var pan: Double
    public var tilt: Double
    /// How many times someone has settled here.
    public var visits: Int

    public init(pan: Double, tilt: Double, visits: Int = 1) {
        self.pan = pan
        self.tilt = tilt
        self.visits = visits
    }
}

/// What a camera knows about its room: named aim positions ("door",
/// "couch", ...) and seats learned from where people settle. Saved as JSON
/// so it survives restarts.
public final class RoomMemory: @unchecked Sendable {
    struct Contents: Codable {
        var presets: [String: PTZ] = [:]
        var seats: [Seat] = []
    }

    /// Where it is saved (nil keeps it in memory only, e.g. in tests).
    public let url: URL?
    /// Two settle positions closer than this (degrees) are the same seat.
    public var seatRadius = 8.0
    private var contents = Contents()
    private let lock = NSLock()

    public init(url: URL?) throws {
        self.url = url
        if let url, FileManager.default.fileExists(atPath: url.path) {
            contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: url))
        }
    }

    public var presets: [String: PTZ] { lock.withLock { contents.presets } }
    public var seats: [Seat] { lock.withLock { contents.seats } }

    public func preset(_ name: String) -> PTZ? {
        lock.withLock { contents.presets[name.lowercased()] }
    }

    public func setPreset(_ name: String, to position: PTZ) throws {
        try mutate { $0.presets[name.lowercased()] = position }
    }

    /// Record that someone settled at this position; merges with a nearby
    /// seat (moving it towards the new position) or adds a new one.
    @discardableResult
    public func learnSeat(at position: PTZ) throws -> Seat {
        var learned = Seat(pan: position.pan, tilt: position.tilt)
        try mutate { c in
            if let i = c.seats.indices.min(by: { distance(c.seats[$0], position) < distance(c.seats[$1], position) }),
               distance(c.seats[i], position) <= seatRadius
            {
                var seat = c.seats[i]
                let n = Double(seat.visits)
                seat.pan = (seat.pan * n + position.pan) / (n + 1)
                seat.tilt = (seat.tilt * n + position.tilt) / (n + 1)
                seat.visits += 1
                c.seats[i] = seat
                learned = seat
            } else {
                c.seats.append(learned)
            }
        }
        return learned
    }

    private func distance(_ s: Seat, _ p: PTZ) -> Double {
        ((s.pan - p.pan) * (s.pan - p.pan) + (s.tilt - p.tilt) * (s.tilt - p.tilt)).squareRoot()
    }

    private func mutate(_ change: (inout Contents) -> Void) throws {
        try lock.withLock {
            change(&contents)
            guard let url else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(contents).write(to: url, options: .atomic)
        }
    }
}
