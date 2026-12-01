import AVFoundation
import CoreMedia

public struct CameraInfo: Equatable, Sendable {
    public var uniqueID: String
    public var name: String
    public var modelID: String

    /// True for the DJI Osmo Pocket 3 in webcam mode.
    public var isPocket3: Bool {
        let haystack = "\(name) \(modelID)".lowercased()
        return haystack.contains("pocket 3") || haystack.contains("osmopocket3")
            || haystack.contains("pocket3")
    }
}

public enum CameraError: Error, CustomStringConvertible {
    case permissionDenied
    case notFound(String)
    case cannotAddInput(String)
    case cannotAddOutput

    public var description: String {
        switch self {
        case .permissionDenied:
            "Camera access denied. Allow it for your terminal app in System Settings > "
                + "Privacy & Security > Camera."
        case .notFound(let query): "No camera matching \"\(query)\". Try --list-cameras."
        case .cannotAddInput(let name): "Could not open camera \(name)."
        case .cannotAddOutput: "Could not attach a video output to the capture session."
        }
    }
}

public enum Cameras {
    public static func list() -> [CameraInfo] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return session.devices.map {
            CameraInfo(uniqueID: $0.uniqueID, name: $0.localizedName, modelID: $0.modelID)
        }
    }

    /// Pick a camera: a name substring if given, else the Pocket 3, else the first one.
    public static func choose(matching query: String?, from cameras: [CameraInfo]) -> CameraInfo? {
        if let query, !query.isEmpty {
            return cameras.first { $0.name.localizedCaseInsensitiveContains(query) }
        }
        return cameras.first(where: \.isPocket3) ?? cameras.first
    }

    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }
}

/// Streams frames from one camera to a handler on a private serial queue.
public final class CameraSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    @unchecked Sendable
{
    public typealias FrameHandler = @Sendable (CVPixelBuffer, CMTime) -> Void

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "reality-cam.camera")
    private let handler: FrameHandler
    public let camera: CameraInfo
    private let device: AVCaptureDevice
    private let chosenFormat: AVCaptureDevice.Format?

    /// Frame size actually selected.
    public private(set) var dimensions: VideoFormatChoice.Size

    /// Opens `camera` at `size` (landscape 1080p by default). Picks the
    /// device format explicitly: asking AVFoundation for "1080p" by preset can
    /// select the Pocket 3's portrait 1080x1920 format instead.
    public init(camera: CameraInfo, size: VideoFormatChoice.Size = .init(width: 1920, height: 1080),
                handler: @escaping FrameHandler) throws {
        self.camera = camera
        self.handler = handler
        guard let device = AVCaptureDevice(uniqueID: camera.uniqueID) else {
            throw CameraError.notFound(camera.name)
        }
        let formats = device.formats.map { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return VideoFormatChoice.Candidate(
                size: .init(width: Int(dims.width), height: Int(dims.height)),
                pixelFormat: CMFormatDescriptionGetMediaSubType(format.formatDescription),
                maxFrameRate: format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
        }
        let chosen = VideoFormatChoice.best(among: formats, wanted: size)
        let active = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        dimensions = chosen.map { formats[$0].size } ?? .init(width: Int(active.width), height: Int(active.height))
        self.device = device
        self.chosenFormat = chosen.map { device.formats[$0] }
        super.init()

        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else { throw CameraError.cannotAddInput(camera.name) }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CameraError.cannotAddOutput }
        session.addOutput(output)
        session.commitConfiguration()
    }

    /// Starts streaming, then selects the chosen format. Measured on the
    /// Pocket 3: a format set before or while configuring the session is
    /// replaced with the portrait 1080x1920 one as soon as streaming starts;
    /// only a format set after `startRunning()` sticks.
    public func start() {
        session.startRunning()
        try? applyChosenFormat()
    }

    private func applyChosenFormat() throws {
        guard let chosenFormat else { return }
        try device.lockForConfiguration()
        device.activeFormat = chosenFormat
        device.unlockForConfiguration()
    }
    public func stop() { session.stopRunning() }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handler(pixels, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}

/// Picks a capture format: the exact size wanted, in its orientation, in a
/// pixel format that actually delivers frames ('420v' preferred; the Pocket
/// 3's '2vuy' 4K60 modes are listed but deliver nothing on macOS).
public enum VideoFormatChoice {
    public struct Size: Equatable, Sendable, CustomStringConvertible {
        public var width: Int
        public var height: Int
        public init(width: Int, height: Int) { self.width = width; self.height = height }
        public var description: String { "\(width)x\(height)" }
    }

    public struct Candidate: Equatable, Sendable {
        public var size: Size
        public var pixelFormat: FourCharCode
        public var maxFrameRate: Double
        public init(size: Size, pixelFormat: FourCharCode, maxFrameRate: Double) {
            self.size = size
            self.pixelFormat = pixelFormat
            self.maxFrameRate = maxFrameRate
        }
    }

    static let preferred: FourCharCode = 0x3432_3076  // '420v'

    /// Index of the best candidate, or nil if no format has that exact size.
    public static func best(among candidates: [Candidate], wanted: Size) -> Int? {
        candidates.indices
            .filter { candidates[$0].size == wanted }
            .max { a, b in
                let ca = candidates[a], cb = candidates[b]
                let pa = ca.pixelFormat == preferred ? 1 : 0, pb = cb.pixelFormat == preferred ? 1 : 0
                return (pa, ca.maxFrameRate) < (pb, cb.maxFrameRate)
            }
    }
}
