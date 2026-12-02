import Testing

@testable import EdgeCore

@Suite struct PauseDetectorTests {
    @Test func nothingHeardIsNeverFinished() {
        var p = PauseDetector()
        p.heard("", at: 0)
        #expect(!p.isFinished(at: 10))
    }

    @Test func finishesAfterTheWordsStopChanging() {
        var p = PauseDetector()
        p.heard("Hello", at: 1.0)
        p.heard("Hello how", at: 1.4)
        p.heard("Hello how are you", at: 2.0)
        #expect(!p.isFinished(at: 2.5))  // a breath between words
        p.heard("Hello how are you", at: 2.6)  // same words again don't count as new
        #expect(!p.isFinished(at: 2.9))
        #expect(p.isFinished(at: 3.0))
    }

    @Test func newWordsKeepTheSentenceGoing() {
        var p = PauseDetector()
        p.heard("It is", at: 0)
        p.heard("It is cool", at: 0.9)
        p.heard("It is cool because", at: 1.8)
        #expect(!p.isFinished(at: 2.5))
    }

    @Test func resetStartsAFreshSentence() {
        var p = PauseDetector()
        p.heard("Done", at: 0)
        #expect(p.isFinished(at: 2))
        p.reset()
        #expect(!p.isFinished(at: 5))
    }
}

@Suite struct SpeakerAttributionTests {
    typealias Seen = SpeakerAttribution.Seen

    /// A talking mouth: openness swinging 0.02-0.06 every few frames.
    private func talking(_ i: Int) -> Double { [0.02, 0.05, 0.06, 0.03][i % 4] }
    /// A still mouth: tiny jitter around 0.016.
    private func still(_ i: Int) -> Double { 0.016 + (i % 2 == 0 ? 0.001 : -0.001) }

    /// 30 frames a second from 0 to `seconds`.
    private func film(_ a: inout SpeakerAttribution, seconds: Double = 5, _ people: (Int) -> [Seen]) {
        for i in 0..<Int(seconds * 30) { a.record(people(i), at: Double(i) / 30) }
    }

    @Test func loneVisiblePersonIsTheSpeaker() {
        var a = SpeakerAttribution()
        film(&a) { _ in [Seen("Jainder")] }  // lips not visible
        #expect(a.attribute(from: 1, to: 3) == ("Jainder", .alone))
    }

    @Test func severalPeopleWithoutLipsIsUnknown() {
        var a = SpeakerAttribution()
        film(&a) { _ in [Seen("Jainder"), Seen("Mia")] }
        #expect(a.attribute(from: 1, to: 3) == (nil, nil))
    }

    @Test func nobodyOrMostlyNobodyIsUnknown() {
        var a = SpeakerAttribution()
        film(&a) { i in i % 3 == 0 ? [Seen("Jainder")] : [] }
        #expect(a.speaker(from: 0, to: 5) == nil)
        #expect(SpeakerAttribution().speaker(from: 0, to: 1) == nil)
    }

    @Test func theMovingMouthIsTheSpeakerAmongSeveral() {
        var a = SpeakerAttribution()
        film(&a) { i in [Seen("Jainder", mouth: still(i)), Seen("Mia", mouth: talking(i))] }
        #expect(a.attribute(from: 1, to: 3) == ("Mia", .mouth))
    }

    @Test func twoMouthsMovingAlikeIsUnknown() {
        var a = SpeakerAttribution()
        film(&a) { i in [Seen("Jainder", mouth: talking(i)), Seen("Mia", mouth: talking(i + 1))] }
        #expect(a.speaker(from: 1, to: 3) == nil)
    }

    @Test func stillMouthsThroughALongSentenceMeansOffCamera() {
        var a = SpeakerAttribution()
        film(&a) { i in [Seen("Jainder", mouth: still(i))] }
        #expect(a.attribute(from: 1, to: 3) == (nil, .offScreen))
    }

    @Test func aShortWordWithAStillMouthFallsBackToWhoIsOnScreen() {
        // On the Pocket 3 a quick word barely shows in the lips.
        var a = SpeakerAttribution()
        film(&a) { i in [Seen("Jainder", mouth: still(i))] }
        #expect(a.attribute(from: 1, to: 1.8) == ("Jainder", .alone))
    }

    @Test func inBetweenMovementFallsBackToWhoIsOnScreen() {
        var a = SpeakerAttribution()
        film(&a) { i in [Seen("Jainder", mouth: 0.016 + (i % 2 == 0 ? 0.007 : -0.007))] }
        #expect(a.attribute(from: 1, to: 3) == ("Jainder", .alone))
    }
}
