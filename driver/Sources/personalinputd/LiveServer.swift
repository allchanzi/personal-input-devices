import Foundation
import Network

/// Read-only live state for the devices web app (app/), on http://127.0.0.1:<port>/api/live
/// as server-sent events: depth per key, held inputs and the active layer, at most 30/s.
/// Config editing lives in the app, which writes config.yaml and sends SIGHUP.
final class LiveServer {
    let port: UInt16
    var snapshot: () -> [String: Any] = { [:] }
    /// POST /api/preview with a JSON body (empty object = end the preview). Returns an error or nil.
    var onPreview: ((Data) -> String?)?
    /// GET /api/capture waits (up to ~10 s) for the next shortcut pressed anywhere and answers
    /// {"key":"ctrl+left"}, {"cancelled":true}, {"timeout":true} or {"error":…}.
    /// POST /api/capture/cancel ends a waiting capture. Both need `X-Devices: 1`, which a web page
    /// can only send after a CORS preflight this server never answers.
    var capture: ShortcutCapture?

    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var timer: Timer?
    private var last = ""

    init(port: UInt16) { self.port = port }

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        do { listener = try NWListener(using: params) } catch {
            log("live: cannot listen on \(port): \(error)")
            return
        }
        listener?.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener?.stateUpdateHandler = { [port] s in
            if case .ready = s { log("live: http://127.0.0.1:\(port)/api/live") }
            if case .failed(let e) = s { log("live: listener failed: \(e)") }
        }
        listener?.start(queue: .main)
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: .main)
        read(c, Data())
    }

    /// Reads one request (headers + Content-Length body, at most 256 KiB).
    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, _ in
            guard let self, let data else { c.cancel(); return }
            let buf = acc + data
            guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if done || buf.count > 262_144 { c.cancel() } else { self.read(c, buf) }
                return
            }
            let head = String(decoding: buf[..<sep.lowerBound], as: UTF8.self)
            let first = head.split(separator: "\r\n").first ?? ""
            if first.hasPrefix("GET /api/capture ") || first.hasPrefix("POST /api/capture/cancel ") {
                let trusted = head.split(separator: "\r\n").contains { l in
                    let p = l.split(separator: ":", maxSplits: 1)
                    return p.count == 2 && p[0].lowercased() == "x-devices" && p[1].trimmingCharacters(in: .whitespaces) == "1"
                }
                guard trusted, let capture = self.capture else {
                    Self.reply(c, "403 Forbidden", ["error": trusted ? "capture unavailable" : "missing X-Devices header"])
                    return
                }
                if first.hasPrefix("POST ") {
                    capture.cancel()
                    Self.reply(c, "200 OK", ["ok": true])
                } else {
                    self.startCapture(c, capture)
                }
                return
            }
            if first.hasPrefix("POST /api/preview ") {
                let len = head.split(separator: "\r\n").compactMap { l -> Int? in
                    let p = l.split(separator: ":", maxSplits: 1)
                    return p.count == 2 && p[0].lowercased() == "content-length" ? Int(p[1].trimmingCharacters(in: .whitespaces)) : nil
                }.first ?? 0
                let body = buf[sep.upperBound...]
                if body.count < len && len <= 262_144 && !done { self.read(c, buf); return }
                let err = self.onPreview?(Data(body.prefix(len)))
                let out = err.map { "{\"error\":\(String(decoding: (try? JSONSerialization.data(withJSONObject: [$0], options: [.fragmentsAllowed])) ?? Data("[\"?\"]".utf8), as: UTF8.self).dropFirst().dropLast())}" } ?? "{\"ok\":true}"
                let status = err == nil ? "200 OK" : "400 Bad Request"
                c.send(content: Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(out.utf8.count)\r\nConnection: close\r\n\r\n\(out)".utf8),
                       completion: .contentProcessed { _ in c.cancel() })
                return
            }
            guard first.hasPrefix("GET /api/live ") else {
                let body = "not found"
                c.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n\(body)".utf8),
                       completion: .contentProcessed { _ in c.cancel() })
                return
            }
            self.subscribe(c)
        }
    }

    private func startCapture(_ c: NWConnection, _ capture: ShortcutCapture) {
        var open = true
        capture.start { outcome in
            guard open else { return }
            open = false
            let body: [String: Any]
            switch outcome {
            case .key(let k): body = ["key": k]
            case .cancelled: body = ["cancelled": true]
            case .timeout: body = ["timeout": true]
            case .error(let e, let pressed): body = ["error": e, "pressed": pressed]
            }
            Self.reply(c, "200 OK", body)
        }
        // The caller went away (closed the request): stop capturing rather than eat a key later.
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            guard open, isComplete || error != nil else { return }
            open = false
            capture.cancel()
            c.cancel()
        }
    }

    private static func reply(_ c: NWConnection, _ status: String, _ obj: [String: Any]) {
        let out = String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
        c.send(content: Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(out.utf8.count)\r\nConnection: close\r\n\r\n\(out)".utf8),
               completion: .contentProcessed { _ in c.cancel() })
    }

    private func subscribe(_ c: NWConnection) {
        let h = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        let id = ObjectIdentifier(c)
        clients[id] = c
        c.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed, .cancelled: self?.clients[id] = nil
            default: break
            }
        }
        last = ""
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.push() }
        }
    }

    private func push() {
        if clients.isEmpty { timer?.invalidate(); timer = nil; return }
        guard let d = try? JSONSerialization.data(withJSONObject: snapshot(), options: [.sortedKeys]) else { return }
        let s = String(decoding: d, as: UTF8.self)
        if s == last { return }
        last = s
        let msg = Data("data: \(s)\n\n".utf8)
        for (id, c) in clients {
            c.send(content: msg, completion: .contentProcessed { [weak self] err in
                if err != nil { self?.clients[id] = nil; c.cancel() }
            })
        }
    }
}
