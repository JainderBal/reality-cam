import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Turns a face in a frame into a fingerprint (a vector) for recognising the
/// same person later, plus a small JPEG of the face for a human to look at.
///
/// Uses Apple Vision's general image feature print on a square face crop.
/// Measured on real frames: the same person facing the camera at different
/// times is 0.08-0.20 apart (cosine distance), but a side-on view of the same
/// person is ~0.5, like a different person. So only roughly frontal faces are
/// fingerprinted (see `IdentityScheduler`), and duplicates are merged by a
/// human on the review page. A dedicated face model would do better.
public final class FaceFingerprinter {
    public static let modelVersion = "vision-featureprint-face-crop-v1"
    private let context = CIContext()

    public init() {}

    public struct Fingerprint: Sendable {
        public var vector: [Float]
        public var jpeg: Data
    }

    public func fingerprint(_ box: NormRect, in pixels: CVPixelBuffer, thumbnailSize: CGFloat = 160) throws -> Fingerprint? {
        let image = CIImage(cvPixelBuffer: pixels)
        let W = image.extent.width, H = image.extent.height
        let side = max(box.width * W, box.height * H) * 1.4
        let cx = (box.x + box.width / 2) * W
        let cyTop = (box.y + box.height / 2) * H
        // CIImage's origin is bottom-left.
        let rect = CGRect(x: cx - side / 2, y: (H - cyTop) - side / 2, width: side, height: side)
            .intersection(image.extent)
        guard rect.width > 16, rect.height > 16,
              let crop = context.createCGImage(image.cropped(to: rect), from: rect)
        else { return nil }

        let request = VNGenerateImageFeaturePrintRequest()
        try VNImageRequestHandler(cgImage: crop).perform([request])
        guard let print = request.results?.first else { return nil }
        var vector = print.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return nil }
        vector = vector.map { $0 / norm }

        let scale = min(1, thumbnailSize / rect.width)
        let thumb = image.cropped(to: rect).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let thumbCG = context.createCGImage(thumb, from: thumb.extent) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, thumbCG, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return Fingerprint(vector: vector, jpeg: data as Data)
    }
}

/// Decides which face tracks to fingerprint on a frame, so identification
/// stays cheap: unidentified tracks are tried every `retryInterval` while
/// they face the camera; identified ones are refreshed rarely.
public struct IdentityScheduler: Sendable {
    public var maxYaw = 20.0
    public var minFaceWidth = 0.05
    public var retryInterval = 0.5
    public var refreshInterval = 10.0
    public var maxPerFrame = 2

    private var lastTried: [Int: Double] = [:]
    private var identified: Set<Int> = []
    private var inFlight: Set<Int> = []

    public init() {}

    /// Track IDs (from `observations`) to fingerprint now.
    public mutating func pick(_ observations: [FaceObservation], yaws: [Int: Double?], at t: Double) -> [Int] {
        var picked: [Int] = []
        for o in observations.sorted(by: { $0.box.area > $1.box.area }) where picked.count < maxPerFrame {
            guard !inFlight.contains(o.trackID), o.box.width >= minFaceWidth else { continue }
            if let yaw = yaws[o.trackID] ?? nil, abs(yaw) > maxYaw { continue }
            let interval = identified.contains(o.trackID) ? refreshInterval : retryInterval
            if let last = lastTried[o.trackID], t - last < interval { continue }
            lastTried[o.trackID] = t
            inFlight.insert(o.trackID)
            picked.append(o.trackID)
        }
        return picked
    }

    /// A request for `trackID` finished; `identified` if it got a person.
    public mutating func finished(_ trackID: Int, identified ok: Bool) {
        inFlight.remove(trackID)
        if ok { identified.insert(trackID) }
    }
}
