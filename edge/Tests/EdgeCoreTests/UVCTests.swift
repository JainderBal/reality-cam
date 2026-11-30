import Testing

@testable import EdgeCore

/// Builds a USB configuration descriptor with a VideoControl interface whose
/// camera terminal advertises `controls`, followed by a VideoStreaming
/// interface containing a decoy class-specific descriptor.
func makeConfigurationDescriptor(vcInterface: UInt8 = 0, terminalID: UInt8 = 1, controls: [UInt8] = [0x00, 0x2A, 0x00])
    -> [UInt8]
{
    let interfaceAssociation: [UInt8] = [8, 0x0B, vcInterface, 2, 0x0E, 0x03, 0, 0]
    let vcInterfaceDesc: [UInt8] = [9, 0x04, vcInterface, 0, 1, 0x0E, 0x01, 0, 0]
    let vcHeader: [UInt8] = [13, 0x24, 0x01, 0x00, 0x01, 0x33, 0x00, 0x00, 0x6C, 0xDC, 0x02, 1, vcInterface + 1]
    let cameraTerminal: [UInt8] =
        [UInt8(15 + controls.count), 0x24, 0x02, terminalID, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(controls.count)]
        + controls
    let outputTerminal: [UInt8] = [9, 0x24, 0x03, 2, 0x01, 0x01, 0, terminalID, 0]
    let vsInterface: [UInt8] = [9, 0x04, vcInterface + 1, 0, 0, 0x0E, 0x02, 0, 0]
    // VS_OUTPUT_HEADER has subtype 0x02 too; it must not be mistaken for a terminal.
    let vsDecoy: [UInt8] = [15, 0x24, 0x02, 9, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    let body = interfaceAssociation + vcInterfaceDesc + vcHeader + cameraTerminal + outputTerminal + vsInterface + vsDecoy
    let total = UInt16(9 + body.count)
    let config: [UInt8] = [9, 0x02, UInt8(total & 0xFF), UInt8(total >> 8), 2, 1, 0, 0x80, 250]
    return config + body
}

@Suite struct UVCDescriptorTests {
    @Test func findsCameraTerminalAndControls() throws {
        let layout = try #require(UVCDescriptorParser.parse(configuration: makeConfigurationDescriptor()))
        #expect(layout.videoControlInterface == 0)
        #expect(layout.cameraTerminalID == 1)
        #expect(layout.controls == 0x2A00)
        #expect(layout.supports(.zoomAbsolute))
        #expect(layout.supports(.panTiltAbsolute))
        #expect(layout.supports(.rollAbsolute))
    }

    @Test func respectsNonDefaultInterfaceAndTerminal() throws {
        let layout = try #require(UVCDescriptorParser.parse(configuration: makeConfigurationDescriptor(vcInterface: 2, terminalID: 3)))
        #expect(layout.videoControlInterface == 2)
        #expect(layout.cameraTerminalID == 3)
        #expect(layout.index == 0x0302)
    }

    @Test func detectsMissingControls() throws {
        // Only zoom (bit 9) advertised.
        let layout = try #require(UVCDescriptorParser.parse(configuration: makeConfigurationDescriptor(controls: [0x00, 0x02, 0x00])))
        #expect(layout.supports(.zoomAbsolute))
        #expect(!layout.supports(.panTiltAbsolute))
        #expect(!layout.supports(.rollAbsolute))
    }

    @Test func noCameraTerminalReturnsNil() {
        let config: [UInt8] = [9, 0x02, 18, 0, 1, 1, 0, 0x80, 250, 9, 0x04, 0, 0, 1, 0x03, 0x01, 0, 0]  // a HID interface
        #expect(UVCDescriptorParser.parse(configuration: config) == nil)
    }

    @Test func ignoresTerminalLikeDescriptorsOutsideVideoControl() {
        // A VideoStreaming interface whose output header looks like a camera
        // terminal, with no real camera terminal anywhere.
        let vs: [UInt8] = [9, 0x04, 1, 0, 0, 0x0E, 0x02, 0, 0]
        let decoy: [UInt8] = [17, 0x24, 0x02, 9, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0x00, 0x2A]
        let vc: [UInt8] = [9, 0x04, 0, 0, 1, 0x0E, 0x01, 0, 0]
        let config: [UInt8] = [9, 0x02, 44, 0, 2, 1, 0, 0x80, 250] + vc + vs + decoy
        #expect(UVCDescriptorParser.parse(configuration: config) == nil)
    }

    @Test func malformedInputDoesNotCrash() {
        #expect(UVCDescriptorParser.parse(configuration: []) == nil)
        #expect(UVCDescriptorParser.parse(configuration: [0, 0, 0, 0]) == nil)  // zero-length descriptor
        let full = makeConfigurationDescriptor()
        for cut in stride(from: 0, to: full.count, by: 7) {
            _ = UVCDescriptorParser.parse(configuration: Array(full.prefix(cut)))
        }
    }

    @Test func unknownControlsMeansAssumeSupported() {
        #expect(UVCLayout.pocket3Fallback.supports(.rollAbsolute))
    }

    @Test func requestEncoding() {
        #expect(UVCRequest.getCur.requestType == 0xA1)
        #expect(UVCRequest.setCur.requestType == 0x21)
        #expect(UVCLayout.pocket3Fallback.value(for: .panTiltAbsolute) == 0x0D00)
        #expect(UVCLayout.pocket3Fallback.index == 0x0100)
    }
}

@Suite struct UVCCodecTests {
    @Test func panTiltIsArcSecondsLittleEndian() throws {
        let bytes = UVCCodec.encodePanTilt(pan: 1, tilt: -1)
        #expect(bytes == [0x10, 0x0E, 0x00, 0x00, 0xF0, 0xF1, 0xFF, 0xFF])  // 3600, -3600
        let decoded = try UVCCodec.decodePanTilt(bytes)
        #expect(decoded.pan == 1)
        #expect(decoded.tilt == -1)
    }

    @Test func panTiltRoundTripsPocket3Range() throws {
        for (pan, tilt) in [(-35.0, -90.0), (215.0, 90.0), (12.345, -6.5)] {
            let d = try UVCCodec.decodePanTilt(UVCCodec.encodePanTilt(pan: pan, tilt: tilt))
            #expect(abs(d.pan - pan) < 1.0 / 3600)
            #expect(abs(d.tilt - tilt) < 1.0 / 3600)
        }
    }

    @Test func zoomAndRoll() throws {
        #expect(UVCCodec.encodeZoom(400) == [0x90, 0x01])
        #expect(try UVCCodec.decodeZoom([0x90, 0x01]) == 400)
        #expect(UVCCodec.encodeRoll(-30) == [0xE2, 0xFF])
        #expect(try UVCCodec.decodeRoll([0xE2, 0xFF]) == -30)
    }

    @Test func shortResponsesThrow() {
        #expect(throws: UVCError.shortResponse(expected: 8, got: 3)) { try UVCCodec.decodePanTilt([1, 2, 3]) }
        #expect(throws: UVCError.shortResponse(expected: 2, got: 1)) { try UVCCodec.decodeZoom([1]) }
    }
}
