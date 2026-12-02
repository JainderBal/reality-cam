import Testing

@testable import EdgeCore

private func face(_ id: Int, x: Double, width: Double = 0.1) -> FaceObservation {
    FaceObservation(t: 0, trackID: id, box: NormRect(x: x, y: 0.3, width: width, height: 0.15), confidence: 1)
}

private let talk = 0.02
private let still = 0.002

@Suite struct MouthActivityTests {
    @Test func talkingMovesStillDoesnt() {
        var m = MouthActivity()
        for i in 0..<30 {
            let t = Double(i) / 30
            m.record(trackID: 1, openness: [0.02, 0.05, 0.06, 0.03][i % 4], at: t)
            m.record(trackID: 2, openness: 0.016 + (i % 2 == 0 ? 0.001 : -0.001), at: t)
        }
        #expect(m.movement(of: 1, at: 1)! > 0.008)
        #expect(m.movement(of: 2, at: 1)! < 0.004)
        #expect(m.movement(of: 3, at: 1) == nil)
        m.prune(at: 10)
        #expect(m.movements(at: 10).isEmpty)
    }
}

@Suite struct ConversationFocusTests {
    @Test func onePersonIsFollowed() {
        var f = ConversationFocus()
        let d = f.decide([face(1, x: 0.2)], cues: ConversationCues(talking: [:], speechActive: false), current: nil, at: 0)
        #expect(d == .follow(1))
    }

    @Test func peopleWhoFitAreFramedTogetherLeaningToTheSpeaker() {
        var f = ConversationFocus()
        let faces = [face(1, x: 0.2), face(2, x: 0.6)]  // span 0.2...0.7 = 0.5 of the frame
        let quiet = f.decide(faces, cues: ConversationCues(talking: [1: still, 2: still], speechActive: false),
                             current: 1, at: 0)
        guard case .group(let middle, nil) = quiet else { Issue.record("expected group, got \(quiet)"); return }
        #expect(abs(middle.x - 0.45) < 1e-9 && abs(middle.y - 0.375) < 1e-9)  // middle of both

        var d = quiet
        for i in 0...30 {  // person 2 talks for a second
            d = f.decide(faces, cues: ConversationCues(talking: [1: still, 2: talk], speechActive: true),
                         current: 1, at: Double(i) / 30)
        }
        guard case .group(let point, let speaker) = d else { Issue.record("expected group, got \(d)"); return }
        #expect(speaker == 2)
        #expect(point.x > 0.45 && point.x < 0.65)  // leans towards person 2 (at 0.65), keeps both
    }

    @Test func peopleTooFarApartGetTheCameraOnWhoeverTalks() {
        var f = ConversationFocus()
        let faces = [face(1, x: 0.05), face(2, x: 0.85)]  // span 0.9: can't frame both
        var d = f.decide(faces, cues: ConversationCues(talking: [1: still, 2: still], speechActive: false),
                         current: 1, at: 0)
        #expect(d == .follow(1))  // nobody talking: stay
        for i in 1...10 {  // person 2 starts talking: not yet (0.33 s)
            d = f.decide(faces, cues: ConversationCues(talking: [1: still, 2: talk], speechActive: true),
                         current: 1, at: Double(i) / 30)
        }
        #expect(d == .follow(1))
        for i in 11...30 {
            d = f.decide(faces, cues: ConversationCues(talking: [1: still, 2: talk], speechActive: true),
                         current: 1, at: Double(i) / 30)
        }
        #expect(d == .follow(2))  // after ~0.7 s of talking
    }

    @Test func quickBackAndForthDoesntPingPong() {
        var f = ConversationFocus()
        let faces = [face(1, x: 0.05), face(2, x: 0.85)]
        var t = 0.0
        func run(_ talker: Int, seconds: Double) -> ConversationFocus.Decision {
            var d = ConversationFocus.Decision.nobody
            let talking = talker == 1 ? [1: talk, 2: still] : [1: still, 2: talk]
            for _ in 0..<Int(seconds * 30) {
                t += 1.0 / 30
                d = f.decide(faces, cues: ConversationCues(talking: talking, speechActive: true), current: nil, at: t)
            }
            return d
        }
        #expect(run(1, seconds: 1) == .follow(1))
        #expect(run(2, seconds: 0.9) == .follow(1))  // too soon after switching to 1
        #expect(run(2, seconds: 1.5) == .follow(2))  // still talking: switch
    }

    @Test func speechWithStillMouthsIsSomeoneOffCamera() {
        var f = ConversationFocus()
        let faces = [face(1, x: 0.4)]
        var d = ConversationFocus.Decision.nobody
        for i in 0..<45 {  // 1.5 s
            d = f.decide(faces, cues: ConversationCues(talking: [1: still], speechActive: true),
                         current: 1, at: Double(i) / 30)
        }
        #expect(d == .follow(1))
        for i in 45..<75 {  // past 2 s
            d = f.decide(faces, cues: ConversationCues(talking: [1: still], speechActive: true),
                         current: 1, at: Double(i) / 30)
        }
        #expect(d == .offScreenSpeaker)
        // Unknown mouths (side-on) or the visible person talking: not off camera.
        d = f.decide(faces, cues: ConversationCues(talking: [:], speechActive: true), current: 1, at: 3)
        #expect(d == .follow(1))
    }
}

@Suite struct PeopleMemoryTests {
    @Test func remembersWhoIsOffScreen() {
        var m = PeopleMemory()
        m.saw(trackID: 1, pan: 150, tilt: 0, at: 0)
        m.saw(trackID: 2, pan: 200, tilt: 5, at: 1)
        #expect(m.lastOffScreen(visible: [1: (150, 0)])! == (200, 5))
        // Someone visible where person 2 was (a new track for the same person): not off screen.
        #expect(m.lastOffScreen(visible: [1: (150, 0), 9: (203, 4)]) == nil)
    }
}

@Suite struct PipelineConversationTests {
    @Test func autoModeTurnsBackToSomeoneTalkingOffCamera() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 180, tilt: 0, zoom: 100))
        let pipeline = PerceptionPipeline(gimbal: gimbal, directive: .auto, smooth: SmoothFollower())
        // Person 2 is seen at the right edge (pan ~205), then the camera only sees person 1.
        let both = [FaceDetection(box: NormRect(x: 0.45, y: 0.3, width: 0.1, height: 0.15), confidence: 1),
                    FaceDetection(box: NormRect(x: 0.8, y: 0.3, width: 0.1, height: 0.15), confidence: 1)]
        for i in 0..<5 { _ = try pipeline.process(both, at: Double(i) / 30) }
        let one = [both[0]]
        let before = try gimbal.position().pan
        var t = 5.0 / 30
        // Speech heard, but person 1's lips are still: for 3 s.
        for _ in 0..<90 {
            t += 1.0 / 30
            _ = try pipeline.process(one, cues: ConversationCues(talking: [1: still], speechActive: true), at: t)
        }
        #expect(try gimbal.position().pan > before + 5)  // turned right, towards person 2
    }
}
