import CUVC

/// The real Pocket 3 gimbal, steered with standard UVC pan/tilt/zoom/roll
/// controls over USB while it streams video in webcam mode.
public final class UVCGimbal: GimbalDriver {
    public static let pocket3VendorID: UInt16 = 0x2CA3
    public static let pocket3ProductID: UInt16 = 0x0023

    public let transport: USBControlTransport
    public let layout: UVCLayout
    public let limits: GimbalLimits
    private var lastZoom: Int?

    /// Builds the driver: reads where the controls live from the descriptors
    /// (falling back to known Pocket 3 values) and the ranges from the device.
    public init(transport: USBControlTransport) throws {
        self.transport = transport
        let parsed = (try? transport.configurationDescriptor()).flatMap(UVCDescriptorParser.parse)
        let layout = parsed ?? .pocket3Fallback
        guard layout.supports(.panTiltAbsolute) else { throw UVCError.unsupported("pan/tilt") }
        self.layout = layout
        self.limits = Self.readLimits(transport, layout)
    }

    /// Open the Pocket 3 (or another device) over USB.
    public convenience init(vendorID: UInt16 = pocket3VendorID, productID: UInt16 = pocket3ProductID) throws {
        try self.init(transport: try IOKitUSBTransport(vendorID: vendorID, productID: productID))
    }

    private static func readLimits(_ t: USBControlTransport, _ layout: UVCLayout) -> GimbalLimits {
        let fallback = GimbalLimits.pocket3
        func panTilt(_ r: UVCRequest) -> (pan: Double, tilt: Double)? {
            (try? t.get(r, .panTiltAbsolute, layout: layout)).flatMap { try? UVCCodec.decodePanTilt($0) }
        }
        func zoom(_ r: UVCRequest) -> Int? {
            guard layout.supports(.zoomAbsolute) else { return nil }
            return (try? t.get(r, .zoomAbsolute, layout: layout)).flatMap { try? UVCCodec.decodeZoom($0) }
        }
        var limits = fallback
        if let lo = panTilt(.getMin), let hi = panTilt(.getMax), lo.pan < hi.pan, lo.tilt < hi.tilt {
            limits.pan = lo.pan...hi.pan
            limits.tilt = lo.tilt...hi.tilt
        }
        if let lo = zoom(.getMin), let hi = zoom(.getMax), lo < hi {
            limits.zoom = lo...hi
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

    /// Roll in whole degrees (the Pocket 3 reports ±30°).
    public func roll() throws -> Int {
        guard layout.supports(.rollAbsolute) else { throw UVCError.unsupported("roll") }
        return try UVCCodec.decodeRoll(try transport.get(.getCur, .rollAbsolute, layout: layout))
    }

    public func setRoll(_ degrees: Int) throws {
        guard layout.supports(.rollAbsolute) else { throw UVCError.unsupported("roll") }
        try transport.setCurrent(.rollAbsolute, layout: layout, data: UVCCodec.encodeRoll(degrees))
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

    public var isPocket3: Bool {
        vendorID == UVCGimbal.pocket3VendorID && productID == UVCGimbal.pocket3ProductID
    }
    public var isDJI: Bool { vendorID == UVCGimbal.pocket3VendorID }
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
