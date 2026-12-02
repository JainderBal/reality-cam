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

/// Two people in a room, rendered into frames from the (laggy) gimbal's aim,
/// like the live failure: the camera starts on the friend, whose face the
/// detector keeps missing, while Jainder talks.
@Suite struct TwoPersonRoomTests {
    struct Person {
        var pan: Double
        /// Talking at time t?
        var talking: (Double) -> Bool
        /// Detected on frame i?
        var detected: (Int) -> Bool = { _ in true }
    }

    /// Returns, for the last `judge` seconds, the fraction of frames in which
    /// each person was inside the frame, and the last follow state.
    func run(_ people: [Person], cues: Bool, seconds: Double = 10, judge: Double = 3, startPan: Double? = nil,
             trace: Bool = false) throws
        -> (inFrame: [Double], state: FollowState?)
    {
        let gimbal = LaggyGimbal(start: PTZ(pan: startPan ?? people[1].pan, tilt: 0), latency: 0.15)
        let pipeline = PerceptionPipeline(gimbal: gimbal, directive: .auto, smooth: SmoothFollower())
        let fov = 72.0
        var mouths = MouthActivity()
        var trackOf: [Int: Int] = [:]  // person index -> last track ID
        var seen = [Int](repeating: 0, count: people.count)
        var judged = 0
        var state: FollowState?
        let frames = Int(seconds * 30)
        for i in 0..<frames {
            let t = Double(i) / 30
            gimbal.step(1.0 / 30)
            let aim = try gimbal.position().pan
            var detections: [FaceDetection] = []
            var who: [Int] = []
            for (p, person) in people.enumerated() {
                let x = 0.5 + (person.pan - aim) / fov
                if x > 0.04, x < 0.96, person.detected(i) {
                    detections.append(FaceDetection(box: NormRect(x: x - 0.04, y: 0.3, width: 0.08, height: 0.12), confidence: 1))
                    who.append(p)
                }
            }
            let c = ConversationCues(talking: mouths.movements(at: t), speechActive: people.contains { $0.talking(t) })
            let result = try pipeline.process(detections, cues: cues ? c : nil, at: t)
            if let s = result.status?.state { state = s }
            if trace, i % 15 == 0 {
                print(String(format: "t=%.1f aim=%.1f faces=%d state=%@ speaker=%@", t, aim, detections.count,
                             "\(state.map { "\($0)" } ?? "-")", "\(pipeline.focus.speaker.map { "\($0)" } ?? "-")"))
            }
            for (o, p) in zip(result.observations, who) {
                trackOf[p] = o.trackID
                let open = people[p].talking(t) ? [0.02, 0.05, 0.06, 0.03][i % 4] : 0.016 + (i % 2 == 0 ? 0.001 : -0.001)
                mouths.record(trackID: o.trackID, openness: open, at: t)
            }
            if t >= seconds - judge {
                judged += 1
                for (p, person) in people.enumerated() where abs(person.pan - aim) < fov / 2 - 3 { seen[p] += 1 }
            }
        }
        return (seen.map { Double($0) / Double(judged) }, state)
    }

    let jainder = Person(pan: 170, talking: { _ in true })
    let flakyFriend = Person(pan: 200, talking: { _ in false }, detected: { $0 % 15 >= 6 })  // missed 6 of every 15 frames

    @Test func framesBothWhenTheyFitEvenWithAFlakyDetector() throws {
        let r = try run([jainder, flakyFriend], cues: true)
        #expect(r.inFrame[0] > 0.95)  // Jainder, who is talking, is in frame
        #expect(r.inFrame[1] > 0.95)  // and so is the friend
        #expect(r.state == .group)
    }

    @Test func withoutCuesItLocksOntoTheFriend() throws {
        // The old behaviour (and the live bug): the speaker is cut out.
        let r = try run([jainder, Person(pan: 210, talking: { _ in false })], cues: false)
        #expect(r.inFrame[0] < 0.05)
    }

    @Test func followsTheSpeakerWhenTheyDontFit() throws {
        // 65° apart (the frame is 72° wide): can't frame both. Pan range ends at 215°.
        let talker = Person(pan: 120, talking: { _ in true })
        let farFriend = Person(pan: 185, talking: { _ in false }, detected: { $0 % 15 >= 6 })
        let r = try run([talker, farFriend], cues: true, seconds: 14)
        #expect(r.inFrame[0] > 0.95)  // too far apart for both: the talker
    }

    @Test func turnsBackToSomeoneItSawWhenTheyTalkOffCamera() throws {
        // 65° apart. The friend talks first (camera goes to them, Jainder
        // drifts out of view); after 5 s Jainder talks from off camera.
        let jainder = Person(pan: 205, talking: { $0 >= 5 })
        let friend = Person(pan: 140, talking: { $0 < 5 }, detected: { $0 % 15 >= 6 })
        let early = try run([jainder, friend], cues: true, seconds: 5, judge: 1, startPan: 172)
        #expect(early.inFrame[1] > 0.95 && early.inFrame[0] < 0.05)  // on the friend
        let later = try run([jainder, friend], cues: true, seconds: 13, startPan: 172)
        #expect(later.inFrame[0] > 0.95)  // turned back to Jainder
    }
}
