import Testing

@testable import EdgeCore

private func face(_ x: Double, _ y: Double, size: Double = 0.2) -> FaceDetection {
    FaceDetection(box: NormRect(x: x, y: y, width: size, height: size), confidence: 0.9)
}

@Suite struct PipelineTests {
    @Test func emitsObservationsWithTrackIDs() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal())
        let result = try pipeline.process([face(0.4, 0.4), face(0.7, 0.1, size: 0.1)], at: 0)
        #expect(result.observations.map(\.trackID) == [1, 2])
        #expect(result.observations.allSatisfy { $0.t == 0 })
    }

    @Test func followsLargestFaceAndMovesGimbal() throws {
        let gimbal = SimulatedGimbal()
        let pipeline = PerceptionPipeline(gimbal: gimbal)
        // Large face on the right, small face on the left.
        let result = try pipeline.process([face(0.05, 0.4, size: 0.1), face(0.6, 0.4, size: 0.3)], at: 0)
        #expect(pipeline.followedTrackID == 2)
        let move = try #require(result.gimbalMove)
        #expect(move.pan > 0)
        #expect(try gimbal.position() == move)
    }

    @Test func staysLockedOnFollowedFace() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(), gimbalInterval: 0)
        _ = try pipeline.process([face(0.6, 0.4, size: 0.3)], at: 0)  // track 1 followed
        // A bigger face appears; we keep following track 1.
        _ = try pipeline.process([face(0.6, 0.4, size: 0.3), face(0.0, 0.0, size: 0.5)], at: 0.1)
        #expect(pipeline.followedTrackID == 1)
    }

    @Test func switchesWhenFollowedFaceIsLost() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal(), tracker: FaceTracker(maxMissedFrames: 0))
        _ = try pipeline.process([face(0.6, 0.4)], at: 0)
        _ = try pipeline.process([face(0.0, 0.0)], at: 1)
        #expect(pipeline.followedTrackID == 2)
    }

    @Test func rateLimitsGimbalCommands() throws {
        let gimbal = SimulatedGimbal()
        let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0.1)
        _ = try pipeline.process([face(0.8, 0.4)], at: 0.0)
        let skipped = try pipeline.process([face(0.8, 0.4)], at: 0.05)
        let next = try pipeline.process([face(0.8, 0.4)], at: 0.1)
        #expect(skipped.gimbalMove == nil)
        #expect(next.gimbalMove != nil)
        #expect(gimbal.history.count == 2)
    }

    @Test func followingDisabledNeverMoves() throws {
        let gimbal = SimulatedGimbal()
        let pipeline = PerceptionPipeline(gimbal: gimbal, followingEnabled: false)
        let result = try pipeline.process([face(0.9, 0.9)], at: 0)
        #expect(result.gimbalMove == nil)
        #expect(gimbal.history.isEmpty)
    }

    @Test func noFacesClearsFollowTarget() throws {
        let pipeline = PerceptionPipeline(gimbal: SimulatedGimbal())
        _ = try pipeline.process([face(0.6, 0.4)], at: 0)
        _ = try pipeline.process([], at: 1)
        #expect(pipeline.followedTrackID == nil)
    }

    @Test func convergesOnStationaryFace() throws {
        // Simulate the world: as the gimbal pans, the face moves left in frame.
        let gimbal = SimulatedGimbal()
        let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0)
        let faceWorldPan = 20.0  // degrees right of start
        let fov = pipeline.follow.config.horizontalFOV
        for step in 0..<30 {
            let offset = (faceWorldPan - (try gimbal.position().pan)) / fov
            _ = try pipeline.process([face(0.5 + offset - 0.1, 0.4)], at: Double(step))
        }
        // Converged to within the deadzone (0.08 of an 80° frame = 6.4°).
        #expect(abs(try gimbal.position().pan - faceWorldPan) <= 6.4)
    }
}
