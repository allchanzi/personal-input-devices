import AppKit
import CoreGraphics
import Foundation

/// "cmd+shift+4", "space", "shift" (modifier only).
struct KeyCombo {
    var keyCode: CGKeyCode?
    var flags: CGEventFlags

    static let modifiers: [String: (CGEventFlags, CGKeyCode)] = [
        "cmd": (.maskCommand, 55), "command": (.maskCommand, 55),
        "shift": (.maskShift, 56),
        "alt": (.maskAlternate, 58), "option": (.maskAlternate, 58), "opt": (.maskAlternate, 58),
        "ctrl": (.maskControl, 59), "control": (.maskControl, 59),
        "fn": (.maskSecondaryFn, 63),
    ]

    static let keys: [String: CGKeyCode] = {
        var k: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "equal": 24, "9": 25, "7": 26,
            "-": 27, "minus": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "quote": 39, "k": 40, ";": 41, "semicolon": 41,
            "\\": 42, "backslash": 42, ",": 43, "comma": 43, "/": 44, "slash": 44, "n": 45, "m": 46,
            ".": 47, "period": 47, "tab": 48, "space": 49, "`": 50, "grave": 50,
            "backspace": 51, "delete": 51, "escape": 53, "esc": 53, "capslock": 57,
            "forward_delete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "help": 114,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let fkeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (i, code) in fkeys.enumerated() { k["f\(i + 1)"] = code }
        return k
    }()

    init?(_ spec: String) {
        flags = []
        keyCode = nil
        let parts = spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        for (i, p) in parts.enumerated() {
            if let (flag, code) = Self.modifiers[p] {
                flags.insert(flag)
                // A lone modifier ("shift") is a held modifier key.
                if parts.count == 1 { keyCode = code }
            } else if i == parts.count - 1, let code = Self.keys[p] {
                keyCode = code
            } else {
                return nil
            }
        }
        if keyCode == nil { return nil }
    }

    var isModifierOnly: Bool { Self.modifiers.values.contains { $0.1 == keyCode } }
}

/// Synthesises keyboard, media and mouse events (needs the "post events" permission).
final class Output {
    private let source: CGEventSource? = {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.userData = Output.eventMarker
        return s
    }()
    /// Stamped into .eventSourceUserData of every event posted here, so ShortcutCapture can tell
    /// personalinputd's own output from real key presses.
    static let eventMarker: Int64 = 0x7461_7274_6172_7573  // "tartarus"
    /// Modifiers currently held by modifier-only actions (e.g. thumb = alt).
    private var heldModifiers: [CGEventFlags.RawValue: Int] = [:]

    static let mediaKeys: [String: Int32] = [
        "volume_up": 0, "volume_down": 1, "brightness_up": 2, "brightness_down": 3,
        "mute": 7, "play": 16, "next": 17, "previous": 18,
    ]

    static func ensurePermission() -> Bool {
        if CGPreflightPostEventAccess() { return true }
        _ = CGRequestPostEventAccess()
        return false
    }

    private var currentFlags: CGEventFlags {
        heldModifiers.reduce(into: CGEventFlags()) { acc, kv in if kv.value > 0 { acc.insert(CGEventFlags(rawValue: kv.key)) } }
    }

    func keyDown(_ c: KeyCombo, autorepeat: Bool = false) {
        guard let code = c.keyCode else { return }
        if c.isModifierOnly {
            heldModifiers[c.flags.rawValue, default: 0] += 1
            postFlagsChanged(code)
            return
        }
        post(code, down: true, flags: currentFlags.union(c.flags), autorepeat: autorepeat)
    }

    func keyUp(_ c: KeyCombo) {
        guard let code = c.keyCode else { return }
        if c.isModifierOnly {
            heldModifiers[c.flags.rawValue, default: 1] -= 1
            postFlagsChanged(code)
            return
        }
        post(code, down: false, flags: currentFlags.union(c.flags), autorepeat: false)
    }

    func tap(_ c: KeyCombo) { keyDown(c); keyUp(c) }

    /// Flags a real keyboard sets on its own for these keys. macOS matches symbolic hotkeys (Mission
    /// Control's ⌃← "Move left a space", ⌃↑ …) against them, so a synthetic ⌃← without fn+numpad
    /// reaches apps but never switches Spaces.
    static func implicitFlags(_ code: CGKeyCode) -> CGEventFlags {
        switch code {
        case 123...126: return [.maskSecondaryFn, .maskNumericPad]       // arrows
        case 114, 115, 116, 117, 119, 121: return .maskSecondaryFn         // help, home, pgup, fwd-del, end, pgdn
        default: return []
        }
    }

    private func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, autorepeat: Bool) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.setIntegerValueField(.eventSourceUserData, value: Self.eventMarker)
        e.flags = flags.union(Self.implicitFlags(code))
        if autorepeat { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        e.post(tap: .cghidEventTap)
    }

    private func postFlagsChanged(_ code: CGKeyCode) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) else { return }
        e.type = .flagsChanged
        e.flags = currentFlags
        e.post(tap: .cghidEventTap)
    }

    func releaseAllModifiers() {
        let held = heldModifiers.filter { $0.value > 0 }
        heldModifiers.removeAll()
        for (flag, _) in held {
            if let code = KeyCombo.modifiers.values.first(where: { $0.0.rawValue == flag })?.1 { postFlagsChanged(code) }
        }
    }

    func type(_ text: String) {
        let units = Array(text.utf16)
        for chunk in stride(from: 0, to: units.count, by: 20) {
            let slice = Array(units[chunk..<min(chunk + 20, units.count)])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: slice)
                e.post(tap: .cghidEventTap)
            }
        }
    }

    func media(_ name: String) {
        guard let key = Self.mediaKeys[name] else { return }
        for down in [true, false] {
            let flags: Int = down ? 0xA00 : 0xB00
            let ev = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                data1: Int((key << 16) | Int32(flags)), data2: -1)
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    func mouse(_ button: String, down: Bool) {
        let loc = CGEvent(source: nil)?.location ?? .zero
        let (type, btn): (CGEventType, CGMouseButton)
        switch button {
        case "left": (type, btn) = (down ? .leftMouseDown : .leftMouseUp, .left)
        case "right": (type, btn) = (down ? .rightMouseDown : .rightMouseUp, .right)
        default: (type, btn) = (down ? .otherMouseDown : .otherMouseUp, .center)
        }
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: loc, mouseButton: btn)?
            .post(tap: .cghidEventTap)
    }

    func scroll(_ lines: Int) {
        CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: Int32(lines), wheel2: 0, wheel3: 0)?
            .post(tap: .cghidEventTap)
    }
}
