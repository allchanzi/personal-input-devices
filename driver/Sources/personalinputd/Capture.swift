import CoreGraphics
import Darwin
import Foundation

/// Records the next shortcut pressed on any keyboard (system-wide tap, no device filter) for the
/// app's shortcut editor, including the
/// ones macOS would otherwise act on (⌃←/→ Spaces, ⌘Space, ⌃Space …), which never reach a browser.
///
/// Only while a capture runs: an active CGEventTap at the HID level (where events enter the
/// WindowServer, before hotkeys are matched) swallows the first non-modifier keyDown and its keyUp;
/// modifiers pass through. Global hotkeys are also switched off for that time (as shortcut-recorder
/// libraries do), then restored. The tap is removed as soon as the capture ends. Events personalinputd
/// posts itself carry Output.eventMarker and are let through untouched.
final class ShortcutCapture {
    enum Outcome {
        case key(String)
        case cancelled
        case timeout
        case error(String, pressed: Bool)
    }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var done: ((Outcome) -> Void)?
    private var timer: Timer?
    /// Key whose keyDown was swallowed: its autorepeats and keyUp are swallowed too.
    private var swallowing: CGKeyCode?
    private var releaseTimer: Timer?

    var isActive: Bool { done != nil }

    /// Waits for one shortcut; `completion` runs exactly once on the main queue.
    func start(timeout: TimeInterval = 10, _ completion: @escaping (Outcome) -> Void) {
        finish(.cancelled)
        teardown()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: captureTapCallback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            completion(.error("cannot create a keyboard event tap — enable PersonalInputService under Privacy & Security → Accessibility and Input Monitoring", pressed: false))
            return
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        GlobalHotKeys.disable()
        done = completion
        timer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.finish(.timeout)
            self?.teardown()
        }
        debug("capture: waiting for a shortcut")
    }

    func cancel() {
        finish(.cancelled)
        teardown()
    }

    private func finish(_ o: Outcome) {
        timer?.invalidate()
        timer = nil
        guard let d = done else { return }
        done = nil
        d(o)
    }

    /// Removes the tap and restores global hotkeys. Safe to call repeatedly.
    private func teardown() {
        timer?.invalidate()
        timer = nil
        releaseTimer?.invalidate()
        releaseTimer = nil
        swallowing = nil
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
            if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
            CFMachPortInvalidate(t)
        }
        tap = nil
        source = nil
        GlobalHotKeys.restore()
    }

    /// Canonical key name per key code (the names the app's editor uses; all accepted by KeyCombo).
    static let names: [CGKeyCode: String] = {
        var canonical = "abcdefghijklmnopqrstuvwxyz".map(String.init) + "1234567890".map(String.init)
        canonical += ["left", "right", "up", "down", "home", "end", "pageup", "pagedown",
                      "space", "return", "tab", "escape", "backspace", "forward_delete",
                      "-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`", "help"]
        canonical += (1...20).map { "f\($0)" }
        var m: [CGKeyCode: String] = [:]
        for n in canonical { if let c = KeyCombo.keys[n], m[c] == nil { m[c] = n } }
        m[76] = "return"  // keypad enter
        return m
    }()

    static func spec(_ code: CGKeyCode, _ flags: CGEventFlags) -> String? {
        guard let key = names[code] else { return nil }
        let mods: [(String, CGEventFlags)] = [("cmd", .maskCommand), ("ctrl", .maskControl), ("alt", .maskAlternate), ("shift", .maskShift)]
        return (mods.filter { flags.contains($0.1) }.map(\.0) + [key]).joined(separator: "+")
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        case _ where event.getIntegerValueField(.eventSourceUserData) == Output.eventMarker:
            // personalinputd's own output (Tartarus / Logitech mappings): never captured, never swallowed.
            return pass
        case .keyDown:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if let s = swallowing { return code == s ? nil : pass }
            guard isActive else { return pass }
            swallowing = code
            if let spec = Self.spec(code, event.flags) {
                log("capture: \(spec)")
                finish(.key(spec))
            } else {
                finish(.error("key code \(code) is not supported — pick the key from the list", pressed: true))
            }
            // Normally ended by the keyUp; this only guards against a lost one.
            releaseTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in self?.teardown() }
            return nil
        case .keyUp:
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            guard let s = swallowing, s == code else { return pass }
            swallowing = nil
            // Not from inside the tap's own callback.
            DispatchQueue.main.async { [weak self] in if self?.isActive == false { self?.teardown() } }
            return nil
        default:
            return pass
        }
    }
}

private func captureTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                                _ info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    return Unmanaged<ShortcutCapture>.fromOpaque(info).takeUnretainedValue().handle(type, event)
}

// MARK: - Global hotkeys (private SkyLight API, looked up at run time)

private typealias CGSConnectionFn = @convention(c) () -> Int32
private typealias CGSSetModeFn = @convention(c) (Int32, Int32) -> Int32
private let cgsGlobalHotKeyEnable: Int32 = 0
private let cgsGlobalHotKeyDisable: Int32 = 1

/// Resolved once from the main thread; plain globals so the fatal-signal handler can use them.
private var cgsSetMode: CGSSetModeFn?
private var cgsConnection: Int32 = 0
private var hotKeysOff = false

/// Switches system-wide hotkeys (symbolic hotkeys such as ⌃← / ⌘Space, Carbon hotkeys) off during a
/// capture. The event tap alone should already keep them from firing; this is a second guard.
/// Restored on every exit path: end of capture, SIGTERM/SIGINT (shutdown), exit() and fatal signals.
enum GlobalHotKeys {
    private static var installed = false

    private static func setup() -> Bool {
        if installed { return cgsSetMode != nil }
        installed = true
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let conn = dlsym(rtldDefault, "CGSMainConnectionID"),
              let set = dlsym(rtldDefault, "CGSSetGlobalHotKeyOperatingMode") else {
            log("capture: CGSSetGlobalHotKeyOperatingMode unavailable — relying on the event tap alone")
            return false
        }
        cgsConnection = unsafeBitCast(conn, to: CGSConnectionFn.self)()
        cgsSetMode = unsafeBitCast(set, to: CGSSetModeFn.self)
        atexit { GlobalHotKeys.restore() }
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] {
            signal(sig) { s in
                if hotKeysOff, let set = cgsSetMode { _ = set(cgsConnection, cgsGlobalHotKeyEnable) }
                signal(s, SIG_DFL)
                raise(s)
            }
        }
        return true
    }

    static func disable() {
        guard setup(), let set = cgsSetMode, !hotKeysOff else { return }
        let err = set(cgsConnection, cgsGlobalHotKeyDisable)
        if err == 0 { hotKeysOff = true } else { log("capture: disabling global hotkeys failed (\(err))") }
    }

    static func restore() {
        guard hotKeysOff, let set = cgsSetMode else { return }
        hotKeysOff = false
        _ = set(cgsConnection, cgsGlobalHotKeyEnable)
    }
}
