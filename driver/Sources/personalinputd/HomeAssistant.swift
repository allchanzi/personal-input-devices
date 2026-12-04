import Foundation

/// Home Assistant over MQTT discovery:
/// - device triggers for every input (subtype = input name) and for every `ha:` name
/// - a sensor per `analog_ha:` name (depth 0–100 %)
/// - a sensor with the active layer
/// - a JSON-schema light for the backlight
/// - raw JSON events on <node>/event for anything else
final class HomeAssistant {
    let mqtt: MQTTClient
    let node: String
    let prefix: String
    var firmware: String?
    var onLightCommand: (([String: Any]) -> Void)?
    var onConnected: (() -> Void)?

    private var triggerNames: [String] = []
    private var analogNames: [String] = []
    private var lastAnalog: [String: (value: Int, at: TimeInterval)] = [:]
    private var pendingAnalog: [String: Int] = [:]
    private var analogFlush: Timer?

    var availabilityTopic: String { "\(node)/status" }
    var lightCommandTopic: String { "\(node)/light/set" }
    var lightStateTopic: String { "\(node)/light/state" }

    init(settings s: MQTTSettings) {
        node = s.nodeID
        prefix = s.discoveryPrefix
        mqtt = MQTTClient(host: s.host, port: s.port, clientID: "tartarusd-\(s.nodeID)",
                          username: s.username, password: s.password,
                          will: .init(topic: "\(s.nodeID)/status", payload: "offline", retain: true))
        mqtt.onConnect = { [weak self] in self?.announce() }
        mqtt.onMessage = { [weak self] topic, data in
            guard let self, topic == self.lightCommandTopic,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            self.onLightCommand?(obj)
        }
        mqtt.subscribe(lightCommandTopic)
    }

    func start() { mqtt.start() }

    func stop() {
        mqtt.publish(availabilityTopic, "offline", retain: true)
        mqtt.stop()
    }

    /// Called with the config's named triggers and analog sensors; re-announces if connected.
    func configure(triggers: [String], analog: [String]) {
        let old = Set(triggerNames + analog.map { "analog:" + $0 })
        triggerNames = triggers
        analogNames = analog
        if mqtt.connected {
            // Remove discovery entries that no longer exist in the config.
            let new = Set(triggerNames + analog.map { "analog:" + $0 })
            for gone in old.subtracting(new) {
                if gone.hasPrefix("analog:") {
                    mqtt.publish("\(prefix)/sensor/\(node)/\(gone.dropFirst(7))/config", "", retain: true)
                } else {
                    for t in ["press", "release"] {
                        mqtt.publish("\(prefix)/device_automation/\(node)/\(gone)_\(t)/config", "", retain: true)
                    }
                }
            }
            announce()
        }
    }

    private var device: [String: Any] {
        var d: [String: Any] = [
            "identifiers": [node], "name": "Razer Tartarus Pro",
            "manufacturer": "Razer", "model": "Tartarus Pro (RZ07-0311)",
        ]
        if let firmware { d["sw_version"] = firmware }
        return d
    }

    private func json(_ o: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    private func announce() {
        let avail: [[String: Any]] = [["topic": availabilityTopic]]
        for name in allInputs + triggerNames {
            for (type, payload) in [("button_short_press", "press"), ("button_short_release", "release")] {
                mqtt.publish("\(prefix)/device_automation/\(node)/\(name)_\(payload)/config", json([
                    "automation_type": "trigger", "topic": "\(node)/trigger/\(name)",
                    "type": type, "subtype": name, "payload": payload, "device": device,
                ]), retain: true)
            }
        }
        for name in analogNames {
            mqtt.publish("\(prefix)/sensor/\(node)/\(name)/config", json([
                "name": name.replacingOccurrences(of: "_", with: " ").capitalized,
                "unique_id": "\(node)_analog_\(name)", "state_topic": "\(node)/analog/\(name)",
                "unit_of_measurement": "%", "state_class": "measurement", "icon": "mdi:gauge",
                "availability": avail, "device": device,
            ]), retain: true)
        }
        mqtt.publish("\(prefix)/sensor/\(node)/layer/config", json([
            "name": "Layer", "unique_id": "\(node)_layer", "state_topic": "\(node)/layer",
            "icon": "mdi:layers", "availability": avail, "device": device,
        ]), retain: true)
        mqtt.publish("\(prefix)/light/\(node)/backlight/config", json([
            "name": "Backlight", "unique_id": "\(node)_backlight", "schema": "json",
            "command_topic": lightCommandTopic, "state_topic": lightStateTopic,
            "brightness": true, "supported_color_modes": ["rgb"],
            "effect": true, "effect_list": LightEffect.allCases.filter { $0 != .off }.map(\.rawValue),
            "availability": avail, "device": device,
        ]), retain: true)
        mqtt.publish(availabilityTopic, "online", retain: true)
        onConnected?()
    }

    func trigger(_ name: String, pressed: Bool) {
        mqtt.publish("\(node)/trigger/\(name)", pressed ? "press" : "release")
    }

    func event(_ input: String, _ type: String, layer: String, depth: Int? = nil) {
        var o: [String: Any] = ["input": input, "event": type, "layer": layer]
        if let depth { o["depth"] = depth }
        mqtt.publish("\(node)/event", json(o))
    }

    func layer(_ name: String) { mqtt.publish("\(node)/layer", name, retain: true) }

    func lightState(_ o: [String: Any]) { mqtt.publish(lightStateTopic, json(o), retain: true) }

    /// Depth in percent, at most 10 updates/s per sensor; the final value is always sent.
    func analog(_ name: String, percent: Int) {
        let now = Date().timeIntervalSinceReferenceDate
        if let last = lastAnalog[name], last.value == percent { return }
        if let last = lastAnalog[name], now - last.at < 0.1 {
            pendingAnalog[name] = percent
            if analogFlush == nil {
                analogFlush = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
                    guard let self else { return }
                    self.analogFlush = nil
                    let pending = self.pendingAnalog
                    self.pendingAnalog.removeAll()
                    for (n, v) in pending { self.analog(n, percent: v) }
                }
            }
            return
        }
        lastAnalog[name] = (percent, now)
        mqtt.publish("\(node)/analog/\(name)", String(percent))
    }
}
