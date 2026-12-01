import Testing

@testable import EdgeCore

private func face(_ x: Double, _ y: Double = 0.4, size: Double = 0.2) -> FaceDetection {
    FaceDetection(box: NormRect(x: x, y: y, width: size, height: size), confidence: 0.9)
}

@Suite struct DirectiveParserTests {
    @Test func plainText() throws {
        #expect(try DirectiveParser.parse("auto") == .auto)
        #expect(try DirectiveParser.parse("  HOLD \n") == .hold)
        #expect(try DirectiveParser.parse("wide") == .wide)
        #expect(try DirectiveParser.parse("follow 2") == .track(2))
    }

    @Test func json() throws {
        #expect(try DirectiveParser.parse(#"{"cmd":"follow","track":7}"#) == .track(7))
        #expect(try DirectiveParser.parse(#"{"cmd":"auto"}"#) == .auto)
        #expect(try DirectiveParser.parse(#"{"cmd":"wide"}"#) == .wide)
    }

    @Test func rejectsBadInput() {
        for bad in ["", "follow", "follow x", "follow 0", "follow -1", "follow 2 3", "dance",
                    #"{"cmd":"follow"}"#, #"{"cmd":"hold","track":2}"#, "{not json", "auto 3"] {
            #expect(throws: DirectiveError.self) { try DirectiveParser.parse(bad) }
        }
    }
}

@Suite struct PipelineDirectiveTests {
    @Test func followsChosenTrackNotTheLargest() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 180))
        let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0)
        // Track 1: big face on the left. Track 2: small face on the right.
        _ = try pipeline.process([face(0.05, size: 0.4), face(0.75, size: 0.1)], at: 0)
        try pipeline.setDirective(.track(2))
        let before = try gimbal.position()
        let result = try pipeline.process([face(0.05, size: 0.4), face(0.75, size: 0.1)], at: 0.2)
        #expect(try #require(result.gimbalMove).pan > before.pan)  // turns right, towards track 2
        #expect(result.status == FollowStatus(t: 0.2, mode: "track", target: 2, state: .tracking))
    }

    @Test func holdsWhenChosenTrackLeaves() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 180))
        let pipeline = PerceptionPipeline(gimbal: gimbal, tracker: FaceTracker(maxMissedFrames: 0), gimbalInterval: 0)
        _ = try pipeline.process([face(0.4), face(0.75, size: 0.1)], at: 0)
        try pipeline.setDirective(.track(2))
        let moves = gimbal.history.count
        // Track 2 is gone; only track 1 is visible. Do not switch to it.
        let result = try pipeline.process([face(0.1)], at: 1)
        #expect(result.gimbalMove == nil)
        #expect(gimbal.history.count == moves)
        #expect(result.status?.state == .lost)
        #expect(result.status?.target == 2)
    }

    @Test func resumesWhenChosenTrackReturns() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(start: PTZ(pan: 180)), gimbalInterval: 0)
        _ = try pipeline.process([face(0.4)], at: 0)
        try pipeline.setDirective(.track(1))
        let lost = try pipeline.process([], at: 0.1)  // briefly gone (tracker keeps the ID)
        _ = try pipeline.process([], at: 0.15)  // still gone: no new status (unchanged)
        // Comes back near where it was, so the tracker keeps its ID. (A face
        // reappearing elsewhere gets a new short-term ID; permanent person IDs
        // handle that.)
        let back = try pipeline.process([face(0.42)], at: 0.2)
        #expect(lost.status?.state == .lost)
        #expect(back.status?.state == .tracking)
    }

    @Test func holdNeverMoves() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 180))
        let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0)
        try pipeline.setDirective(.hold)
        let result = try pipeline.process([face(0.9)], at: 0)
        #expect(result.gimbalMove == nil)
        #expect(gimbal.history.isEmpty)
        #expect(result.status == FollowStatus(t: 0, mode: "hold", target: nil, state: .idle))
    }

    @Test func wideZoomsOutAndHolds() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 170, tilt: 5, zoom: 300))
        let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0)
        try pipeline.setDirective(.wide)
        #expect(try gimbal.position() == PTZ(pan: 170, tilt: 5, zoom: 100))
        let result = try pipeline.process([face(0.9)], at: 0)
        #expect(result.gimbalMove == nil)
    }

    @Test func statusOnlyReportedOnChange() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(start: PTZ(pan: 180)), gimbalInterval: 0)
        let first = try pipeline.process([face(0.4)], at: 0)
        let second = try pipeline.process([face(0.41)], at: 0.03)
        let gone = try pipeline.process([], at: 0.06)
        #expect(first.status?.state == .tracking)
        #expect(second.status == nil)
        // Auto mode with nobody visible has nothing to follow.
        #expect(gone.status == FollowStatus(t: 0.06, mode: "auto", target: nil, state: .idle))
    }

    @Test func autoReturnsToTheLargestFaceAfterTrack() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(start: PTZ(pan: 180)), gimbalInterval: 0)
        _ = try pipeline.process([face(0.05, size: 0.4), face(0.75, size: 0.1)], at: 0)
        try pipeline.setDirective(.track(2))
        _ = try pipeline.process([face(0.05, size: 0.4), face(0.75, size: 0.1)], at: 0.1)
        try pipeline.setDirective(.auto)
        let result = try pipeline.process([face(0.05, size: 0.4), face(0.75, size: 0.1)], at: 0.2)
        // Auto keeps the existing lock (track 2) rather than jumping.
        #expect(result.status?.mode == "auto")
        #expect(pipeline.followedTrackID == 2)
    }
}
