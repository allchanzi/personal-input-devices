// Dumps raw HID input reports from a Razer Tartarus Pro (1532:0244), all interfaces.
// Usage: listen [seconds]
// Retries opening until it succeeds: while any app holds Secure Input (e.g. a focused
// Ghostty with Secure Keyboard Entry), opening keyboards fails with kIOReturnNotPermitted.
import Foundation
import IOKit.hid

let secs = Double(CommandLine.arguments.dropFirst().first ?? "60") ?? 60
let deadline = Date().addingTimeInterval(secs)

func log(_ s: String) {
    let t = String(format: "%7.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
    print("\(t) \(s)"); fflush(stdout)
}

// Ask for Input Monitoring for this binary/app (shows the system prompt the first time).
let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
log("input monitoring access: \(access == kIOHIDAccessTypeGranted ? "granted" : access == kIOHIDAccessTypeDenied ? "denied" : "unknown")")
if access != kIOHIDAccessTypeGranted { log("requesting: \(IOHIDRequestAccess(kIOHIDRequestTypeListenEvent))") }

let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x1532, kIOHIDProductIDKey: 0x0244] as CFDictionary)

var r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
var warned = false
while r != kIOReturnSuccess && Date() < deadline {
    if !warned {
        log(String(format: "open: 0x%08x — waiting (switch away from any Secure Input app)", UInt32(bitPattern: r)))
        warned = true
    }
    IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
    Thread.sleep(forTimeInterval: 0.5)
    r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
}
log(String(format: "open: 0x%08x", UInt32(bitPattern: r)))
guard r == kIOReturnSuccess else { exit(1) }

let devs = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>) ?? []
for d in devs {
    let iface = IOHIDDeviceGetProperty(d, "bInterfaceNumber" as CFString) as? Int ?? -1
    let sz = 64
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: sz)
    let ctx = UnsafeMutableRawPointer(bitPattern: iface + 1)
    IOHIDDeviceRegisterInputReportCallback(d, buf, sz, { ctx, _, _, _, rid, rep, len in
        let i = Int(bitPattern: ctx) - 1
        let bytes = (0..<len).map { String(format: "%02x", rep[$0]) }.joined(separator: " ")
        log("if\(i) id\(rid) [\(len)]: \(bytes)")
    }, ctx)
}
IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
log("listening on \(devs.count) interfaces until deadline — press keys on the Tartarus")
CFRunLoopRunInMode(.defaultMode, max(0, deadline.timeIntervalSinceNow), false)
log("done")
