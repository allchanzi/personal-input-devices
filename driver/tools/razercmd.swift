// Sends a Razer control command to a Tartarus Pro (1532:0244) over the 90-byte feature
// report on interface 2 (the mouse interface: no Input Monitoring needed), then reads the reply.
//
//   razercmd mode analog|normal
//   razercmd raw <txn> <class> <cmd> [args...]      (hex bytes, e.g. raw 1f 0f 02 01 05 01 00 01 01 ff 00 00)
//   razercmd static <rrggbb>                         whole backlight one colour
//   razercmd frame <col|all> [rrggbb]                per-key frame (1×21 matrix): light one column, show it
import Foundation
import IOKit.hid

let reportLen = 90

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

func frame(txn: UInt8, cls: UInt8, cmd: UInt8, args: [UInt8]) -> [UInt8] {
    precondition(args.count <= 80, "at most 80 args")
    var f = [UInt8](repeating: 0, count: reportLen)
    f[1] = txn
    f[5] = UInt8(args.count)
    f[6] = cls
    f[7] = cmd
    for (i, a) in args.enumerated() { f[8 + i] = a }
    f[88] = f[2..<88].reduce(0, ^)
    return f
}

func openControl() -> IOHIDDevice {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(m, [
        kIOHIDVendorIDKey: 0x1532, kIOHIDProductIDKey: 0x0244,
        kIOHIDPrimaryUsagePageKey: 1, kIOHIDPrimaryUsageKey: 2,
    ] as CFDictionary)
    guard let devs = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>, let d = devs.first else {
        fputs("Tartarus Pro control interface not found\n", stderr); exit(1)
    }
    let r = IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeNone))
    guard r == kIOReturnSuccess else {
        fputs(String(format: "IOHIDDeviceOpen failed: 0x%08x\n", UInt32(bitPattern: r)), stderr); exit(1)
    }
    return d
}

let statusNames: [UInt8: String] = [0: "new", 1: "busy", 2: "ok", 3: "failure", 4: "timeout", 5: "not supported"]

func send(_ d: IOHIDDevice, _ f: [UInt8]) -> Bool {
    print("-> \(hex(Array(f[0..<12]))) … crc \(String(format: "%02x", f[88]))")
    let r = f.withUnsafeBufferPointer { IOHIDDeviceSetReport(d, kIOHIDReportTypeFeature, 0, $0.baseAddress!, reportLen) }
    guard r == kIOReturnSuccess else { print(String(format: "SetReport failed: 0x%08x", UInt32(bitPattern: r))); return false }
    for attempt in 0..<10 {
        Thread.sleep(forTimeInterval: 0.01 * Double(attempt + 1))
        var reply = [UInt8](repeating: 0, count: reportLen)
        var len = CFIndex(reportLen)
        let g = reply.withUnsafeMutableBufferPointer { IOHIDDeviceGetReport(d, kIOHIDReportTypeFeature, 0, $0.baseAddress!, &len) }
        guard g == kIOReturnSuccess else { print(String(format: "GetReport failed: 0x%08x", UInt32(bitPattern: g))); return false }
        let st = reply[0]
        if st == 1 { continue } // busy, poll again
        print("<- \(hex(Array(reply[0..<12]))) status=\(statusNames[st] ?? "?\(st)")")
        return st == 2
    }
    print("<- still busy after 10 polls"); return false
}

var args = Array(CommandLine.arguments.dropFirst())
guard let verb = args.first else {
    print("usage: razercmd mode analog|normal | razercmd raw <txn> <class> <cmd> [args...]"); exit(2)
}
args.removeFirst()
let d = openControl()
let ok: Bool
switch verb {
case "mode":
    let m: UInt8 = args.first == "analog" ? 0x03 : 0x00
    ok = send(d, frame(txn: 0x01, cls: 0x00, cmd: 0x04, args: [m, 0x00]))
case "raw":
    let b = args.compactMap { UInt8($0, radix: 16) }
    guard b.count >= 3, b.count == args.count else { print("raw needs hex bytes: txn class cmd [args]"); exit(2) }
    ok = send(d, frame(txn: b[0], cls: b[1], cmd: b[2], args: Array(b[3...])))
case "static":
    let c = UInt32(args.first ?? "ff0000", radix: 16) ?? 0xFF0000
    ok = send(d, frame(txn: 0x1F, cls: 0x0F, cmd: 0x02, args: [0x01, 0x05, 0x01, 0x00, 0x00, 0x01, UInt8(c >> 16 & 0xFF), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF)]))
case "frame":
    // OpenRazer extended custom frame: 0F/03 args [0, 0, row, start, stop, RGB…], then effect 0x08.
    let which = args.first ?? "all"
    let c = UInt32(args.dropFirst().first ?? "ffffff", radix: 16) ?? 0xFFFFFF
    var rgb: [UInt8] = []
    for col in 0..<21 {
        let on = which == "all" || Int(which) == col
        rgb += on ? [UInt8(c >> 16 & 0xFF), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF)] : [0, 0, 0]
    }
    let up = send(d, frame(txn: 0x1F, cls: 0x0F, cmd: 0x03, args: [0x00, 0x00, 0x00, 0x00, 20] + rgb))
    let show = send(d, frame(txn: 0x1F, cls: 0x0F, cmd: 0x02, args: [0x00, 0x00, 0x08, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
    ok = up && show
default:
    print("unknown command \(verb)"); exit(2)
}
exit(ok ? 0 : 1)
