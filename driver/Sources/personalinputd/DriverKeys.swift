import CoreGraphics
import Foundation

/// sofle-driver.yaml: Sofle "driver keys". The keyboard's firmware sends keycodes nothing else uses
/// (F13–F20, optionally with Shift); personalinputd catches them system-wide, swallows them and runs an
/// action, so what those keys do can change without reflashing. On other computers the keys just
/// send F13…F20.
///
///     keys:
///       f13: { use: mac_overview }
///       f14: { media: play }
///       shift+f13: "cmd+shift+4"
///
/// Position mappings need firmware with the position channel (zmk-position-reporter): the key is
/// bound to `&none` (sends nothing on any computer) and personalinputd acts on the physical position
/// reported over the channel. "13" = position 13 on any layer; "1:13" = position 13 when ZMK resolves
/// it on keymap layer 1 (the highest active layer that is not transparent there). "L:P" wins over "P".
///
///     positions:
///       "0:13": { use: mac_overview }
///       "52": { media: play }
struct DriverKeysConfig: Decodable {
    var keys: [String: Action] = [:]
    var positions: [String: Action] = [:]

    init() {}
    init(from d: Decoder) throws {
        enum K: String, CodingKey { case keys, positions }
        let c = try d.container(keyedBy: K.self)
        let raw = try c.decodeIfPresent([String: Action].self, forKey: .keys) ?? [:]
        for (k, v) in raw { keys[k.lowercased().replacingOccurrences(of: " ", with: "")] = v }
        for (k, v) in try c.decodeIfPresent([String: Action].self, forKey: .positions) ?? [:] {
            positions[Self.normalizePosition(k)] = v
        }
    }

    /// " 1 : 013 " → "1:13" (numbers without leading zeros); anything else is kept for validation to reject.
    static func normalizePosition(_ k: String) -> String {
        let parts = k.replacingOccurrences(of: " ", with: "").split(separator: ":", omittingEmptySubsequences: false)
        let nums = parts.map { Int($0) }
        guard (1...2).contains(parts.count), nums.allSatisfy({ $0 != nil }) else { return k }
        return nums.map { String($0!) }.joined(separator: ":")
    }

    /// Position keys: "P" (0–254) or "L:P" (layer 0–31).
    static func validPosition(_ k: String) -> Bool {
        let n = k.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        switch n.count {
        case 1: return n[0].map { (0...254).contains($0) } ?? false
        case 2: return (n[0].map { (0...31).contains($0) } ?? false) && (n[1].map { (0...254).contains($0) } ?? false)
        default: return false
        }
    }

    /// Function keys macOS delivers as key events. F21–F24 exist in HID (and ZMK) but macOS maps
    /// them to no key code, so they never reach an event tap.
    static let fkeys = (13...20).map { "f\($0)" }
    /// Valid slot names: "f13"…"f20" and "shift+f13"…"shift+f20".
    static let slots = fkeys + fkeys.map { "shift+\($0)" }
    /// Key code → function key name, for the slots above.
    static let codes: [CGKeyCode: String] = Dictionary(uniqueKeysWithValues: fkeys.map { (KeyCombo.keys[$0]!, $0) })
}

/// Active CGEventTap (HID level, before the system acts on the key) that swallows keyDown/keyUp of
/// configured driver keys and reports them as presses/releases. Everything else passes untouched,
/// including events personalinputd posts itself (Output.eventMarker). The tap only exists while at least
/// one key is configured.
///
/// Note: some macOS setups give F14/F15 a meaning (display brightness) and F13…F19 can be bound to
/// shortcuts; configured keys are swallowed before that happens. In secure input (password fields)
/// macOS hides key events from taps, so there the keys reach the app as plain F-keys.
final class DriverKeyTap {
    /// Slot name ("f13", "shift+f13") → action.
    private(set) var keys: [String: Action] = [:]
    /// Position mappings ("13", "1:13") → action; driven by SofleMonitor's position channel.
    private(set) var positions: [String: Action] = [:]
    /// Held position → the input it pressed ("sofle:pos1:13").
    private var positionsDown: [Int: String] = [:]
    var onPress: ((String, Action) -> Void)?
    var onRelease: ((String) -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Timer?
    /// Key code → slot whose keyDown was swallowed (its repeats and keyUp are swallowed too).
    private var down: [CGKeyCode: String] = [:]

    static func input(_ slot: String) -> String { "sofle:\(slot)" }
    /// The tap is installed (keys configured and permission granted).
    var listening: Bool { tap != nil }

    func update(_ c: DriverKeysConfig) {
        keys = c.keys
        if keys.isEmpty { remove() } else { install() }
        releasePositions()
        positions = c.positions
        if !positions.isEmpty { log("driver keys: positions \(positions.keys.sorted().joined(separator: ", "))") }
    }

    /// A physical key from the Sofle's position channel. `layer` is the keymap layer ZMK resolved the
    /// press on; the mapping for "layer:position" wins over the plain "position".
    func position(_ pos: Int, pressed: Bool, layer: Int?) {
        if pressed {
            guard positionsDown[pos] == nil else { return }
            let names = (layer.map { ["\($0):\(pos)"] } ?? []) + ["\(pos)"]
            guard let k = names.first(where: { positions[$0] != nil }), let a = positions[k] else { return }
            let input = "sofle:pos\(k)"
            positionsDown[pos] = input
            debug("driver keys: position \(k) down")
            onPress?(input, a)
        } else if let input = positionsDown.removeValue(forKey: pos) {
            debug("driver keys: \(input) up")
            onRelease?(input)
        }
    }

    private func releasePositions() {
        for input in positionsDown.values { onRelease?(input) }
        positionsDown.removeAll()
    }

    private func install() {
        guard tap == nil else { return }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: driverTapCallback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            if retry == nil {
                log("driver keys: cannot create the keyboard event tap — enable PersonalInputService under Privacy & Security → Accessibility and Input Monitoring; retrying")
                retry = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.install() }
            }
            return
        }
        retry?.invalidate()
        retry = nil
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        log("driver keys: listening for \(keys.keys.sorted().joined(separator: ", "))")
    }

    func remove() {
        retry?.invalidate()
        retry = nil
        for slot in down.values { onRelease?(Self.input(slot)) }
        down.removeAll()
        releasePositions()
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        CFMachPortInvalidate(t)
        tap = nil
        source = nil
        log("driver keys: off (none configured)")
    }

    /// The configured slot for a key code + modifiers: an exact "shift+f13" first, else plain "f13".
    private func slot(_ code: CGKeyCode, _ flags: CGEventFlags) -> String? {
        guard let f = DriverKeysConfig.codes[code] else { return nil }
        if flags.contains(.maskShift), keys["shift+\(f)"] != nil { return "shift+\(f)" }
        return keys[f] != nil ? f : nil
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            debug("driver keys: tap re-enabled")
            return pass
        case _ where event.getIntegerValueField(.eventSourceUserData) == Output.eventMarker:
            return pass
        case .keyDown:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if down[code] != nil { return nil }  // autorepeat of a held driver key
            guard let s = slot(code, event.flags), let a = keys[s] else { return pass }
            down[code] = s
            debug("driver keys: \(s) down")
            // Act outside the tap callback, which must return quickly.
            DispatchQueue.main.async { [weak self] in self?.onPress?(Self.input(s), a) }
            return nil
        case .keyUp:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            guard let s = down.removeValue(forKey: code) else { return pass }
            debug("driver keys: \(s) up")
            DispatchQueue.main.async { [weak self] in self?.onRelease?(Self.input(s)) }
            return nil
        default:
            return pass
        }
    }
}

private func driverTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                               _ info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    return Unmanaged<DriverKeyTap>.fromOpaque(info).takeUnretainedValue().handle(type, event)
}
