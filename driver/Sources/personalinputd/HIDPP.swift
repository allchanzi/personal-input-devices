import Foundation
import IOKit.hid

/// Logitech HID++ 2.0 over one IOHIDDevice: a Bluetooth device (device index 0xFF) or a
/// Bolt/Unifying receiver (device indices 1…6). Every transport runs on its own thread with its
/// own run loop, so requests can wait for replies without blocking key handling on the main thread.
final class HIDPPTransport {
    let device: IOHIDDevice
    let name: String
    let isReceiver: Bool
    var isBluetoothKeyboard = false
    /// Notifications (software id 0) and receiver reports, called on the transport thread.
    var onNotification: (([UInt8]) -> Void)?

    private var thread: Thread!
    private var runLoop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var replies: [[UInt8]] = []
    private static let swid: UInt8 = 0x0A

    init(device: IOHIDDevice, name: String, isReceiver: Bool) {
        self.device = device
        self.name = name
        self.isReceiver = isReceiver
        thread = Thread { [unowned self] in self.run() }
        thread.name = "hidpp \(name)"
        thread.start()
        ready.wait()
    }

    private func run() {
        runLoop = CFRunLoopGetCurrent()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buf, 64, { ctx, _, _, _, id, report, len in
            let me = Unmanaged<HIDPPTransport>.fromOpaque(ctx!).takeUnretainedValue()
            var r = Array(UnsafeBufferPointer(start: report, count: len))
            if r.first != UInt8(truncatingIfNeeded: id) { r.insert(UInt8(truncatingIfNeeded: id), at: 0) }
            me.received(r)
        }, ctx)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        // Keep the run loop alive even without sources firing.
        let keep = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0) { _ in }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), keep, .defaultMode)
        ready.signal()
        while !Thread.current.isCancelled {
            CFRunLoopRunInMode(.defaultMode, 1, false)
        }
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    func stop() {
        thread.cancel()
        if let rl = runLoop { CFRunLoopStop(rl) }
    }

    /// Runs `block` on the transport thread.
    func perform(_ block: @escaping () -> Void) {
        guard let rl = runLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private func received(_ r: [UInt8]) {
        guard r.count >= 4 else { return }
        // Long/short HID++ replies to our software id; everything else is a notification.
        if (r[0] == 0x11 || r[0] == 0x10) && (r[3] & 0x0F) == Self.swid || r[2] == 0xFF || r[2] == 0x8F {
            replies.append(r)
        } else {
            onNotification?(r)
        }
    }

    /// HID++ 2.0 request (long report). Must run on the transport thread.
    func request(_ dev: UInt8, _ feature: UInt8, _ fn: UInt8, _ params: [UInt8] = [], timeout: TimeInterval = 0.8) -> [UInt8]? {
        var rep = [UInt8](repeating: 0, count: 20)
        rep[0] = 0x11; rep[1] = dev; rep[2] = feature; rep[3] = fn << 4 | Self.swid
        for (i, p) in params.prefix(16).enumerated() { rep[4 + i] = p }
        return exchange(rep, timeout: timeout) { r in
            r[1] == dev && ((r[2] == feature && r[3] == rep[3]) || ((r[2] == 0xFF || r[2] == 0x8F) && r[3] == feature))
        }.flatMap { ($0[2] == 0xFF || $0[2] == 0x8F) ? nil : $0 }
    }

    /// HID++ 1.0 short register write to the receiver (e.g. ask it to announce connected devices).
    func receiverWrite(register: UInt8, _ params: [UInt8]) {
        var rep = [UInt8](repeating: 0, count: 7)
        rep[0] = 0x10; rep[1] = 0xFF; rep[2] = 0x80; rep[3] = register
        for (i, p) in params.prefix(3).enumerated() { rep[4 + i] = p }
        _ = exchange(rep, timeout: 0.5) { $0[1] == 0xFF && $0[2] == 0x80 && $0[3] == register }
    }

    private func exchange(_ rep: [UInt8], timeout: TimeInterval, match: ([UInt8]) -> Bool) -> [UInt8]? {
        replies.removeAll()
        let r = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(rep[0]), rep, rep.count)
        guard r == kIOReturnSuccess else {
            debug(String(format: "hidpp %@: send failed %@", name, ioErr(r)))
            return nil
        }
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            CFRunLoopRunInMode(.defaultMode, 0.01, true)
            if let i = replies.firstIndex(where: match) { return replies.remove(at: i) }
        }
        return nil
    }
}

/// One Logitech device behind a transport, with its feature table.
final class HIDPPDevice {
    let transport: HIDPPTransport
    let index: UInt8
    var name = "?"
    var features: [UInt16: UInt8] = [:]
    /// Reprogrammable controls (feature 0x1B04): control id → flags.
    var controls: [(cid: UInt16, flags: UInt8)] = []
    var battery: Int?
    var dpi: Int?
    var dpiRange: (min: Int, max: Int)?
    /// Values found at connect, restored when no layer/config sets them.
    var original = LogiProfile()

    init(transport: HIDPPTransport, index: UInt8) {
        self.transport = transport
        self.index = index
    }

    static let reprog: UInt16 = 0x1B04, dpiFeature: UInt16 = 0x2201, smartShift: UInt16 = 0x2110,
        smartShiftEnhanced: UInt16 = 0x2111, hiresWheel: UInt16 = 0x2121, thumbwheel: UInt16 = 0x2150,
        battery: UInt16 = 0x1004, deviceName: UInt16 = 0x0005, featureSet: UInt16 = 0x0001

    func req(_ feature: UInt16, _ fn: UInt8, _ params: [UInt8] = []) -> [UInt8]? {
        guard let i = features[feature] else { return nil }
        return transport.request(index, i, fn, params)
    }

    /// Reads name, features, controls, battery and DPI. Runs on the transport thread.
    func discover() -> Bool {
        guard transport.request(index, 0, 1, [0, 0, 0x5A], timeout: 1.5) != nil else { return false }
        guard let fs = transport.request(index, 0, 0, [0x00, 0x01]), fs[4] != 0,
              let count = transport.request(index, fs[4], 0) else { return false }
        features = [0x0000: 0]
        for i in 1...max(1, Int(count[4])) {
            if let r = transport.request(index, fs[4], 1, [UInt8(i)]) { features[UInt16(r[4]) << 8 | UInt16(r[5])] = UInt8(i) }
        }
        if let n = req(Self.deviceName, 0) {
            var s = ""
            while s.utf8.count < Int(n[4]), let part = req(Self.deviceName, 1, [UInt8(s.utf8.count)]) {
                let chunk = part[4..<min(20, part.count)].prefix(while: { $0 != 0 })
                if chunk.isEmpty { break }
                s += String(decoding: chunk, as: UTF8.self)
            }
            name = s.trimmingCharacters(in: .whitespaces)
        }
        controls = []
        if let c = req(Self.reprog, 0) {
            for i in 0..<Int(c[4]) {
                if let r = req(Self.reprog, 1, [UInt8(i)]) { controls.append((UInt16(r[4]) << 8 | UInt16(r[5]), r[8])) }
            }
        }
        readStatus()
        original.dpi = dpi
        if let r = req(Self.smartShift, 0) { original.smartshift = r[4] == 1 ? 0 : Int(r[5]) }
        if let r = req(Self.hiresWheel, 1) { original.invertScroll = r[4] & 0x04 != 0 }
        if let r = req(Self.thumbwheel, 1) { original.invertThumbwheel = r.count > 5 && r[5] & 0x01 != 0 }
        if let l = req(Self.dpiFeature, 1, [0]) {
            var vals: [Int] = []
            var i = 5
            while i + 1 < l.count {
                let w = Int(l[i]) << 8 | Int(l[i + 1])
                if w == 0 { break }
                if w & 0xE000 == 0xE000 { i += 2; continue } // step marker
                vals.append(w)
                i += 2
            }
            if let lo = vals.min(), let hi = vals.max() { dpiRange = (lo, hi) }
        }
        return true
    }

    func readStatus() {
        if let b = req(Self.battery, 1) { battery = Int(b[4]) }
        if let d = req(Self.dpiFeature, 2, [0]) { dpi = Int(d[5]) << 8 | Int(d[6]) }
    }

    var divertable: [UInt16] { controls.filter { $0.flags & 0x20 != 0 }.map(\.cid) }

    func setDiverted(_ cid: UInt16, _ on: Bool) {
        // setCidReporting: cid, flags (bit0 divert, bit1 divert valid)
        _ = req(Self.reprog, 3, [UInt8(cid >> 8), UInt8(cid & 0xFF), on ? 0x03 : 0x02, 0, 0])
    }

    /// getCidReporting: whether the control is currently diverted to us (nil if the device did not answer).
    /// Another app (Logi Options+) or a device reset can take a diverted button back without telling us.
    func isDiverted(_ cid: UInt16) -> Bool? {
        guard let r = req(Self.reprog, 2, [UInt8(cid >> 8), UInt8(cid & 0xFF)]), r.count > 6,
              (UInt16(r[4]) << 8 | UInt16(r[5])) == cid else { return nil }
        return r[6] & 0x01 != 0
    }

    func setDPI(_ dpi: Int) {
        if req(Self.dpiFeature, 3, [0, UInt8(dpi >> 8 & 0xFF), UInt8(dpi & 0xFF)]) != nil { self.dpi = dpi }
    }

    /// threshold 0 = always free spin, 255 = always ratchet, else the SmartShift speed threshold.
    func setSmartShift(_ threshold: Int) {
        let mode: UInt8 = threshold == 0 ? 1 : 2
        let t = UInt8(clamping: threshold == 0 ? 0 : threshold)
        if features[Self.smartShiftEnhanced] != nil {
            _ = req(Self.smartShiftEnhanced, 2, [mode, t, 0])
        } else {
            _ = req(Self.smartShift, 1, [mode, t, 0])
        }
    }

    func setScrollInvert(_ invert: Bool) {
        guard let cur = req(Self.hiresWheel, 1) else { return }
        // getWheelMode → bit2 invert, bit1 resolution, bit0 target; keep the others.
        let mode = invert ? cur[4] | 0x04 : cur[4] & ~0x04
        _ = req(Self.hiresWheel, 2, [mode & 0x07])
    }

    /// divert: rotation comes to the driver as events instead of horizontal scrolling.
    func setThumbwheel(divert: Bool, invert: Bool) {
        _ = req(Self.thumbwheel, 2, [divert ? 1 : 0, invert ? 1 : 0])
    }
}

/// Known control ids (Solaar's special_keys table); the rest show as cid_XXXX.
let logitechControlNames: [UInt16: String] = [
    0x0050: "left", 0x0051: "right", 0x0052: "middle", 0x0053: "back", 0x0056: "forward",
    0x00C3: "gesture", 0x00C4: "wheel_mode", 0x00D7: "virtual_gesture", 0x005B: "wheel_left", 0x005D: "wheel_right",
    0x00FD: "dpi_switch", 0x00ED: "dpi_cycle",
    0x00E0: "mission_control", 0x00E1: "launchpad", 0x00E2: "show_desktop", 0x00E3: "lock_screen",
    0x00C7: "brightness_down", 0x00C8: "brightness_up", 0x00E4: "dictation", 0x00E5: "emoji",
    0x00E6: "snipping", 0x00E9: "mute_mic", 0x00EA: "backlight_down", 0x00EB: "backlight_up",
    0x00E8: "app_switch", 0x00D4: "app_expose", 0x00DD: "do_not_disturb",
    0x00A3: "volume_down", 0x00A4: "volume_up", 0x00A5: "mute", 0x00A6: "play_pause",
    0x00A7: "previous", 0x00A8: "next", 0x0103: "search", 0x0104: "screen_capture",
    0x011A: "backlight", 0x0111: "fn_lock",
]
func logitechControlName(_ cid: UInt16) -> String { logitechControlNames[cid] ?? String(format: "cid_%04x", cid) }
