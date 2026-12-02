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
    @Test func loneVisiblePersonIsTheSpeaker() {
        var a = SpeakerAttribution()
        for i in 0..<50 { a.record(["Jainder"], at: Double(i) / 10) }
        #expect(a.speaker(from: 1, to: 3) == "Jainder")
    }

    @Test func severalPeopleOnScreenIsUnknown() {
        var a = SpeakerAttribution()
        for i in 0..<50 { a.record(["Jainder", "Mia"], at: Double(i) / 10) }
        #expect(a.speaker(from: 1, to: 3) == nil)
    }

    @Test func nobodyOrMostlyNobodyIsUnknown() {
        var a = SpeakerAttribution()
        for i in 0..<50 { a.record(i % 3 == 0 ? ["Jainder"] : [], at: Double(i) / 10) }
        #expect(a.speaker(from: 0, to: 5) == nil)
        #expect(SpeakerAttribution().speaker(from: 0, to: 1) == nil)
    }
}
