import Foundation

private let logFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()

var verboseLogging = false

func log(_ message: String) {
    print("\(logFormatter.string(from: Date())) \(message)")
    fflush(stdout)
}

func debug(_ message: @autoclosure () -> String) {
    if verboseLogging { log(message()) }
}

func hex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

func ioErr(_ r: IOReturn) -> String { String(format: "0x%08x", UInt32(bitPattern: r)) }
