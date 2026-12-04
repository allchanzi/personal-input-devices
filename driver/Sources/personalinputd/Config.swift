import Foundation
import Yams

/// Input names used in the config:
///   "01"…"20"   the 20 analog keys
///   thumb       the thumb key
///   up down left right   the D-pad
///   wheel_up wheel_down wheel_click
let analogInputs = (1...20).map { String(format: "%02d", $0) }
let allInputs = analogInputs + ["thumb", "up", "down", "left", "right", "wheel_up", "wheel_down", "wheel_click"]

struct Config: Decodable {
    var device = DeviceSettings()
    var lighting = LightSettings()
    var mqtt: MQTTSettings?
    var baseLayer = "base"
    var layers: [String: Layer] = [:]
    /// Port of the read-only live stream for the devices app (0 = off).
    var livePort = 7745
    /// Shared macro library (relative to this config file).
    var macrosFile = "../macros.yaml"
    /// Logitech device settings (relative to this config file); missing file = none.
    var logitechFile = "../logitech/config.yaml"
    var logitech = LogitechConfig()
    /// Sofle driver keys (relative to this config file); missing file = none.
    var sofleDriverFile = "../sofle-driver.yaml"
    var sofleDriver = DriverKeysConfig()

    enum CodingKeys: String, CodingKey { case device, lighting, mqtt, base_layer, layers, live_port, macros_file, logitech_file, sofle_driver_file }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        device = try c.decodeIfPresent(DeviceSettings.self, forKey: .device) ?? .init()
        lighting = try c.decodeIfPresent(LightSettings.self, forKey: .lighting) ?? .init()
        mqtt = try c.decodeIfPresent(MQTTSettings.self, forKey: .mqtt)
        baseLayer = try c.decodeIfPresent(String.self, forKey: .base_layer) ?? "base"
        layers = try c.decodeIfPresent([String: Layer].self, forKey: .layers) ?? [:]
        livePort = try c.decodeIfPresent(Int.self, forKey: .live_port) ?? livePort
        macrosFile = try c.decodeIfPresent(String.self, forKey: .macros_file) ?? macrosFile
        logitechFile = try c.decodeIfPresent(String.self, forKey: .logitech_file) ?? logitechFile
        sofleDriverFile = try c.decodeIfPresent(String.self, forKey: .sofle_driver_file) ?? sofleDriverFile
    }
}

struct DeviceSettings: Decodable {
    /// Put the keypad into analog mode (depth per key). Off = stock on/off keys.
    var analog = true
    /// Default actuation / release points as a fraction of full travel (0…1).
    var actuation = 0.40
    var release = 0.30
    var autorepeatDelay = 0.40
    var autorepeatRate = 30.0

    enum CodingKeys: String, CodingKey { case analog, actuation, release, autorepeat_delay, autorepeat_rate }
    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        analog = try c.decodeIfPresent(Bool.self, forKey: .analog) ?? analog
        actuation = try c.decodeIfPresent(Double.self, forKey: .actuation) ?? actuation
        release = try c.decodeIfPresent(Double.self, forKey: .release) ?? release
        autorepeatDelay = try c.decodeIfPresent(Double.self, forKey: .autorepeat_delay) ?? autorepeatDelay
        autorepeatRate = try c.decodeIfPresent(Double.self, forKey: .autorepeat_rate) ?? autorepeatRate
    }
}

struct LightSettings: Decodable {
    var effect: LightEffect = .static
    var color = "#00ff66"
    var brightness = 200
    /// Software effects: 1 (slow) … 10 (fast).
    var speed: Double = 5
    /// Flash colour of reactive / ripple.
    var reactiveColor = "#ffffff"

    init() {}
    init(from d: Decoder) throws {
        enum K: String, CodingKey { case effect, color, brightness, speed, reactive_color }
        let c = try d.container(keyedBy: K.self)
        effect = try c.decodeIfPresent(LightEffect.self, forKey: .effect) ?? effect
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? color
        brightness = try c.decodeIfPresent(Int.self, forKey: .brightness) ?? brightness
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? speed
        reactiveColor = try c.decodeIfPresent(String.self, forKey: .reactive_color) ?? reactiveColor
    }
}

struct MQTTSettings: Decodable {
    var host: String
    var port = 1883
    var username: String?
    var password: String?
    var nodeID = "tartarus_pro"
    var discoveryPrefix = "homeassistant"

    enum CodingKeys: String, CodingKey { case host, port, username, password, node_id, discovery_prefix }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? port
        username = try c.decodeIfPresent(String.self, forKey: .username)
        password = try c.decodeIfPresent(String.self, forKey: .password)
        nodeID = try c.decodeIfPresent(String.self, forKey: .node_id) ?? nodeID
        discoveryPrefix = try c.decodeIfPresent(String.self, forKey: .discovery_prefix) ?? discoveryPrefix
    }
}

struct Layer: Decodable {
    var color: String?
    var keys: [String: Action] = [:]
    /// Per-key backlight colour on this layer, keys 01–20.
    var keyColors: [String: String] = [:]

    init(from d: Decoder) throws {
        enum K: String, CodingKey { case color, keys, key_colors }
        let c = try d.container(keyedBy: K.self)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        for (k, v) in try c.decodeIfPresent([String: String].self, forKey: .key_colors) ?? [:] {
            keyColors[Int(k).map { String(format: "%02d", $0) } ?? k] = v
        }
        // YAML turns unquoted 01 into the integer 1: normalise numeric names to "01".
        let raw = try c.decodeIfPresent([String: Action].self, forKey: .keys) ?? [:]
        for (k, v) in raw {
            if let n = Int(k), (1...20).contains(n) { keys[String(format: "%02d", n)] = v } else { keys[k] = v }
        }
    }
}

/// What an input does. Every field that is set runs, so `{key: space, ha: jump}` both
/// types a space and fires a Home Assistant trigger. A bare string is shorthand for `key`.
struct Action: Decodable {
    var key: String?                 // "a", "cmd+shift+4", "shift" (held modifier)
    var text: String?                // types a string
    var macro: [Action]?             // runs steps in order on press
    var delay: Double?               // ms, only meaningful as a macro step
    var shell: String?               // /bin/sh -c, fire and forget
    var layer: String?               // layer active while held
    var toggle: String?              // toggles a layer on/off
    var cycle: [String]?             // each press switches to the next layer in the list
    var use: String?                 // a macro from the shared library (macros.yaml)
    var media: String?               // volume_up volume_down mute play next previous brightness_up brightness_down
    var mouse: String?               // left right middle
    var scroll: Int?                 // lines, + = up
    var ha: String?                  // extra named Home Assistant trigger (press/release)
    var analogHA: String?            // publishes key depth 0–100 % as an HA sensor
    var `repeat`: Repeat?            // repeat while held; analog depth sets the rate
    var actuation: Double?
    var release: Double?

    struct Repeat: Decodable {
        var minHz = 2.0
        var maxHz = 20.0
        enum CodingKeys: String, CodingKey { case min_hz, max_hz }
        init(from d: Decoder) throws {
            if let on = try? d.singleValueContainer().decode(Bool.self) {
                if !on { maxHz = 0 }
                return
            }
            let c = try d.container(keyedBy: CodingKeys.self)
            minHz = try c.decodeIfPresent(Double.self, forKey: .min_hz) ?? minHz
            maxHz = try c.decodeIfPresent(Double.self, forKey: .max_hz) ?? maxHz
        }
    }

    enum CodingKeys: String, CodingKey {
        case key, text, macro, delay, shell, layer, toggle, cycle, use, media, mouse, scroll, ha, analog_ha, `repeat`, actuation, release
    }

    init(from d: Decoder) throws {
        if let s = try? d.singleValueContainer().decode(String.self) {
            key = s
            return
        }
        let c = try d.container(keyedBy: CodingKeys.self)
        key = try c.decodeIfPresent(String.self, forKey: .key)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        macro = try c.decodeIfPresent([Action].self, forKey: .macro)
        delay = try c.decodeIfPresent(Double.self, forKey: .delay)
        shell = try c.decodeIfPresent(String.self, forKey: .shell)
        layer = try c.decodeIfPresent(String.self, forKey: .layer)
        toggle = try c.decodeIfPresent(String.self, forKey: .toggle)
        cycle = try c.decodeIfPresent([String].self, forKey: .cycle)
        use = try c.decodeIfPresent(String.self, forKey: .use)
        media = try c.decodeIfPresent(String.self, forKey: .media)
        mouse = try c.decodeIfPresent(String.self, forKey: .mouse)
        scroll = try c.decodeIfPresent(Int.self, forKey: .scroll)
        ha = try c.decodeIfPresent(String.self, forKey: .ha)
        analogHA = try c.decodeIfPresent(String.self, forKey: .analog_ha)
        self.repeat = try c.decodeIfPresent(Repeat.self, forKey: .repeat)
        actuation = try c.decodeIfPresent(Double.self, forKey: .actuation)
        release = try c.decodeIfPresent(Double.self, forKey: .release)
    }
}

enum ConfigError: Error, CustomStringConvertible {
    case invalid([String])
    var description: String {
        switch self { case .invalid(let p): return "invalid config:\n  - " + p.joined(separator: "\n  - ") }
    }
}

extension Config {
    /// Loads config.yaml, then fills MQTT credentials from secrets.yaml next to it (git-ignored).
    static func load(_ path: String) throws -> Config {
        let url = URL(fileURLWithPath: path)
        var cfg = try YAMLDecoder().decode(Config.self, from: try String(contentsOf: url, encoding: .utf8))
        let secretsURL = url.deletingLastPathComponent().appendingPathComponent("secrets.yaml")
        if var m = cfg.mqtt, let s = try? String(contentsOf: secretsURL, encoding: .utf8),
           let secrets = try? YAMLDecoder().decode([String: String].self, from: s) {
            m.username = m.username ?? secrets["mqtt_username"]
            m.password = m.password ?? secrets["mqtt_password"]
            cfg.mqtt = m
        }
        let logiURL = URL(fileURLWithPath: cfg.logitechFile, relativeTo: url.deletingLastPathComponent())
        if let t = try? String(contentsOf: logiURL, encoding: .utf8) {
            do { cfg.logitech = try YAMLDecoder().decode(LogitechConfig.self, from: t) }
            catch { throw ConfigError.invalid(["\(logiURL.lastPathComponent) (logitech): \(error)"]) }
        }
        let driverURL = URL(fileURLWithPath: cfg.sofleDriverFile, relativeTo: url.deletingLastPathComponent())
        if let t = try? String(contentsOf: driverURL, encoding: .utf8) {
            do { cfg.sofleDriver = try YAMLDecoder().decode(DriverKeysConfig.self, from: t) }
            catch { throw ConfigError.invalid(["\(driverURL.lastPathComponent) (Sofle driver keys): \(error)"]) }
        }
        try cfg.resolveMacros(relativeTo: url)
        try cfg.validate()
        return cfg
    }

    /// Replaces `use: id` with the library macro: a single key step becomes a held key
    /// (so a shortcut like alt+1 can be held), anything else runs as a sequence on press.
    mutating func resolveMacros(relativeTo configURL: URL) throws {
        let logiActions = logitech.devices.values.flatMap { s in [s.profile] + Array(s.layers.values) }.flatMap(\.buttons.values)
        let uses = layers.values.flatMap { $0.keys.values.compactMap(\.use) } + logiActions.compactMap(\.use)
            + sofleDriver.keys.values.compactMap(\.use) + sofleDriver.positions.values.compactMap(\.use)
        if uses.isEmpty { return }
        let libURL = URL(fileURLWithPath: macrosFile, relativeTo: configURL.deletingLastPathComponent())
        let text = try String(contentsOf: libURL, encoding: .utf8)
        let lib = try YAMLDecoder().decode(MacroLibrary.self, from: text).macros
        var problems: [String] = []
        func resolve(_ a: inout Action, _ where_: String) {
            guard let id = a.use else { return }
            guard let m = lib[id] else { problems.append("\(where_): no macro '\(id)' in \(libURL.lastPathComponent)"); return }
            if m.steps.count == 1, let k = m.steps[0].key, m.steps[0].text == nil { a.key = k } else { a.macro = m.steps }
        }
        for (ln, var layer) in layers {
            for input in Array(layer.keys.keys) { resolve(&layer.keys[input]!, "layer \(ln) \(input)") }
            layers[ln] = layer
        }
        for (dn, var dev) in logitech.devices {
            for b in Array(dev.profile.buttons.keys) { resolve(&dev.profile.buttons[b]!, "\(dn) \(b)") }
            for (ln, var p) in dev.layers {
                for b in Array(p.buttons.keys) { resolve(&p.buttons[b]!, "\(dn) layer \(ln) \(b)") }
                dev.layers[ln] = p
            }
            logitech.devices[dn] = dev
        }
        for k in Array(sofleDriver.keys.keys) { resolve(&sofleDriver.keys[k]!, "Sofle driver \(k)") }
        for k in Array(sofleDriver.positions.keys) { resolve(&sofleDriver.positions[k]!, "Sofle driver position \(k)") }
        if !problems.isEmpty { throw ConfigError.invalid(problems) }
    }

    func validate() throws {
        var problems: [String] = []
        if layers[baseLayer] == nil { problems.append("base layer '\(baseLayer)' is not defined") }
        if let c = RGB(hex: lighting.color) { _ = c } else { problems.append("lighting.color '\(lighting.color)' is not #rrggbb") }
        for (name, layer) in layers {
            if let c = layer.color, RGB(hex: c) == nil { problems.append("layer \(name): color '\(c)' is not #rrggbb") }
            for (input, c) in layer.keyColors {
                if !analogInputs.contains(input) { problems.append("layer \(name): key_colors only for keys 01–20, not '\(input)'") }
                if RGB(hex: c) == nil { problems.append("layer \(name): key colour '\(c)' is not #rrggbb") }
            }
            for (input, action) in layer.keys {
                if !allInputs.contains(input) { problems.append("layer \(name): unknown input '\(input)'") }
                problems += action.problems(where: "layer \(name) \(input)", layers: Set(layers.keys))
            }
        }
        for (dn, dev) in logitech.devices {
            for (ln, p) in [("", dev.profile)] + dev.layers.map({ ($0.key, $0.value) }) {
                let at = ln.isEmpty ? dn : "\(dn) layer \(ln)"
                if !ln.isEmpty && layers[ln] == nil { problems.append("\(dn): layer '\(ln)' is not defined") }
                if let v = p.dpi, !(100...25600).contains(v) { problems.append("\(at): dpi 100–25600") }
                if let v = p.smartshift, !(0...255).contains(v) { problems.append("\(at): smartshift 0–255") }
                for (b, a) in p.buttons { problems += a.problems(where: "\(at) \(b)", layers: Set(layers.keys)) }
            }
        }
        for (k, a) in sofleDriver.keys {
            if !DriverKeysConfig.slots.contains(k) { problems.append("Sofle driver: unknown key '\(k)' (use f13…f20 or shift+f13…shift+f20)") }
            problems += a.problems(where: "Sofle driver \(k)", layers: Set(layers.keys))
        }
        for (k, a) in sofleDriver.positions {
            if !DriverKeysConfig.validPosition(k) { problems.append("Sofle driver: bad position '\(k)' (use \"13\" or \"layer:position\" like \"1:13\")") }
            problems += a.problems(where: "Sofle driver position \(k)", layers: Set(layers.keys))
        }
        if !problems.isEmpty { throw ConfigError.invalid(problems.sorted()) }
    }
}

extension Action {
    func problems(where w: String, layers: Set<String>) -> [String] {
        var p: [String] = []
        if let k = key, KeyCombo(k) == nil { p.append("\(w): unknown key '\(k)'") }
        if let l = layer, !layers.contains(l) { p.append("\(w): unknown layer '\(l)'") }
        if let l = toggle, !layers.contains(l) { p.append("\(w): unknown layer '\(l)'") }
        if let c = cycle {
            if c.count < 2 { p.append("\(w): cycle needs at least two layers") }
            for l in c where !layers.contains(l) { p.append("\(w): unknown layer '\(l)'") }
        }
        if let m = media, Output.mediaKeys[m] == nil { p.append("\(w): unknown media key '\(m)'") }
        if let m = mouse, !["left", "right", "middle"].contains(m) { p.append("\(w): unknown mouse button '\(m)'") }
        for a in [actuation, release].compactMap({ $0 }) where !(0.02...1).contains(a) {
            p.append("\(w): actuation/release must be between 0.02 and 1")
        }
        for (i, step) in (macro ?? []).enumerated() { p += step.problems(where: "\(w) macro[\(i)]", layers: layers) }
        return p
    }
}

struct MacroLibrary: Decodable {
    struct Macro: Decodable {
        var name: String?
        var steps: [Action]
    }
    var macros: [String: Macro] = [:]
    init(from d: Decoder) throws {
        enum K: String, CodingKey { case macros }
        macros = try d.container(keyedBy: K.self).decodeIfPresent([String: Macro].self, forKey: .macros) ?? [:]
    }
}
