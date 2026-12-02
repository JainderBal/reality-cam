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

    private let landmarksRequest = VNDetectFaceLandmarksRequest()

    /// How open each face's mouth is: the gap between the inner lips as a
    /// fraction of the face's height (nil where the lips weren't found).
    /// Talking shows up as this changing quickly; see `SpeakerAttribution`.
    public func mouthOpenness(of boxes: [NormRect], in pixels: CVPixelBuffer) -> [Double?] {
        guard !boxes.isEmpty else { return [] }
        let visionBoxes = boxes.map { CGRect(x: $0.x, y: 1 - $0.y - $0.height, width: $0.width, height: $0.height) }
        landmarksRequest.inputFaceObservations = visionBoxes.map { VNFaceObservation(boundingBox: $0) }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, options: [:])
        guard (try? handler.perform([landmarksRequest])) != nil else { return boxes.map { _ in nil } }
        let results = landmarksRequest.results ?? []
        return visionBoxes.map { box in
            // Match each result to its face by position (Vision may adjust the box).
            let nearest = results.min { a, b in
                hypot(a.boundingBox.midX - box.midX, a.boundingBox.midY - box.midY)
                    < hypot(b.boundingBox.midX - box.midX, b.boundingBox.midY - box.midY)
            }
            guard let nearest, hypot(nearest.boundingBox.midX - box.midX, nearest.boundingBox.midY - box.midY) < box.width / 2,
                  let lips = nearest.landmarks?.innerLips, lips.pointCount >= 3
            else { return nil }
            let ys = lips.normalizedPoints.map { Double($0.y) }
            return (ys.max() ?? 0) - (ys.min() ?? 0)
        }
    }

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
