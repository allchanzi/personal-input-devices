import Foundation
import IOKit.hid

/// logitech/config.yaml: per-device settings, matched by the device name (e.g. "MX Master 3S").
struct LogitechConfig: Decodable {
    var devices: [String: LogiDeviceSettings] = [:]

    init() {}
    init(from d: Decoder) throws {
        enum K: String, CodingKey { case devices }
        devices = try d.container(keyedBy: K.self).decodeIfPresent([String: LogiDeviceSettings].self, forKey: .devices) ?? [:]
    }
}

struct LogiDeviceSettings: Decodable {
    /// Follow the driver's active layer (layer overrides below apply); false = fixed settings.
    var syncLayers = false
    var profile = LogiProfile()
    var layers: [String: LogiProfile] = [:]

    init(from d: Decoder) throws {
        enum K: String, CodingKey { case sync_layers, layers }
        let c = try d.container(keyedBy: K.self)
        syncLayers = try c.decodeIfPresent(Bool.self, forKey: .sync_layers) ?? false
        layers = try c.decodeIfPresent([String: LogiProfile].self, forKey: .layers) ?? [:]
        profile = try LogiProfile(from: d)
    }
}

/// Settings that a layer can override; nil = inherit / leave the device alone.
struct LogiProfile: Decodable {
    var dpi: Int?
    var smartshift: Int?          // 0 = free spin, 255 = always ratchet, else threshold
    var invertScroll: Bool?
    var invertThumbwheel: Bool?
    var buttons: [String: Action] = [:]

    init() {}
    init(from d: Decoder) throws {
        enum K: String, CodingKey { case dpi, smartshift, invert_scroll, invert_thumbwheel, buttons }
        let c = try d.container(keyedBy: K.self)
        dpi = try c.decodeIfPresent(Int.self, forKey: .dpi)
        smartshift = try c.decodeIfPresent(Int.self, forKey: .smartshift)
        invertScroll = try c.decodeIfPresent(Bool.self, forKey: .invert_scroll)
        invertThumbwheel = try c.decodeIfPresent(Bool.self, forKey: .invert_thumbwheel)
        buttons = try c.decodeIfPresent([String: Action].self, forKey: .buttons) ?? [:]
    }

    /// `other` on top of self.
    func overlaid(by other: LogiProfile) -> LogiProfile {
        var p = self
        p.dpi = other.dpi ?? dpi
        p.smartshift = other.smartshift ?? smartshift
        p.invertScroll = other.invertScroll ?? invertScroll
        p.invertThumbwheel = other.invertThumbwheel ?? invertThumbwheel
        p.buttons.merge(other.buttons) { _, new in new }
        return p
    }
}

/// Finds Logitech devices (Bluetooth and behind Bolt/Unifying receivers), applies their settings
/// for the active layer and turns diverted buttons into engine actions.
final class LogitechManager {
    var config = LogitechConfig()
    /// Active layer stack from the engine (base first).
    var layerStack: () -> [String] = { [] }
    var onPress: ((String, Action) -> Void)?
    var onRelease: ((String) -> Void)?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var transports: [IOHIDDevice: HIDPPTransport] = [:]
    /// Ready devices, keyed by "<transport name>#<index>"; touched on the main thread only.
    private var devices: [String: HIDPPDevice] = [:]
    private var held: [String: Set<UInt16>] = [:]
    /// Thumb wheel rotation not yet turned into a step, per device.
    private var thumbAcc: [String: Int] = [:]
    static let thumbUp = "thumb_wheel_up", thumbDown = "thumb_wheel_down"
    /// Devices seen but not controllable, with the reason (shown in the app).
    private var unavailable: [String: String] = [:]

    func start() {
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, dev in
            Unmanaged<LogitechManager>.fromOpaque(ctx!).takeUnretainedValue().attached(dev)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, dev in
            Unmanaged<LogitechManager>.fromOpaque(ctx!).takeUnretainedValue().removed(dev)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        // Battery/DPI refresh for the app.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            for d in self?.devices.values ?? [:].values { d.transport.perform { d.readStatus() } }
        }
        // Diverted buttons can be taken back behind our back (Logi Options+ starting or quitting,
        // the device resetting its settings): check them and re-apply the device if one was lost.
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.reassertDiversion() }
    }

    private func reassertDiversion() {
        for d in devices.values {
            guard let (_, p) = settings(for: d) else { continue }
            let wanted = d.divertable.filter { p.buttons[logitechControlName($0)] != nil }
            guard !wanted.isEmpty else { continue }
            d.transport.perform { [weak self] in
                guard let lost = wanted.first(where: { d.isDiverted($0) == false }) else { return }
                log("logitech: \(d.name): \(logitechControlName(lost)) is no longer diverted (another app?) — re-applying")
                DispatchQueue.main.async { self?.apply(d) }
            }
        }
    }

    private func prop(_ d: IOHIDDevice, _ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }

    private func attached(_ dev: IOHIDDevice) {
        let name = prop(dev, kIOHIDProductKey) as? String ?? "Logitech"
        let maxOut = prop(dev, kIOHIDMaxOutputReportSizeKey) as? Int ?? 0
        let page = prop(dev, kIOHIDPrimaryUsagePageKey) as? Int ?? 0
        let transport = prop(dev, kIOHIDTransportKey) as? String ?? ""
        let isReceiver = transport == "USB" && page >= 0xFF00
        // Bluetooth devices carry HID++ in their only interface; receivers in the vendor one.
        guard maxOut >= 7, isReceiver || transport.hasPrefix("Bluetooth"), transports[dev] == nil else { return }
        guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            log("logitech: cannot open \(name)")
            return
        }
        let isKeyboard = (prop(dev, kIOHIDPrimaryUsageKey) as? Int) == 6 && page == 1
        let t = HIDPPTransport(device: dev, name: name, isReceiver: isReceiver)
        t.isBluetoothKeyboard = isKeyboard && !isReceiver
        transports[dev] = t
        t.onNotification = { [weak self, weak t] r in
            guard let self, let t else { return }
            self.notification(t, r)
        }
        t.perform { [weak self] in
            if isReceiver {
                // Ask the receiver to announce its connected devices (0x41 notifications).
                t.receiverWrite(register: 0x02, [0x02])
            } else {
                self?.setUp(t, index: 0xFF)
            }
        }
    }

    private func removed(_ dev: IOHIDDevice) {
        guard let t = transports.removeValue(forKey: dev) else { return }
        unavailable[t.name] = nil
        for (key, d) in devices where d.transport === t { forget(key) }
        t.stop()
    }

    private func key(_ t: HIDPPTransport, _ i: UInt8) -> String { "\(t.name)#\(i)" }

    private func forget(_ key: String) {
        guard let d = devices.removeValue(forKey: key) else { return }
        for cid in held.removeValue(forKey: key) ?? [] { onRelease?(inputId(d, cid)) }
        log("logitech: \(d.name) disconnected")
    }

    /// Runs on the transport thread.
    private func setUp(_ t: HIDPPTransport, index: UInt8) {
        let d = HIDPPDevice(transport: t, index: index)
        guard d.discover() else {
            if t.isBluetoothKeyboard {
                let why = "macOS does not let apps send commands to Bluetooth keyboards — connect it through a Logi Bolt receiver to configure it here"
                log("logitech: \(t.name): \(why)")
                DispatchQueue.main.async { self.unavailable[t.name] = why }
            } else {
                debug("logitech: \(t.name) #\(index) did not answer")
            }
            return
        }
        DispatchQueue.main.async { [self] in
            devices[key(t, index)] = d
            log("logitech: \(d.name) connected (\(index == 0xFF ? "Bluetooth" : "receiver #\(index)"), battery \(d.battery.map { "\($0) %" } ?? "?"))")
            apply(d)
        }
    }

    /// Runs on the transport thread.
    private func notification(_ t: HIDPPTransport, _ r: [UInt8]) {
        // Receiver: device (dis)connected.
        if t.isReceiver, r[0] == 0x10, r[2] == 0x41 {
            let idx = r[1], linked = r[4] & 0x40 == 0
            DispatchQueue.main.async { [self] in forget(key(t, idx)) }
            if linked { setUp(t, index: idx) }
            return
        }
        guard r[0] == 0x11, r.count >= 12 else { return }
        let idx = r[1]
        DispatchQueue.main.async { [self] in
            guard let d = devices[key(t, idx)] else { return }
            if let fi = d.features[HIDPPDevice.reprog], r[2] == fi, r[3] >> 4 == 0 {
                // Diverted buttons: up to 4 control ids currently held.
                var now = Set<UInt16>()
                for i in stride(from: 4, to: 12, by: 2) {
                    let cid = UInt16(r[i]) << 8 | UInt16(r[i + 1])
                    if cid != 0 { now.insert(cid) }
                }
                buttons(d, key(t, idx), now)
            } else if let fi = d.features[HIDPPDevice.thumbwheel], r[2] == fi, r[3] >> 4 == 0 {
                // Diverted thumb wheel: signed rotation in [4…5]; one action per ~1/8 turn.
                let rot = Int(Int16(bitPattern: UInt16(r[4]) << 8 | UInt16(r[5])))
                let k = key(t, idx)
                var acc = (thumbAcc[k] ?? 0) + rot
                let step = 15
                while abs(acc) >= step {
                    let name = acc > 0 ? Self.thumbUp : Self.thumbDown
                    if let a = settings(for: d)?.1.buttons[name] {
                        let id = "logi:\(d.name):\(name)"
                        onPress?(id, a)
                        onRelease?(id)
                    }
                    acc -= acc > 0 ? step : -step
                }
                thumbAcc[k] = acc
            }
        }
    }

    // MARK: settings and buttons (main thread)

    private func settings(for d: HIDPPDevice) -> (LogiDeviceSettings, LogiProfile)? {
        guard let s = config.devices[d.name] else { return nil }
        var p = d.original.overlaid(by: s.profile)
        if s.syncLayers { for l in layerStack() { if let o = s.layers[l] { p = p.overlaid(by: o) } } }
        return (s, p)
    }

    private func inputId(_ d: HIDPPDevice, _ cid: UInt16) -> String { "logi:\(d.name):\(logitechControlName(cid))" }

    private func buttons(_ d: HIDPPDevice, _ key: String, _ now: Set<UInt16>) {
        let before = held[key] ?? []
        held[key] = now
        let profile = settings(for: d)?.1
        for cid in before.subtracting(now) { onRelease?(inputId(d, cid)) }
        for cid in now.subtracting(before) {
            if let a = profile?.buttons[logitechControlName(cid)] { onPress?(inputId(d, cid), a) }
        }
    }

    private func apply(_ d: HIDPPDevice) {
        guard let (_, p) = settings(for: d) else { return }
        let divert = Set(d.divertable.filter { p.buttons[logitechControlName($0)] != nil })
        let all = d.divertable
        d.transport.perform {
            for cid in all { d.setDiverted(cid, divert.contains(cid)) }
            if let v = p.dpi, d.features[HIDPPDevice.dpiFeature] != nil { d.setDPI(v) }
            if let v = p.smartshift { d.setSmartShift(v) }
            if let v = p.invertScroll { d.setScrollInvert(v) }
            let divertThumb = p.buttons[Self.thumbUp] != nil || p.buttons[Self.thumbDown] != nil
            if d.features[HIDPPDevice.thumbwheel] != nil, divertThumb || p.invertThumbwheel != nil {
                d.setThumbwheel(divert: divertThumb, invert: p.invertThumbwheel ?? false)
            }
        }
    }

    /// Re-applies every device (config reload, layer change).
    func applyAll(onlySynced: Bool = false) {
        for d in devices.values where !onlySynced || (config.devices[d.name]?.syncLayers ?? false) { apply(d) }
    }

    /// Gives every diverted button back to the device (on exit).
    func restoreAll() {
        let group = DispatchGroup()
        for d in devices.values {
            group.enter()
            d.transport.perform {
                for cid in d.divertable { d.setDiverted(cid, false) }
                if d.features[HIDPPDevice.thumbwheel] != nil { d.setThumbwheel(divert: false, invert: d.original.invertThumbwheel ?? false) }
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 1.5)
    }

    func snapshot() -> [[String: Any]] {
        unavailable.sorted { $0.key < $1.key }.map { ["name": $0.key, "error": $0.value, "controls": [String](), "features": [String]()] as [String: Any] }
        + devices.values.sorted { $0.name < $1.name }.map { d in
            var s: [String: Any] = [
                "name": d.name, "via": d.index == 0xFF ? "bluetooth" : "receiver",
                "controls": d.divertable.map(logitechControlName)
                    + (d.features[HIDPPDevice.thumbwheel] != nil ? [Self.thumbUp, Self.thumbDown] : []),
                "fixed": d.controls.filter { $0.flags & 0x20 == 0 && $0.flags & 0x80 == 0 }.map { logitechControlName($0.cid) },
                "features": d.features.keys.sorted().map { String(format: "%04x", $0) },
                "configured": config.devices[d.name] != nil,
            ]
            if let b = d.battery { s["battery"] = b }
            if let v = d.dpi { s["dpi"] = v }
            if let r = d.dpiRange { s["dpi_range"] = [r.min, r.max] }
            return s
        }
    }
}
