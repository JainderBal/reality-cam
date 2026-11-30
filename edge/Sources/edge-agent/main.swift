import CoreMedia
import EdgeCore
import Foundation

// edge-agent: capture from a camera, detect + track faces, steer a gimbal.
//
// Prints one JSON object per line:
//   {"kind":"face", "t":..., "trackID":..., "box":{...}, "confidence":...}
//   {"kind":"gimbal", "t":..., "pan":..., "tilt":..., "zoom":...}
//
// Until the Pocket 3 driver lands, the gimbal is simulated.

struct Options {
    var listCameras = false
    var camera: String?
    var seconds: Double = 10
    var follow = true

    static let usage = """
        usage: edge-agent [--list-cameras] [--camera NAME] [--seconds N] [--no-follow]

          --list-cameras   list cameras and exit
          --camera NAME    camera whose name contains NAME (default: Pocket 3, else first)
          --seconds N      stop after N seconds (default 10; 0 = run until Ctrl-C)
          --no-follow      detect faces but don't move the (simulated) gimbal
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
            case "--no-follow": options.follow = false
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

/// Owns the detector + pipeline; only touched on the camera's serial queue.
final class FrameProcessor: @unchecked Sendable {
    private let detector = FaceDetector()
    private let pipeline: PerceptionPipeline
    private let out: JSONLines
    private var startTime: CMTime?

    init(pipeline: PerceptionPipeline, out: JSONLines) {
        self.pipeline = pipeline
        self.out = out
    }

    func handle(_ pixels: CVPixelBuffer, _ time: CMTime) {
        let start = startTime ?? time
        startTime = start
        let t = CMTimeGetSeconds(CMTimeSubtract(time, start))
        do {
            let result = try pipeline.process(try detector.detect(in: pixels), at: t)
            result.observations.forEach(out.emit)
            if let move = result.gimbalMove {
                out.emit(GimbalLine(t: t, pan: move.pan, tilt: move.tilt, zoom: move.zoom))
            }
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
let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(), followingEnabled: options.follow)
let processor = FrameProcessor(pipeline: pipeline, out: out)
let source: CameraSource
do {
    source = try CameraSource(camera: camera) { pixels, time in processor.handle(pixels, time) }
} catch {
    fail("\(error)")
}

FileHandle.standardError.write(Data("edge-agent: using \(camera.name) (simulated gimbal)\n".utf8))
source.start()
if options.seconds > 0 {
    try await Task.sleep(for: .seconds(options.seconds))
    source.stop()
} else {
    while true { try await Task.sleep(for: .seconds(3600)) }
}
