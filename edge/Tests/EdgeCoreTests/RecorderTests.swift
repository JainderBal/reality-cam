import AVFoundation
import Foundation
import Testing

@testable import EdgeCore

private func makeFrame(_ shade: UInt8) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let pixels = try #require(buffer)
    CVPixelBufferLockBaseAddress(pixels, [])
    memset(CVPixelBufferGetBaseAddress(pixels), Int32(shade), CVPixelBufferGetDataSize(pixels))
    CVPixelBufferUnlockBaseAddress(pixels, [])
    return pixels
}

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("rc-rec-\(UUID().uuidString)")
}

/// Feed `seconds` of 30 fps frames.
private func record(_ recorder: SegmentRecorder, seconds: Double, from start: Double = 0) throws {
    for i in 0..<Int(seconds * 30) {
        try recorder.append(try makeFrame(UInt8(i % 255)), at: start + Double(i) / 30)
    }
}

@Suite struct RecorderTests {
    @Test func splitsIntoPlayablePieces() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = try SegmentRecorder(directory: dir, segmentSeconds: 2, keepSeconds: nil)
        try record(recorder, seconds: 5)
        try recorder.finish()

        #expect(recorder.segments.map(\.file) == ["segment-000001.mp4", "segment-000002.mp4", "segment-000003.mp4"])
        #expect(recorder.segments.map(\.start) == [0, 2, 4])
        for segment in recorder.segments {
            let asset = AVURLAsset(url: dir.appendingPathComponent(segment.file))
            let duration = try await asset.load(.duration).seconds
            #expect(abs(duration - segment.duration) < 0.15)
            #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        }
    }

    @Test func indexMatchesDisk() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = try SegmentRecorder(directory: dir, segmentSeconds: 2, keepSeconds: nil)
        try record(recorder, seconds: 3)
        try recorder.finish()
        let index = try JSONDecoder().decode([Segment].self, from: Data(contentsOf: dir.appendingPathComponent("index.json")))
        #expect(index == recorder.segments)
        for s in index { #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(s.file).path)) }
    }

    @Test func rollingBufferDeletesOldPieces() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = try SegmentRecorder(directory: dir, segmentSeconds: 2, keepSeconds: 4)
        try record(recorder, seconds: 11)
        try recorder.finish()
        // Only pieces ending within the last 4 s remain, on disk and in the index.
        #expect(recorder.segments.allSatisfy { 11 - ($0.start + $0.duration) <= 4 })
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".mp4") }.sorted()
        #expect(files == recorder.segments.map(\.file))
        #expect(files.count < 6)
        #expect(!files.contains("segment-000001.mp4"))
    }
}

@Suite struct RecorderSizeChangeTests {
    @Test func sizeChangeStartsANewPiece() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rc-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = try SegmentRecorder(directory: dir, segmentSeconds: 10, keepSeconds: nil)
        func frame(_ w: Int, _ h: Int) throws -> CVPixelBuffer {
            var b: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
            return try #require(b)
        }
        for i in 0..<15 { try recorder.append(try frame(180, 320), at: Double(i) / 30) }        // portrait
        for i in 15..<60 { try recorder.append(try frame(320, 180), at: Double(i) / 30) }      // landscape
        try recorder.finish()
        #expect(recorder.segments.count == 2)
        #expect(abs(recorder.segments[1].start - 0.5) < 0.01)
    }
}
