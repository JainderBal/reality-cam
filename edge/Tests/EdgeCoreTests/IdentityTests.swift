import AppKit
import CoreVideo
import Testing

@testable import EdgeCore

private func obs(_ id: Int, x: Double = 0.4, width: Double = 0.1) -> FaceObservation {
    FaceObservation(t: 0, trackID: id, box: NormRect(x: x, y: 0.3, width: width, height: width), confidence: 0.9)
}

@Suite struct IdentitySchedulerTests {
    @Test func triesNewFacesThenWaitsForTheAnswer() {
        var s = IdentityScheduler()
        #expect(s.pick([obs(1)], yaws: [:], at: 0) == [1])
        #expect(s.pick([obs(1)], yaws: [:], at: 1) == [])  // request still in flight
        s.finished(1, identified: false)
        #expect(s.pick([obs(1)], yaws: [:], at: 1.2) == [1])  // unidentified: retry after 0.5 s
    }

    @Test func identifiedFacesAreRefreshedRarely() {
        var s = IdentityScheduler()
        _ = s.pick([obs(1)], yaws: [:], at: 0)
        s.finished(1, identified: true)
        #expect(s.pick([obs(1)], yaws: [:], at: 5) == [])
        #expect(s.pick([obs(1)], yaws: [:], at: 10.5) == [1])
    }

    @Test func skipsTurnedAwayAndTinyFaces() {
        var s = IdentityScheduler()
        #expect(s.pick([obs(1)], yaws: [1: 45], at: 0) == [])
        #expect(s.pick([obs(2, width: 0.02)], yaws: [:], at: 0) == [])
        #expect(s.pick([obs(3)], yaws: [3: -10], at: 0) == [3])
    }

    @Test func limitsWorkPerFrameLargestFirst() {
        var s = IdentityScheduler()
        let picked = s.pick([obs(1, width: 0.06), obs(2, width: 0.2), obs(3, width: 0.1)], yaws: [:], at: 0)
        #expect(picked == [2, 3])
    }
}

@Suite struct FaceFingerprintTests {
    /// A frame with an emoji drawn at (left, top), as in FaceDetectorTests.
    private func frame(_ emoji: String, left: CGFloat = 380, top: CGFloat = 200) throws -> CVPixelBuffer {
        let width = 640, height = 480
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let context = try #require(CGContext(
            data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let font = NSFont.systemFont(ofSize: 220)
        let size = (emoji as NSString).size(withAttributes: [.font: font])
        (emoji as NSString).draw(at: NSPoint(x: left, y: CGFloat(height) - top - size.height), withAttributes: [.font: font])
        NSGraphicsContext.restoreGraphicsState()
        return pixels
    }

    private func cosine(_ a: [Float], _ b: [Float]) -> Float {
        1 - zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }  // vectors are unit length
    }

    @Test func sameFaceSameFingerprintDifferentFaceDifferent() throws {
        let fp = FaceFingerprinter()
        let box = NormRect(x: 0.62, y: 0.45, width: 0.3, height: 0.4)
        let a = try #require(try fp.fingerprint(box, in: try frame("🧑")))
        let b = try #require(try fp.fingerprint(box, in: try frame("🧑")))
        let c = try #require(try fp.fingerprint(box, in: try frame("🐶")))
        #expect(cosine(a.vector, b.vector) < 0.001)
        #expect(cosine(a.vector, c.vector) > 0.1)
        #expect(abs(a.vector.reduce(0) { $0 + $1 * $1 } - 1) < 0.001)  // unit length
        #expect(a.jpeg.starts(with: [0xFF, 0xD8]))
    }

    @Test func tinyCropsAreSkipped() throws {
        let fp = FaceFingerprinter()
        #expect(try fp.fingerprint(NormRect(x: 0.5, y: 0.5, width: 0.01, height: 0.01), in: try frame("🧑")) == nil)
    }
}
