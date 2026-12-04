// Tries different ways of sending a HID++ ping to a Logitech Bluetooth keyboard.
import Foundation
import IOKit.hid
let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)
IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x046D, kIOHIDPrimaryUsageKey: 6] as CFDictionary)
IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let devs = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? []
guard let d = devs.first else { print("no keyboard"); exit(1) }
var replies: [[UInt8]] = []
let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
for (label, opt) in [("shared", kIOHIDOptionsTypeNone), ("seize", kIOHIDOptionsTypeSeizeDevice)] {
    let o = IOHIDDeviceOpen(d, IOOptionBits(opt))
    print("open \(label): \(String(format: "0x%08x", UInt32(bitPattern: o)))")
    guard o == kIOReturnSuccess else { continue }
    IOHIDDeviceRegisterInputReportCallback(d, buf, 64, { _, _, _, _, id, r, n in
        replies.append([UInt8(truncatingIfNeeded: id)] + Array(UnsafeBufferPointer(start: r, count: n)))
    }, nil)
    IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    let long: [UInt8] = [0x11, 0xFF, 0x00, 0x1A, 0, 0, 0x5A] + [UInt8](repeating: 0, count: 13)
    let short: [UInt8] = [0x10, 0xFF, 0x00, 0x1A, 0, 0, 0x5A]
    for (n, type, rep) in [("output long", kIOHIDReportTypeOutput, long), ("output short", kIOHIDReportTypeOutput, short),
                           ("feature long", kIOHIDReportTypeFeature, long)] {
        replies.removeAll()
        let r = IOHIDDeviceSetReport(d, type, CFIndex(rep[0]), rep, rep.count)
        CFRunLoopRunInMode(.defaultMode, 0.5, false)
        print("  \(n): \(String(format: "0x%08x", UInt32(bitPattern: r)))  replies \(replies.map { $0.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ") })")
    }
    IOHIDDeviceClose(d, IOOptionBits(opt))
    if label == "seize" { print("  (keyboard typing was blocked while seized)") }
}
