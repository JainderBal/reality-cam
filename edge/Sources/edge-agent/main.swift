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
    private var startTime: CMTime?
    private let lock = NSLock()
    private var pendingDirective: FollowDirective?
    private var frames = 0
    private var faces = 0
    private var lastPosition: PTZ?
    private var snapshotPath: String?
    private var lastSize = ""

    init(pipeline: PerceptionPipeline, out: JSONLines, snapshotPath: String?) {
        self.pipeline = pipeline
        self.out = out
        self.snapshotPath = snapshotPath
    }

    /// Called from any thread; applied at the start of the next frame.
    func submit(_ directive: FollowDirective) {
        lock.lock()
        pendingDirective = directive
        lock.unlock()
    }

    /// Frames and faces since the last call, plus the last gimbal position.
    func takeStats() -> (frames: Int, faces: Int, position: PTZ?) {
        lock.lock()
        defer { frames = 0; faces = 0; lock.unlock() }
        return (frames, faces, lastPosition)
    }

    func handle(_ pixels: CVPixelBuffer, _ time: CMTime) {
        let start = startTime ?? time
        startTime = start
        let t = CMTimeGetSeconds(CMTimeSubtract(time, start))
        let size = "\(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels))"
        if size != lastSize {
            lastSize = size
            FileHandle.standardError.write(Data("edge-agent: frames are \(size)\n".utf8))
        }
        if let path = snapshotPath, t >= 1 {  // skip the first second while exposure settles
            snapshotPath = nil
            do {
                try FrameSnapshot.writeJPEG(pixels, to: URL(fileURLWithPath: path))
                FileHandle.standardError.write(Data("edge-agent: saved snapshot to \(path)\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("edge-agent: snapshot failed: \(error)\n".utf8))
            }
        }
        lock.lock()
        let directive = pendingDirective
        pendingDirective = nil
        lock.unlock()
        do {
            if let directive { try pipeline.setDirective(directive) }
            let people = try detector.detectPeople(in: pixels)
            let result = try pipeline.process(people.faces, bodies: people.bodies, at: t)
            result.observations.forEach(out.emit)
            if let status = result.status { out.emit(status) }
            if let move = result.gimbalMove {
                out.emit(GimbalLine(t: t, pan: move.pan, tilt: move.tilt, zoom: move.zoom))
            }
            lock.lock()
            frames += 1
            faces += result.observations.count
            if let move = result.gimbalMove { lastPosition = move }
            lock.unlock()
        } catch {
            FileHandle.standardError.write(Data("frame error: \(error)\n".utf8))
        }
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("edge-agent: \(message)\n".utf8))
    exit(1)
}

let options: Options
do {
    options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
} catch let error as UsageError {
    if let message = error.message {
        FileHandle.standardError.write(Data("\(message)\n\n\(Options.usage)\n".utf8))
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
let gimbal: GimbalDriver
let pipeline: PerceptionPipeline
if options.gimbal == "pocket3" {
    do {
        gimbal = try UVCGimbal()
    } catch {
        fail(UVCError.pocket3Missing(devices: (try? USBDevices.list()) ?? []) + " (\(error))")
    }
    pipeline = PerceptionPipeline(
        gimbal: gimbal, follow: FollowController(config: .pocket3),
        gimbalInterval: FollowConfig.pocket3Interval, directive: options.directive,
        smooth: options.motion == "smooth" ? SmoothFollower() : nil)
} else {
    gimbal = SimulatedGimbal()
    pipeline = PerceptionPipeline(
        gimbal: gimbal, directive: options.directive,
        smooth: options.motion == "smooth" ? SmoothFollower() : nil)
}
if options.directive == .wide { try? pipeline.setDirective(.wide) }
let processor = FrameProcessor(pipeline: pipeline, out: out, snapshotPath: options.snapshot)
let source: CameraSource
do {
    source = try CameraSource(camera: camera) { pixels, time in processor.handle(pixels, time) }
} catch {
    fail("\(error)")
}

let gimbalName = options.gimbal == "pocket3" ? "Pocket 3 gimbal over USB" : "simulated gimbal"
FileHandle.standardError.write(Data("edge-agent: using \(camera.name) (requested \(source.dimensions)), \(gimbalName), follow: \(options.directive.mode), motion: \(options.motion)\n".utf8))

// Directives from stdin (the agent's control channel). Stops at end of input.
Thread.detachNewThread {
    while let line = readLine() {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        do {
            processor.submit(try DirectiveParser.parse(line))
        } catch {
            FileHandle.standardError.write(Data("edge-agent: \(error)\n".utf8))
        }
    }
}

// Progress every 2 seconds, so "no faces" and "no frames" are distinguishable.
Thread.detachNewThread {
    while true {
        Thread.sleep(forTimeInterval: 2)
        let stats = processor.takeStats()
        let position = stats.position.map { String(format: ", gimbal pan %.1f tilt %.1f zoom %d", $0.pan, $0.tilt, $0.zoom) } ?? ""
        FileHandle.standardError.write(Data(String(
            format: "edge-agent: %.1f fps, %d face detections%@\n",
            Double(stats.frames) / 2, stats.faces, position).utf8))
    }
}

source.start()
if options.seconds > 0 {
    try await Task.sleep(for: .seconds(options.seconds))
    source.stop()
} else {
    while true { try await Task.sleep(for: .seconds(3600)) }
}
