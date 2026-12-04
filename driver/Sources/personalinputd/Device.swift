import Foundation
import IOKit.hid

/// Finds the Tartarus Pro's three HID interfaces, opens them (seized when possible, so the
/// stock keystrokes do not also reach macOS) and forwards raw input reports.
final class DeviceManager {
    static let vendorID = 0x1532
    static let productID = 0x0244

    enum Interface: Int, CustomStringConvertible {
        case boot = 0      // D-pad, thumb key
        case keys = 1      // keys 01–20 (basic report 1, analog report 6)
        case control = 2   // wheel + Razer control feature report
        var description: String { ["boot", "keys", "control"][rawValue] }
    }

    final class Opened {
        let device: IOHIDDevice
        let iface: Interface
        let seized: Bool
        let buffer: UnsafeMutablePointer<UInt8>
        weak var owner: DeviceManager?
        init(device: IOHIDDevice, iface: Interface, seized: Bool, owner: DeviceManager) {
            self.device = device; self.iface = iface; self.seized = seized; self.owner = owner
            buffer = .allocate(capacity: 64)
        }
        deinit { buffer.deallocate() }
    }

    var onReady: (() -> Void)?
    var onGone: (() -> Void)?
    var onReport: ((Interface, [UInt8]) -> Void)?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private(set) var opened: [Interface: Opened] = [:]
    private var readyWork: DispatchWorkItem?
    private(set) var isReady = false

    var control: IOHIDDevice? { opened[.control]?.device }
    func isSeized(_ i: Interface) -> Bool { opened[i]?.seized ?? false }

    func start() {
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: Self.vendorID, kIOHIDProductIDKey: Self.productID,
        ] as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, dev in
            Unmanaged<DeviceManager>.fromOpaque(ctx!).takeUnretainedValue().attach(dev)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, dev in
            Unmanaged<DeviceManager>.fromOpaque(ctx!).takeUnretainedValue().detach(dev)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        log("device: waiting for Razer Tartarus Pro")
    }

    func closeAll() {
        for o in opened.values { IOHIDDeviceClose(o.device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        opened.removeAll()
    }

    private func attach(_ dev: IOHIDDevice) {
        guard let n = IOHIDDeviceGetProperty(dev, "bInterfaceNumber" as CFString) as? Int,
              let iface = Interface(rawValue: n) else { return }
        if opened[iface] != nil { return }

        var seized = true
        var r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if r != kIOReturnSuccess {
            seized = false
            r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        guard r == kIOReturnSuccess else {
            log("device: cannot open interface \(iface): \(ioErr(r)) — is Input Monitoring granted to PersonalInputService?")
            return
        }
        let o = Opened(device: dev, iface: iface, seized: seized, owner: self)
        opened[iface] = o
        IOHIDDeviceRegisterInputReportCallback(dev, o.buffer, 64, { ctx, _, _, _, _, report, len in
            let o = Unmanaged<Opened>.fromOpaque(ctx!).takeUnretainedValue()
            o.owner?.onReport?(o.iface, Array(UnsafeBufferPointer(start: report, count: len)))
        }, Unmanaged.passUnretained(o).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        log("device: opened interface \(iface)\(seized ? " (seized)" : " (shared — stock events still reach macOS)")")

        // All three interfaces show up within a few ms; act once they have settled.
        readyWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.opened[.control] != nil, !self.isReady else { return }
            self.isReady = true
            self.onReady?()
        }
        readyWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    private func detach(_ dev: IOHIDDevice) {
        guard let (iface, _) = opened.first(where: { $0.value.device == dev }) else { return }
        opened[iface] = nil
        log("device: interface \(iface) removed")
        if opened.isEmpty && isReady {
            isReady = false
            onGone?()
        }
    }
}
