import Foundation
import IOKit.hid

/// Backlight state: a base look (config, preview or Home Assistant), the active layer's colour and
/// per-key colours on top. Hardware effects (static, breathing, spectrum) run in the keypad;
/// software effects (wave, reactive, ripple, glow) are drawn here as per-key frames at ~30 fps.
/// Device I/O runs on a serial queue so it never delays key handling.
final class Lighting {
    var on = true
    var effect: LightEffect
    var color: RGB
    var brightness: UInt8
    var speed: Double = 5
    var reactiveColor = RGB(r: 255, g: 255, b: 255)
    var layerColor: RGB?
    /// Per-key overrides from the active layers (LED index 0…19 = keys 01…20).
    var keyColors: [Int: RGB] = [:]
    /// Analog depth per key, index 1…20 (from the engine).
    var depth: () -> [UInt8] = { [] }

    var device: IOHIDDevice?
    var onStateChange: (([String: Any]) -> Void)?

    private let io = DispatchQueue(label: "personalinputd.lighting", qos: .userInitiated)
    private var sending = false
    private var pending: (() -> Void)?
    private var applied: String?
    private var frameShown = false
    private var lastFrame: [RGB]?
    private var timer: Timer?
    private var presses: [(key: Int, at: TimeInterval)] = []
    private let start = Date().timeIntervalSinceReferenceDate

    init(_ s: LightSettings) {
        effect = s.effect == .off ? .static : s.effect
        on = s.effect != .off
        color = RGB(hex: s.color) ?? RGB(r: 0, g: 255, b: 102)
        brightness = UInt8(clamping: s.brightness)
        speed = s.speed
        reactiveColor = RGB(hex: s.reactiveColor) ?? reactiveColor
    }

    func reset(to s: LightSettings) {
        effect = s.effect == .off ? .static : s.effect
        on = s.effect != .off
        color = RGB(hex: s.color) ?? color
        brightness = UInt8(clamping: s.brightness)
        speed = s.speed
        reactiveColor = RGB(hex: s.reactiveColor) ?? reactiveColor
        apply(force: true)
    }

    func keyPressed(_ k: Int) {
        guard (1...20).contains(k) else { return }
        presses.append((k, now))
        if presses.count > 24 { presses.removeFirst(presses.count - 24) }
    }

    private var now: TimeInterval { Date().timeIntervalSinceReferenceDate - start }

    /// What the keypad should show right now.
    private enum Mode: Equatable { case off, hardware(LightEffect, RGB), frame([RGB]), animated }

    private func mode() -> Mode {
        guard on else { return .off }
        let base = layerColor ?? color
        // A layer colour turns rainbow effects into that colour so the layer is visible.
        let eff: LightEffect = layerColor != nil && (effect == .spectrum || effect == .wave) ? .static : effect
        if eff.isSoftware { return .animated }
        if !keyColors.isEmpty { return .frame((0..<21).map { keyColors[$0] ?? base }) }
        return .hardware(eff, base)
    }

    /// Pushes the effective state to the device (skipped when nothing changed).
    func apply(force: Bool = false) {
        defer { publish() }
        guard let device else { stopTimer(); return }
        let m = mode()
        if force { applied = nil; frameShown = false; lastFrame = nil }
        let b = brightness
        switch m {
        case .animated:
            if applied != "animated|\(b)" {
                applied = "animated|\(b)"
                enqueue { RazerControl.setBrightness(device, b) }
            }
            startTimer()
        case .frame(let f):
            stopTimer()
            let key = "frame|\(b)|\(f.map { "\($0.r),\($0.g),\($0.b)" }.joined(separator: ";"))"
            if applied == key { return }
            applied = key
            sendFrame(f, brightness: b)
        case .hardware(let e, let c):
            stopTimer()
            let key = "hw|\(e)|\(c.r),\(c.g),\(c.b)|\(b)"
            if applied == key { return }
            applied = key
            frameShown = false
            lastFrame = nil
            enqueue { RazerControl.setBrightness(device, b); RazerControl.setEffect(device, e, c) }
        case .off:
            stopTimer()
            if applied == "off" { return }
            applied = "off"
            frameShown = false
            let black = c0; enqueue { RazerControl.setEffect(device, .off, black) }
        }
    }

    private let c0 = RGB(r: 0, g: 0, b: 0)

    func forgetApplied() { applied = nil; frameShown = false; lastFrame = nil }

    // MARK: device I/O

    /// Runs `work` on the I/O queue; while busy, only the newest pending work is kept.
    private func enqueue(_ work: @escaping () -> Void) {
        if sending { pending = work; return }
        sending = true
        io.async { [weak self] in
            work()
            DispatchQueue.main.async {
                guard let self else { return }
                self.sending = false
                if let p = self.pending { self.pending = nil; self.enqueue(p) }
            }
        }
    }

    private func sendFrame(_ f: [RGB], brightness b: UInt8? = nil) {
        guard let device else { return }
        let show = !frameShown
        frameShown = true
        lastFrame = f
        enqueue { if let b { RazerControl.setBrightness(device, b) }; RazerControl.setFrame(device, f, show: show) }
    }

    // MARK: animation

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    /// Key positions (key units) for wave and ripple; LED 20 is not a key.
    private static let pos: [(x: Double, y: Double)] = (0..<21).map { i in
        if i < 19 { return (Double(i % 5), Double(i / 5)) }
        return i == 19 ? (4.3, 3.7) : (-10, -10)
    }

    private func tick() {
        guard !sending else { return } // the device is still busy with the last frame: skip this one
        let t = now
        let base = layerColor ?? color
        let sp = max(0.2, speed / 5)
        let d = depth()
        presses.removeAll { t - $0.at > 3 }
        var f = [RGB](repeating: c0, count: 21)
        for i in 0..<21 {
            let own = keyColors[i] ?? base
            let p = Self.pos[i]
            switch effect {
            case .wave:
                f[i] = keyColors[i] ?? RGB.hue((p.x * 0.12 + p.y * 0.05 - t * 0.25 * sp).truncatingRemainder(dividingBy: 1))
            case .reactive:
                var c = own.scaled(0.18)
                if let last = presses.last(where: { $0.key == i + 1 }) {
                    let k = max(0, 1 - (t - last.at) * 1.6 * sp)
                    c = c.mix(reactiveColor, k)
                }
                f[i] = c
            case .ripple:
                var c = own.scaled(0.18)
                for pr in presses {
                    let o = Self.pos[pr.key - 1]
                    let dist = ((p.x - o.x) * (p.x - o.x) + (p.y - o.y) * (p.y - o.y)).squareRoot()
                    let radius = (t - pr.at) * 4 * sp
                    let k = max(0, 1 - abs(dist - radius) / 0.9) * max(0, 1 - (t - pr.at) * 0.7 * sp)
                    c = c.mix(reactiveColor, min(1, k))
                }
                f[i] = c
            case .glow:
                let v = i < 20 && i + 1 < d.count ? Double(d[i + 1]) / 255 : 0
                f[i] = own.scaled(0.08 + 0.92 * v)
            default:
                f[i] = own
            }
        }
        if i20Off { f[20] = c0 }
        if f == lastFrame { return }
        sendFrame(f)
    }
    private let i20Off = true

    private func publish() {
        onStateChange?([
            "state": on ? "ON" : "OFF", "brightness": Int(brightness), "color_mode": "rgb",
            "color": ["r": Int(color.r), "g": Int(color.g), "b": Int(color.b)], "effect": effect.rawValue,
        ])
    }

    /// Home Assistant JSON-schema light command.
    func handle(_ cmd: [String: Any]) {
        if let s = cmd["state"] as? String { on = s.uppercased() == "ON" }
        if let b = cmd["brightness"] as? Int { brightness = UInt8(clamping: b) }
        if let c = cmd["color"] as? [String: Any], let r = c["r"] as? Int, let g = c["g"] as? Int, let b = c["b"] as? Int {
            color = RGB(r: UInt8(clamping: r), g: UInt8(clamping: g), b: UInt8(clamping: b))
            if effect == .spectrum || effect == .wave { effect = .static }
        }
        if let e = cmd["effect"] as? String, let le = LightEffect(rawValue: e), le != .off { effect = le }
        apply()
    }
}

extension RGB {
    func scaled(_ k: Double) -> RGB {
        RGB(r: UInt8(clamping: Int(Double(r) * k)), g: UInt8(clamping: Int(Double(g) * k)), b: UInt8(clamping: Int(Double(b) * k)))
    }
    func mix(_ o: RGB, _ k: Double) -> RGB {
        let a = 1 - k
        return RGB(r: UInt8(clamping: Int(Double(r) * a + Double(o.r) * k)),
                   g: UInt8(clamping: Int(Double(g) * a + Double(o.g) * k)),
                   b: UInt8(clamping: Int(Double(b) * a + Double(o.b) * k)))
    }
    /// Fully saturated colour for hue 0…1.
    static func hue(_ h0: Double) -> RGB {
        let h = (h0 < 0 ? h0 + 1 : h0) * 6
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        let (r, g, b): (Double, Double, Double)
        switch Int(h) % 6 {
        case 0: (r, g, b) = (1, x, 0)
        case 1: (r, g, b) = (x, 1, 0)
        case 2: (r, g, b) = (0, 1, x)
        case 3: (r, g, b) = (0, x, 1)
        case 4: (r, g, b) = (x, 0, 1)
        default: (r, g, b) = (1, 0, x)
        }
        return RGB(r: UInt8(r * 255), g: UInt8(g * 255), b: UInt8(b * 255))
    }
}
