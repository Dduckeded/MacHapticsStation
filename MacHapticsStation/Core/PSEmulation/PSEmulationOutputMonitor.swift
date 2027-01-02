import Foundation
import IOKit
import IOKit.hid

/// Listens for game-authored DualSense output reports on the virtual pad.
///
/// OJD already owns the virtual HID device. When `listenForGameOutput` is on,
/// Station opens that `054C:0CE6` device (not the physical pad) and parses
/// output reports. Opening HID can prompt for Input Monitoring, so the session
/// leaves this monitor stopped unless the config asks for it.
final class PSEmulationOutputMonitor {
    var onReport: ((DualSenseOutputState) -> Void)?

    private let lock = NSLock()
    private var manager: IOHIDManager?
    private var started = false
    private(set) var lastError: String?
    private(set) var reportsSeen = 0

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: DualSenseHID.sonyVendorID,
            kIOHIDProductIDKey as String: DualSenseHID.usbProductID,
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportCallback(manager, { context, _, _, _, reportID, report, length in
            guard let context else { return }
            let monitor = Unmanaged<PSEmulationOutputMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.handle(reportID: reportID, report: report, length: length)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let status = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard status == kIOReturnSuccess else {
            lastError = String(format: "Could not open DualSense HID manager (0x%08X)", status)
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            return
        }
        self.manager = manager
        started = true
        lastError = nil
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard started, let manager else { return }
        IOHIDManagerRegisterInputReportCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
        started = false
    }

    /// Test / OJD-watch entry: feed raw output-report bytes without opening HID.
    func ingest(_ bytes: [UInt8]) {
        guard let state = try? DualSenseOutputReportParser.parse(bytes) else { return }
        reportsSeen += 1
        onReport?(state)
    }

    private func handle(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        var bytes = [UInt8](repeating: 0, count: Int(length))
        for i in 0..<Int(length) {
            bytes[i] = report[i]
        }
        if bytes.first != UInt8(reportID) && reportID != 0 {
            bytes.insert(UInt8(reportID), at: 0)
        }
        // Input reports share this callback on some stacks; only parse output IDs
        // and 47-byte set-state blocks.
        let id = bytes.first ?? 0
        guard id == DualSenseHID.usbOutputReportID
                || id == DualSenseHID.bluetoothOutputReportID
                || (id == DualSenseHID.usbInputReportID && bytes.count >= 48 && bytes.count != 64)
        else { return }
        ingest(bytes)
    }
}
