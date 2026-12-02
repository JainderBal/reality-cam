import AVFoundation
import Foundation
import Speech

/// Seconds since the session started, shared by video and audio so their
/// timestamps line up. Both arrive with presentation times on the same host
/// clock; the first sample of either kind is time zero.
public final class SessionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var start: CMTime?

    public init() {}

    public func seconds(_ time: CMTime) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let s = start ?? time
        start = s
        return CMTimeGetSeconds(CMTimeSubtract(time, s))
    }
}

/// A finished stretch of speech.
public struct Utterance: Codable, Equatable, Sendable {
    public var kind = "speech"
    /// Seconds since the session started.
    public var t: Double
    public var duration: Double
    public var text: String
    public var words: [Word]
    /// Who said it, if that could be told (see `SpeakerAttribution`): their
    /// name (or code) and backend person ID.
    public var speaker: String?
    public var speakerID: String?
    /// How the speaker was decided: "mouth", "alone" or "off-screen".
    public var speakerBasis: SpeakerAttribution.Basis?

    public struct Word: Codable, Equatable, Sendable {
        public var text: String
        public var t: Double
        public var duration: Double
    }

    public init(t: Double, duration: Double, text: String, words: [Word], speaker: String? = nil) {
        self.t = t
        self.duration = duration
        self.text = text
        self.words = words
        self.speaker = speaker
    }
}

/// Works out who said something from what the camera saw at the time.
///
/// 1. Whose mouth was moving: talking makes the gap between the lips change
///    quickly, so the person whose mouth openness varies clearly more than
///    anyone else's is the speaker.
/// 2. If, through a longer sentence, everyone on screen kept their mouth
///    almost perfectly still, the speaker is off camera: nobody on screen is
///    credited. (Short words are never judged this way: on the Pocket 3 a
///    quick word barely shows in the lip landmarks.)
/// 3. Otherwise (lips not visible, e.g. side-on), the person alone on screen
///    for most of the sentence, if there was one.
public struct SpeakerAttribution: Sendable {
    /// Someone seen in one frame: their name (or code) and mouth openness.
    public struct Seen: Equatable, Sendable {
        public var name: String
        public var mouth: Double?
        public init(_ name: String, mouth: Double? = nil) {
            self.name = name
            self.mouth = mouth
        }
    }

    public enum Basis: String, Codable, Sendable {
        /// Their mouth was moving.
        case mouth
        /// They were the only person on screen.
        case alone
        /// Everyone on screen had a still mouth: the speaker was off camera.
        case offScreen = "off-screen"
    }

    /// Mouth movement (standard deviation of openness, as a fraction of face
    /// height) that counts as talking. Measured on the Pocket 3 at ~2 m:
    /// talking 0.008-0.05 (usually ~0.013), quiet 0.0015-0.005.
    public var talkingMovement = 0.008
    /// Below this a mouth counts as still...
    public var stillMovement = 0.004
    /// ...but only over a sentence at least this long, with this many readings.
    public var offScreenMinimumSeconds = 1.5
    public var offScreenMinimumSamples = 20
    /// Lips move a little before and after the sound; look this much wider.
    public var mouthPadding = 0.3
    /// The speaker's mouth must move this many times more than anyone else's.
    public var dominance = 1.5
    /// Mouth readings needed to judge someone.
    public var minimumMouthSamples = 5
    /// For the "alone on screen" rule: fraction of frames showing only them.
    public var minimumShare = 0.6
    /// Keep this many seconds of history.
    public var historySeconds = 120.0
    private var samples: [(t: Double, people: [Seen])] = []

    public init() {}

    /// Record who is visible at time `t`.
    public mutating func record(_ people: [Seen], at t: Double) {
        samples.append((t, people))
        if let first = samples.first, t - first.t > historySeconds {
            samples.removeAll { t - $0.t > historySeconds }
        }
    }

    /// Who spoke between `start` and `end`, and how that was decided.
    public func attribute(from start: Double, to end: Double) -> (speaker: String?, basis: Basis?) {
        let window = samples.filter { $0.t >= start && $0.t <= end }
        guard !window.isEmpty else { return (nil, nil) }

        // How much each person's mouth moved, and how often they were seen.
        var mouths: [String: [Double]] = [:]
        var appearances: [String: Int] = [:]
        for sample in window {
            for person in sample.people { appearances[person.name, default: 0] += 1 }
        }
        for sample in samples where sample.t >= start - mouthPadding && sample.t <= end + mouthPadding {
            for person in sample.people {
                if let m = person.mouth { mouths[person.name, default: []].append(m) }
            }
        }
        let movement = mouths.compactMapValues { values -> Double? in
            guard values.count >= minimumMouthSamples else { return nil }
            let mean = values.reduce(0, +) / Double(values.count)
            return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
        }
        let ranked = movement.sorted { $0.value > $1.value }
        if let top = ranked.first, top.value >= talkingMovement,
           ranked.count == 1 || top.value >= dominance * ranked[1].value
        {
            return (top.key, .mouth)
        }

        // A longer sentence, and everyone on screen for most of it had a
        // clearly still mouth throughout.
        let present = appearances.filter { Double($0.value) / Double(window.count) >= minimumShare }.map(\.key)
        if end - start >= offScreenMinimumSeconds, !present.isEmpty,
           present.allSatisfy({ (mouths[$0]?.count ?? 0) >= offScreenMinimumSamples && (movement[$0] ?? .infinity) < stillMovement })
        {
            return (nil, .offScreen)
        }

        var alone: [String: Int] = [:]
        for sample in window where sample.people.count == 1 { alone[sample.people[0].name, default: 0] += 1 }
        if let best = alone.max(by: { $0.value < $1.value }),
           Double(best.value) / Double(window.count) >= minimumShare
        {
            return (best.key, .alone)
        }
        return (nil, nil)
    }

    public func speaker(from start: Double, to end: Double) -> String? {
        attribute(from: start, to: end).speaker
    }
}

/// Decides when someone has finished a sentence, from the recognizer's own
/// running transcript: once the recognised words stop changing for
/// `endPause` seconds, the sentence is over. (Audio loudness can't do this
/// reliably on the Pocket 3: its background hum is nearly as loud as quiet
/// speech, and the gimbal's motors add more.)
public struct PauseDetector: Sendable {
    public var endPause = 1.0
    private var text = ""
    private var changedAt: Double?

    public init() {}

    /// The recognizer's latest partial transcript, at time `t`.
    public mutating func heard(_ newText: String, at t: Double) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != text {
            text = trimmed
            changedAt = t
        }
    }

    /// True once some words were heard and nothing new came for `endPause`.
    public func isFinished(at t: Double) -> Bool {
        guard !text.isEmpty, let changedAt else { return false }
        return t - changedAt >= endPause
    }

    /// Start listening for the next sentence.
    public mutating func reset() {
        text = ""
        changedAt = nil
    }
}

/// Audio buffer helpers.
public enum AudioLevel {
    /// RMS level (0...1) of a PCM audio buffer: float32, int16 or int32,
    /// interleaved or split across several buffers (e.g. one per channel).
    public static func rms(of sample: CMSampleBuffer) -> Float {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
        else { return 0 }
        // Ask how big the buffer list must be (one entry per channel when
        // the audio is not interleaved), then fetch it.
        var size = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil) == noErr,
            size > 0
        else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let listPointer = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: listPointer, bufferListSize: size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &blockBuffer) == noErr
        else { return 0 }
        var sum: Double = 0
        var n = 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        for buffer in UnsafeMutableAudioBufferListPointer(listPointer) {
            guard let data = buffer.mData else { continue }
            let bytes = Int(buffer.mDataByteSize)
            switch (isFloat, asbd.mBitsPerChannel) {
            case (true, 32):
                let p = data.assumingMemoryBound(to: Float.self)
                for i in 0..<(bytes / 4) { sum += Double(p[i] * p[i]) }
                n += bytes / 4
            case (false, 16):
                let p = data.assumingMemoryBound(to: Int16.self)
                for i in 0..<(bytes / 2) { let v = Double(p[i]) / 32768; sum += v * v }
                n += bytes / 2
            case (false, 32):
                let p = data.assumingMemoryBound(to: Int32.self)
                for i in 0..<(bytes / 4) { let v = Double(p[i]) / 2147483648; sum += v * v }
                n += bytes / 4
            default:
                continue
            }
        }
        return n > 0 ? Float((sum / Double(n)).squareRoot()) : 0
    }

    /// e.g. "48000 Hz, 2 ch, 32-bit float, non-interleaved" (for debugging).
    public static func describe(_ sample: CMSampleBuffer) -> String {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let a = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
        else { return "unknown format" }
        let kind = a.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? "float" : "int"
        let layout = a.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? "non-interleaved" : "interleaved"
        return "\(Int(a.mSampleRate)) Hz, \(a.mChannelsPerFrame) ch, \(a.mBitsPerChannel)-bit \(kind), \(layout)"
    }
}

public enum SpeechError: Error, CustomStringConvertible {
    case notAuthorized
    case unavailable
    case noMicrophone(String)

    public var description: String {
        switch self {
        case .notAuthorized:
            "Speech recognition or microphone access not allowed. Allow both for your terminal app in "
                + "System Settings > Privacy & Security (Speech Recognition, Microphone)."
        case .unavailable: "On-device speech recognition is not available for this language."
        case .noMicrophone(let name): "No microphone matching \"\(name)\"."
        }
    }
}

/// Live, on-device transcription of a microphone (Apple Speech framework).
/// Calls `onUtterance` with each finished utterance (word timings in session
/// seconds) and `onAudio` with every audio buffer (e.g. for recording).
public final class LiveTranscriber: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    public typealias UtteranceHandler = @Sendable (Utterance) -> Void
    public typealias AudioHandler = @Sendable (CMSampleBuffer) -> Void

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "reality-cam.audio")
    private let recognizer: SFSpeechRecognizer
    private let clock: SessionClock
    private let onUtterance: UtteranceHandler
    private let onAudio: AudioHandler?
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// A request whose audio has ended and whose final text hasn't arrived.
    /// Opening a new request meanwhile makes the recognizer cancel it (and
    /// lose that sentence), so new audio waits in `pending` until it is done.
    private var finishing: SFSpeechAudioBufferRecognitionRequest?
    private var finishingSince: Date?
    private var pending: [(t: Double, buffer: CMSampleBuffer)] = []
    private var stopping = false
    /// Give up waiting for a final result after this long.
    public var finishTimeout: TimeInterval = 5
    private var requestOpenedAt: Date?
    private var pauses = PauseDetector()
    /// Logs recognition errors (always) and, with RC_SPEECH_DEBUG=1, the
    /// audio level once a second and each sentence as it is finished.
    public var log: @Sendable (String) -> Void = { _ in }
    private var heardText = ""
    private var lastHeard: TimeInterval?

    /// True while new words are being recognized (within the last `within`
    /// seconds): someone is talking right now.
    public func isHearingSpeech(within: TimeInterval = 1.5) -> Bool {
        lock.withLock { lastHeard.map { ProcessInfo.processInfo.systemUptime - $0 <= within } ?? false }
    }
    private let debug = ProcessInfo.processInfo.environment["RC_SPEECH_DEBUG"] == "1"
    private var debugBuffers = 0
    private var debugPeak: Float = 0
    private var debugLast = 0.0
    /// Start a fresh recognition request after this long, so very long
    /// sessions don't build up one huge request.
    public var maxRequestSeconds: TimeInterval = 50

    public static func microphones() -> [(name: String, id: String)] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { ($0.localizedName, $0.uniqueID) }
    }

    public static func requestAccess() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        return speech && mic
    }

    /// `microphone`: a name substring (default: the Pocket 3, else the first).
    public init(microphone: String?, locale: Locale = Locale(identifier: "en-US"), clock: SessionClock,
                onAudio: AudioHandler? = nil, onUtterance: @escaping UtteranceHandler) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition
        else { throw SpeechError.unavailable }
        self.recognizer = recognizer
        self.clock = clock
        self.onAudio = onAudio
        self.onUtterance = onUtterance
        super.init()

        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        let device = microphone.flatMap { name in devices.first { $0.localizedName.localizedCaseInsensitiveContains(name) } }
            ?? devices.first { $0.localizedName.localizedCaseInsensitiveContains("pocket") }
            ?? devices.first
        guard let device else { throw SpeechError.noMicrophone(microphone ?? "any") }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw SpeechError.noMicrophone(device.localizedName) }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        microphoneName = device.localizedName
    }

    public private(set) var microphoneName = ""

    public func start() { session.startRunning() }

    public func stop() {
        session.stopRunning()
        lock.withLock {
            stopping = true
            // Anything held is flushed once the finishing request is done.
            if finishing == nil { finishRequest() }
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onAudio?(sampleBuffer)
        let t = clock.seconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        if debug {
            let level = AudioLevel.rms(of: sampleBuffer)
            debugBuffers += 1
            debugPeak = max(debugPeak, level)
            if debugBuffers == 1, debugLast == 0 { log("speech debug: audio format \(AudioLevel.describe(sampleBuffer))") }
            if t - debugLast >= 1 {
                log(String(format: "speech debug: %.0fs, %d buffers, peak level %.4f", t, debugBuffers, debugPeak))
                debugBuffers = 0
                debugPeak = 0
                debugLast = t
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if finishing != nil, let since = finishingSince, Date().timeIntervalSince(since) > finishTimeout {
            log("speech: gave up waiting for a final result")
            finishing = nil
            openWithPending()
        }
        if request == nil, finishing != nil {
            // Still waiting for the last sentence's text; hold this audio
            // (up to 30 s) and replay it into the next request.
            pending.append((t, sampleBuffer))
            pending.removeFirst(max(0, pending.count - 30 * 100))
            return
        }
        if request != nil, requestOpenedAt.map({ Date().timeIntervalSince($0) > maxRequestSeconds }) ?? false {
            finishRequest()
            pending.append((t, sampleBuffer))
            return
        }
        if request == nil { openRequest(startingAt: t) }
        request?.appendAudioSampleBuffer(sampleBuffer)
        if pauses.isFinished(at: ProcessInfo.processInfo.systemUptime) {
            // The words stopped changing: the sentence is over, so finish
            // this request and its final text arrives now.
            finishRequest()
        }
    }

    /// End the current request's audio; its final text arrives shortly.
    /// Must be called with `lock` held.
    private func finishRequest() {
        guard let request else { return }
        request.endAudio()
        finishing = request
        finishingSince = Date()
        self.request = nil
        pauses.reset()
    }

    /// The finishing request is done: open the next one with the held audio.
    /// Must be called with `lock` held.
    private func requestDone(_ done: SFSpeechAudioBufferRecognitionRequest) {
        if request === done { request = nil }
        guard finishing === done else { return }
        finishing = nil
        openWithPending()
    }

    /// Open the next request with the audio held while the last one finished.
    /// Must be called with `lock` held.
    private func openWithPending() {
        guard let first = pending.first else { return }
        openRequest(startingAt: first.t)
        for item in pending { request?.appendAudioSampleBuffer(item.buffer) }
        pending = []
        if stopping { finishRequest() }
    }

    /// Must be called with `lock` held.
    private func openRequest(startingAt t: Double) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        // Partial results show when the words stop changing (see PauseDetector).
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        self.request = request
        pauses.reset()
        requestOpenedAt = Date()
        let start = t
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result, !result.isFinal {
                let now = ProcessInfo.processInfo.systemUptime
                self.lock.withLock {
                    if self.request === request {
                        let before = self.heardText
                        self.heardText = result.bestTranscription.formattedString
                        if self.heardText != before { self.lastHeard = now }
                        self.pauses.heard(result.bestTranscription.formattedString, at: now)
                    }
                }
            }
            if let result, result.isFinal {
                let segments = result.bestTranscription.segments
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, let first = segments.first, let last = segments.last {
                    let words = segments.map {
                        Utterance.Word(text: $0.substring, t: start + $0.timestamp, duration: $0.duration)
                    }
                    let begin = start + first.timestamp
                    self.onUtterance(Utterance(t: begin, duration: (start + last.timestamp + last.duration) - begin,
                                               text: text, words: words))
                }
            }
            if let error, (error as NSError).code != 216, (error as NSError).code != 1110 {
                // 216: request cancelled; 1110: no speech detected. Both are normal.
                self.log("speech recognition error: \(error.localizedDescription) (\((error as NSError).domain) \((error as NSError).code))")
            } else if self.debug, let result, result.isFinal {
                self.log("speech debug: result final=\(result.isFinal) \"\(result.bestTranscription.formattedString)\"")
            }
            if result?.isFinal == true || error != nil {
                self.lock.withLock { self.requestDone(request) }
            }
        }
    }
}
