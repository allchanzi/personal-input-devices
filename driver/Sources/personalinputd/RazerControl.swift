import Foundation
import IOKit.hid

/// Razer control protocol: a 90-byte feature report (report ID 0) on interface 2.
/// Layout and verified commands are documented in PROTOCOL.md.
enum RazerControl {
    static let reportLength = 90
    static let txnLighting: UInt8 = 0x1F
    static let txnDevice: UInt8 = 0x01
    /// One command at a time: lighting runs on its own queue, mode checks on the main thread.
    private static let lock = NSLock()

    static func frame(txn: UInt8, cls: UInt8, cmd: UInt8, args: [UInt8]) -> [UInt8] {
        precondition(args.count <= 80)
        var f = [UInt8](repeating: 0, count: reportLength)
        f[1] = txn
        f[5] = UInt8(args.count)
        f[6] = cls
        f[7] = cmd
        for (i, a) in args.enumerated() { f[8 + i] = a }
        f[88] = f[2..<88].reduce(0, ^)
        return f
    }

    /// Sends a command and returns the reply frame when the device reports success.
    @discardableResult
    static func send(_ device: IOHIDDevice, txn: UInt8, cls: UInt8, cmd: UInt8, args: [UInt8]) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        let f = frame(txn: txn, cls: cls, cmd: cmd, args: args)
        let r = f.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, reportLength)
        }
        guard r == kIOReturnSuccess else {
            log(String(format: "razer: SetReport %02x/%02x failed: %@", cls, cmd, ioErr(r)))
            return nil
        }
        for attempt in 1...10 {
            Thread.sleep(forTimeInterval: 0.004 * Double(attempt))
            var reply = [UInt8](repeating: 0, count: reportLength)
            var len = CFIndex(reportLength)
            let g = reply.withUnsafeMutableBufferPointer {
                IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, &len)
            }
            guard g == kIOReturnSuccess else {
                log(String(format: "razer: GetReport %02x/%02x failed: %@", cls, cmd, ioErr(g)))
                return nil
            }
            switch reply[0] {
            case 0x01: continue // busy
            case 0x02: return reply
            default:
                log(String(format: "razer: command %02x/%02x status %02x (args %@)", cls, cmd, reply[0], hex(args)))
                return nil
            }
        }
        log(String(format: "razer: command %02x/%02x still busy", cls, cmd))
        return nil
    }

    static func firmware(_ d: IOHIDDevice) -> String? {
        guard let r = send(d, txn: txnLighting, cls: 0x00, cmd: 0x81, args: [0, 0]) else { return nil }
        return "\(r[8]).\(String(format: "%02d", r[9]))"
    }

    static func deviceMode(_ d: IOHIDDevice) -> UInt8? {
        send(d, txn: txnDevice, cls: 0x00, cmd: 0x84, args: [0, 0]).map { $0[8] }
    }

    @discardableResult
    static func setAnalogMode(_ d: IOHIDDevice, _ analog: Bool) -> Bool {
        send(d, txn: txnDevice, cls: 0x00, cmd: 0x04, args: [analog ? 0x03 : 0x00, 0x00]) != nil
    }

    // MARK: Lighting (extended matrix, VARSTORE 0x01, backlight LED 0x05)

    @discardableResult
    static func setEffect(_ d: IOHIDDevice, _ effect: LightEffect, _ c: RGB) -> Bool {
        let args: [UInt8]
        switch effect {
        case .off: args = [0x01, 0x05, 0x00, 0x00, 0x00, 0x00]
        case .static, .wave, .reactive, .ripple, .glow: args = [0x01, 0x05, 0x01, 0x00, 0x00, 0x01, c.r, c.g, c.b]
        case .breathing: args = [0x01, 0x05, 0x02, 0x01, 0x00, 0x01, c.r, c.g, c.b]
        case .spectrum: args = [0x01, 0x05, 0x03, 0x00, 0x00, 0x00]
        }
        return send(d, txn: txnLighting, cls: 0x0F, cmd: 0x02, args: args) != nil
    }

    /// Per-key colours: 21 LEDs in one row, LED index N−1 = key N (PROTOCOL.md).
    @discardableResult
    static func setFrame(_ d: IOHIDDevice, _ colors: [RGB], show: Bool = true) -> Bool {
        let rgb = colors.prefix(21).flatMap { [$0.r, $0.g, $0.b] }
        let up = send(d, txn: txnLighting, cls: 0x0F, cmd: 0x03, args: [0x00, 0x00, 0x00, 0x00, UInt8(colors.count - 1)] + rgb) != nil
        // The custom-frame effect only needs switching on once; later frames just replace the colours.
        guard show else { return up }
        return up && send(d, txn: txnLighting, cls: 0x0F, cmd: 0x02, args: [0x00, 0x00, 0x08] + [UInt8](repeating: 0, count: 9)) != nil
    }

    @discardableResult
    static func setBrightness(_ d: IOHIDDevice, _ b: UInt8) -> Bool {
        send(d, txn: txnLighting, cls: 0x0F, cmd: 0x04, args: [0x01, 0x05, b]) != nil
    }
}

enum LightEffect: String, Codable, CaseIterable {
    case off, `static`, breathing, spectrum, wave, reactive, ripple, glow
    /// Drawn by the driver as per-key frames (the others run in the keypad).
    var isSoftware: Bool { [.wave, .reactive, .ripple, .glow].contains(self) }
}

struct RGB: Equatable {
    var r: UInt8, g: UInt8, b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }

    /// "#rrggbb" or "rrggbb"
    init?(hex s: String) {
        let h = s.hasPrefix("#") ? String(s.dropFirst()) : s
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        r = UInt8(v >> 16 & 0xFF); g = UInt8(v >> 8 & 0xFF); b = UInt8(v & 0xFF)
    }
}
