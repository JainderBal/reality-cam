import CoreVideo
import Vision

/// Finds faces in a frame with Apple's Vision framework (runs on the Neural Engine/GPU).
public final class FaceDetector {
    private let request = VNDetectFaceRectanglesRequest()

    public init() {}

    /// Detected faces, top-left-origin normalized boxes, largest first.
    public func detect(in pixels: CVPixelBuffer) throws -> [FaceDetection] {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, options: [:])
        try handler.perform([request])
        return (request.results ?? [])
            .map { face in
                let b = face.boundingBox
                return FaceDetection(
                    box: .fromVision(x: b.minX, y: b.minY, width: b.width, height: b.height),
                    confidence: Double(face.confidence)
                )
            }
            .sorted { $0.box.area > $1.box.area }
    }
}
