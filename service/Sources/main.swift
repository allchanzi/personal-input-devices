// PersonalInputService — one app bundle that holds the macOS permissions (Input Monitoring,
// Accessibility) and supervises the repo's services as child processes, which inherit them.
//
//   PersonalInputService --agent --root <repo>       run as the LaunchAgent: start and supervise services
//   PersonalInputService --run <program> [args...]   run one tool under the app's permissions (listen, razercmd)
//   (no arguments, e.g. double-clicked)              make sure the agent runs, open the web UI
//
// Services come from service/services.json; SIGHUP re-reads it (enable/disable, new args).
// State for the web app is written to service/run/state.json.
import AppKit
import CoreGraphics
import Foundation
import IOKit.hid

let label = "dev.smallboss.personal-input-service"
let webURL = URL(string: "http://localhost:7700")!

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date())) \(s)")
    fflush(stdout)
}

struct Permissions {
    static var inputMonitoring: Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted }
    static var accessibility: Bool { CGPreflightPostEventAccess() }
    static func request() {
        if !inputMonitoring { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
        if !accessibility { _ = CGRequestPostEventAccess() }
    }
}

// MARK: - --run: one tool, then exit

func runTool(_ argv: [String]) -> Never {
    guard let tool = argv.first else { print("--run needs a program"); exit(2) }
    if !Permissions.inputMonitoring { print("PersonalInputService: Input Monitoring is not granted") }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = Array(argv.dropFirst())
    do { try p.run() } catch { print("\(tool): \(error)"); exit(2) }
    forward(to: { [p] in [p.processIdentifier] })
    p.terminationHandler = { p in DispatchQueue.main.async { exit(p.terminationStatus) } }
    dispatchMain()
}

var signalSources: [DispatchSourceSignal] = []
func forward(to pids: @escaping () -> [Int32], hup: (() -> Void)? = nil, term: (() -> Void)? = nil) {
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler {
            if sig == SIGHUP, let hup { hup(); return }
            if sig != SIGHUP, let term { term(); return }
            for pid in pids() { kill(pid, sig) }
        }
        s.resume()
        signalSources.append(s)
    }
}

// MARK: - no arguments: open the UI

func openUI() -> Never {
    // Start the agent if it is installed but not running, then open the browser.
    let k = Process()
    k.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    k.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
    try? k.run()
    k.waitUntilExit()
    for _ in 0..<30 {
        if let c = try? Data(contentsOf: webURL.appendingPathComponent("api/status")), !c.isEmpty { break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    NSWorkspace.shared.open(webURL)
    exit(0)
}

// MARK: - --agent: supervisor

struct ServiceDef: Codable, Equatable {
    var name: String
    var program: String
    var args: [String]
    var enabled: Bool
    var description: String?
}

final class Service {
    var def: ServiceDef
    var process: Process?
    var startedAt: Date?
    var restarts = 0
    var lastExit: Int32?
    var stopping = false
    var pendingStart: DispatchWorkItem?

    init(_ d: ServiceDef) { def = d }
    var pid: Int32? { process?.isRunning == true ? process!.processIdentifier : nil }
}

final class Supervisor {
    let root: URL
    let servicesFile: URL
    let logDir: URL
    let stateFile: URL
    var services: [String: Service] = [:]
    var order: [String] = []

    init(root: URL) {
        self.root = root
        servicesFile = root.appendingPathComponent("service/services.json")
        logDir = root.appendingPathComponent("service/logs")
        stateFile = root.appendingPathComponent("service/run/state.json")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func load() {
        let defs: [ServiceDef]
        do {
            defs = try JSONDecoder().decode([ServiceDef].self, from: Data(contentsOf: servicesFile))
        } catch {
            log("cannot read \(servicesFile.path): \(error)")
            return
        }
        order = defs.map(\.name)
        for d in defs {
            if let s = services[d.name] {
                let changed = s.def != d
                s.def = d
                if !d.enabled { stop(s) } else if changed { restart(s) } else if s.pid == nil { start(s) }
            } else {
                let s = Service(d)
                services[d.name] = s
                if d.enabled { start(s) }
            }
        }
        for (name, s) in services where !order.contains(name) {
            stop(s)
            services[name] = nil
        }
        writeState()
    }

    func logFile(_ s: Service) -> FileHandle? {
        let url = logDir.appendingPathComponent("\(s.def.name).log")
        // Keep logs small: start over past 5 MB.
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 5_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        h?.seekToEndOfFile()
        return h
    }

    func start(_ s: Service) {
        s.pendingStart?.cancel()
        s.pendingStart = nil
        guard s.def.enabled, s.pid == nil else { return }
        let exe = s.def.program.hasPrefix("/") ? URL(fileURLWithPath: s.def.program) : root.appendingPathComponent(s.def.program)
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            log("\(s.def.name): \(exe.path) is missing — build it first (make -C service build)")
            s.lastExit = -1
            writeState()
            retry(s, after: 30)
            return
        }
        let p = Process()
        p.executableURL = exe
        p.arguments = s.def.args.map { $0.replacingOccurrences(of: "{root}", with: root.path) }
        p.currentDirectoryURL = root
        let out = logFile(s)
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.exited(s, proc) }
        }
        do {
            try p.run()
        } catch {
            log("\(s.def.name): failed to start: \(error)")
            retry(s, after: 10)
            return
        }
        s.process = p
        s.startedAt = Date()
        s.stopping = false
        log("\(s.def.name): started (pid \(p.processIdentifier))")
        writeState()
    }

    func exited(_ s: Service, _ p: Process) {
        guard s.process === p else { return }
        s.process = nil
        s.lastExit = p.terminationStatus
        let ranFor = Date().timeIntervalSince(s.startedAt ?? Date())
        log("\(s.def.name): exited \(p.terminationStatus) after \(Int(ranFor))s")
        if s.stopping || !s.def.enabled { s.stopping = false; writeState(); return }
        // Back off when it keeps crashing; a run longer than a minute resets the counter.
        s.restarts = ranFor > 60 ? 0 : s.restarts + 1
        retry(s, after: min(30, pow(2, Double(min(s.restarts, 5)))))
        writeState()
    }

    func retry(_ s: Service, after seconds: Double) {
        let w = DispatchWorkItem { [weak self] in self?.start(s) }
        s.pendingStart = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func stop(_ s: Service, then: (() -> Void)? = nil) {
        s.pendingStart?.cancel()
        guard let p = s.process, p.isRunning else { then?(); return }
        s.stopping = true
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(pid, SIGKILL) } }
        if let then {
            let prev = p.terminationHandler
            p.terminationHandler = { proc in prev?(proc); DispatchQueue.main.async { then() } }
        }
    }

    func restart(_ s: Service) {
        stop(s) { [weak self] in self?.start(s) }
    }

    func stopAll() -> Never {
        log("stopping all services")
        for s in services.values { s.stopping = true; s.process?.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while services.values.contains(where: { $0.process?.isRunning == true }) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        for s in services.values where s.process?.isRunning == true { kill(s.process!.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: stateFile)
        exit(0)
    }

    func writeState() {
        let state: [String: Any] = [
            "pid": Int(getpid()),
            "updated": ISO8601DateFormatter().string(from: Date()),
            "permissions": ["input_monitoring": Permissions.inputMonitoring, "accessibility": Permissions.accessibility],
            "services": order.compactMap { services[$0] }.map { s -> [String: Any] in
                var o: [String: Any] = ["name": s.def.name, "enabled": s.def.enabled, "restarts": s.restarts,
                                        "description": s.def.description ?? ""]
                if let pid = s.pid { o["pid"] = Int(pid) }
                if let t = s.startedAt, s.pid != nil { o["since"] = ISO8601DateFormatter().string(from: t) }
                if let e = s.lastExit { o["last_exit"] = Int(e) }
                return o
            },
        ]
        if let d = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: stateFile, options: .atomic)
        }
    }
}

// MARK: - entry

var args = Array(CommandLine.arguments.dropFirst())
if args.first == "--run" { runTool(Array(args.dropFirst())) }
guard args.contains("--agent") else { openUI() }

let rootPath = args.firstIndex(of: "--root").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
guard let rootPath else { log("--agent needs --root <repo>"); exit(2) }

let sup = Supervisor(root: URL(fileURLWithPath: rootPath))
log("PersonalInputService starting (root \(rootPath)); input monitoring \(Permissions.inputMonitoring), accessibility \(Permissions.accessibility)")
Permissions.request()
forward(to: { [] }, hup: { log("reloading services.json"); sup.load() }, term: { sup.stopAll() })
sup.load()

// Permissions can be granted while running: refresh the state file so the web app sees it.
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in sup.writeState() }
RunLoop.main.run()
