import CoreVideo

/// Checks a frame for the Pocket 3's "scrambled" failure: the camera sends
/// its portrait-shaped picture while the landscape format is selected, so the
/// image arrives as shredded strips with black bands at the top and bottom.
/// Real room footage almost never has both outer thirds pure black with a
/// bright middle.
public enum FrameQuality {
    /// Mean brightness (0…255) of rows between `from` and `to` (fractions of
    /// the height), sampled sparsely from the luma plane.
    static func meanLuma(_ pixels: CVPixelBuffer, from: Double, to: Double) -> Double? {
        let format = CVPixelBufferGetPixelFormatType(pixels)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        else { return nil }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let rowStart = Int(Double(height) * from), rowEnd = max(rowStart + 1, Int(Double(height) * to))
        var sum = 0, count = 0
        for row in Swift.stride(from: rowStart, to: min(rowEnd, height), by: 8) {
            for col in Swift.stride(from: 0, to: width, by: 16) {
                sum += Int(bytes[row * stride + col])
                count += 1
            }
        }
        return count > 0 ? Double(sum) / Double(count) : nil
    }

    /// True if the frame looks like the scrambled/letterboxed failure.
    public static func looksScrambled(_ pixels: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidth(pixels) > CVPixelBufferGetHeight(pixels),
              let top = meanLuma(pixels, from: 0.03, to: 0.30),
              let bottom = meanLuma(pixels, from: 0.70, to: 0.97),
              let middle = meanLuma(pixels, from: 0.40, to: 0.60)
        else { return false }
        return top < 20 && bottom < 20 && middle > 40
    }
}
