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
    /// Room mode: watch the `home` position (e.g. the door) while the room is
    /// empty, follow whoever comes in, frame groups, and return home once
    /// nobody has been seen for a while.
    case room(home: String)
    /// Move to a saved position and hold there.
    case goto(String)
    /// Save the current position under a name. Doesn't change what the
    /// camera is doing.
    case save(String)
    /// Sweep the room until someone is found, then follow them (auto).
    case find

    public var mode: String {
        switch self {
        case .auto: "auto"
        case .track: "track"
        case .hold: "hold"
        case .wide: "wide"
        case .room: "room"
        case .goto: "goto"
        case .save: "save"
        case .find: "find"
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
            "unknown directive \"\(line)\"; use auto | find | follow <track> | hold | wide | "
                + "room <home> | goto <name> | save <name> "
                + #"(or JSON: {"cmd":"follow","track":2}, {"cmd":"room","home":"door"})"#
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
                let name: String?
                let home: String?
            }
            guard let data = line.data(using: .utf8),
                  let command = try? JSONDecoder().decode(Command.self, from: data)
            else { throw DirectiveError.unknown(line) }
            let cmd = command.cmd.lowercased()
            if let named = try named(cmd, command.home ?? command.name, line) { return named }
            return try make(cmd, command.track, line)
        }
        let words = line.lowercased().split(separator: " ").map(String.init)
        guard let first = words.first else { throw DirectiveError.unknown(line) }
        if ["room", "goto", "save"].contains(first) {
            guard words.count == 2, let named = try named(first, words[1], line) else { throw DirectiveError.unknown(line) }
            return named
        }
        let number = words.count == 2 ? Int(words[1]) : nil
        if words.count > 2 || (words.count == 2 && number == nil) { throw DirectiveError.unknown(line) }
        return try make(first, number, line)
    }

    /// Directives that take a position name (letters, digits, - and _).
    private static func named(_ cmd: String, _ name: String?, _ line: String) throws -> FollowDirective? {
        guard ["room", "goto", "save"].contains(cmd) else { return nil }
        guard let name = name?.lowercased(), !name.isEmpty,
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { throw DirectiveError.unknown(line) }
        switch cmd {
        case "room": return .room(home: name)
        case "goto": return .goto(name)
        default: return .save(name)
        }
    }

    private static func make(_ cmd: String, _ track: Int?, _ line: String) throws -> FollowDirective {
        switch (cmd, track) {
        case ("auto", nil): return .auto
        case ("hold", nil): return .hold
        case ("wide", nil): return .wide
        case ("find", nil): return .find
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
    /// Told not to follow anyone (hold / wide / goto), or no face to follow.
    case idle
    /// Room mode, room empty: aimed at home (e.g. the door), waiting.
    case watching
    /// Room mode: the person has settled (e.g. sat down); framing stays calm.
    case seated
    /// Room mode: framing several people together.
    case group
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
