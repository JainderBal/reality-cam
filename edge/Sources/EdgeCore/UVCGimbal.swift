import CUVC

/// The real Pocket 3 gimbal, steered with standard UVC pan/tilt/zoom/roll
/// controls over USB while it streams video in webcam mode.
public final class UVCGimbal: GimbalDriver {
    public static let pocket3VendorID: UInt16 = 0x2CA3
    public static let pocket3ProductID: UInt16 = 0x0023

    public let transport: USBControlTransport
    public let layout: UVCLayout
    /// Optional pan floor for the Pocket 3. nil: use the reported -35°.
    /// (An earlier session measured a 0° floor; later tests reached -35°
    /// reliably, so that was likely left over from the roll quirk.)
    public static let pocket3PanFloor: Double? = nil

    /// Usable range: what the device reports, narrowed by any known quirks.
    public let limits: GimbalLimits
    /// Range exactly as the device reported it (nil if it didn't).
    public let reportedLimits: GimbalLimits?
    public var limitsFromDevice: Bool { reportedLimits != nil }
    private var lastZoom: Int?

    /// Builds the driver: reads where the controls live from the descriptors
    /// (falling back to known Pocket 3 values) and the ranges from the device.
    /// `panFloor` raises the lower pan limit for devices that report more
    /// range than they can reach.
    public init(transport: USBControlTransport, panFloor: Double? = nil) throws {
        self.transport = transport
        let parsed = (try? transport.configurationDescriptor()).flatMap(UVCDescriptorParser.parse)
        let layout = parsed ?? .pocket3Fallback
        guard layout.supports(.panTiltAbsolute) else { throw UVCError.unsupported("pan/tilt") }
        self.layout = layout
        let reported = Self.readLimits(transport, layout)
        self.reportedLimits = reported
        var usable = reported ?? .pocket3
        if let panFloor, panFloor > usable.pan.lowerBound, panFloor < usable.pan.upperBound {
            usable.pan = panFloor...usable.pan.upperBound
        }
        self.limits = usable
    }

    /// Open the Pocket 3 (or another device) over USB. Known Pocket 3 quirks
    /// are applied when the IDs are the Pocket 3's.
    public convenience init(vendorID: UInt16 = pocket3VendorID, productID: UInt16 = pocket3ProductID) throws {
        let isPocket3 = vendorID == Self.pocket3VendorID && productID == Self.pocket3ProductID
        try self.init(
            transport: try IOKitUSBTransport(vendorID: vendorID, productID: productID),
            panFloor: isPocket3 ? Self.pocket3PanFloor : nil)
    }

    /// The device's own pan/tilt (and zoom) range, or nil if it won't say.
    private static func readLimits(_ t: USBControlTransport, _ layout: UVCLayout) -> GimbalLimits? {
        func panTilt(_ r: UVCRequest) -> (pan: Double, tilt: Double)? {
            (try? t.get(r, .panTiltAbsolute, layout: layout)).flatMap { try? UVCCodec.decodePanTilt($0) }
        }
        func zoom(_ r: UVCRequest) -> Int? {
            guard layout.supports(.zoomAbsolute) else { return nil }
            return (try? t.get(r, .zoomAbsolute, layout: layout)).flatMap { try? UVCCodec.decodeZoom($0) }
        }
        guard let lo = panTilt(.getMin), let hi = panTilt(.getMax), lo.pan < hi.pan, lo.tilt < hi.tilt else {
            return nil
        }
        var limits = GimbalLimits(pan: lo.pan...hi.pan, tilt: lo.tilt...hi.tilt, zoom: GimbalLimits.pocket3.zoom)
        if let zlo = zoom(.getMin), let zhi = zoom(.getMax), zlo < zhi {
            limits.zoom = zlo...zhi
        }
        return limits
    }

    public func position() throws -> PTZ {
        let (pan, tilt) = try UVCCodec.decodePanTilt(try transport.get(.getCur, .panTiltAbsolute, layout: layout))
        var zoom = lastZoom ?? limits.zoom.lowerBound
        if layout.supports(.zoomAbsolute) {
            zoom = try UVCCodec.decodeZoom(try transport.get(.getCur, .zoomAbsolute, layout: layout))
            lastZoom = zoom
        }
        return PTZ(pan: pan, tilt: tilt, zoom: zoom)
    }

    public func move(to target: PTZ) throws {
        let clamped = limits.clamp(target)
        try transport.setCurrent(
            .panTiltAbsolute, layout: layout,
            data: UVCCodec.encodePanTilt(pan: clamped.pan, tilt: clamped.tilt))
        if layout.supports(.zoomAbsolute), clamped.zoom != lastZoom {
            try transport.setCurrent(.zoomAbsolute, layout: layout, data: UVCCodec.encodeZoom(clamped.zoom))
            lastZoom = clamped.zoom
        }
    }

    /// Roll range in whole degrees, from the device (Pocket 3: ±30°).
    public lazy var rollRange: ClosedRange<Int> = {
        let read = { (r: UVCRequest) in
            (try? self.transport.get(r, .rollAbsolute, layout: self.layout)).flatMap { try? UVCCodec.decodeRoll($0) }
        }
        if let lo = read(.getMin), let hi = read(.getMax), lo < hi { return lo...hi }
        return -30...30
    }()

    /// Current roll in whole degrees.
    public func roll() throws -> Int {
        guard layout.supports(.rollAbsolute) else { throw UVCError.unsupported("roll") }
        return try UVCCodec.decodeRoll(try transport.get(.getCur, .rollAbsolute, layout: layout))
    }

    /// Start rolling to `degrees` (clamped to `rollRange`). The Pocket 3 takes
    /// about 0.25 s to get there; poll `roll()` to wait for it.
    ///
    /// - Warning: Avoid roll on the Pocket 3 unless you need it. Two firmware
    ///   quirks were measured (docs/pocket3-hardware-test.md):
    ///   1. Changing roll on its own swings pan to 0° (facing backwards) over
    ///      about a second. Re-sending the pan/tilt it had just before the roll
    ///      command prevents that, so this always does.
    ///   2. Even so, after rolling back to 0° from separate short-lived
    ///      connections, the next pan/tilt command was sometimes ignored and
    ///      the camera went to pan/tilt 0°/0° instead. Not reproducible within
    ///      a single connection. The tools in this repo therefore never roll.
    @discardableResult
    public func setRoll(_ degrees: Int) throws -> Int {
        guard layout.supports(.rollAbsolute) else { throw UVCError.unsupported("roll") }
        let clamped = min(max(degrees, rollRange.lowerBound), rollRange.upperBound)
        let panTilt = try transport.get(.getCur, .panTiltAbsolute, layout: layout)
        try transport.setCurrent(.rollAbsolute, layout: layout, data: UVCCodec.encodeRoll(clamped))
        try transport.setCurrent(.panTiltAbsolute, layout: layout, data: panTilt)
        return clamped
    }
}

/// USB control transport backed by IOKit (see `CUVC`).
public final class IOKitUSBTransport: USBControlTransport {
    private let device: OpaquePointer

    public init(vendorID: UInt16, productID: UInt16) throws {
        var error: Int32 = 0
        guard let device = cuvc_open(vendorID, productID, &error) else {
            if error == CUVC_ERROR_NOT_FOUND {
                throw UVCError.deviceNotFound(vendor: vendorID, product: productID)
            }
            throw UVCError.transfer(code: error, message: String(cString: cuvc_error_string(error)))
        }
        self.device = device
    }

    deinit { cuvc_close(device) }

    /// Software unplug/replug (see `cuvc_reenumerate`). Don't use this
    /// transport afterwards; open a new one once the device is back.
    public func reenumerate() throws {
        let code = cuvc_reenumerate(device)
        guard code == 0 else { throw UVCError.transfer(code: code, message: String(cString: cuvc_error_string(code))) }
    }

    public func get(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: length)
        var transferred: UInt32 = 0
        let code = buffer.withUnsafeMutableBytes { raw in
            cuvc_request(device, requestType, request, value, index, raw.baseAddress, UInt16(length), &transferred)
        }
        guard code == 0 else { throw UVCError.transfer(code: code, message: String(cString: cuvc_error_string(code))) }
        return Array(buffer.prefix(Int(transferred)))
    }

    public func set(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, data: [UInt8]) throws {
        var buffer = data
        var transferred: UInt32 = 0
        let code = buffer.withUnsafeMutableBytes { raw in
            cuvc_request(device, requestType, request, value, index, raw.baseAddress, UInt16(data.count), &transferred)
        }
        guard code == 0 else { throw UVCError.transfer(code: code, message: String(cString: cuvc_error_string(code))) }
    }
}

/// A USB device seen on the bus.
public struct USBDeviceInfo: Equatable, Sendable {
    public var vendorID: UInt16
    public var productID: UInt16
    public var name: String

    /// The Pocket 3 in webcam (UVC) mode, where the gimbal controls exist.
    public var isPocket3: Bool {
        vendorID == UVCGimbal.pocket3VendorID && productID == UVCGimbal.pocket3ProductID
    }
    public var isDJI: Bool { vendorID == UVCGimbal.pocket3VendorID }

    /// The Pocket 3 connected in another USB mode (e.g. file transfer shows as
    /// 2ca3:0020 "DJIPocket3"), where there are no gimbal controls.
    public var isPocket3InOtherMode: Bool {
        isDJI && !isPocket3 && name.lowercased().replacingOccurrences(of: " ", with: "").contains("pocket3")
    }
}

extension UVCError {
    /// Explains a missing Pocket 3, given what is actually on the bus.
    public static func pocket3Missing(devices: [USBDeviceInfo]) -> String {
        if let other = devices.first(where: \.isPocket3InOtherMode) {
            return String(
                format: "The Pocket 3 is connected but not in webcam mode (it shows as %04x:%04x). "
                    + "Unplug and reconnect it, then choose Webcam on the camera's screen.",
                other.vendorID, other.productID)
        }
        return UVCError.deviceNotFound(vendor: UVCGimbal.pocket3VendorID, product: UVCGimbal.pocket3ProductID)
            .description
    }
}

public enum USBDevices {
    public static func list() throws -> [USBDeviceInfo] {
        final class Box { var devices: [USBDeviceInfo] = [] }
        let box = Box()
        let code = withExtendedLifetime(box) {
            cuvc_list_devices({ vendor, product, name, context in
                let box = Unmanaged<Box>.fromOpaque(context!).takeUnretainedValue()
                box.devices.append(USBDeviceInfo(vendorID: vendor, productID: product, name: String(cString: name!)))
            }, Unmanaged.passUnretained(box).toOpaque())
        }
        guard code == 0 else { throw UVCError.transfer(code: code, message: String(cString: cuvc_error_string(code))) }
        return box.devices
    }
}
