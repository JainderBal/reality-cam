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

    public init(camera: CameraInfo, preset: AVCaptureSession.Preset = .hd1920x1080,
                handler: @escaping FrameHandler) throws {
        self.camera = camera
        self.handler = handler
        super.init()

        guard let device = AVCaptureDevice(uniqueID: camera.uniqueID) else {
            throw CameraError.notFound(camera.name)
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        if session.canSetSessionPreset(preset) { session.sessionPreset = preset }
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

    public func start() { session.startRunning() }
    public func stop() { session.stopRunning() }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handler(pixels, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
