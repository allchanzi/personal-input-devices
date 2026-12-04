import Foundation
import IOKit.hid

/// Passive monitor for the Sofle (ZMK) keyboard, so the app can show which keys are held.
///
/// The keyboard is matched like ZMK identifies itself: USB VID/PID 0x1D50:0x615E (ZMK's defaults,
/// also its Bluetooth DIS PnP ID) or the product name "Sofle" (CONFIG_ZMK_KEYBOARD_NAME, which is the
/// USB product string and the Bluetooth device name). Over Bluetooth macOS exposes the same HID device
/// (transport "Bluetooth Low Energy"), so both transports work the same way.
///
/// The devices are opened without seizing and only element values are read: input reaches macOS
/// untouched, and DriverKeyTap (a CGEvent tap) still sees and swallows its F13… keys. Since HID sees
/// the keys before that tap, held F13… keys are reported here too.
///
/// What is reported are HID usages, not physical positions: keyboard page 0x07 (incl. modifiers
/// 0xE0–0xE7) and consumer page 0x0C (media), as "07:04", "07:e1", "0c:e9".
///
/// Position channel: firmware with zmk-position-reporter (left half, via zzeneg/zmk-raw-hid) adds a
/// vendor raw HID interface (usage page 0xFF60, usage 0x61) next to the keyboard, over USB and BLE. It
/// reports physical key positions, the layer ZMK resolved them on, encoder ticks and the active layers
/// (protocol: zmk-position-reporter/src/position_reporter.c). It is opened the same passive way; the
/// positions feed DriverKeyTap's position mappings (keys bound to &none in firmware).
final class SofleMonitor {
    static let vendorID = 0x1D50
    static let productID = 0x615E
    static let productName = "Sofle"
    static let channelUsagePage = 0xFF60
    static let channelUsage = 0x61

    /// A physical key on the channel: position, pressed, and the keymap layer (index) ZMK resolved the
    /// press on (nil on release, or when the firmware did not say).
    var onPosition: ((Int, Bool, Int?) -> Void)?

    /// One raw HID channel device (USB and Bluetooth can both be open at once).
    private final class Channel {
        let transport: String
        let input: UnsafeMutablePointer<UInt8>
        let inputSize: Int
        let output: UnsafeMutablePointer<UInt8>
        let outputSize: Int
        /// A valid report arrived (the firmware speaks the protocol).
        var alive = false
        var version = 0
        var held = Set<Int>()
        var layers: UInt32 = 0
        var keyCount = 0
        var encoders: [Int] = []
        var helloTimer: Timer?
        init(transport: String, inputSize: Int, outputSize: Int) {
            self.transport = transport
            self.inputSize = inputSize
            self.outputSize = outputSize
            input = .allocate(capacity: inputSize)
            output = .allocate(capacity: outputSize)
            output.initialize(repeating: 0, count: outputSize)
        }
        deinit { input.deallocate(); output.deallocate() }
    }
    private var channels: [IOHIDDevice: Channel] = [:]
    /// The channel that reported last (its layer state is the one shown).
    private var lastChannel: IOHIDDevice?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    /// Matched devices → transport ("usb" / "bluetooth").
    private var devices: [IOHIDDevice: String] = [:]
    /// Held usages per device, in press order ((page << 16) | usage).
    private var held: [IOHIDDevice: [UInt32]] = [:]
    /// The device that sent input last (its transport is the one reported).
    private var lastActive: IOHIDDevice?

    func start() {
        IOHIDManagerSetDeviceMatchingMultiple(manager, [
            [kIOHIDVendorIDKey: Self.vendorID, kIOHIDProductIDKey: Self.productID],
            [kIOHIDProductKey: Self.productName],
        ] as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, dev in
            Unmanaged<SofleMonitor>.fromOpaque(ctx!).takeUnretainedValue().attached(dev)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, dev in
            Unmanaged<SofleMonitor>.fromOpaque(ctx!).takeUnretainedValue().removed(dev)
        }, ctx)
        IOHIDManagerRegisterInputValueCallback(manager, { ctx, _, _, value in
            Unmanaged<SofleMonitor>.fromOpaque(ctx!).takeUnretainedValue().input(value)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        // Never seize: the keyboard must keep typing normally.
        let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess { log("sofle: cannot monitor the keyboard: \(ioErr(r))") }
    }

    private func prop(_ d: IOHIDDevice, _ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }

    private func attached(_ dev: IOHIDDevice) {
        guard devices[dev] == nil else { return }
        // The manager's matching dictionaries proved too loose (it also reported the built-in keyboard
        // and a headset), so check the identity here as well.
        let vid0 = prop(dev, kIOHIDVendorIDKey) as? Int ?? 0, pid0 = prop(dev, kIOHIDProductIDKey) as? Int ?? 0
        guard (vid0 == Self.vendorID && pid0 == Self.productID) || (prop(dev, kIOHIDProductKey) as? String) == Self.productName else { return }
        let t = (prop(dev, kIOHIDTransportKey) as? String ?? "").lowercased()
        let transport = t.contains("bluetooth") ? "bluetooth" : t.contains("usb") ? "usb" : (t.isEmpty ? "unknown" : t)
        if isChannel(dev) {
            attachChannel(dev, transport)
            // A separate vendor interface (USB, and BLE as macOS presents it) carries no keys; only if
            // macOS merged it with the keyboard is the device monitored for usages too.
            guard hasUsage(dev, page: 0x01, usage: 0x06) else { return }
        }
        devices[dev] = transport
        held[dev] = []
        let name = prop(dev, kIOHIDProductKey) as? String ?? "?"
        let vid = prop(dev, kIOHIDVendorIDKey) as? Int ?? 0, pid = prop(dev, kIOHIDProductIDKey) as? Int ?? 0
        log(String(format: "sofle: monitoring \"%@\" %04x:%04x over %@", name, vid, pid, transport))
    }

    private func removed(_ dev: IOHIDDevice) {
        removeChannel(dev)
        guard let t = devices.removeValue(forKey: dev) else { return }
        held[dev] = nil
        if lastActive == dev { lastActive = nil }
        log("sofle: \(t) connection gone")
    }

    private func input(_ value: IOHIDValue) {
        let el = IOHIDValueGetElement(value)
        let dev = IOHIDElementGetDevice(el)
        guard devices[dev] != nil else { return }
        let page = IOHIDElementGetUsagePage(el), usage = IOHIDElementGetUsage(el)
        switch page {
        case 0x07: guard (0x04...0xE7).contains(usage) else { return } // skip "no event"/rollover entries
        case 0x0C: guard usage > 0 && usage < 0xFFFF else { return }
        default: return
        }
        let code = (page << 16) | usage
        var list = held[dev] ?? []
        let down = IOHIDValueGetIntegerValue(value) != 0
        if down {
            if !list.contains(code) { list.append(code) }
        } else {
            list.removeAll { $0 == code }
        }
        held[dev] = list
        lastActive = dev
    }

    // MARK: position channel

    private func hasUsage(_ dev: IOHIDDevice, page: Int, usage: Int) -> Bool {
        if prop(dev, kIOHIDPrimaryUsagePageKey) as? Int == page, prop(dev, kIOHIDPrimaryUsageKey) as? Int == usage { return true }
        let pairs = prop(dev, kIOHIDDeviceUsagePairsKey) as? [[String: Any]] ?? []
        return pairs.contains { $0[kIOHIDDeviceUsagePageKey] as? Int == page && $0[kIOHIDDeviceUsageKey] as? Int == usage }
    }

    private func isChannel(_ dev: IOHIDDevice) -> Bool { hasUsage(dev, page: Self.channelUsagePage, usage: Self.channelUsage) }

    private func attachChannel(_ dev: IOHIDDevice, _ transport: String) {
        guard channels[dev] == nil else { return }
        let inSize = max(prop(dev, kIOHIDMaxInputReportSizeKey) as? Int ?? 0, 64)
        let outSize = max(prop(dev, kIOHIDMaxOutputReportSizeKey) as? Int ?? 0, 1)
        let ch = Channel(transport: transport, inputSize: inSize, outputSize: outSize)
        channels[dev] = ch
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(dev, ch.input, inSize, { ctx, result, sender, _, reportID, report, length in
            // The channel has no report IDs; anything with one is a keyboard report of a merged device.
            guard result == kIOReturnSuccess, reportID == 0, let ctx, let sender else { return }
            let dev = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            Unmanaged<SofleMonitor>.fromOpaque(ctx).takeUnretainedValue()
                .channelReport(dev, UnsafeBufferPointer(start: report, count: length))
        }, ctx)
        log("sofle: position channel found over \(transport)")
        // Ask for the current state (layers, held keys); retry until the firmware answers.
        var tries = 0
        ch.helloTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self, weak ch] t in
            guard let self, let ch, !ch.alive, tries < 5 else { t.invalidate(); return }
            tries += 1
            self.requestHello(dev, ch)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak ch] in
            if let self, let ch, !ch.alive { self.requestHello(dev, ch) }
        }
    }

    private func requestHello(_ dev: IOHIDDevice, _ ch: Channel) {
        ch.output.update(repeating: 0, count: ch.outputSize)
        ch.output[0] = 0x03
        // Asynchronous: over Bluetooth a synchronous write would block the run loop.
        let r = IOHIDDeviceSetReportWithCallback(dev, kIOHIDReportTypeOutput, 0, ch.output, ch.outputSize, 2, { _, result, _, _, _, _, _ in
            if result != kIOReturnSuccess { debug("sofle: channel hello request failed: \(ioErr(result))") }
        }, nil)
        if r != kIOReturnSuccess { debug("sofle: channel hello request failed: \(ioErr(r))") }
    }

    private func removeChannel(_ dev: IOHIDDevice) {
        guard let ch = channels.removeValue(forKey: dev) else { return }
        ch.helloTimer?.invalidate()
        IOHIDDeviceRegisterInputReportCallback(dev, ch.input, ch.inputSize, nil, nil)
        if lastChannel == dev { lastChannel = nil }
        // Keys only this channel held are released.
        for p in ch.held.sorted() where !heldPositions.contains(p) { onPosition?(p, false, nil) }
        log("sofle: position channel over \(ch.transport) gone")
    }

    /// Positions held on any channel (the keyboard sends the same reports to USB and Bluetooth).
    private var heldPositions: Set<Int> { channels.values.reduce(into: Set<Int>()) { $0.formUnion($1.held) } }

    private func setHeld(_ ch: Channel, _ pos: Int, _ down: Bool, layer: Int?) {
        let before = heldPositions.contains(pos)
        if down { ch.held.insert(pos) } else { ch.held.remove(pos) }
        let after = heldPositions.contains(pos)
        if before != after { onPosition?(pos, after, after ? layer : nil) }
    }

    private static func le32(_ b: UnsafeBufferPointer<UInt8>, _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[at + $1]) << (8 * $1) }
    }

    /// Highest set bit of a layer bitmap (the default layer 0 when none is set).
    private static func highest(_ layers: UInt32) -> Int { layers == 0 ? 0 : 31 - layers.leadingZeroBitCount }

    private func channelReport(_ dev: IOHIDDevice, _ b: UnsafeBufferPointer<UInt8>) {
        guard let ch = channels[dev], b.count >= 9 else { return }
        switch b[0] {
        case 0x01: // key: position, pressed, source, layers, resolved layer
            let layers = Self.le32(b, 4)
            ch.layers = layers
            let resolved = b[8] == 0xFF ? Self.highest(layers) : Int(b[8])
            setHeld(ch, Int(b[1]), b[2] != 0, layer: resolved)
        case 0x02: // layers: highest, bitmap
            ch.layers = Self.le32(b, 2)
        case 0x03: // hello: version, key count, layer count, sensor count, layers, highest, held bitmap
            guard b[1] >= 1 else { return }
            if !ch.alive || ch.version != Int(b[1]) {
                log("sofle: position channel over \(ch.transport): protocol v\(b[1]), \(b[2]) keys, \(b[3]) layers, \(b[4]) encoders")
            }
            ch.version = Int(b[1])
            ch.keyCount = Int(b[2])
            if ch.encoders.count != Int(b[4]) { ch.encoders = Array(repeating: 0, count: Int(b[4])) }
            ch.layers = Self.le32(b, 5)
            var now = Set<Int>()
            for p in 0..<min(ch.keyCount, (b.count - 10) * 8) where b[10 + p / 8] & (1 << (p % 8)) != 0 { now.insert(p) }
            // Releases we missed are passed on; keys already down when we connected are not pressed.
            for p in ch.held.subtracting(now).sorted() { setHeld(ch, p, false, layer: nil) }
            ch.held.formUnion(now)
        case 0x04: // encoder tick: sensor index, direction
            let i = Int(b[1]), dir = Int(Int8(bitPattern: b[2]))
            if i >= ch.encoders.count { ch.encoders += Array(repeating: 0, count: i + 1 - ch.encoders.count) }
            ch.encoders[i] += dir
            ch.layers = Self.le32(b, 4)
        default:
            return
        }
        ch.alive = true
        lastChannel = dev
    }

    /// {"connected": Bool, "transport": "usb"|"bluetooth"|null, "transports": [...], "held": ["07:04", …],
    ///  "channel": Bool, "positions": [Int], "layers": [Int], "encoders": [Int]}
    func snapshot() -> [String: Any] {
        var codes: [UInt32] = []
        for d in devices.keys.sorted(by: { (devices[$0] ?? "") > (devices[$1] ?? "") }) {
            for c in held[d] ?? [] where !codes.contains(c) { codes.append(c) }
        }
        let active = lastActive.flatMap { devices[$0] } ?? (devices.values.contains("usb") ? "usb" : devices.values.first)
        return [
            "connected": !devices.isEmpty,
            "transport": active ?? NSNull(),
            "transports": Array(Set(devices.values)).sorted(),
            "held": codes.map { String(format: "%02x:%02x", $0 >> 16, $0 & 0xFFFF) },
            "channel": channel != nil,
            "positions": heldPositions.sorted(),
            "layers": (0..<32).filter { (channel?.layers ?? 0) & (1 << $0) != 0 },
            "encoders": channel?.encoders ?? [],
        ]
    }

    /// The live channel to show: the one that reported last, else any that answered.
    private var channel: Channel? {
        if let d = lastChannel, let c = channels[d], c.alive { return c }
        return channels.values.first { $0.alive }
    }
}
