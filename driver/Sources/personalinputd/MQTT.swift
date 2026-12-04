import Foundation
import Network

/// Minimal MQTT 3.1.1 client: QoS 0 publish/subscribe, last will, keepalive, reconnect.
final class MQTTClient {
    struct Will { var topic: String; var payload: String; var retain: Bool }

    let host: String, port: Int, clientID: String
    let username: String?, password: String?
    let will: Will?
    let keepAlive: UInt16 = 30

    var onConnect: (() -> Void)?
    var onMessage: ((String, Data) -> Void)?

    private var conn: NWConnection?
    private var buffer: [UInt8] = []
    private(set) var connected = false
    private var subscriptions: [String] = []
    private var pingTimer: Timer?
    private var backoff = 1.0
    private var reconnectPending = false
    private var packetID: UInt16 = 0
    private var stopped = false

    init(host: String, port: Int, clientID: String, username: String?, password: String?, will: Will?) {
        self.host = host; self.port = port; self.clientID = clientID
        self.username = username; self.password = password; self.will = will
    }

    func start() { connect() }

    func stop() {
        stopped = true
        if connected { sendRaw([0xE0, 0x00]) } // DISCONNECT
        pingTimer?.invalidate()
        conn?.cancel()
    }

    func subscribe(_ topic: String) {
        subscriptions.append(topic)
        if connected { sendSubscribe(topic) }
    }

    func publish(_ topic: String, _ payload: String, retain: Bool = false) {
        publish(topic, Array(payload.utf8), retain: retain)
    }

    func publish(_ topic: String, _ payload: [UInt8], retain: Bool = false) {
        guard connected else { return }
        sendPacket(0x30 | (retain ? 0x01 : 0x00), Self.str(topic) + payload)
    }

    // MARK: connection

    private func connect() {
        guard !stopped else { return }
        reconnectPending = false
        buffer.removeAll()
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: UInt16(port)), using: .tcp)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self, c === self.conn else { return }
            switch state {
            case .ready:
                self.sendConnect()
                self.receive(c)
            case .failed(let e):
                log("mqtt: connection failed: \(e)")
                self.scheduleReconnect()
            case .waiting(let e):
                log("mqtt: waiting: \(e)")
                self.scheduleReconnect()
            default: break
            }
        }
        c.start(queue: .main)
    }

    private func scheduleReconnect() {
        let wasConnected = connected
        connected = false
        pingTimer?.invalidate()
        conn?.cancel()
        guard !stopped, !reconnectPending else { return }
        if wasConnected { log("mqtt: disconnected") }
        reconnectPending = true
        let delay = backoff
        backoff = min(backoff * 2, 60)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, c === self.conn else { return }
            if let data { self.buffer += data; self.parse() }
            if done || error != nil {
                if let error { log("mqtt: receive error: \(error)") }
                self.scheduleReconnect()
                return
            }
            self.receive(c)
        }
    }

    // MARK: packets

    private func sendConnect() {
        var flags: UInt8 = 0x02 // clean session
        var payload = Self.str(clientID)
        if let w = will {
            flags |= 0x04 | (w.retain ? 0x20 : 0)
            payload += Self.str(w.topic) + Self.str(w.payload)
        }
        if let u = username { flags |= 0x80; payload += Self.str(u) }
        if let p = password { flags |= 0x40; payload += Self.str(p) }
        let header = Self.str("MQTT") + [0x04, flags, UInt8(keepAlive >> 8), UInt8(keepAlive & 0xFF)]
        sendPacket(0x10, header + payload)
    }

    private func sendSubscribe(_ topic: String) {
        packetID &+= 1
        if packetID == 0 { packetID = 1 }
        sendPacket(0x82, [UInt8(packetID >> 8), UInt8(packetID & 0xFF)] + Self.str(topic) + [0x00])
    }

    private func sendPacket(_ type: UInt8, _ body: [UInt8]) {
        var p: [UInt8] = [type]
        var len = body.count
        repeat {
            var b = UInt8(len % 128)
            len /= 128
            if len > 0 { b |= 0x80 }
            p.append(b)
        } while len > 0
        sendRaw(p + body)
    }

    private func sendRaw(_ bytes: [UInt8]) {
        conn?.send(content: Data(bytes), completion: .contentProcessed { error in
            if let error { log("mqtt: send error: \(error)") }
        })
    }

    private static func str(_ s: String) -> [UInt8] {
        let u = Array(s.utf8)
        return [UInt8(u.count >> 8), UInt8(u.count & 0xFF)] + u
    }

    private func parse() {
        while buffer.count >= 2 {
            var mult = 1, len = 0, i = 1
            while true {
                guard i < buffer.count else { return } // length not complete yet
                let b = Int(buffer[i])
                len += (b & 0x7F) * mult
                mult *= 128
                i += 1
                if b & 0x80 == 0 { break }
                if i > 4 { scheduleReconnect(); return }
            }
            guard buffer.count >= i + len else { return }
            let type = buffer[0]
            let body = Array(buffer[i..<(i + len)])
            buffer.removeFirst(i + len)
            handle(type, body)
        }
    }

    private func handle(_ type: UInt8, _ body: [UInt8]) {
        switch type >> 4 {
        case 2: // CONNACK
            let rc = body.count > 1 ? body[1] : 0xFF
            guard rc == 0 else {
                let why = [1: "bad protocol", 2: "client id rejected", 3: "server unavailable",
                           4: "bad username or password", 5: "not authorised"][Int(rc)] ?? "code \(rc)"
                log("mqtt: connection refused: \(why)")
                scheduleReconnect()
                return
            }
            connected = true
            backoff = 1
            log("mqtt: connected to \(host):\(port)")
            subscriptions.forEach(sendSubscribe)
            pingTimer = Timer.scheduledTimer(withTimeInterval: Double(keepAlive) * 0.7, repeats: true) { [weak self] _ in
                self?.sendRaw([0xC0, 0x00])
            }
            onConnect?()
        case 3: // PUBLISH
            guard body.count >= 2 else { return }
            let tlen = Int(body[0]) << 8 | Int(body[1])
            guard body.count >= 2 + tlen else { return }
            let topic = String(decoding: body[2..<(2 + tlen)], as: UTF8.self)
            let qos = (type >> 1) & 0x03
            let start = 2 + tlen + (qos > 0 ? 2 : 0)
            guard body.count >= start else { return }
            onMessage?(topic, Data(body[start...]))
        default: break // SUBACK, PINGRESP
        }
    }
}
