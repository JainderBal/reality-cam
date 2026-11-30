/// USB Video Class (UVC 1.5) camera-terminal controls used to steer the Pocket 3.
///
/// Pure protocol logic (request codes, descriptor parsing, value encoding) so
/// it is unit-tested without hardware. The USB transport lives elsewhere.
public enum UVCRequest: UInt8, Sendable {
    case setCur = 0x01
    case getCur = 0x81
    case getMin = 0x82
    case getMax = 0x83
    case getRes = 0x84
    case getInfo = 0x86
    case getDef = 0x87

    public var isGet: Bool { rawValue & 0x80 != 0 }
    /// bmRequestType: class-specific request to an interface, in the request's direction.
    public var requestType: UInt8 { isGet ? 0xA1 : 0x21 }
}

/// Camera-terminal control selectors (UVC 1.5, table A-12).
public enum CameraControl: UInt8, CaseIterable, Sendable {
    case zoomAbsolute = 0x0B
    case panTiltAbsolute = 0x0D
    case rollAbsolute = 0x0F

    /// Payload size in bytes.
    public var length: Int {
        switch self {
        case .zoomAbsolute: 2  // wObjectiveFocalLength, unsigned
        case .panTiltAbsolute: 8  // dwPanAbsolute + dwTiltAbsolute, signed arc-seconds
        case .rollAbsolute: 2  // wAbsoluteRoll, signed degrees
        }
    }

    /// Bit in the camera terminal's bmControls that advertises support.
    public var controlBit: Int {
        switch self {
        case .zoomAbsolute: 9
        case .panTiltAbsolute: 11
        case .rollAbsolute: 13
        }
    }

    public var name: String {
        switch self {
        case .zoomAbsolute: "zoom"
        case .panTiltAbsolute: "pan/tilt"
        case .rollAbsolute: "roll"
        }
    }
}

/// Where a camera's controls live, read from its USB configuration descriptor.
public struct UVCLayout: Equatable, Sendable {
    public var videoControlInterface: UInt8
    public var cameraTerminalID: UInt8
    /// The camera terminal's bmControls bitmap (nil if unknown).
    public var controls: UInt32?

    public init(videoControlInterface: UInt8, cameraTerminalID: UInt8, controls: UInt32?) {
        self.videoControlInterface = videoControlInterface
        self.cameraTerminalID = cameraTerminalID
        self.controls = controls
    }

    /// Values reported for the Pocket 3, used if descriptors can't be read.
    public static let pocket3Fallback = UVCLayout(videoControlInterface: 0, cameraTerminalID: 1, controls: nil)

    /// Whether the descriptor advertises the control (true if unknown).
    public func supports(_ control: CameraControl) -> Bool {
        guard let controls else { return true }
        return controls & (1 << UInt32(control.controlBit)) != 0
    }

    /// wValue / wIndex for a control request.
    public func value(for control: CameraControl) -> UInt16 { UInt16(control.rawValue) << 8 }
    public var index: UInt16 { UInt16(cameraTerminalID) << 8 | UInt16(videoControlInterface) }
}

public enum UVCDescriptorParser {
    /// Find the VideoControl interface and camera terminal in a full
    /// configuration descriptor. Returns nil if there is no camera terminal.
    public static func parse(configuration bytes: [UInt8]) -> UVCLayout? {
        var i = 0
        var inVideoControl = false
        var vcInterface: UInt8?
        while i + 1 < bytes.count {
            let length = Int(bytes[i])
            let type = bytes[i + 1]
            guard length >= 2, i + length <= bytes.count else { break }

            if type == 0x04, length >= 9 {  // INTERFACE
                let isVC = bytes[i + 5] == 0x0E && bytes[i + 6] == 0x01  // CC_VIDEO, SC_VIDEOCONTROL
                inVideoControl = isVC
                if isVC, vcInterface == nil { vcInterface = bytes[i + 2] }
            } else if type == 0x24, inVideoControl, length >= 15,  // CS_INTERFACE
                bytes[i + 2] == 0x02  // VC_INPUT_TERMINAL
            {
                let terminalType = UInt16(bytes[i + 4]) | UInt16(bytes[i + 5]) << 8
                if terminalType == 0x0201, let vcInterface {  // ITT_CAMERA
                    let size = Int(bytes[i + 14])
                    var controls: UInt32 = 0
                    for b in 0..<min(size, 4) where 15 + b < length {
                        controls |= UInt32(bytes[i + 15 + b]) << (8 * UInt32(b))
                    }
                    return UVCLayout(
                        videoControlInterface: vcInterface,
                        cameraTerminalID: bytes[i + 3],
                        controls: controls
                    )
                }
            }
            i += length
        }
        return nil
    }
}

/// Little-endian payload encoding for the controls.
public enum UVCCodec {
    public static let arcSecondsPerDegree = 3600.0

    public static func encodePanTilt(pan: Double, tilt: Double) -> [UInt8] {
        le(Int32((pan * arcSecondsPerDegree).rounded())) + le(Int32((tilt * arcSecondsPerDegree).rounded()))
    }

    public static func decodePanTilt(_ bytes: [UInt8]) throws -> (pan: Double, tilt: Double) {
        guard bytes.count >= 8 else { throw UVCError.shortResponse(expected: 8, got: bytes.count) }
        let pan = Int32(bitPattern: u32(bytes, at: 0))
        let tilt = Int32(bitPattern: u32(bytes, at: 4))
        return (Double(pan) / arcSecondsPerDegree, Double(tilt) / arcSecondsPerDegree)
    }

    public static func encodeZoom(_ zoom: Int) -> [UInt8] { le(UInt16(clamping: zoom)) }

    public static func decodeZoom(_ bytes: [UInt8]) throws -> Int {
        guard bytes.count >= 2 else { throw UVCError.shortResponse(expected: 2, got: bytes.count) }
        return Int(UInt16(bytes[0]) | UInt16(bytes[1]) << 8)
    }

    public static func encodeRoll(_ degrees: Int) -> [UInt8] { le(Int16(clamping: degrees)) }

    public static func decodeRoll(_ bytes: [UInt8]) throws -> Int {
        guard bytes.count >= 2 else { throw UVCError.shortResponse(expected: 2, got: bytes.count) }
        return Int(Int16(bitPattern: UInt16(bytes[0]) | UInt16(bytes[1]) << 8))
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian, Array.init)
    }

    private static func u32(_ b: [UInt8], at o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
}

public enum UVCError: Error, Equatable, CustomStringConvertible {
    case deviceNotFound(vendor: UInt16, product: UInt16)
    case transfer(code: Int32, message: String)
    case shortResponse(expected: Int, got: Int)
    case unsupported(String)

    public var description: String {
        switch self {
        case .deviceNotFound(let v, let p):
            String(format: "No USB device %04x:%04x. Is the camera plugged in and in webcam mode?", v, p)
        case .transfer(let code, let message):
            String(format: "USB request failed (0x%08x): %@", UInt32(bitPattern: code), message)
        case .shortResponse(let expected, let got): "Expected \(expected) bytes from the camera, got \(got)."
        case .unsupported(let what): "The camera does not advertise \(what) control."
        }
    }
}

/// Sends raw control requests to a USB device.
public protocol USBControlTransport: AnyObject {
    /// Device-to-host request; returns the bytes received.
    func get(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: Int) throws -> [UInt8]
    /// Host-to-device request.
    func set(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, data: [UInt8]) throws
}

extension USBControlTransport {
    /// Read the full configuration descriptor (standard GET_DESCRIPTOR).
    public func configurationDescriptor() throws -> [UInt8] {
        let header = try get(requestType: 0x80, request: 0x06, value: 0x0200, index: 0, length: 9)
        guard header.count >= 4 else { throw UVCError.shortResponse(expected: 4, got: header.count) }
        let total = Int(header[2]) | Int(header[3]) << 8
        return try get(requestType: 0x80, request: 0x06, value: 0x0200, index: 0, length: total)
    }

    public func get(_ request: UVCRequest, _ control: CameraControl, layout: UVCLayout) throws -> [UInt8] {
        let bytes = try get(
            requestType: request.requestType, request: request.rawValue,
            value: layout.value(for: control), index: layout.index,
            length: request == .getInfo ? 1 : control.length)
        return bytes
    }

    public func setCurrent(_ control: CameraControl, layout: UVCLayout, data: [UInt8]) throws {
        try set(
            requestType: UVCRequest.setCur.requestType, request: UVCRequest.setCur.rawValue,
            value: layout.value(for: control), index: layout.index, data: data)
    }
}
