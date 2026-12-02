import CoreMedia
import EdgeCore
import Foundation

// edge-agent: capture from a camera, detect + track faces, steer a gimbal.
//
// Prints one JSON object per line on stdout:
//   {"kind":"face", "t":..., "trackID":..., "box":{...}, "confidence":...}
//   {"kind":"gimbal", "t":..., "pan":..., "tilt":..., "zoom":...}
//   {"kind":"follow", "t":..., "mode":..., "target":..., "state":...}
//
// Reads follow directives from stdin, one per line, so an agent can steer it:
//   auto | follow <track> | hold | wide   (or JSON {"cmd":"follow","track":2})
//
// Progress (frames, faces, gimbal position) goes to stderr every 2 seconds.

struct Options {
    var listCameras = false
    var camera: String?
    var seconds: Double = 10
    var directive: FollowDirective = .auto
    var gimbal = "sim"
    var snapshot: String?
    var motion = "smooth"
    var roomMemory: String?
    var record: String?
    var backend: String?
    var speech = false
    var mic: String?
    var keepMinutes: Double = 5

    static let usage = """
        usage: edge-agent [--list-cameras] [--camera NAME] [--seconds N]
                          [--gimbal sim|pocket3] [--follow auto|hold|wide|<track>]

          --list-cameras   list cameras and exit
          --camera NAME    camera whose name contains NAME (default: Pocket 3, else first)
          --seconds N      stop after N seconds (default 10; 0 = run until Ctrl-C)
          --gimbal G       sim (default) or pocket3 (steer the real gimbal over USB)
          --follow F       starting directive (default auto); change it any time by
                           typing a directive on stdin: auto | follow <track> | hold | wide
          --no-follow      same as --follow hold
          --snapshot PATH  save the first frame as a JPEG (to check what the camera sees)
          --motion M       smooth (default: continuous, eased motion) or step (older
                           jump-and-stop motion, kept for comparison)
          --backend URL    recognise people via the backend (e.g. http://127.0.0.1:8000);
                           new faces become unnamed people to name at URL/review
          --speech         transcribe speech on-device (Apple Speech) and attribute it
                           to the person on screen when exactly one is visible
          --mic NAME       microphone whose name contains NAME (default: Pocket 3)
          --record DIR     record 10-second MP4 pieces into DIR (rolling buffer)
          --keep-minutes N keep the last N minutes of pieces (default 5; 0 = keep all)
          --room-memory P  file for saved positions and learned seats (default:
                           ~/Library/Application Support/reality-cam/room.json)

        Directives (stdin, one per line): auto | follow <track> | hold | wide |
          save <name> | goto <name> | room <home> | recover
        e.g. point at the door, "save door", then "room door".
        """

    static func parse(_ args: [String]) throws -> Options {
        var options = Options()
        var it = args.makeIterator()
        while let arg = it.next() {
            switch arg {
            case "--list-cameras": options.listCameras = true
            case "--camera": options.camera = try value(for: arg, &it)
            case "--seconds":
                guard let n = Double(try value(for: arg, &it)), n >= 0 else {
                    throw UsageError("--seconds needs a number >= 0")
                }
                options.seconds = n
            case "--no-follow": options.directive = .hold
            case "--snapshot": options.snapshot = try value(for: arg, &it)
            case "--room-memory": options.roomMemory = try value(for: arg, &it)
            case "--record": options.record = try value(for: arg, &it)
            case "--speech": options.speech = true
            case "--mic": options.mic = try value(for: arg, &it)
            case "--backend":
                let v = try value(for: arg, &it)
                guard let url = URL(string: v), url.scheme?.hasPrefix("http") == true else { throw UsageError("--backend needs an http(s) URL") }
                options.backend = url.absoluteString
            case "--keep-minutes":
                guard let n = Double(try value(for: arg, &it)), n >= 0 else { throw UsageError("--keep-minutes needs a number >= 0") }
                options.keepMinutes = n
            case "--motion":
                let v = try value(for: arg, &it)
                guard ["smooth", "step"].contains(v) else { throw UsageError("--motion needs smooth or step") }
                options.motion = v
            case "--follow":
                let v = try value(for: arg, &it)
                do {
                    options.directive = try DirectiveParser.parse(Int(v) != nil ? "follow \(v)" : v)
                } catch {
                    throw UsageError("--follow needs auto, hold, wide or a track number")
                }
            case "--gimbal":
                let v = try value(for: arg, &it)
                guard ["sim", "pocket3"].contains(v) else { throw UsageError("--gimbal needs sim or pocket3") }
                options.gimbal = v
            case "-h", "--help": throw UsageError(nil)
            default: throw UsageError("unknown option \(arg)")
            }
        }
        return options
    }

    private static func value(for flag: String, _ it: inout IndexingIterator<[String]>) throws -> String {
        guard let v = it.next() else { throw UsageError("\(flag) needs a value") }
        return v
    }
}

struct UsageError: Error {
    let message: String?
    init(_ message: String?) { self.message = message }
}

/// Serializes output lines from the camera queue.
final class JSONLines: @unchecked Sendable {
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let lock = NSLock()

    func emit<T: Encodable>(_ value: T) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? encoder.encode(value), let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }
    }
}

/// A face track was matched to a person (or that changed).
struct IdentityLine: Encodable {
    let kind = "identity"
    let t: Double
    let trackID: Int
    let personID: String
    let code: String
    let name: String?
    let status: String
}

/// Room mode learned (or reinforced) a seat.
struct SeatLine: Encodable {
    let kind = "seat"
    let t: Double
    let pan: Double
    let tilt: Double
    let visits: Int
}

/// A problem the agent (or operator) should know about.
struct HealthLine: Encodable {
    let kind = "health"
    let t: Double
    let problem: String
}

struct GimbalLine: Encodable {
    let kind = "gimbal"
    let t: Double
    let pan: Double
    let tilt: Double
    let zoom: Int
}

/// Owns the detector + pipeline; only touched on the camera's serial queue,
/// except for the lock-protected directive mailbox and stats.
final class FrameProcessor: @unchecked Sendable {
    private let detector = FaceDetector()
    private let pipeline: PerceptionPipeline
    private let out: JSONLines
    let clock = SessionClock()
    private var attribution = SpeakerAttribution()
    private let lock = NSLock()
    private var pendingDirective: FollowDirective?
    private var frames = 0
    private var scrambled = 0
    private var faces = 0
    private var lastPosition: PTZ?
    private var snapshotPath: String?
    private var lastSize = ""
    var recorder: SegmentRecorder?
    var sightings: SightingClient?
    private let fingerprinter = FaceFingerprinter()
    private var scheduler = IdentityScheduler()
    private var identities: [Int: Identity] = [:]

    init(pipeline: PerceptionPipeline, out: JSONLines, snapshotPath: String?) {
        self.pipeline = pipeline
        self.out = out
        self.snapshotPath = snapshotPath
    }

    private var pendingReset = false

    /// Called from any thread; the pipeline forgets its motion state at the
    /// start of the next frame (after a reconnect).
    func submitReset() {
        lock.lock()
        pendingReset = true
        lock.unlock()
    }

    /// Called from any thread; applied at the start of the next frame.
    func submit(_ directive: FollowDirective) {
        lock.lock()
        pendingDirective = directive
        followPersonID = nil  // a new directive replaces "follow person"
        lock.unlock()
    }

    /// Follow a person by their backend ID: whichever face track is
    /// identified as them; if they aren't visible, search the room first.
    func followPerson(_ personID: String) {
        lock.withLock {
            followPersonID = personID.lowercased()
            followingTrack = nil
            searchedForPerson = false
        }
    }

    private var followPersonID: String?
    private var followingTrack: Int?
    private var searchedForPerson = false

    /// Good frames, scrambled frames and faces since the last call, plus the
    /// last gimbal position.
    func takeStats() -> (frames: Int, scrambled: Int, faces: Int, position: PTZ?) {
        lock.lock()
        defer { frames = 0; scrambled = 0; faces = 0; lock.unlock() }
        return (frames, scrambled, faces, lastPosition)
    }

    /// Who spoke during this time (person ID and display name), and how that
    /// was decided (see SpeakerAttribution).
    func speaker(from start: Double, to end: Double) -> (id: String?, name: String?, basis: SpeakerAttribution.Basis?) {
        lock.withLock {
            let (id, basis) = attribution.attribute(from: start, to: end)
            return (id, id.flatMap { names[$0] }, basis)
        }
    }

    /// Display names (name or code) by person ID.
    private var names: [String: String] = [:]
    /// Streams what is seen to the backend's context engine.
    var context: ContextClient?
    private var lastPresence = -1.0

    /// Measure mouths (for crediting speech and following the conversation);
    /// only with --speech.
    var watchMouths = false
    private var mouthActivity = MouthActivity()
    /// Whether speech is being heard right now (from the transcriber).
    var hearingSpeech: (@Sendable () -> Bool)?
    private let mouthDebug = ProcessInfo.processInfo.environment["RC_MOUTH_DEBUG"] == "1"
    private var mouthDebugLast = 0.0

    /// Keep following the person asked for ("follow person <id>") as their
    /// face track changes. Camera queue only.
    private func followPersonIfAsked(_ observations: [FaceObservation], _ t: Double) {
        let (target, track): (String?, Int?) = lock.withLock {
            guard let target = followPersonID else { return (nil, nil) }
            let match = observations.first { identities[$0.trackID]?.personID.lowercased() == target }
            return (target, match?.trackID)
        }
        guard let target else { return }
        if let track, track != followingTrack {
            followingTrack = track
            do {
                try pipeline.setDirective(.track(track))
                fputs("edge-agent: following person \(target) (track \(track))\n", stderr)
            } catch {
                fputs("edge-agent: \(error)\n", stderr)
            }
        } else if track == nil, followingTrack == nil, !searchedForPerson {
            searchedForPerson = true
            try? pipeline.setDirective(.find)
            fputs("edge-agent: looking for person \(target)\n", stderr)
        }
    }

    /// Fingerprint a few faces and ask the backend who they are (async).
    private func identify(_ observations: [FaceObservation], _ faces: [FaceDetection], _ pixels: CVPixelBuffer, _ t: Double) {
        guard let sightings else { return }
        var yaws: [Int: Double?] = [:]
        for (o, f) in zip(observations, faces) { yaws[o.trackID] = f.yaw }
        lock.lock()
        let picked = scheduler.pick(observations, yaws: yaws, at: t)
        lock.unlock()
        for trackID in picked {
            guard let o = observations.first(where: { $0.trackID == trackID }),
                  let print = try? fingerprinter.fingerprint(o.box, in: pixels)
            else {
                lock.withLock { scheduler.finished(trackID, identified: false) }
                continue
            }
            sightings.send(print) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let identity):
                    let ok = identity.status != "uncertain"
                    let changed: Bool = self.lock.withLock {
                        self.scheduler.finished(trackID, identified: ok)
                        let old = self.identities[trackID]
                        self.identities[trackID] = identity
                        return old?.personID != identity.personID || old?.name != identity.name
                    }
                    if changed {
                        self.out.emit(IdentityLine(t: t, trackID: trackID, personID: identity.personID,
                                                   code: identity.code, name: identity.name, status: identity.status))
                    }
                case .failure(let error):
                    self.lock.withLock { self.scheduler.finished(trackID, identified: false) }
                    fputs("edge-agent: backend: \(error.localizedDescription)\n", stderr)
                }
            }
        }
    }

    func handle(_ pixels: CVPixelBuffer, _ time: CMTime) {
        let t = clock.seconds(time)
        let size = "\(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels))"
        if size != lastSize {
            lastSize = size
            fputs("edge-agent: frames are \(size)\n", stderr)
        }
        lock.lock()
        let directive = pendingDirective
        pendingDirective = nil
        let reset = pendingReset
        pendingReset = false
        lock.unlock()
        if let directive {
            do {
                try pipeline.setDirective(directive)
                fputs("edge-agent: ok: \(directive)\n", stderr)
            } catch {
                fputs("edge-agent: \(error)\n", stderr)
            }
        }
        if FrameQuality.looksScrambled(pixels) {
            // Don't detect faces in garbage; the watchdog counts these as stalled.
            lock.lock()
            scrambled += 1
            lock.unlock()
            return
        }
        if let path = snapshotPath, t >= 1 {  // skip the first second (exposure, format switch); never save a scrambled frame
            snapshotPath = nil
            do {
                try FrameSnapshot.writeJPEG(pixels, to: URL(fileURLWithPath: path))
                fputs("edge-agent: saved snapshot to \(path)\n", stderr)
            } catch {
                fputs("edge-agent: snapshot failed: \(error)\n", stderr)
            }
        }

        // Don't record the camera's brief portrait start-up before it switches
        // to the requested landscape format.
        if let recorder, CVPixelBufferGetWidth(pixels) >= CVPixelBufferGetHeight(pixels) {
            do { try recorder.append(pixels, at: t) } catch {
                fputs("edge-agent: recording error: \(error)\n", stderr)
            }
        }
        do {
            if reset { pipeline.resetMotion() }
            let people = try detector.detectPeople(in: pixels)
            // Who is talking (lips moving over the last second, from earlier
            // frames; track IDs are stable), so auto mode follows the conversation.
            mouthActivity.prune(at: t)
            let cues = watchMouths
                ? ConversationCues(talking: mouthActivity.movements(at: t), speechActive: hearingSpeech?() ?? false)
                : nil
            let result = try pipeline.process(people.faces, bodies: people.bodies, cues: cues, at: t)
            result.observations.forEach(out.emit)
            if let status = result.status { out.emit(status) }
            identify(result.observations, people.faces, pixels, t)
            // Who is identified on screen now (person ID, display name, box).
            let known: [(id: String, name: String, box: NormRect, track: Int)] = lock.withLock {
                result.observations.compactMap { o in
                    identities[o.trackID].map { ($0.personID, $0.name ?? $0.code, o.box, o.trackID) }
                }
            }
            followPersonIfAsked(result.observations, t)
            if let context, t - lastPresence >= 2 {
                lastPresence = t
                context.send(.presence(known.map(\.id), at: t))
            }
            if watchMouths {
                // How open every face's mouth is (up to 4): for following the
                // conversation, and for crediting speech to identified people.
                let faces = Array(result.observations.sorted { $0.box.area > $1.box.area }.prefix(4))
                let openness = detector.mouthOpenness(of: faces.map(\.box), in: pixels)
                var byTrack: [Int: Double] = [:]
                for (face, open) in zip(faces, openness) {
                    guard let open else { continue }
                    byTrack[face.trackID] = open
                    mouthActivity.record(trackID: face.trackID, openness: open, at: t)
                }
                let mouths = known.map { byTrack[$0.track] }
                let seen = zip(known, mouths).map { SpeakerAttribution.Seen($0.0.id, mouth: $0.1) }
                lock.withLock {
                    for k in known { names[k.id] = k.name }
                    attribution.record(seen, at: t)
                }
                if mouthDebug, t - mouthDebugLast >= 0.2 {
                    mouthDebugLast = t
                    let text = zip(known, seen).map { "\($0.0.name)=\($0.1.mouth.map { String(format: "%.3f", $0) } ?? "-")" }
                    fputs("edge-agent: mouth \(String(format: "%.1f", t)) \(text.joined(separator: " "))\n", stderr)
                }
            }
            if let seat = result.learnedSeat { out.emit(SeatLine(t: t, pan: seat.pan, tilt: seat.tilt, visits: seat.visits)) }
            if let move = result.gimbalMove {
                out.emit(GimbalLine(t: t, pan: move.pan, tilt: move.tilt, zoom: move.zoom))
            }
            lock.lock()
            frames += 1
            faces += result.observations.count
            if let move = result.gimbalMove { lastPosition = move }
            lock.unlock()
        } catch {
            fputs("frame error: \(error)\n", stderr)
        }
    }
}

func fail(_ message: String) -> Never {
    fputs("edge-agent: \(message)\n", stderr)
    exit(1)
}

let options: Options
do {
    options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
} catch let error as UsageError {
    if let message = error.message {
        fputs("\(message)\n\n\(Options.usage)\n", stderr)
        exit(2)
    }
    print(Options.usage)
    exit(0)
}

let cameras = Cameras.list()
if options.listCameras {
    if cameras.isEmpty { print("No cameras found.") }
    for camera in cameras {
        let tag = camera.isPocket3 ? "  [Pocket 3]" : ""
        print("\(camera.name)  (model: \(camera.modelID), id: \(camera.uniqueID))\(tag)")
    }
    exit(0)
}

guard let camera = Cameras.choose(matching: options.camera, from: cameras) else {
    fail(cameras.isEmpty ? "no cameras found" : CameraError.notFound(options.camera ?? "").description)
}
guard await Cameras.requestAccess() else { fail(CameraError.permissionDenied.description) }

let out = JSONLines()
let gimbalBox: SwappableGimbal?
let pipeline: PerceptionPipeline
if options.gimbal == "pocket3" {
    do {
        gimbalBox = SwappableGimbal(try UVCGimbal())
    } catch {
        fail(UVCError.pocket3Missing(devices: (try? USBDevices.list()) ?? []) + " (\(error))")
    }
    pipeline = PerceptionPipeline(
        gimbal: gimbalBox!, follow: FollowController(config: .pocket3),
        gimbalInterval: FollowConfig.pocket3Interval, directive: options.directive,
        smooth: options.motion == "smooth" ? SmoothFollower() : nil)
} else {
    gimbalBox = nil
    pipeline = PerceptionPipeline(
        gimbal: SimulatedGimbal(), directive: options.directive,
        smooth: options.motion == "smooth" ? SmoothFollower() : nil)
}
let memoryURL = options.roomMemory.map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("reality-cam/room.json")
do {
    pipeline.memory = try RoomMemory(url: memoryURL)
} catch {
    fail("cannot read room memory \(memoryURL.path): \(error)")
}
if options.directive == .wide { try? pipeline.setDirective(.wide) }
let processor = FrameProcessor(pipeline: pipeline, out: out, snapshotPath: options.snapshot)
if let backend = options.backend.flatMap(URL.init(string:)) {
    processor.sightings = SightingClient(baseURL: backend)
}
if let dir = options.record {
    do {
        processor.recorder = try SegmentRecorder(
            directory: URL(fileURLWithPath: dir), keepSeconds: options.keepMinutes > 0 ? options.keepMinutes * 60 : nil)
    } catch {
        fail("cannot record to \(dir): \(error)")
    }
}

@Sendable func log(_ message: String) { fputs("edge-agent: \(message)\n", stderr) }

/// Owns the capture session and recovers the camera when its video stalls:
/// a software unplug/replug (USB re-enumeration), then reopening the video
/// and gimbal. Nobody has to touch the cable.
final class CameraSupervisor: @unchecked Sendable {
    private let lock = NSLock()
    private var source: CameraSource
    private var camera: CameraInfo
    private var recovering = false

    init(camera: CameraInfo) throws {
        self.camera = camera
        source = try CameraSource(camera: camera) { pixels, time in processor.handle(pixels, time) }
    }

    var dimensions: VideoFormatChoice.Size { lock.withLock { source.dimensions } }
    func start() { lock.withLock { source.start() } }
    func stop() { lock.withLock { source.stop() } }

    /// Returns true if the camera is streaming again.
    @discardableResult
    func recover(reason: String) -> Bool {
        lock.lock()
        if recovering { lock.unlock(); return false }
        recovering = true
        lock.unlock()
        defer { lock.withLock { recovering = false } }

        out.emit(HealthLine(t: Date().timeIntervalSince1970, problem: reason))
        guard camera.isPocket3 else {
            log("\(reason): automatic recovery is only available for the Pocket 3")
            return false
        }
        log("\(reason): resetting the camera over USB (software unplug/replug)")
        lock.withLock { source.stop() }
        do {
            try IOKitUSBTransport(vendorID: UVCGimbal.pocket3VendorID, productID: UVCGimbal.pocket3ProductID).reenumerate()
        } catch {
            log("USB reset failed: \(error)")
            out.emit(HealthLine(t: Date().timeIntervalSince1970, problem: "recovery_failed"))
            return false
        }
        // Wait for it to come back as a camera.
        let deadline = Date().addingTimeInterval(20)
        var found: CameraInfo?
        Thread.sleep(forTimeInterval: 1.5)
        while Date() < deadline, found == nil {
            found = Cameras.list().first(where: \.isPocket3)
            if found == nil { Thread.sleep(forTimeInterval: 0.5) }
        }
        guard let found else {
            log("camera did not come back after the USB reset")
            out.emit(HealthLine(t: Date().timeIntervalSince1970, problem: "recovery_failed"))
            return false
        }
        do {
            if let gimbalBox { gimbalBox.replace(with: try UVCGimbal()) }
            let newSource = try CameraSource(camera: found) { pixels, time in processor.handle(pixels, time) }
            lock.withLock {
                camera = found
                source = newSource
            }
            processor.submitReset()
            newSource.start()
        } catch {
            log("reopening the camera failed: \(error)")
            out.emit(HealthLine(t: Date().timeIntervalSince1970, problem: "recovery_failed"))
            return false
        }
        log("camera recovered")
        out.emit(HealthLine(t: Date().timeIntervalSince1970, problem: "recovered"))
        return true
    }
}

let supervisor: CameraSupervisor
do {
    supervisor = try CameraSupervisor(camera: camera)
} catch {
    fail("\(error)")
}

var transcriber: LiveTranscriber?
if options.speech {
    guard await LiveTranscriber.requestAccess() else { fail(SpeechError.notAuthorized.description) }
    do {
        // Record the microphone into the video pieces too, so clips have sound.
        let recorder = processor.recorder
        recorder?.recordsAudio = true
        let clock = processor.clock
        var recordAudio: LiveTranscriber.AudioHandler?
        if let recorder {
            recordAudio = { @Sendable (sample: CMSampleBuffer) in
                recorder.appendAudio(sample, at: clock.seconds(CMSampleBufferGetPresentationTimeStamp(sample)))
            }
        }
        transcriber = try LiveTranscriber(microphone: options.mic, clock: processor.clock, onAudio: recordAudio) { utterance in
            var u = utterance
            let who = processor.speaker(from: u.t, to: u.t + u.duration)
            (u.speakerID, u.speaker, u.speakerBasis) = (who.id, who.name, who.basis)
            out.emit(u)
            processor.context?.send(.speech(u, personID: who.id))
        }
    } catch {
        fail("\(error)")
    }
    transcriber!.log = { log($0) }
    processor.watchMouths = true
    let liveSpeech = transcriber!
    processor.hearingSpeech = { liveSpeech.isHearingSpeech() }
    log("transcribing from \(transcriber!.microphoneName) (on-device)")
}

let gimbalName = options.gimbal == "pocket3" ? "Pocket 3 gimbal over USB" : "simulated gimbal"
log("using \(camera.name) (requested \(supervisor.dimensions)), \(gimbalName), follow: \(options.directive.mode), motion: \(options.motion)")

// Directives from stdin (the agent's control channel). Stops at end of input.
// Besides follow directives, "recover" resets the camera on demand.
Thread.detachNewThread {
    while let line = readLine() {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        if trimmed.lowercased() == "recover" {
            supervisor.recover(reason: "recover_requested")
            continue
        }
        do {
            processor.submit(try DirectiveParser.parse(trimmed))
        } catch {
            log("\(error)")
        }
    }
}

// Progress every 2 seconds, so "no faces" and "no frames" are distinguishable,
// and the stall watchdog: under 5 fps for 6 s triggers a USB reset (seen on
// the Pocket 3 after long sessions: frames stop or arrive scrambled).
Thread.detachNewThread {
    var watchdog = StallWatchdog()
    while true {
        Thread.sleep(forTimeInterval: 2)
        let stats = processor.takeStats()
        let fps = Double(stats.frames) / 2  // good frames only
        let position = stats.position.map { String(format: ", gimbal pan %.1f tilt %.1f zoom %d", $0.pan, $0.tilt, $0.zoom) } ?? ""
        let scrambledNote = stats.scrambled > 0 ? String(format: ", %d scrambled frames", stats.scrambled) : ""
        log(String(format: "%.1f fps, %d face detections%@%@", fps, stats.faces, scrambledNote, position))
        switch watchdog.observe(fps: fps, at: Date().timeIntervalSince1970) {
        case .ok: break
        case .recover:
            let reason = stats.scrambled > 0 ? "video_scrambled" : "video_stalled"
            log("WARNING camera video is \(stats.scrambled > 0 ? "scrambled" : "stalled") (under 5 good fps for 6 s)")
            supervisor.recover(reason: reason)
        case .giveUp:
            log("WARNING camera video keeps stalling; giving up automatic recovery. Power-cycle the camera.")
            out.emit(HealthLine(t: Date().timeIntervalSince1970, problem: "gave_up"))
        }
    }
}

// Register this session with the backend's context engine (moments,
// storylines, clips).
if let backend = options.backend.flatMap(URL.init(string:)) {
    let context = ContextClient(baseURL: backend)
    context.log = { log($0) }
    context.onCommand = { command in
        let words = command.split(separator: " ").map(String.init)
        if words.count == 3, words[0] == "follow", words[1] == "person" {
            processor.followPerson(words[2])
        } else if command == "recover" {
            supervisor.recover(reason: "recover_requested")
        } else {
            do { processor.submit(try DirectiveParser.parse(command)) } catch { log("\(error)") }
        }
    }
    let media = options.record.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    let title = "Session " + ISO8601DateFormatter().string(from: Date())
    do {
        try await context.start(title: title, device: camera.name, mediaDirectory: media)
        processor.context = context
        log("backend recording \(context.recordingID ?? "?")\(media == nil ? " (no video: add --record DIR for clips)" : "")")
    } catch {
        log("backend: could not start a recording, continuing without context: \(error.localizedDescription)")
    }
}

/// Stop cleanly: finish the last sentence and video piece, then tell the
/// backend the recording ended (closes the last moment, cuts its clip).
let liveTranscriber = transcriber
@Sendable func shutdown() async {
    supervisor.stop()
    liveTranscriber?.stop()
    try? await Task.sleep(for: .seconds(1.5))  // let the last utterance finish
    try? processor.recorder?.finish()
    await processor.context?.end()
}

// Ctrl-C / kill: shut down cleanly instead of dying mid-piece. A closed
// stdout (e.g. the reader of a pipe stopped first) must not kill it either.
signal(SIGPIPE, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let stopSignals = [SIGINT, SIGTERM].map { DispatchSource.makeSignalSource(signal: $0, queue: .global()) }
for source in stopSignals {
    source.setEventHandler {
        log("stopping…")
        Task {
            await shutdown()
            exit(0)
        }
    }
    source.resume()
}

supervisor.start()
transcriber?.start()
if options.seconds > 0 {
    try await Task.sleep(for: .seconds(options.seconds))
    await shutdown()
} else {
    while true { try await Task.sleep(for: .seconds(3600)) }
}
