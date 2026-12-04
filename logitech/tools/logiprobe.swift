// Probes Logitech HID++ access on macOS: finds the HID++ interfaces (Bluetooth devices and Bolt/
// Unifying receivers), pings each device index and reads the device name (feature 0x0005).
//   logiprobe            (run under PersonalInputService for Input Monitoring)
import Foundation
import IOKit.hid

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

final class Iface {
    let dev: IOHIDDevice
    let name: String
    var replies: [[UInt8]] = []
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    init(_ d: IOHIDDevice, _ n: String) { dev = d; name = n }
}

let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
let all = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? []
func prop(_ d: IOHIDDevice, _ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }

print("Logitech HID interfaces:")
var ifaces: [Iface] = []
for d in all.sorted(by: { (prop($0, kIOHIDProductKey) as? String ?? "") < (prop($1, kIOHIDProductKey) as? String ?? "") }) {
    let name = prop(d, kIOHIDProductKey) as? String ?? "?"
    let pid = prop(d, kIOHIDProductIDKey) as? Int ?? 0
    let page = prop(d, kIOHIDPrimaryUsagePageKey) as? Int ?? 0
    let usage = prop(d, kIOHIDPrimaryUsageKey) as? Int ?? 0
    let transport = prop(d, kIOHIDTransportKey) as? String ?? "?"
    let maxOut = prop(d, kIOHIDMaxOutputReportSizeKey) as? Int ?? 0
    print(String(format: "  %@  pid %04x  %@  usage %04x:%04x  out %d", name, pid, transport, page, usage, maxOut))
    if maxOut >= 7 && name != "Sofle" { ifaces.append(Iface(d, "\(name) [\(transport)]")) }
}
if ifaces.isEmpty { print("no HID++ interface found"); exit(1) }

for f in ifaces {
    let r = IOHIDDeviceOpen(f.dev, IOOptionBits(kIOHIDOptionsTypeNone))
    print("\n== \(f.name): open \(r == kIOReturnSuccess ? "ok" : String(format: "failed 0x%08x", UInt32(bitPattern: r)))")
    guard r == kIOReturnSuccess else { continue }
    let ctx = Unmanaged.passUnretained(f).toOpaque()
    IOHIDDeviceRegisterInputReportCallback(f.dev, f.buf, 64, { ctx, _, _, _, id, report, len in
        let me = Unmanaged<Iface>.fromOpaque(ctx!).takeUnretainedValue()
        me.replies.append([UInt8(id)] + Array(UnsafeBufferPointer(start: report, count: len)).dropFirst(report[0] == UInt8(id) ? 1 : 0))
    }, ctx)
    IOHIDDeviceScheduleWithRunLoop(f.dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

    // HID++ 2.0 long report: 11 <dev> <feature idx> <fn<<4 | swid> params…
    func request(_ devIdx: UInt8, _ feat: UInt8, _ fn: UInt8, _ params: [UInt8]) -> [UInt8]? {
        var rep = [UInt8](repeating: 0, count: 20)
        rep[0] = 0x11; rep[1] = devIdx; rep[2] = feat; rep[3] = fn << 4 | 0x0A
        for (i, p) in params.enumerated() { rep[4 + i] = p }
        f.replies.removeAll()
        let s = IOHIDDeviceSetReport(f.dev, kIOHIDReportTypeOutput, 0x11, rep, rep.count)
        if s != kIOReturnSuccess { print(String(format: "    send failed 0x%08x", UInt32(bitPattern: s))); return nil }
        let until = Date().addingTimeInterval(0.6)
        while Date() < until {
            CFRunLoopRunInMode(.defaultMode, 0.02, false)
            if let r = f.replies.first(where: { $0.count > 4 && $0[1] == devIdx && ($0[2] == feat || $0[2] == 0xFF || $0[2] == 0x8F) }) { return r }
        }
        return nil
    }
    let receiver = f.name.lowercased().contains("receiver") || f.name.lowercased().contains("bolt") || f.name.lowercased().contains("unifying")
    for idx in (receiver ? Array(UInt8(1)...6) : [0xFF]) {
        guard let p = request(idx, 0x00, 0x1, [0, 0, 0x5A]) else { print("    device \(idx): no reply"); continue }
        if p[2] == 0x8F || p[2] == 0xFF { print("    device \(idx): error \(hex(Array(p.prefix(8))))"); continue }
        print("    device \(idx): HID++ \(p[4]).\(p[5])")
        // Root.getFeature(0x0005) → index of DeviceName
        guard let fi = request(idx, 0x00, 0x0, [0x00, 0x05]), fi[4] != 0 else { continue }
        guard let cnt = request(idx, fi[4], 0x0, []) else { continue }
        var name = ""
        while name.utf8.count < Int(cnt[4]), let part = request(idx, fi[4], 0x1, [UInt8(name.utf8.count)]) {
            name += String(decoding: part[4..<min(20, part.count)].prefix(while: { $0 != 0 }), as: UTF8.self)
            if part[4] == 0 { break }
        }
        print("    device \(idx): name “\(name)”")
        // FeatureSet (0x0001): list every feature id
        guard let fs = request(idx, 0x00, 0x0, [0x00, 0x01]), fs[4] != 0, let fc = request(idx, fs[4], 0x0, []) else { continue }
        var feats: [String] = []
        var reprog: UInt8 = 0
        for i in 0...Int(fc[4]) {
            guard let r = request(idx, fs[4], 0x1, [UInt8(i)]) else { continue }
            let id = UInt16(r[4]) << 8 | UInt16(r[5])
            feats.append(String(format: "%d:%04x", i, id))
            if id == 0x1B04 { reprog = UInt8(i) }
        }
        print("    features: \(feats.joined(separator: " "))")
        guard reprog != 0, let cc = request(idx, reprog, 0x0, []) else { continue }
        for i in 0..<Int(cc[4]) {
            guard let r = request(idx, reprog, 0x1, [UInt8(i)]) else { continue }
            let cid = UInt16(r[4]) << 8 | UInt16(r[5]), tid = UInt16(r[6]) << 8 | UInt16(r[7])
            print(String(format: "    control cid %04x task %04x flags %02x %02x pos %d group %d gmask %02x", cid, tid, r[8], r.count > 13 ? r[13] : 0, r[9], r[10], r[11]))
        }
    }
}
