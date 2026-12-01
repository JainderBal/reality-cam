import Foundation

/// What the camera should follow. Sent by the agent (or the backend on its
/// behalf); nobody operates the camera by hand.
public enum FollowDirective: Equatable, Sendable {
    /// Follow the largest face and stay locked on it until it is lost.
    case auto
    /// Follow this face track only. If it leaves the frame, hold position.
    case track(Int)
    /// Stop moving and keep the current framing.
    case hold
    /// Zoom all the way out, then hold.
    case wide

    public var mode: String {
        switch self {
        case .auto: "auto"
        case .track: "track"
        case .hold: "hold"
        case .wide: "wide"
        }
    }

    public var trackID: Int? {
        if case .track(let id) = self { return id }
        return nil
    }
}

public enum DirectiveError: Error, Equatable, CustomStringConvertible {
    case unknown(String)

    public var description: String {
        switch self {
        case .unknown(let line):
            "unknown directive \"\(line)\"; use auto | follow <track> | hold | wide "
                + #"(or JSON: {"cmd":"follow","track":2})"#
        }
    }
}

public enum DirectiveParser {
    /// Parse one line: plain text (`auto`, `follow 2`, `hold`, `wide`) or
    /// JSON (`{"cmd":"follow","track":2}`, `{"cmd":"auto"}`, ...).
    public static func parse(_ raw: String) throws -> FollowDirective {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("{") {
            struct Command: Decodable {
                let cmd: String
                let track: Int?
            }
            guard let data = line.data(using: .utf8),
                  let command = try? JSONDecoder().decode(Command.self, from: data)
            else { throw DirectiveError.unknown(line) }
            return try make(command.cmd.lowercased(), command.track, line)
        }
        let words = line.lowercased().split(separator: " ").map(String.init)
        guard let first = words.first else { throw DirectiveError.unknown(line) }
        let number = words.count == 2 ? Int(words[1]) : nil
        if words.count > 2 || (words.count == 2 && number == nil) { throw DirectiveError.unknown(line) }
        return try make(first, number, line)
    }

    private static func make(_ cmd: String, _ track: Int?, _ line: String) throws -> FollowDirective {
        switch (cmd, track) {
        case ("auto", nil): return .auto
        case ("hold", nil): return .hold
        case ("wide", nil): return .wide
        case ("follow", let id?) where id > 0: return .track(id)
        default: throw DirectiveError.unknown(line)
        }
    }
}

/// Whether the camera is currently doing what it was told.
public enum FollowState: String, Sendable, Codable {
    /// Following its target.
    case tracking
    /// Its target isn't in frame; holding position until it returns.
    case lost
    /// Told not to follow anyone (hold / wide), or no face to follow.
    case idle
    /// Lost the subject and sweeping the room to find them again.
    case searching
}

/// Emitted whenever the directive, target or state changes.
public struct FollowStatus: Equatable, Sendable, Codable {
    public var kind = "follow"
    public var t: Double
    public var mode: String
    public var target: Int?
    public var state: FollowState

    public init(t: Double, mode: String, target: Int?, state: FollowState) {
        self.t = t
        self.mode = mode
        self.target = target
        self.state = state
    }
}
