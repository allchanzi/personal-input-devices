import Foundation
import IOKit.hid
import Yams

// personalinputd — user-space input driver: Razer Tartarus Pro, Logitech mice (HID++), Sofle driver keys.
//   personalinputd --config config.yaml [--verbose]
//   personalinputd --config config.yaml --check        validate the config and exit
//   personalinputd --meta                              print input/key/media names as JSON (for the app)
// Signals: SIGHUP reloads the config; SIGTERM/SIGINT put the keypad back in normal mode and exit.

var configPath = "config.yaml"
var checkOnly = false
var argv = CommandLine.arguments.dropFirst().makeIterator()
while let a = argv.next() {
    switch a {
    case "--config", "-c": configPath = argv.next() ?? configPath
    case "--verbose", "-v": verboseLogging = true
    case "--check": checkOnly = true
    case "--meta":
        let meta: [String: Any] = [
            "inputs": allInputs,
            "keys": KeyCombo.keys.keys.sorted(),
            "modifiers": ["cmd", "shift", "alt", "ctrl", "fn"],
            "media": Output.mediaKeys.keys.sorted(),
            "effects": LightEffect.allCases.map(\.rawValue),
        ]
        let d = try! JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])
        print(String(decoding: d, as: UTF8.self))
        exit(0)
    default: fputs("unknown argument \(a)\n", stderr); exit(2)
    }
}

let config: Config
do { config = try Config.load(configPath) } catch {
    log("config \(configPath): \(error)")
    exit(1)
}
if checkOnly { print("config OK"); exit(0) }

log("personalinputd starting (config \(configPath))")

if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
    log("warning: Input Monitoring not granted — run personalinputd under PersonalInputService")
}
if !Output.ensurePermission() {
    log("warning: no permission to post events — enable PersonalInputService under Privacy & Security → Accessibility, then restart it")
}

let output = Output()
let engine = Engine(config: config, output: output)
let devices = DeviceManager()
let lighting = Lighting(config.lighting)
engine.lighting = lighting
lighting.depth = { engine.depths }

var ha: HomeAssistant?
if let m = config.mqtt {
    let h = HomeAssistant(settings: m)
    h.configure(triggers: engine.haTriggerNames, analog: engine.haAnalogNames)
    h.onLightCommand = { lighting.handle($0) }
    h.onConnected = { h.layer(engine.activeLayer); lighting.apply() }
    lighting.onStateChange = { h.lightState($0) }
    engine.ha = h
    ha = h
    h.start()
}

var currentAnalog = config.device.analog

let logitech = LogitechManager()
logitech.config = config.logitech
logitech.layerStack = { engine.layerStack }
logitech.onPress = { engine.externalPress($0, $1) }
logitech.onRelease = { engine.externalRelease($0) }
engine.onLayerChange = { logitech.applyAll(onlySynced: true) }

// Sofle driver keys (sofle-driver.yaml): F13…F20 from the keyboard's firmware run actions here.
let driverKeys = DriverKeyTap()
driverKeys.onPress = { engine.externalPress($0, $1) }
driverKeys.onRelease = { engine.externalRelease($0) }

// Sofle held keys for the app (passive HID monitor, never seized); its position channel also drives
// the position driver keys (keys bound to &none in firmware).
let sofle = SofleMonitor()
sofle.onPosition = { pos, pressed, layer in driverKeys.position(pos, pressed: pressed, layer: layer) }

engine.canActLocally = { iface in
    switch iface {
    case .keys: return currentAnalog || devices.isSeized(.keys)
    default: return devices.isSeized(iface)
    }
}

devices.onReport = { iface, report in
    debug("report \(iface): \(hex(report))")
    engine.handle(iface, report)
}

devices.onReady = {
    guard let ctl = devices.control else { return }
    let fw = RazerControl.firmware(ctl)
    log("device: Tartarus Pro ready, firmware \(fw ?? "?")")
    ha?.firmware = fw
    if RazerControl.setAnalogMode(ctl, currentAnalog) {
        log("device: \(currentAnalog ? "analog" : "normal") mode")
    }
    for i in [DeviceManager.Interface.boot, .control] where !devices.isSeized(i) {
        log("device: interface \(i) is shared — its inputs keep their stock function and only reach Home Assistant")
    }
    lighting.device = ctl
    lighting.forgetApplied()
    lighting.apply(force: true)
}

devices.onGone = {
    log("device: Tartarus Pro disconnected")
    engine.releaseAll()
    lighting.device = nil
}

// Re-assert analog mode if something (e.g. Razer Synapse) switches it back.
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
    guard devices.isReady, let ctl = devices.control, let mode = RazerControl.deviceMode(ctl) else { return }
    let want: UInt8 = currentAnalog ? 0x03 : 0x00
    if mode != want {
        log(String(format: "device: mode was %02x, restoring %02x", mode, want))
        engine.releaseAll()
        RazerControl.setAnalogMode(ctl, currentAnalog)
    }
}

func shutdown(_ why: String) -> Never {
    log("personalinputd stopping (\(why))")
    capture.cancel()
    driverKeys.remove()
    engine.releaseAll()
    logitech.restoreAll()
    if let ctl = devices.control { RazerControl.setAnalogMode(ctl, false) }
    devices.closeAll()
    ha?.stop()
    // Give the MQTT "offline" message a moment to leave.
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    exit(0)
}

func applyConfig(_ c: Config) {
    engine.reload(c)
    logitech.config = c.logitech
    logitech.applyAll()
    driverKeys.update(c.sofleDriver)
    lighting.reset(to: c.lighting)
    ha?.configure(triggers: engine.haTriggerNames, analog: engine.haAnalogNames)
    if c.device.analog != currentAnalog, let ctl = devices.control {
        currentAnalog = c.device.analog
        RazerControl.setAnalogMode(ctl, currentAnalog)
    }
    currentAnalog = c.device.analog
}

let capture = ShortcutCapture()
var live: LiveServer?
if config.livePort > 0, let port = UInt16(exactly: config.livePort) {
    let server = LiveServer(port: port)
    server.onPreview = { body in
        // {"config": <tartarus config as JSON>, "layer": "name"} shows unsaved lighting; {} ends it.
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "invalid JSON" }
        guard let cfgObj = obj["config"], let data = try? JSONSerialization.data(withJSONObject: cfgObj) else {
            engine.previewConfig = nil
            engine.previewLayer = nil
            lighting.reset(to: engine.config.lighting)
            engine.updateLighting()
            return nil
        }
        do {
            let c = try YAMLDecoder().decode(Config.self, from: String(decoding: data, as: UTF8.self))
            engine.previewConfig = c
            engine.previewLayer = (obj["layer"] as? String).flatMap { c.layers[$0] != nil ? $0 : nil }
            lighting.reset(to: c.lighting)
            engine.updateLighting()
            return nil
        } catch { return "\(error)" }
    }
    server.snapshot = {
        var s = engine.snapshot()
        s["logitech"] = logitech.snapshot()
        s["driver_keys"] = ["listening": driverKeys.listening, "keys": driverKeys.keys.keys.sorted(),
                            "positions": driverKeys.positions.keys.sorted()]
        s["sofle"] = sofle.snapshot()
        return s
    }
    server.capture = capture
    server.start()
    live = server
}

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler {
        if sig == SIGHUP {
            do {
                applyConfig(try Config.load(configPath))
                log("config reloaded")
            } catch {
                log("config reload failed, keeping the old one: \(error)")
            }
        } else {
            shutdown(sig == SIGTERM ? "SIGTERM" : "SIGINT")
        }
    }
    s.resume()
    signalSources.append(s)
}

devices.start()
logitech.start()
sofle.start()
driverKeys.update(config.sofleDriver)
RunLoop.main.run()
