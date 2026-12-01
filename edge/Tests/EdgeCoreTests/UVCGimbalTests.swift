import Testing

@testable import EdgeCore

/// Pretends to be a Pocket 3 on USB: answers descriptor and UVC requests,
/// stores SET_CUR values, and records every request.
final class FakePocket3: USBControlTransport {
    struct Request: Equatable {
        var requestType: UInt8
        var request: UInt8
        var value: UInt16
        var index: UInt16
        var data: [UInt8]
    }

    var descriptor: [UInt8]? = makeConfigurationDescriptor()
    var panTiltMin = UVCCodec.encodePanTilt(pan: -35, tilt: -90)
    var panTiltMax = UVCCodec.encodePanTilt(pan: 215, tilt: 90)
    var current: [UInt8: [UInt8]] = [
        CameraControl.panTiltAbsolute.rawValue: UVCCodec.encodePanTilt(pan: 0, tilt: 0),
        CameraControl.zoomAbsolute.rawValue: UVCCodec.encodeZoom(100),
        CameraControl.rollAbsolute.rawValue: UVCCodec.encodeRoll(0),
    ]
    var failRangeQueries = false
    private(set) var log: [Request] = []

    var sets: [Request] { log.filter { $0.request == UVCRequest.setCur.rawValue } }

    func get(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: Int) throws -> [UInt8] {
        log.append(Request(requestType: requestType, request: request, value: value, index: index, data: []))
        if request == 0x06 {  // GET_DESCRIPTOR
            guard let descriptor else { throw UVCError.transfer(code: -536870206, message: "stall") }
            return Array(descriptor.prefix(length))
        }
        let selector = UInt8(value >> 8)
        switch UVCRequest(rawValue: request) {
        case .getMin, .getMax:
            if failRangeQueries { throw UVCError.transfer(code: -536870206, message: "stall") }
            if selector == CameraControl.panTiltAbsolute.rawValue {
                return request == UVCRequest.getMin.rawValue ? panTiltMin : panTiltMax
            }
            if selector == CameraControl.zoomAbsolute.rawValue {
                return UVCCodec.encodeZoom(request == UVCRequest.getMin.rawValue ? 100 : 400)
            }
            return UVCCodec.encodeRoll(request == UVCRequest.getMin.rawValue ? -30 : 30)
        default:
            return current[selector] ?? []
        }
    }

    func set(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, data: [UInt8]) throws {
        log.append(Request(requestType: requestType, request: request, value: value, index: index, data: data))
        current[UInt8(value >> 8)] = data
    }
}

@Suite struct UVCGimbalTests {
    @Test func readsLayoutAndLimitsFromDevice() throws {
        let fake = FakePocket3()
        fake.panTiltMin = UVCCodec.encodePanTilt(pan: -40, tilt: -80)
        let gimbal = try UVCGimbal(transport: fake)
        #expect(gimbal.layout.cameraTerminalID == 1)
        #expect(gimbal.limits.pan == -40...215)
        #expect(gimbal.limits.tilt == -80...90)
        #expect(gimbal.limits.zoom == 100...400)
    }

    @Test func fallsBackWhenDeviceWontDescribeItself() throws {
        let fake = FakePocket3()
        fake.descriptor = nil
        fake.failRangeQueries = true
        let gimbal = try UVCGimbal(transport: fake)
        #expect(gimbal.layout == .pocket3Fallback)
        #expect(gimbal.limits == .pocket3)
        #expect(!gimbal.limitsFromDevice)
        #expect(gimbal.rollRange == -30...30)
    }

    @Test func reportsWhenLimitsCameFromDevice() throws {
        #expect(try UVCGimbal(transport: FakePocket3()).limitsFromDevice)
    }

    @Test func realPocket3RangeBytesDecode() throws {
        // Raw GET_MIN / GET_MAX bytes read from a real Pocket 3 (2026-12-01).
        let fake = FakePocket3()
        fake.panTiltMin = [0xD0, 0x13, 0xFE, 0xFF, 0x60, 0x0E, 0xFB, 0xFF]
        let gimbal = try UVCGimbal(transport: fake)
        #expect(gimbal.limits.pan.lowerBound == -35)
        #expect(gimbal.limits.tilt.lowerBound == -90)
    }

    @Test func rollIsClampedToDeviceRange() throws {
        let fake = FakePocket3()
        let gimbal = try UVCGimbal(transport: fake)
        #expect(gimbal.rollRange == -30...30)
        #expect(try gimbal.setRoll(45) == 30)
        #expect(try gimbal.roll() == 30)
        #expect(try gimbal.setRoll(-99) == -30)
    }

    @Test func refusesCameraWithoutPanTilt() {
        let fake = FakePocket3()
        fake.descriptor = makeConfigurationDescriptor(controls: [0x00, 0x02, 0x00])  // zoom only
        #expect(throws: UVCError.unsupported("pan/tilt")) { try UVCGimbal(transport: fake) }
    }

    @Test func moveSendsExactUVCRequests() throws {
        let fake = FakePocket3()
        let gimbal = try UVCGimbal(transport: fake)
        try gimbal.move(to: PTZ(pan: 10, tilt: -5, zoom: 200))

        #expect(fake.sets == [
            .init(requestType: 0x21, request: 0x01, value: 0x0D00, index: 0x0100,
                  data: UVCCodec.encodePanTilt(pan: 10, tilt: -5)),
            .init(requestType: 0x21, request: 0x01, value: 0x0B00, index: 0x0100,
                  data: UVCCodec.encodeZoom(200)),
        ])
        #expect(try gimbal.position() == PTZ(pan: 10, tilt: -5, zoom: 200))
    }

    @Test func zoomOnlySentWhenItChanges() throws {
        let fake = FakePocket3()
        let gimbal = try UVCGimbal(transport: fake)
        try gimbal.move(to: PTZ(pan: 1, tilt: 0, zoom: 150))
        try gimbal.move(to: PTZ(pan: 2, tilt: 0, zoom: 150))
        try gimbal.move(to: PTZ(pan: 3, tilt: 0, zoom: 150))
        let zoomSets = fake.sets.filter { $0.value == 0x0B00 }
        #expect(zoomSets.count == 1)
        #expect(fake.sets.count == 4)
    }

    @Test func moveClampsToLimits() throws {
        let fake = FakePocket3()
        let gimbal = try UVCGimbal(transport: fake)
        try gimbal.move(to: PTZ(pan: 500, tilt: -500, zoom: 9999))
        #expect(try gimbal.position() == PTZ(pan: 215, tilt: -90, zoom: 400))
    }

    @Test func roll() throws {
        let fake = FakePocket3()
        let gimbal = try UVCGimbal(transport: fake)
        try gimbal.move(to: PTZ(pan: 180, tilt: 5, zoom: 100))
        try gimbal.setRoll(-12)
        #expect(try gimbal.roll() == -12)
    }

    @Test func rollResendsPanTiltSoPanDoesNotSwing() throws {
        // On the Pocket 3 a roll change alone swings pan to 0°; the driver
        // must immediately re-send the pan/tilt it had before the roll.
        let fake = FakePocket3()
        let gimbal = try UVCGimbal(transport: fake)
        try gimbal.move(to: PTZ(pan: 180, tilt: 5, zoom: 100))
        let before = fake.sets.count
        try gimbal.setRoll(10)
        let rollSets = Array(fake.sets.dropFirst(before))
        try #require(rollSets.map(\.value) == [0x0F00, 0x0D00])
        #expect(rollSets[1].data == UVCCodec.encodePanTilt(pan: 180, tilt: 5))
    }

    @Test func pocket3PanFloorNarrowsReportedRange() throws {
        let gimbal = try UVCGimbal(transport: FakePocket3(), panFloor: UVCGimbal.pocket3PanFloor)
        #expect(gimbal.reportedLimits?.pan == -35...215)
        #expect(gimbal.limits.pan == 0...215)
        try gimbal.move(to: PTZ(pan: -15, tilt: 0, zoom: 100))
        #expect(try gimbal.position().pan == 0)
    }

    @Test func panFloorOutsideRangeIsIgnored() throws {
        let gimbal = try UVCGimbal(transport: FakePocket3(), panFloor: 500)
        #expect(gimbal.limits.pan == -35...215)
    }

    @Test func rollUnsupportedThrows() throws {
        let fake = FakePocket3()
        fake.descriptor = makeConfigurationDescriptor(controls: [0x00, 0x0A, 0x00])  // zoom + pan/tilt
        let gimbal = try UVCGimbal(transport: fake)
        #expect(throws: UVCError.unsupported("roll")) { try gimbal.setRoll(5) }
    }

    @Test func followPipelineDrivesRealDriver() throws {
        // The same pipeline that drives the simulator drives the USB driver.
        let fake = FakePocket3()
        let pipeline = PerceptionPipeline(gimbal: try UVCGimbal(transport: fake))
        let face = FaceDetection(box: NormRect(x: 0.7, y: 0.4, width: 0.2, height: 0.2), confidence: 0.9)
        let result = try pipeline.process([face], at: 0)
        let move = try #require(result.gimbalMove)
        let sent = try #require(fake.sets.first { $0.value == 0x0D00 })
        #expect(try UVCCodec.decodePanTilt(sent.data).pan == move.pan)
    }
}

@Suite struct GimbalSettleTests {
    /// Gimbal that moves a fixed number of degrees towards its target per read.
    final class SlowGimbal: GimbalDriver {
        let limits = GimbalLimits.pocket3
        var current = PTZ()
        var target = PTZ()
        let speed: Double
        init(speed: Double) { self.speed = speed }
        func position() throws -> PTZ {
            let delta = target.pan - current.pan
            current.pan += max(-speed, min(speed, delta))
            current.zoom = target.zoom
            return current
        }
        func move(to t: PTZ) throws { target = t }
    }

    /// Fake clock advanced by the fake sleep.
    final class FakeTime {
        var now = 0.0
        lazy var clock: () -> Double = { self.now }
        lazy var sleep: (Double) -> Void = { self.now += $0 }
    }

    @Test func reportsTimeToReachTarget() throws {
        let gimbal = SlowGimbal(speed: 5)
        try gimbal.move(to: PTZ(pan: 20))
        let time = FakeTime()
        let result = try waitUntilSettled(gimbal, at: PTZ(pan: 20), pollInterval: 0.1, clock: time.clock, sleep: time.sleep)
        #expect(result.reached)
        #expect(abs(result.elapsed - 0.3) < 1e-9)  // 5, 10, 15, 20 -> 4 reads, 3 sleeps
        #expect(result.final.pan == 20)
    }

    @Test func timesOutWhenStuck() throws {
        let gimbal = SlowGimbal(speed: 0)
        try gimbal.move(to: PTZ(pan: 20))
        let time = FakeTime()
        let result = try waitUntilSettled(gimbal, at: PTZ(pan: 20), timeout: 1, pollInterval: 0.25, clock: time.clock, sleep: time.sleep)
        #expect(!result.reached)
        #expect(result.elapsed >= 1)
    }

    @Test func samplesForDuration() throws {
        let time = FakeTime()
        let samples = try samplePositions(SlowGimbal(speed: 1), for: 2, every: 0.5, clock: time.clock, sleep: time.sleep)
        #expect(samples.map(\.t) == [0, 0.5, 1, 1.5, 2])
    }
}

@Suite struct USBDeviceInfoTests {
    // As seen on a real Pocket 3 (2026-12-01).
    let webcam = USBDeviceInfo(vendorID: 0x2CA3, productID: 0x0023, name: "DJIPocket3")
    let fileTransfer = USBDeviceInfo(vendorID: 0x2CA3, productID: 0x0020, name: "DJIPocket3")
    let otherDJI = USBDeviceInfo(vendorID: 0x2CA3, productID: 0x0011, name: "DJI Mic 2")

    @Test func classifiesModes() {
        #expect(webcam.isPocket3 && !webcam.isPocket3InOtherMode)
        #expect(!fileTransfer.isPocket3 && fileTransfer.isPocket3InOtherMode)
        #expect(otherDJI.isDJI && !otherDJI.isPocket3InOtherMode)
    }

    @Test func missingMessageExplainsWrongMode() {
        let message = UVCError.pocket3Missing(devices: [otherDJI, fileTransfer])
        #expect(message.contains("not in webcam mode"))
        #expect(message.contains("2ca3:0020"))
    }

    @Test func missingMessageWhenAbsent() {
        #expect(UVCError.pocket3Missing(devices: [otherDJI]).contains("No USB device 2ca3:0023"))
    }
}
