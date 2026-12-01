import Foundation
import Testing

@testable import EdgeCore

private func face(_ x: Double, _ y: Double = 0.33, size: Double = 0.1) -> FaceDetection {
    // Box whose centre is (x, y).
    FaceDetection(box: NormRect(x: x - size / 2, y: y - size / 2, width: size, height: size), confidence: 0.9)
}

private let door = PTZ(pan: 120, tilt: 5, zoom: 100)

private func roomPipeline(start: PTZ = PTZ(pan: 180, tilt: 0, zoom: 100)) throws -> (PerceptionPipeline, SimulatedGimbal, RoomMemory) {
    let gimbal = SimulatedGimbal(start: start)
    let memory = try RoomMemory(url: nil)
    try memory.setPreset("door", to: door)
    let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0, smooth: SmoothFollower())
    pipeline.memory = memory
    return (pipeline, gimbal, memory)
}

@Suite struct RoomDirectiveParsingTests {
    @Test func parsesRoomGotoSave() throws {
        #expect(try DirectiveParser.parse("room door") == .room(home: "door"))
        #expect(try DirectiveParser.parse("goto Couch") == .goto("couch"))
        #expect(try DirectiveParser.parse("save seat_1") == .save("seat_1"))
        #expect(try DirectiveParser.parse(#"{"cmd":"room","home":"door"}"#) == .room(home: "door"))
        #expect(try DirectiveParser.parse(#"{"cmd":"save","name":"door"}"#) == .save("door"))
    }

    @Test func rejectsBadNames() {
        for bad in ["room", "save", "goto a b", "save ../etc", "room door!", #"{"cmd":"goto"}"#] {
            #expect(throws: DirectiveError.self) { try DirectiveParser.parse(bad) }
        }
    }
}

@Suite struct SaveAndGotoTests {
    @Test func saveThenGoto() throws {
        let (pipeline, gimbal, memory) = try roomPipeline(start: PTZ(pan: 150, tilt: -10, zoom: 100))
        try pipeline.setDirective(.save("couch"))
        #expect(memory.preset("couch") == PTZ(pan: 150, tilt: -10, zoom: 100))
        #expect(pipeline.directive == .auto)  // save doesn't change the mode

        try gimbal.move(to: PTZ(pan: 200))
        try pipeline.setDirective(.goto("couch"))
        #expect(try gimbal.position() == PTZ(pan: 150, tilt: -10, zoom: 100))
        let result = try pipeline.process([face(0.9)], at: 0)
        #expect(result.gimbalMove == nil)  // goto holds; nobody is followed
    }

    @Test func unknownPositionAndMissingMemoryThrow() throws {
        let (pipeline, _, _) = try roomPipeline()
        #expect(throws: RoomError.unknownPosition("kitchen")) { try pipeline.setDirective(.goto("kitchen")) }
        #expect(throws: RoomError.unknownPosition("kitchen")) { try pipeline.setDirective(.room(home: "kitchen")) }
        let bare = PerceptionPipeline(gimbal: SimulatedGimbal())
        #expect(throws: RoomError.noMemory) { try bare.setDirective(.save("door")) }
    }
}

@Suite struct RoomModeTests {
    @Test func emptyRoomWatchesTheDoor() throws {
        let (pipeline, gimbal, _) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        let result = try pipeline.process([], at: 0)
        #expect(try gimbal.position() == door)
        #expect(result.status?.state == .watching)
        #expect(pipeline.atHome)
    }

    /// A face for a person standing at a fixed spot in the room, as seen by
    /// a camera aimed at `camera` (72°x45° field of view, framing at y 0.38).
    private func personAt(pan: Double, tilt: Double, seenFrom camera: PTZ) -> [FaceDetection] {
        let x = 0.5 + (pan - camera.pan) / 72
        let y = 0.38 - (tilt - camera.tilt) / 45
        return (0...1).contains(x) && (0...1).contains(y) ? [face(x, y)] : []
    }

    @Test func followsSomeoneWhoComesInThenSettles() throws {
        let (pipeline, gimbal, memory) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        _ = try pipeline.process([], at: 0)  // at the door (pan 120)
        var states: [FollowState] = []
        // Someone walks in near the door and sits down at pan 140.
        for i in 0..<240 {
            let t = 0.1 + Double(i) / 30
            let r = try pipeline.process(personAt(pan: 140, tilt: 0, seenFrom: try gimbal.position()), at: t)
            if let s = r.status?.state { states.append(s) }
        }
        #expect(!pipeline.atHome)
        #expect(states.contains(.tracking))
        #expect(states.last == .seated)
        #expect(abs(try gimbal.position().pan - 140) < 4)
        #expect(memory.seats.count == 1)  // learned once, not every frame
        #expect(abs(try #require(memory.seats.first).pan - 140) < 4)
    }

    @Test func fidgetingInASeatStaysSeated() throws {
        let (pipeline, gimbal, memory) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        var states: [FollowState] = []
        for i in 0..<900 {  // 30 s seated, shifting ±3° every couple of seconds
            let t = Double(i) / 30
            let jitter = 3 * sin(t * 2)
            let r = try pipeline.process(personAt(pan: 140 + jitter, tilt: jitter / 2, seenFrom: try gimbal.position()), at: t)
            if let s = r.status?.state { states.append(s) }
        }
        let afterSeated = states.drop { $0 != .seated }
        #expect(!afterSeated.isEmpty)
        #expect(!afterSeated.contains(.tracking))  // no flicker back to tracking
        #expect(memory.seats.count == 1)
        #expect(memory.seats.first?.visits == 1)
    }

    @Test func returningToASeatLaterIsANewVisit() throws {
        let (pipeline, gimbal, memory) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        func sit(from start: Double, seconds: Double) throws {
            for i in 0..<Int(seconds * 30) {
                _ = try pipeline.process(personAt(pan: 140, tilt: 0, seenFrom: try gimbal.position()), at: start + Double(i) / 30)
            }
        }
        try sit(from: 0, seconds: 8)
        // Walk over to pan 100 for a while, then come back much later.
        for i in 0..<300 {
            _ = try pipeline.process(personAt(pan: 100, tilt: 0, seenFrom: try gimbal.position()), at: 8 + Double(i) / 30)
        }
        try sit(from: 200, seconds: 8)
        let seat140 = try #require(memory.seats.first { abs($0.pan - 140) < 6 })
        #expect(seat140.visits == 2)
    }

    @Test func returnsToTheDoorAfterThePersonLeaves() throws {
        let (pipeline, gimbal, _) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        for i in 0..<30 { _ = try pipeline.process([face(0.5, 0.38)], at: Double(i) / 30) }
        var returned = false
        var t = 1.0
        while t < 1 + pipeline.returnHomeAfter + 1 {
            let r = try pipeline.process([], at: t)
            if r.status?.state == .watching { returned = true }
            t += 1.0 / 30
        }
        #expect(returned)
        #expect(try gimbal.position() == door)
    }

    @Test func doesNotReturnHomeDuringABriefLoss() throws {
        let (pipeline, gimbal, _) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        for i in 0..<30 { _ = try pipeline.process([face(0.5, 0.38)], at: Double(i) / 30) }
        for i in 0..<90 { _ = try pipeline.process([], at: 1 + Double(i) / 30) }  // 3 s gone
        #expect(!pipeline.atHome)
        #expect(try gimbal.position() != door)
    }

    @Test func framesGroups() throws {
        let (pipeline, gimbal, memory) = try roomPipeline()
        try pipeline.setDirective(.room(home: "door"))
        var states: [FollowState] = []
        let before = try gimbal.position()
        // Two people, both on the right of the frame: centre is right of centre.
        for i in 0..<60 {
            let r = try pipeline.process([face(0.6), face(0.8)], at: Double(i) / 30)
            if let s = r.status?.state { states.append(s) }
        }
        #expect(states.first == .group)
        #expect(try gimbal.position().pan > before.pan)  // turned towards the group
        #expect(memory.seats.isEmpty)  // groups aren't learned as one seat
    }
}

@Suite struct RoomMemoryTests {
    @Test func persistsAcrossRestarts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rc-room-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("room.json")
        let first = try RoomMemory(url: url)
        try first.setPreset("Door", to: door)
        try first.learnSeat(at: PTZ(pan: 150, tilt: -5))

        let reloaded = try RoomMemory(url: url)
        #expect(reloaded.preset("door") == door)
        #expect(reloaded.seats == [Seat(pan: 150, tilt: -5, visits: 1)])
    }

    @Test func nearbySettlesMergeIntoOneSeat() throws {
        let memory = try RoomMemory(url: nil)
        try memory.learnSeat(at: PTZ(pan: 150, tilt: -5))
        try memory.learnSeat(at: PTZ(pan: 154, tilt: -3))  // within 8°
        try memory.learnSeat(at: PTZ(pan: 190, tilt: 0))   // a different seat
        #expect(memory.seats.count == 2)
        let couch = try #require(memory.seats.first)
        #expect(couch.visits == 2)
        #expect(couch.pan == 152)
        #expect(couch.tilt == -4)
    }
}

@Suite struct FindTests {
    @Test func parsesFind() throws {
        #expect(try DirectiveParser.parse("find") == .find)
        #expect(try DirectiveParser.parse(#"{"cmd":"find"}"#) == .find)
    }

    @Test func sweepsUntilSomeoneIsFoundThenFollows() throws {
        let gimbal = SimulatedGimbal(start: PTZ(pan: 180, tilt: 0, zoom: 100))
        let pipeline = PerceptionPipeline(gimbal: gimbal, gimbalInterval: 0, smooth: SmoothFollower())
        try pipeline.setDirective(.find)
        // The person sits at pan 60, out of view at first.
        var found: Double?
        var states: [FollowState] = []
        for i in 0..<900 {
            let t = Double(i) / 30
            let cam = try gimbal.position()
            let x = 0.5 + (60 - cam.pan) / 72
            let faces = (0...1).contains(x) ? [FaceDetection(box: NormRect(x: x - 0.05, y: 0.33, width: 0.1, height: 0.1), confidence: 0.9)] : []
            let r = try pipeline.process(faces, at: t)
            if let s = r.status?.state { states.append(s) }
            if found == nil, !faces.isEmpty { found = t }
        }
        #expect(states.contains(.searching))
        #expect(found != nil && found! < 20)
        #expect(states.last == .tracking)
        #expect(abs(try gimbal.position().pan - 60) < 6)
        #expect(pipeline.directive == .auto)
    }
}
