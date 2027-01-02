import Foundation
import IOKit
import IOKit.hid

/// Destination for translated DualSense rumble. Hardware sinks stay closed
/// unless `allowHardwareOutput` is set, so a session can run without touching
/// a pad the user is already holding.
protocol PSEmulationRumbleSinking: AnyObject {
    var lastIntensities: DualSenseRumbleTranslator.Intensities { get }
    func apply(_ intensities: DualSenseRumbleTranslator.Intensities)
    func stop()
}

/// Records intensities and never opens a HID device. Default sink for offline
/// work and for the live-game constraint.
final class PSEmulationLogRumbleSink: PSEmulationRumbleSinking {
    private(set) var lastIntensities = DualSenseRumbleTranslator.Intensities.zero
    private(set) var history: [DualSenseRumbleTranslator.Intensities] = []

    func apply(_ intensities: DualSenseRumbleTranslator.Intensities) {
        lastIntensities = intensities
        history.append(intensities)
    }

    func stop() {
        lastIntensities = .zero
    }
}

/// Minimal Flydigi APEX-class rumble writer. Overlaps the generic forwarding
/// layer another worker is building in `Core/HapticsForwarding/` — keep this
/// copy local until those two are consolidated.
///
/// Does not open a device until `openIfNeeded()` is called, and `openIfNeeded`
/// is a no-op unless hardware output is explicitly allowed.
final class PSEmulationFlydigiRumbleSink: PSEmulationRumbleSinking {
    private let allowHardwareOutput: Bool
    private let lock = NSLock()
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var opened = false
    private(set) var lastIntensities = DualSenseRumbleTranslator.Intensities.zero
    private(set) var lastError: String?

    init(allowHardwareOutput: Bool) {
        self.allowHardwareOutput = allowHardwareOutput
    }

    deinit {
        closeDevice()
    }

    func apply(_ intensities: DualSenseRumbleTranslator.Intensities) {
        lastIntensities = intensities
        guard allowHardwareOutput else { return }
        lock.lock()
        defer { lock.unlock() }
        openIfNeededLocked()
        sendHaptic(low: UInt8((intensities.low * 255).rounded()),
                   high: UInt8((intensities.high * 255).rounded()))
    }

    func stop() {
        lastIntensities = .zero
        guard allowHardwareOutput else { return }
        lock.lock()
        defer { lock.unlock() }
        if opened {
            sendHaptic(low: 0, high: 0)
        }
        closeDeviceLocked()
    }

    /// Intentionally separate from `init` so constructing a session cannot
    /// prompt for Input Monitoring or write to a pad.
    func openIfNeeded() {
        guard allowHardwareOutput else { return }
        lock.lock()
        defer { lock.unlock() }
        openIfNeededLocked()
    }

    private func openIfNeededLocked() {
        guard !opened else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [kIOHIDVendorIDKey as String: 0x37D7],
            [kIOHIDVendorIDKey as String: 0x3537],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
        let openStatus = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openStatus == kIOReturnSuccess else {
            lastError = String(format: "IOHIDManagerOpen failed (0x%08X)", openStatus)
            return
        }
        self.manager = manager
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let chosen = devices.first else {
            lastError = "No Flydigi HID device"
            return
        }
        let deviceStatus = IOHIDDeviceOpen(chosen, IOOptionBits(kIOHIDOptionsTypeNone))
        guard deviceStatus == kIOReturnSuccess else {
            lastError = String(format: "IOHIDDeviceOpen failed (0x%08X)", deviceStatus)
            return
        }
        device = chosen
        opened = true
        lastError = nil
        sendAcquire()
    }

    private func sendAcquire() {
        var packet = [UInt8](repeating: 0, count: 32)
        packet[0] = 0x03
        packet[1] = 0x5A
        packet[2] = 0xA5
        packet[3] = 0x1C
        packet[4] = 23
        packet[5] = 1
        packet[6] = 0x53
        packet[7] = 0x44
        packet[8] = 0x4C
        writePacket(&packet)
    }

    private func sendHaptic(low: UInt8, high: UInt8) {
        var packet: [UInt8] = [0x03, 0x5A, 0xA5, 0x12, 0x06, low, high, 0, 0, 0]
        writePacket(&packet)
    }

    private func writePacket(_ packet: inout [UInt8]) {
        guard let device else { return }
        // APEX 6 uses unnumbered reports: the 0x03 ID is sent as 0x00.
        let reportID: CFIndex = 0
        var payload = packet
        if payload[0] == 0x03 {
            payload[0] = 0
        }
        if payload.count < 32 {
            payload.append(contentsOf: repeatElement(0, count: 32 - payload.count))
        }
        _ = payload.withUnsafeBufferPointer { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, reportID, base, buffer.count)
        }
    }

    private func closeDevice() {
        lock.lock()
        defer { lock.unlock() }
        closeDeviceLocked()
    }

    private func closeDeviceLocked() {
        if let device {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        device = nil
        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
        opened = false
    }
}
