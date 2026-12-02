import Foundation

/// Something seen or heard, for the backend's context engine.
public struct ContextObservation: Encodable, Equatable, Sendable {
    public var kind: String
    /// Seconds since the session started (same clock as the recorded pieces).
    public var t: Double
    public var duration: Double = 0
    public var personID: String?
    public var text: String?
    public var data = Details()

    public struct Details: Encodable, Equatable, Sendable {
        /// Everyone identified on screen (person IDs), for "presence".
        public var people: [String]?
        /// How the speaker was decided, for "speech".
        public var speakerBasis: String?

        enum CodingKeys: String, CodingKey {
            case people
            case speakerBasis = "speaker_basis"
        }
    }

    enum CodingKeys: String, CodingKey {
        case kind, t, duration, text, data
        case personID = "person_id"
    }

    /// A finished sentence, credited to `personID` if known.
    public static func speech(_ u: Utterance, personID: String?) -> ContextObservation {
        ContextObservation(kind: "speech", t: u.t, duration: u.duration, personID: personID, text: u.text,
                           data: Details(speakerBasis: u.speakerBasis?.rawValue))
    }

    /// Who is on screen now.
    public static func presence(_ people: [String], at t: Double) -> ContextObservation {
        ContextObservation(kind: "presence", t: t, data: Details(people: people))
    }
}

/// Registers this session as a recording with the backend and streams
/// observations to it in small batches (every `flushSeconds`). If the
/// backend is briefly unreachable, observations wait and are sent later.
public final class ContextClient: @unchecked Sendable {
    public let baseURL: URL
    public var flushSeconds = 2.0
    /// Keep at most this many unsent observations.
    public var maxPending = 5000
    public var log: @Sendable (String) -> Void = { _ in }
    /// Camera commands sent to this recording through the backend (e.g. by an
    /// agent over MCP), checked every `commandSeconds`.
    public var onCommand: (@Sendable (String) -> Void)?
    public var commandSeconds = 1.0
    public private(set) var recordingID: String?
    private var lastCommandID = 0
    private var polling = false
    private var commandTimer: DispatchSourceTimer?
    private let session: URLSession
    private let lock = NSLock()
    private var pending: [ContextObservation] = []
    private var sending = false
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "reality-cam.context")

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    struct RecordingBody: Encodable {
        let title: String
        let device: String
        let started_at: String
        let media_dir: String?
    }

    struct RecordingReply: Decodable { let id: String }

    /// Create the recording; observations are sent from now on.
    public func start(title: String, device: String, mediaDirectory: String?) async throws {
        let body = RecordingBody(title: title, device: device,
                                 started_at: ISO8601DateFormatter().string(from: Date()), media_dir: mediaDirectory)
        let data = try await post("recordings", body)
        recordingID = try JSONDecoder().decode(RecordingReply.self, from: data).id
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + flushSeconds, repeating: flushSeconds)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.flush() }
        }
        timer.resume()
        self.timer = timer
        let commandTimer = DispatchSource.makeTimerSource(queue: queue)
        commandTimer.schedule(deadline: .now() + commandSeconds, repeating: commandSeconds)
        commandTimer.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.pollCommands() }
        }
        commandTimer.resume()
        self.commandTimer = commandTimer
    }

    struct Command: Decodable {
        let id: Int
        let command: String
    }

    private func pollCommands() async {
        guard let id = recordingID, let onCommand else { return }
        let after: Int? = lock.withLock {
            guard !polling else { return nil }
            polling = true
            return lastCommandID
        }
        guard let after else { return }
        defer { lock.withLock { polling = false } }
        var request = URLRequest(url: baseURL.appendingPathComponent("recordings/\(id)/commands"))
        request.url = URL(string: request.url!.absoluteString + "?after=\(after)")
        request.timeoutInterval = 5
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let commands = try? JSONDecoder().decode([Command].self, from: data)
        else { return }
        for command in commands {
            lock.withLock { lastCommandID = max(lastCommandID, command.id) }
            log("command from backend: \(command.command)")
            onCommand(command.command)
        }
    }

    public func send(_ observation: ContextObservation) {
        lock.withLock {
            pending.append(observation)
            if pending.count > maxPending { pending.removeFirst(pending.count - maxPending) }
        }
    }

    /// Send what's waiting, then mark the recording ended (closes the last
    /// moment and cuts its clip).
    public func end() async {
        timer?.cancel()
        commandTimer?.cancel()
        for _ in 0..<20 {
            let busy = lock.withLock { sending }
            if !busy { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        await flush()
        guard let id = recordingID else { return }
        struct End: Encodable { let ended_at: String }
        do {
            _ = try await post("recordings/\(id)/end", End(ended_at: ISO8601DateFormatter().string(from: Date())))
        } catch {
            log("backend: could not end the recording: \(error.localizedDescription)")
        }
    }

    private func flush() async {
        guard let id = recordingID else { return }
        let batch: [ContextObservation] = lock.withLock {
            guard !sending, !pending.isEmpty else { return [] }
            sending = true
            return Array(pending.prefix(1000))
        }
        guard !batch.isEmpty else { return }
        struct Body: Encodable { let observations: [ContextObservation] }
        do {
            _ = try await post("recordings/\(id)/observations", Body(observations: batch))
            lock.withLock {
                pending.removeFirst(min(batch.count, pending.count))
                sending = false
            }
        } catch {
            lock.withLock { sending = false }  // keep them; retry next time
            log("backend: observations not sent yet (\(batch.count)): \(error.localizedDescription)")
        }
    }

    private func post(_ path: String, _ body: some Encodable) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) \(detail.prefix(200))"])
        }
        return data
    }
}
