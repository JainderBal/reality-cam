import CoreImage
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Finds faces in a frame with Apple's Vision framework (runs on the Neural Engine/GPU).
public final class FaceDetector {
    private let request = VNDetectFaceRectanglesRequest()
    private let bodyRequest: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false  // whole body, so walking people stay detected
        return r
    }()

    /// Faces (largest first) and upper bodies in one pass over the frame.
    public func detectPeople(in pixels: CVPixelBuffer) throws -> (faces: [FaceDetection], bodies: [NormRect]) {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, options: [:])
        try handler.perform([request, bodyRequest])
        let faces = (request.results ?? [])
            .map { face in
                let b = face.boundingBox
                return FaceDetection(
                    box: .fromVision(x: b.minX, y: b.minY, width: b.width, height: b.height),
                    confidence: Double(face.confidence),
                    yaw: face.yaw.map { $0.doubleValue * 180 / .pi })
            }
            .sorted { $0.box.area > $1.box.area }
        let bodies = (bodyRequest.results ?? []).map { body in
            let b = body.boundingBox
            return NormRect.fromVision(x: b.minX, y: b.minY, width: b.width, height: b.height)
        }
        return (faces, bodies)
    }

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

public enum FrameSnapshot {
    /// Save a frame as a JPEG (for checking what the camera sees).
    public static func writeJPEG(_ pixels: CVPixelBuffer, to url: URL) throws {
        let image = CIImage(cvPixelBuffer: pixels)
        guard let cg = CIContext().createCGImage(image, from: image.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }
}
