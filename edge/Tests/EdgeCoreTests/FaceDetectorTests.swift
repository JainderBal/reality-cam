import AppKit
import CoreVideo
import Testing

@testable import EdgeCore

/// Integration tests against the real Vision framework. Vision detects a face
/// in the 🧑 emoji, which lets us check detection and coordinate conversion
/// without a camera or photos of real people.
///
/// Vision only finds the emoji at some sizes/positions; the placements below
/// were chosen because they are detected. If a macOS update changes Vision and
/// these start failing with "no face", re-pick placements rather than loosening
/// the position assertions.
@Suite struct FaceDetectorTests {
    /// A 640x480 white frame with 🧑 drawn so its top-left corner is at
    /// (`left`, `top`), in top-left-origin pixel coordinates.
    private func frame(emojiAtLeft left: CGFloat, top: CGFloat, size: CGFloat = 240) throws -> CVPixelBuffer {
        let width = 640, height = 480
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer)
        let pixels = try #require(buffer)

        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let context = try #require(
            CGContext(
                data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let emoji = "🧑" as NSString
        let font = NSFont.systemFont(ofSize: size)
        let glyph = emoji.size(withAttributes: [.font: font])
        // CoreGraphics is bottom-left origin; convert from top-left.
        emoji.draw(at: NSPoint(x: left, y: CGFloat(height) - top - glyph.height), withAttributes: [.font: font])
        NSGraphicsContext.restoreGraphicsState()
        return pixels
    }

    @Test func blankFrameHasNoFaces() throws {
        let pixels = try frame(emojiAtLeft: 10_000, top: 10_000)  // drawn off-frame
        #expect(try FaceDetector().detect(in: pixels).isEmpty)
    }

    @Test func faceInTopLeftIsReportedTopLeft() throws {
        let faces = try FaceDetector().detect(in: try frame(emojiAtLeft: 40, top: 0))
        let face = try #require(faces.first)
        #expect(face.box.center.x < 0.5)
        #expect(face.box.center.y < 0.5)
        #expect(face.confidence > 0)
    }

    @Test func faceInBottomRightIsReportedBottomRight() throws {
        let faces = try FaceDetector().detect(in: try frame(emojiAtLeft: 380, top: 200, size: 220))
        let face = try #require(faces.first)
        #expect(face.box.center.x > 0.5)
        #expect(face.box.center.y > 0.5)
    }

    @Test func detectionDrivesSimulatedGimbal() throws {
        // End to end: real detection -> tracking -> follow -> gimbal.
        let gimbal = SimulatedGimbal()
        let pipeline = PerceptionPipeline(gimbal: gimbal)
        let detections = try FaceDetector().detect(in: try frame(emojiAtLeft: 380, top: 200, size: 220))
        let result = try pipeline.process(detections, at: 0)
        let move = try #require(result.gimbalMove)
        #expect(move.pan > 0)   // face is right of centre
        #expect(move.tilt < 0)  // face is below centre
    }
}
