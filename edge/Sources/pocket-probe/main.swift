import EdgeCore
import Foundation

// pocket-probe: verify Pocket 3 gimbal control over USB (webcam/UVC mode).
//
//   pocket-probe list                 USB devices; marks the Pocket 3
//   pocket-probe info                 controls, ranges and current position
//   pocket-probe move [--pan D] [--tilt D] [--zoom Z]
//   pocket-probe home                 level: tilt 0, zoom wide (pan unchanged)
//   pocket-probe test                 small moves on each axis, with readback + timing
//   pocket-probe activetrack          guided check of how DJI ActiveTrack reacts

let usage = """
    usage: pocket-probe <command> [options]

    commands:
      list                         list USB devices (the Pocket 3 is 2ca3:0023)
      info                         controls the camera advertises, ranges, current position
      move [--pan D] [--tilt D] [--zoom Z]
                                   move to an absolute position (degrees; zoom 100-400)
      reset                        software unplug/replug (recovers a stalled video stream)
      home                         level the camera: tilt 0, widest zoom (keeps pan)
      test                         move each axis a little, read back, report timing
      activetrack                  guided test: does ActiveTrack hold or fight our moves?

    options:
      --vid HEX --pid HEX          use another USB device (default 2ca3:0023)

    Put the Pocket 3 in webcam mode and connect it over USB-C first.
    """

/// A usage mistake (bad command or arguments): the usage text is shown.
struct ProbeError: Error, CustomStringConvertible {
    let description: String
}

/// A problem with the camera itself: only the message is shown.
struct DeviceError: Error, CustomStringConvertible {
    let description: String
}

func stderr(_ s: String) { FileHandle.standardError.write(Data("\(s)\n".utf8)) }

func fmt(_ ptz: PTZ) -> String {
    String(format: "pan %7.2f°  tilt %7.2f°  zoom %d (%.1fx)", ptz.pan, ptz.tilt, ptz.zoom, ptz.zoomFactor)
}

func hex16(_ s: String) throws -> UInt16 {
    let digits = s.hasPrefix("0x") ? String(s.dropFirst(2)) : s
    guard let v = UInt16(digits, radix: 16) else { throw ProbeError(description: "not a hex ID: \(s)") }
    return v
}

func double(_ s: String, _ flag: String) throws -> Double {
    guard let v = Double(s) else { throw ProbeError(description: "\(flag) needs a number, got \(s)") }
    return v
}

/// Parses `--flag value` pairs after the command.
func flags(_ args: ArraySlice<String>, allowed: Set<String>) throws -> [String: String] {
    var out: [String: String] = [:]
    var it = args.makeIterator()
    while let arg = it.next() {
        guard allowed.contains(arg) else { throw ProbeError(description: "unknown option \(arg)") }
        guard let value = it.next() else { throw ProbeError(description: "\(arg) needs a value") }
        out[arg] = value
    }
    return out
}

func openGimbal(_ f: [String: String]) throws -> UVCGimbal {
    let vid = try f["--vid"].map(hex16) ?? UVCGimbal.pocket3VendorID
    let pid = try f["--pid"].map(hex16) ?? UVCGimbal.pocket3ProductID
    do {
        return try UVCGimbal(vendorID: vid, productID: pid)
    } catch UVCError.deviceNotFound where vid == UVCGimbal.pocket3VendorID && pid == UVCGimbal.pocket3ProductID {
        throw DeviceError(description: UVCError.pocket3Missing(devices: (try? USBDevices.list()) ?? []))
    }
}

func pause(_ prompt: String) {
    print("\n\(prompt)\nPress Enter to continue...", terminator: "")
    fflush(stdout)
    _ = readLine()
}

// MARK: - commands

func list() throws {
    let devices = try USBDevices.list()
    if devices.isEmpty { print("No USB devices found.") }
    for d in devices.sorted(by: { ($0.isPocket3 ? 0 : 1, $0.name) < ($1.isPocket3 ? 0 : 1, $1.name) }) {
        let tag =
            d.isPocket3 ? "  <- Pocket 3 (webcam mode)"
            : d.isPocket3InOtherMode ? "  <- Pocket 3 (NOT webcam mode)"
            : d.isDJI ? "  <- DJI" : ""
        print(String(format: "%04x:%04x  %@%@", d.vendorID, d.productID, d.name, tag))
    }
    if !devices.contains(where: \.isPocket3) {
        print("\n" + UVCError.pocket3Missing(devices: devices))
    }
}

func info(_ g: UVCGimbal) throws {
    let l = g.layout
    print("VideoControl interface \(l.videoControlInterface), camera terminal \(l.cameraTerminalID)")
    if let bits = l.controls {
        print(String(format: "bmControls 0x%08x", bits))
    } else {
        print("bmControls unknown (descriptor not readable; using Pocket 3 defaults)")
    }
    for control in CameraControl.allCases {
        print("  \(control.name.padding(toLength: 9, withPad: " ", startingAt: 0)) \(l.supports(control) ? "supported" : "not advertised")")
    }
    func ranges(_ r: GimbalLimits) -> String {
        String(format: "pan %.1f…%.1f°, tilt %.1f…%.1f°, zoom %d…%d",
               r.pan.lowerBound, r.pan.upperBound, r.tilt.lowerBound, r.tilt.upperBound,
               r.zoom.lowerBound, r.zoom.upperBound)
    }
    if let reported = g.reportedLimits {
        print("reported range: \(ranges(reported))")
        if reported != g.limits { print("usable range:   \(ranges(g.limits))  (known Pocket 3 limits applied)") }
    } else {
        print("usable range:   \(ranges(g.limits))  (camera didn't report; using measured Pocket 3 values)")
    }
    if l.supports(.rollAbsolute) {
        print("roll range: \(g.rollRange.lowerBound)…\(g.rollRange.upperBound)° (read-only here; see UVCGimbal.setRoll)")
    }

    for (name, request) in [("resolution", UVCRequest.getRes), ("default", .getDef)] {
        if let bytes = try? g.transport.get(request, .panTiltAbsolute, layout: l),
           let pt = try? UVCCodec.decodePanTilt(bytes) {
            print(String(format: "pan/tilt %@: %.4f° / %.4f°", name, pt.pan, pt.tilt))
        }
    }
    print("current: \(fmt(try g.position()))")
    if l.supports(.rollAbsolute), let roll = try? g.roll() { print("roll: \(roll)°") }
}

struct MoveArgs {
    var pan: Double?
    var tilt: Double?
    var zoom: Int?

    init(_ f: [String: String]) throws {
        pan = try f["--pan"].map { try double($0, "--pan") }
        tilt = try f["--tilt"].map { try double($0, "--tilt") }
        zoom = try f["--zoom"].map {
            guard let z = Int($0) else { throw ProbeError(description: "--zoom needs a whole number") }
            return z
        }
        guard pan != nil || tilt != nil || zoom != nil else {
            throw ProbeError(description: "move needs at least one of --pan, --tilt, --zoom")
        }
    }
}

func move(_ g: UVCGimbal, _ args: MoveArgs) throws {
    var target = try g.position()
    if let pan = args.pan { target.pan = pan }
    if let tilt = args.tilt { target.tilt = tilt }
    if let zoom = args.zoom { target.zoom = zoom }
    let clamped = g.limits.clamp(target)
    if clamped != target { print("clamped to limits: \(fmt(clamped))") }
    try g.move(to: clamped)
    let r = try waitUntilSettled(g, at: clamped)
    print("\(r.reached ? "reached" : "did NOT reach") target in \(String(format: "%.2f", r.elapsed))s: \(fmt(r.final))")
}

func test(_ g: UVCGimbal) throws {
    let start = try g.position()
    print("start:   \(fmt(start))")
    let steps: [(String, PTZ)] = [
        ("pan +15°", PTZ(pan: start.pan + 15, tilt: start.tilt, zoom: start.zoom)),
        ("pan -15°", PTZ(pan: start.pan - 15, tilt: start.tilt, zoom: start.zoom)),
        ("tilt +10°", PTZ(pan: start.pan, tilt: start.tilt + 10, zoom: start.zoom)),
        ("tilt -10°", PTZ(pan: start.pan, tilt: start.tilt - 10, zoom: start.zoom)),
        ("zoom 2x", PTZ(pan: start.pan, tilt: start.tilt, zoom: 200)),
        ("restore", start),
    ]
    var failures = 0
    for (name, raw) in steps {
        let target = g.limits.clamp(raw)
        try g.move(to: target)
        let r = try waitUntilSettled(g, at: target, timeout: 4)
        if !r.reached { failures += 1 }
        print(String(format: "%-10@ %@ in %.2fs -> %@", name, r.reached ? "ok  " : "FAIL", r.elapsed, fmt(r.final)))
    }
    print(failures == 0
          ? "\nAll axes responded. Check that each move went the direction its name says (axis signs)."
          : "\n\(failures) move(s) did not reach the target. Note which axis and whether ActiveTrack was on.")
}

func activetrack(_ g: UVCGimbal) throws {
    print("""
        ActiveTrack check. We want to know:
          1. Does DJI's ActiveTrack keep running in webcam mode?
          2. Does a USB pan command override it, or does it pull back?
          3. After we aim at someone else, does it re-lock onto whoever is centred?
        Watch the camera screen during each step.
        """)

    pause("Step 1: On the camera, turn ActiveTrack ON and let it lock onto a face (person A).")
    let locked = try g.position()
    print("position while tracking A: \(fmt(locked))")

    pause("Step 2: We'll pan 30° away from person A and watch for 6 seconds.")
    let away = g.limits.clamp(PTZ(pan: locked.pan + 30, tilt: locked.tilt, zoom: locked.zoom))
    try g.move(to: away)
    let watch = try samplePositions(g, for: 6)
    for s in watch { print(String(format: "  t=%.1fs  %@", s.t, fmt(s.ptz))) }
    let end = watch.last!.ptz
    let distanceFromAway = abs(end.pan - away.pan)
    let distanceFromLocked = abs(end.pan - locked.pan)
    if distanceFromLocked < distanceFromAway {
        print("=> Gimbal drifted BACK towards A: ActiveTrack overrides USB moves (they fight).")
    } else {
        print("=> Gimbal STAYED where we sent it: USB moves override ActiveTrack (or it switched off).")
    }

    pause("Step 3: Put person B in the centre of the new view. Then we'll watch 6 seconds while B moves slowly.")
    let follow = try samplePositions(g, for: 6)
    // Total path length, so back-and-forth following counts too.
    let moved = zip(follow, follow.dropFirst()).reduce(0.0) { total, pair in
        total + abs(pair.1.ptz.pan - pair.0.ptz.pan) + abs(pair.1.ptz.tilt - pair.0.ptz.tilt)
    }
    print(String(format: "gimbal moved %.1f° in total while B moved.", moved))
    print(moved > 2
          ? "=> It appears to follow B: ActiveTrack re-locks onto whoever is centred (hybrid mode works)."
          : "=> It did not follow B: ActiveTrack did not re-lock; plan on our own tracking.")
    print("\nAnswer on screen too: does the camera UI still show ActiveTrack active? Note it in the PR/issue.")
}

// MARK: - main

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, command != "-h", command != "--help" else {
    print(usage)
    exit(args.isEmpty ? 2 : 0)
}
let rest = args.dropFirst()

do {
    switch command {
    case "list":
        _ = try flags(rest, allowed: [])
        try list()
    case "info":
        try info(try openGimbal(try flags(rest, allowed: ["--vid", "--pid"])))
    case "move":
        let f = try flags(rest, allowed: ["--vid", "--pid", "--pan", "--tilt", "--zoom"])
        let target = try MoveArgs(f)  // validate before touching the device
        try move(try openGimbal(f), target)
    case "home":
        // Level the camera: tilt 0, widest zoom. Roll is not touched (roll
        // commands can make the Pocket 3 swing pan; see UVCGimbal.setRoll).
        // Pan is left alone:
        // our Pocket 3 read ~180° in normal use and which way 0° faces is
        // unconfirmed, so homing pan could spin the camera around.
        let g = try openGimbal(try flags(rest, allowed: ["--vid", "--pid"]))
        let target = g.limits.clamp(PTZ(pan: try g.position().pan, tilt: 0, zoom: g.limits.zoom.lowerBound))
        try g.move(to: target)
        let settled = try waitUntilSettled(g, at: target)
        print("\(settled.reached ? "level" : "did NOT settle"): \(fmt(settled.final))")
    case "reset":
        let f = try flags(rest, allowed: ["--vid", "--pid"])
        let vid = try f["--vid"].map(hex16) ?? UVCGimbal.pocket3VendorID
        let pid = try f["--pid"].map(hex16) ?? UVCGimbal.pocket3ProductID
        try IOKitUSBTransport(vendorID: vid, productID: pid).reenumerate()
        print("Re-enumerating: the camera disconnects and reconnects in a few seconds.")
        let start = Date()
        var back = false
        Thread.sleep(forTimeInterval: 1)
        while Date().timeIntervalSince(start) < 20 {
            if (try? USBDevices.list())?.contains(where: { $0.vendorID == vid && $0.productID == pid }) == true {
                back = true
                break
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        print(back
              ? String(format: "Back after %.1fs.", Date().timeIntervalSince(start))
              : "Not back after 20 s; check the camera's screen (it may be asking for a USB mode).")
    case "test":
        try test(try openGimbal(try flags(rest, allowed: ["--vid", "--pid"])))
    case "activetrack":
        try activetrack(try openGimbal(try flags(rest, allowed: ["--vid", "--pid"])))
    default:
        throw ProbeError(description: "unknown command \(command)")
    }
} catch {
    stderr("pocket-probe: \(error)")
    if error is ProbeError { stderr("\n\(usage)") }
    exit(1)
}
