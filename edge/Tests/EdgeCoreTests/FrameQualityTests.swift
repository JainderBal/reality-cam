import CoreVideo
import Testing

@testable import EdgeCore

/// A 420f frame whose luma is `band(rowFraction)` per row.
private func frame(width: Int = 1920, height: Int = 1080, luma band: (Double) -> UInt8) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &buffer)
    let pixels = try #require(buffer)
    CVPixelBufferLockBaseAddress(pixels, [])
    defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
    let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
    for row in 0..<height {
        let v = band(Double(row) / Double(height))
        for col in 0..<width { base[row * stride + col] = v }
    }
    return pixels
}

@Suite struct FrameQualityTests {
    @Test func detectsScrambledLetterbox() throws {
        // Black top third, bright middle, black bottom third (as captured live).
        let pixels = try frame { y in (0.34...0.66).contains(y) ? 150 : 2 }
        #expect(FrameQuality.looksScrambled(pixels))
    }

    @Test func normalRoomIsFine() throws {
        #expect(!FrameQuality.looksScrambled(try frame { _ in 140 }))
        // Dark floor at the bottom but a lit wall at the top: fine.
        #expect(!FrameQuality.looksScrambled(try frame { y in y > 0.7 ? 5 : 150 }))
    }

    @Test func darkRoomIsNotScrambled() throws {
        // Lights off: everything dark, middle included.
        #expect(!FrameQuality.looksScrambled(try frame { _ in 4 }))
    }

    @Test func portraitFramesAreNotJudged() throws {
        let pixels = try frame(width: 1080, height: 1920) { y in (0.34...0.66).contains(y) ? 150 : 2 }
        #expect(!FrameQuality.looksScrambled(pixels))
    }
}
