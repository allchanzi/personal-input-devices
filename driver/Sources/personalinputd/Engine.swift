import Foundation

/// Turns raw Tartarus reports into presses/releases, resolves them through the layer stack
/// and runs the configured actions.
final class Engine {
    private(set) var config: Config
    let output: Output
    var ha: HomeAssistant?
    var lighting: Lighting?
    /// Interfaces whose stock events are suppressed (seized). Local actions only run for
    /// inputs on those, or keys 01–20 in analog mode — otherwise macOS already got the key.
    var canActLocally: (DeviceManager.Interface) -> Bool = { _ in true }

    private var depth = [UInt8](repeating: 0, count: 21)
    private var down: [String: Action] = [:]           // input -> action captured at press
    private var localDown: Set<String> = []            // inputs whose local action ran
    private var momentary: [(layer: String, input: String)] = []
    private var toggled: [String] = []
    private var bootKeys: Set<String> = []
    private var basicKeys: Set<String> = []
    private var wheelClick = false

    private struct Repeater { var action: Action; var input: String; var next: TimeInterval; var autorepeat: Bool }
    private var repeaters: [String: Repeater] = [:]
    private var ticker: Timer?
    private let macroQueue = DispatchQueue(label: "personalinputd.macro")

    /// Basic-mode HID usages of keys 01–20 (PROTOCOL.md).
    private static let basicUsage: [UInt8: String] = [
        0x1E: "01", 0x1F: "02", 0x20: "03", 0x21: "04", 0x22: "05", 0x2B: "06", 0x14: "07", 0x1A: "08",
        0x08: "09", 0x15: "10", 0x39: "11", 0x04: "12", 0x16: "13", 0x07: "14", 0x09: "15", 0xE1: "16",
        0x1D: "17", 0x1B: "18", 0x06: "19", 0x2C: "20",
    ]
    private static let dpadUsage: [UInt8: String] = [0x52: "up", 0x51: "down", 0x50: "left", 0x4F: "right"]

    init(config: Config, output: Output) {
        self.config = config
        self.output = output
    }

    var activeLayer: String { momentary.last?.layer ?? toggled.last ?? config.baseLayer }

    func reload(_ c: Config) {
        releaseAll()
        toggled.removeAll()
        previewConfig = nil
        previewLayer = nil
        config = c
        layerChanged()
    }

    // MARK: reports

    func handle(_ iface: DeviceManager.Interface, _ r: [UInt8]) {
        switch iface {
        case .keys:
            if r.first == 0x06, r.count >= 21 {
                for k in 1...20 where depth[k] != r[k] { analog(k, r[k]) }
            } else if r.first == 0x01, r.count >= 3 {
                let now = Set(r.dropFirst(2).compactMap { Self.basicUsage[$0] })
                diff(old: basicKeys, new: now, iface: .keys)
                basicKeys = now
            }
        case .boot:
            guard r.count >= 3 else { return }
            var now = Set(r.dropFirst(2).compactMap { Self.dpadUsage[$0] })
            if r[0] != 0 { now.insert("thumb") }
            diff(old: bootKeys, new: now, iface: .boot)
            bootKeys = now
        case .control:
            guard r.count >= 4 else { return }
            let click = r[0] & 0x04 != 0
            if click != wheelClick {
                wheelClick = click
                click ? press("wheel_click", iface: .control) : release("wheel_click")
            }
            let w = Int8(bitPattern: r[3])
            for _ in 0..<abs(Int(w)) {
                let name = w > 0 ? "wheel_up" : "wheel_down"
                press(name, iface: .control)
                release(name)
            }
        }
    }

    private func diff(old: Set<String>, new: Set<String>, iface: DeviceManager.Interface) {
        for i in old.subtracting(new) { release(i) }
        for i in new.subtracting(old) { press(i, iface: iface) }
    }

    private func analog(_ k: Int, _ value: UInt8) {
        depth[k] = value
        let name = analogInputs[k - 1]
        let action = down[name] ?? resolve(name)
        let act = action?.actuation ?? config.device.actuation
        let rel = min(action?.release ?? config.device.release, act)
        let v = Double(value) / 255

        if let sensor = action?.analogHA { ha?.analog(sensor, percent: Int((v * 100).rounded())) }
        if down[name] == nil, v >= act {
            press(name, iface: .keys)
        } else if down[name] != nil, v <= rel {
            release(name)
        }
    }

    // MARK: press / release

    private func resolve(_ input: String) -> Action? {
        var stack = [config.baseLayer] + toggled + momentary.map(\.layer)
        while let l = stack.popLast() {
            if let a = config.layers[l]?.keys[input] { return a }
        }
        return nil
    }

    private func press(_ input: String, iface: DeviceManager.Interface) {
        let layerAtPress = activeLayer
        ha?.trigger(input, pressed: true)
        ha?.event(input, "press", layer: layerAtPress, depth: analogInputs.contains(input) ? Int(depth[Int(input)!]) : nil)
        if let k = Int(input) { lighting?.keyPressed(k) }
        guard let a = resolve(input) else { return }
        begin(input, a, local: canActLocally(iface))
    }

    /// Layer stack, base first (for devices that follow the layers).
    var layerStack: [String] { [config.baseLayer] + toggled + momentary.map(\.layer) }
    var onLayerChange: (() -> Void)?

    /// Inputs from other devices (Logitech buttons), already resolved by their owner.
    func externalPress(_ input: String, _ a: Action) {
        if down[input] != nil { release(input) }
        begin(input, a, local: true)
    }
    func externalRelease(_ input: String) { release(input) }

    private func begin(_ input: String, _ a: Action, local: Bool) {
        down[input] = a
        if let t = a.ha { ha?.trigger(t, pressed: true) }

        if let l = a.layer {
            momentary.append((l, input))
            layerChanged()
        }
        if let l = a.toggle {
            if let i = toggled.firstIndex(of: l) { toggled.remove(at: i) } else { toggled.append(l) }
            layerChanged()
        }
        if let c = a.cycle, !c.isEmpty {
            // Next layer after the current toggled one (or the base); the base layer means "none".
            let current = toggled.last ?? config.baseLayer
            let next = c[((c.firstIndex(of: current) ?? -1) + 1) % c.count]
            toggled = next == config.baseLayer ? [] : [next]
            layerChanged()
        }
        guard local else { return }
        localDown.insert(input)
        // With `repeat`, the key is tapped on every repeat instead of being held.
        let held = a.repeat == nil
        if held, let k = a.key, let c = KeyCombo(k) { output.keyDown(c) }
        if let m = a.mouse { output.mouse(m, down: true) }
        fire(a, includeHeld: !held)
        startRepeat(input, a)
    }

    private func release(_ input: String) {
        ha?.trigger(input, pressed: false)
        ha?.event(input, "release", layer: activeLayer)
        stopRepeat(input)
        guard let a = down.removeValue(forKey: input) else { return }
        if let t = a.ha { ha?.trigger(t, pressed: false) }
        if a.layer != nil, let i = momentary.lastIndex(where: { $0.input == input }) {
            momentary.remove(at: i)
            layerChanged()
        }
        guard localDown.remove(input) != nil else { return }
        if a.repeat == nil, let k = a.key, let c = KeyCombo(k) { output.keyUp(c) }
        if let m = a.mouse { output.mouse(m, down: false) }
    }

    /// One-shot parts of an action (not the held key / mouse button).
    private func fire(_ a: Action, includeHeld: Bool) {
        if includeHeld, let k = a.key, let c = KeyCombo(k) { output.tap(c) }
        if let t = a.text { output.type(t) }
        if let m = a.media { output.media(m) }
        if let s = a.scroll { output.scroll(s) }
        if let cmd = a.shell { runShell(cmd) }
        if let steps = a.macro {
            macroQueue.async { [output] in
                for s in steps {
                    if let d = s.delay { Thread.sleep(forTimeInterval: d / 1000) }
                    DispatchQueue.main.sync {
                        if let k = s.key, let c = KeyCombo(k) { output.tap(c) }
                        if let t = s.text { output.type(t) }
                        if let m = s.media { output.media(m) }
                        if let sc = s.scroll { output.scroll(sc) }
                        if let cmd = s.shell { self.runShell(cmd) }
                    }
                }
            }
        }
    }

    private func runShell(_ cmd: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        do { try p.run() } catch { log("shell: \(cmd): \(error)") }
    }

    func releaseAll() {
        for input in Array(down.keys) { release(input) }
        momentary.removeAll()
        repeaters.removeAll()
        output.releaseAllModifiers()
        depth = .init(repeating: 0, count: 21)
        bootKeys = []; basicKeys = []; wheelClick = false
    }

    /// Lighting preview from the app: an unsaved config, showing `previewLayer`.
    var previewConfig: Config?
    var previewLayer: String?
    var depths: [UInt8] { depth }

    func layerChanged() {
        let l = activeLayer
        debug("layer: \(l)")
        ha?.layer(l)
        updateLighting()
        onLayerChange?()
    }

    func updateLighting() {
        let lc = previewConfig ?? config
        let stack = previewLayer.map { $0 == lc.baseLayer ? [$0] : [lc.baseLayer, $0] } ?? layerStack
        lighting?.layerColor = lc.layers[stack.last ?? lc.baseLayer]?.color.flatMap(RGB.init(hex:))
        // Key colours stack like actions: base first, then toggled and held layers on top.
        var colors: [Int: RGB] = [:]
        for name in stack {
            for (input, hex) in lc.layers[name]?.keyColors ?? [:] {
                if let k = Int(input), let c = RGB(hex: hex) { colors[k - 1] = c }
            }
        }
        lighting?.keyColors = colors
        lighting?.apply()
    }

    // MARK: repeat

    private func startRepeat(_ input: String, _ a: Action) {
        let now = Date().timeIntervalSinceReferenceDate
        if let r = a.repeat, r.maxHz > 0 {
            repeaters[input] = Repeater(action: a, input: input, next: now + 1 / hz(input, r), autorepeat: false)
        } else if a.repeat == nil, let k = a.key, let c = KeyCombo(k), !c.isModifierOnly {
            repeaters[input] = Repeater(action: a, input: input, next: now + config.device.autorepeatDelay, autorepeat: true)
        } else {
            return
        }
        if ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 0.005, repeats: true) { [weak self] _ in self?.tick() }
        }
    }

    private func stopRepeat(_ input: String) {
        repeaters[input] = nil
        if repeaters.isEmpty { ticker?.invalidate(); ticker = nil }
    }

    /// Repeat rate: depth between the actuation point and the bottom maps to min…max Hz.
    private func hz(_ input: String, _ r: Action.Repeat) -> Double {
        guard let k = Int(input), (1...20).contains(k), config.device.analog else { return r.maxHz }
        let act = down[input]?.actuation ?? config.device.actuation
        let t = max(0, min(1, (Double(depth[k]) / 255 - act) / max(0.01, 1 - act)))
        return max(0.5, r.minHz + (r.maxHz - r.minHz) * t)
    }

    private func tick() {
        let now = Date().timeIntervalSinceReferenceDate
        for (input, var r) in repeaters where now >= r.next {
            if r.autorepeat {
                if let k = r.action.key, let c = KeyCombo(k) { output.keyDown(c, autorepeat: true) }
                r.next = now + 1 / config.device.autorepeatRate
            } else {
                fire(r.action, includeHeld: true)
                r.next = now + 1 / hz(input, r.action.repeat!)
            }
            repeaters[input] = r
        }
    }

    /// Live state for the web UI.
    func snapshot() -> [String: Any] {
        var held = Set(down.keys).union(bootKeys).union(basicKeys)
        if wheelClick { held.insert("wheel_click") }
        return [
            "depth": Array(depth.dropFirst()).map(Int.init),
            "held": held.sorted(),
            "layer": activeLayer,
            "toggled": toggled,
        ]
    }

    /// Names to announce to Home Assistant.
    var haTriggerNames: [String] {
        Set(config.layers.values.flatMap { $0.keys.values.compactMap(\.ha) }).sorted()
    }
    var haAnalogNames: [String] {
        Set(config.layers.values.flatMap { $0.keys.values.compactMap(\.analogHA) }).sorted()
    }
}
