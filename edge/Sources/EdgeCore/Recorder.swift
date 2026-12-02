import AVFoundation
import CoreMedia
import Foundation

/// One finished recording piece.
public struct Segment: Codable, Equatable, Sendable {
    public var file: String
    /// Seconds since the recording started.
    public var start: Double
    public var duration: Double
}

/// Records frames (and optionally microphone audio) into fixed-length MP4
/// pieces (H.264 + AAC, hardware encoded) and keeps a rolling buffer: pieces
/// older than `keepSeconds` are deleted. An `index.json` lists the pieces on
/// disk.
///
/// Video and audio may arrive on different queues; both use session seconds
/// from the same `SessionClock`, so they line up.
public final class SegmentRecorder: @unchecked Sendable {
    public let directory: URL
    public let segmentSeconds: Double
    /// Delete pieces that ended more than this long ago (nil = keep all).
    public var keepSeconds: Double?
    public private(set) var segments: [Segment] = []

    /// Add an audio track (set before the first frame).
    public var recordsAudio = false
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var current: (file: String, start: Double)?
    private var size: (width: Int, height: Int)?
    private var lastTime: Double = 0
    private var counter = 0

    public init(directory: URL, segmentSeconds: Double = 10, keepSeconds: Double? = 300) throws {
        self.directory = directory
        self.segmentSeconds = segmentSeconds
        self.keepSeconds = keepSeconds
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Add a frame taken `t` seconds after the recording started.
    public func append(_ pixels: CVPixelBuffer, at t: Double) throws {
        lock.lock()
        defer { lock.unlock() }
        let frameSize = (CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        let sizeChanged = size.map { $0 != frameSize } ?? false
        if let current, t - current.start >= segmentSeconds || sizeChanged { try finishSegment(endingAt: t) }
        if writer == nil { try startSegment(at: t, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)) }
        guard let input, let adaptor, let current, input.isReadyForMoreMediaData else { return }  // drop if busy
        let pts = CMTime(seconds: t - current.start, preferredTimescale: 600)
        if !adaptor.append(pixels, withPresentationTime: pts) {
            throw writer?.error ?? CocoaError(.fileWriteUnknown)
        }
        lastTime = t
    }

    /// Add microphone audio whose first sample is `t` seconds after the
    /// recording started. Audio before the open piece began is dropped (it is
    /// at most one buffer, ~10 ms, at each piece boundary).
    public func appendAudio(_ sample: CMSampleBuffer, at t: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard let audioInput, let current, t >= current.start, audioInput.isReadyForMoreMediaData else { return }
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: CMTime(seconds: t - current.start, preferredTimescale: 48000),
            decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleBufferOut: &retimed) == noErr, let retimed
        else { return }
        audioInput.append(retimed)
    }

    /// Finish the open piece (call when stopping).
    public func finish() throws {
        lock.lock()
        defer { lock.unlock() }
        try finishSegment(endingAt: lastTime + 1.0 / 30)
    }

    private func startSegment(at t: Double, width: Int, height: Int) throws {
        counter += 1
        let file = String(format: "segment-%06d.mp4", counter)
        let url = directory.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        var audioInput: AVAssetWriterInput?
        if recordsAudio {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
            audio.expectsMediaDataInRealTime = true
            guard writer.canAdd(audio) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(audio)
            audioInput = audio
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        (self.writer, self.input, self.adaptor, self.audioInput) = (writer, input, adaptor, audioInput)
        current = (file, t)
        size = (width, height)
    }

    private func finishSegment(endingAt t: Double) throws {
        guard let writer, let input, let current else { return }
        input.markAsFinished()
        audioInput?.markAsFinished()
        // End the piece's timeline exactly at the boundary, so its duration
        // matches the index (not just the last frame's timestamp).
        writer.endSession(atSourceTime: CMTime(seconds: t - current.start, preferredTimescale: 600))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        segments.append(Segment(file: current.file, start: current.start, duration: t - current.start))
        (self.writer, self.input, self.adaptor, self.audioInput, self.current) = (nil, nil, nil, nil, nil)
        try pruneOld(now: t)
        try writeIndex()
    }

    /// Rolling buffer: delete pieces that ended more than `keepSeconds` ago.
    private func pruneOld(now: Double) throws {
        guard let keep = keepSeconds else { return }
        let (old, recent) = segments.reduce(into: ([Segment](), [Segment]())) {
            if now - ($1.start + $1.duration) > keep { $0.0.append($1) } else { $0.1.append($1) }
        }
        for segment in old { try? FileManager.default.removeItem(at: directory.appendingPathComponent(segment.file)) }
        segments = recent
    }

    private func writeIndex() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(segments).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }
}
