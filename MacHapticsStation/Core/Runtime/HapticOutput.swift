import Foundation
import IOKit
import IOKit.hid

// MARK: - Rumble output
//
// Flydigi APEX 6 protocol from SDL_hidapi_flydigi.c (V2):
//   numbered command report ID 0x03, magic 0x5A 0xA5
//   haptic command 0x12, length 6, left/low motor, right/high motor
//   APEX 6 (PID 0x2502) uses *unnumbered* reports: the 0x03 ID is sent as 0x00
//
// Packet (SDL HIDAPI_DriverFlydigi_RumbleJoystick, V2 path):
//   [report, 0x5A, 0xA5, 0x12, 0x06, low, high, 0, 0, 0]
//   low/high are the high bytes of the 16-bit SDL rumble values (0…255).
//
// Acquire heartbeat (command 0x1C) is sent so third-party rumble is accepted.
// Vendor HID pages on this pad: 0xFFA0 (32-byte I/O) and 0xFFEE (64-byte).

protocol RumbleOutput: AnyObject {
    var isConnected: Bool { get }
    func setRumble(low: Float, high: Float)
    func stop()
}

/// Placeholder for non-Flydigi pads. Real generic HID rumble is a later milestone.
final class LogRumbleOutput: RumbleOutput {
    private(set) var isConnected = false
    private var lastLow: Float = -1
    private var lastHigh: Float = -1

    func setRumble(low: Float, high: Float) {
        let l = min(1, max(0, low))
        let h = min(1, max(0, high))
        if abs(l - lastLow) < 0.02 && abs(h - lastHigh) < 0.02 { return }
        lastLow = l
        lastHigh = h
        if l > 0.01 || h > 0.01 {
            fputs(String(format: "[rumble-log] low=%.2f high=%.2f\n", l, h), stderr)
        }
    }

    func stop() {
        lastLow = 0
        lastHigh = 0
    }
}

/// Flydigi APEX 6 rumble over IOKit HID.
final class FlydigiRumbleOutput: RumbleOutput {
    static let usbVendorID = 0x37D7
    static let bluetoothVendorID = 0x3537
    static let apex6ProductID = 0x2502

    private static let cmdReportID: UInt8 = 0x03
    private static let magic1: UInt8 = 0x5A
    private static let magic2: UInt8 = 0xA5
    private static let hapticCommand: UInt8 = 0x12
    private static let acquireCommand: UInt8 = 0x1C
    private static let vendorPageFFA0 = 0xFFA0
    private static let vendorPageFFEE = 0xFFEE

    private let lock = NSLock()
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var usesUnnumberedReports = true
    private var maxOutputReport = 32
    private var lastLowByte: UInt8 = 0
    private var lastHighByte: UInt8 = 0
    private var lastSend = Date.distantPast
    private var heartbeatTimer: DispatchSourceTimer?
    private(set) var isConnected = false
    private(set) var lastError: String?

    init() {
        openDevice()
    }

    deinit {
        stop()
        closeDevice()
    }

    static func isPadConnected() -> Bool {
        !matchingDevices().isEmpty
    }

    func setRumble(low: Float, high: Float) {
        let lowByte = UInt8((min(1, max(0, low)) * 255).rounded())
        let highByte = UInt8((min(1, max(0, high)) * 255).rounded())
        lock.lock()
        defer { lock.unlock() }
        guard isConnected, device != nil else { return }
        let now = Date()
        let changed = lowByte != lastLowByte || highByte != lastHighByte
        let refresh = (lowByte > 0 || highByte > 0) && now.timeIntervalSince(lastSend) > 0.04
        guard changed || refresh else { return }
        lastLowByte = lowByte
        lastHighByte = highByte
        lastSend = now
        sendHaptic(low: lowByte, high: highByte)
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        if isConnected {
            sendHaptic(low: 0, high: 0)
        }
        lastLowByte = 0
        lastHighByte = 0
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    /// Short rumble used by Tools/test-runtime.swift --rumble.
    func playTestRumble(duration: TimeInterval = 0.35) {
        setRumble(low: 0.7, high: 0.45)
        Thread.sleep(forTimeInterval: duration)
        setRumble(low: 0, high: 0)
    }

    // MARK: - Device open

    private func openDevice() {
        var openedManager: IOHIDManager?
        let devices = Self.matchingDevices { openedManager = $0 }
        guard let chosen = Self.preferProtocolInterface(devices) else {
            if let openedManager {
                IOHIDManagerClose(openedManager, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            lastError = "Flydigi APEX 6 HID interface not found"
            return
        }
        manager = openedManager

        let openStatus = IOHIDDeviceOpen(chosen, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openStatus == kIOReturnSuccess else {
            lastError = String(format: "IOHIDDeviceOpen failed (0x%08X); Input Monitoring may be required", openStatus)
            return
        }

        let usagePage = Self.intProperty(chosen, key: kIOHIDPrimaryUsagePageKey) ?? 0
        let productID = Self.intProperty(chosen, key: kIOHIDProductIDKey) ?? 0
        let vendorID = Self.intProperty(chosen, key: kIOHIDVendorIDKey) ?? 0
        let maxOut = Self.intProperty(chosen, key: kIOHIDMaxOutputReportSizeKey) ?? 32

        device = chosen
        maxOutputReport = max(maxOut, 10)
        // SDL: APEX 6 / Vader 5 V2 use unnumbered reports.
        usesUnnumberedReports = (vendorID == Self.usbVendorID && productID == Self.apex6ProductID)
            || usagePage == Self.vendorPageFFA0
            || usagePage == Self.vendorPageFFEE
        isConnected = true
        lastError = nil

        sendAcquire(true)
        startHeartbeat()
    }

    private func closeDevice() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        if let device {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        device = nil
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
        isConnected = false
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.sendAcquire(true)
            self.lock.unlock()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    // MARK: - Packets

    private func sendHaptic(low: UInt8, high: UInt8) {
        var packet: [UInt8] = [
            Self.cmdReportID,
            Self.magic1,
            Self.magic2,
            Self.hapticCommand,
            6,
            low,
            high,
            0, 0, 0
        ]
        writePacket(&packet)
    }

    private func sendAcquire(_ acquire: Bool) {
        var packet = [UInt8](repeating: 0, count: 32)
        packet[0] = Self.cmdReportID
        packet[1] = Self.magic1
        packet[2] = Self.magic2
        packet[3] = Self.acquireCommand
        packet[4] = 23
        packet[5] = acquire ? 1 : 0
        let tag: [UInt8] = [0x53, 0x44, 0x4C] // "SDL"
        for (i, byte) in tag.enumerated() {
            packet[6 + i] = byte
        }
        writePacket(&packet)
    }

    private func writePacket(_ packet: inout [UInt8]) {
        guard let device else { return }
        if usesUnnumberedReports && packet[0] == Self.cmdReportID {
            packet[0] = 0
        }
        if packet.count < maxOutputReport {
            packet.append(contentsOf: repeatElement(0, count: maxOutputReport - packet.count))
        }

        let reportID: CFIndex
        let payload: [UInt8]
        if usesUnnumberedReports {
            // hidapi treats the first byte as the report ID; unnumbered → ID 0.
            reportID = 0
            payload = Array(packet.dropFirst())
        } else {
            reportID = CFIndex(packet[0])
            payload = Array(packet.dropFirst())
        }

        let status = payload.withUnsafeBufferPointer { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                reportID,
                base,
                buffer.count
            )
        }
        if status != kIOReturnSuccess {
            // Fallback: some stacks want the report ID inside the buffer.
            var numbered = packet
            if usesUnnumberedReports {
                numbered[0] = Self.cmdReportID
            }
            _ = numbered.withUnsafeBufferPointer { buffer -> IOReturn in
                guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
                return IOHIDDeviceSetReport(
                    device,
                    kIOHIDReportTypeOutput,
                    CFIndex(numbered[0]),
                    base,
                    buffer.count
                )
            }
        }
    }

    // MARK: - Enumeration

    /// Enumerate matching HID interfaces. The returned manager must stay open
    /// for as long as the devices are used; pass `keepManager` to retain it.
    private static func matchingDevices(keepManager: ((IOHIDManager) -> Void)? = nil) -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Match Flydigi USB vendor broadly; APEX 6 PID is filtered below.
        // A VID+PID dictionary can miss composite interfaces on some macOS builds.
        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey: usbVendorID],
            [kIOHIDVendorIDKey: bluetoothVendorID]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, false)

        func collect(from manager: IOHIDManager) -> [IOHIDDevice] {
            guard let copied = IOHIDManagerCopyDevices(manager) else { return [] }
            return (copied as NSSet).compactMap { $0 as! IOHIDDevice? }.filter { device in
                let vid = intProperty(device, key: kIOHIDVendorIDKey) ?? 0
                let pid = intProperty(device, key: kIOHIDProductIDKey) ?? 0
                if vid == usbVendorID && (pid == apex6ProductID || pid == 0x2501) { return true }
                // Bluetooth variant: accept Flydigi 0x3537 when the product looks like Apex / a pad.
                if vid == bluetoothVendorID {
                    let name = (stringProperty(device, key: kIOHIDProductKey) ?? "").lowercased()
                    return name.contains("flydigi") || name.contains("apex") || pid == apex6ProductID
                }
                return false
            }
        }

        var devices = collect(from: manager)
        if devices.isEmpty {
            // Fallback: enumerate every HID device and keep Flydigi interfaces.
            let broad = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(broad, nil)
            IOHIDManagerOpen(broad, IOOptionBits(kIOHIDOptionsTypeNone))
            devices = collect(from: broad)
            IOHIDManagerClose(broad, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        if let keepManager {
            keepManager(manager)
        } else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        return devices
    }

    private static func preferProtocolInterface(_ devices: [IOHIDDevice]) -> IOHIDDevice? {
        let ranked = devices.sorted { lhs, rhs in
            rank(lhs) < rank(rhs)
        }
        return ranked.first
    }

    private static func rank(_ device: IOHIDDevice) -> Int {
        let page = intProperty(device, key: kIOHIDPrimaryUsagePageKey) ?? 0
        if page == vendorPageFFA0 { return 0 }
        if page == vendorPageFFEE { return 1 }
        return 2
    }

    private static func intProperty(_ device: IOHIDDevice, key: String) -> Int? {
        guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        if let intValue = value as? Int { return intValue }
        return nil
    }

    private static func stringProperty(_ device: IOHIDDevice, key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }
}

// MARK: - Category → envelope → motors

/// Receives the stem-separation layer's motor intensities (see
/// Core/AudioSeparation/). HapticOutput combines them additively with the
/// whole-mix category envelope: per motor, max(category, stem).
extension HapticOutput: StemHapticSink {}

/// Applies HapticGains attack / release envelopes and drives a RumbleOutput.
final class HapticOutput: @unchecked Sendable {
    private let rumble: RumbleOutput
    private let lock = NSLock()

    private var currentCategory: HapticCategory?
    private var currentGains = ProfileDefaults.gains[.other]!
    private var envelope: Float = 0
    private var targetEnvelope: Float = 0
    private var lastTick = Date()

    // Stem-separation layer (additive; nil/0 = layer off).
    private var stemLow: Float = 0
    private var stemHigh: Float = 0

    init(rumble: RumbleOutput) {
        self.rumble = rumble
    }

    var isControllerConnected: Bool { rumble.isConnected }

    /// Latest per-motor intensity from the stem-separation layer (0...1).
    /// Called on the separator's background queue; applied on the next
    /// per-hop update() tick (≤ ~10.7 ms later).
    func setStemLayer(low: Float, high: Float) {
        lock.lock()
        stemLow = min(1, max(0, low))
        stemHigh = min(1, max(0, high))
        lock.unlock()
    }

    func clearStemLayer() {
        lock.lock()
        stemLow = 0
        stemHigh = 0
        lock.unlock()
    }

    /// Call once per classified hop. `active` is false when audio is silent
    /// or the category should release.
    func update(category: HapticCategory, gains: HapticGains, active: Bool, dt: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }

        let categoryChanged = currentCategory != nil && currentCategory != category
        if !active {
            targetEnvelope = 0
            currentGains = gains
        } else if currentCategory == nil || envelope <= 0.001 {
            // Rising edge: attack toward the new category.
            currentCategory = category
            currentGains = gains
            targetEnvelope = 1
        } else if categoryChanged {
            // Category change: release the old envelope; the next rising
            // edge (or continued activity after release) attacks the new one.
            targetEnvelope = 0
            currentCategory = category
            currentGains = gains
        } else {
            currentCategory = category
            currentGains = gains
            targetEnvelope = 1
        }

        let stepTime: Float
        if targetEnvelope > envelope {
            stepTime = Float(max(currentGains.attack, 0.001))
        } else {
            stepTime = Float(max(currentGains.release, 0.001))
        }
        let delta = Float(dt) / stepTime
        if envelope < targetEnvelope {
            envelope = min(targetEnvelope, envelope + delta)
        } else if envelope > targetEnvelope {
            envelope = max(targetEnvelope, envelope - delta)
        }

        if !active && envelope <= 0.001 {
            currentCategory = nil
        } else if categoryChanged && envelope <= 0.001 && active {
            targetEnvelope = 1
        }

        let low = Float(currentGains.lowGain) * envelope
        let high = Float(currentGains.highGain) * envelope
        // Additive stem-separation layer: can only add intensity, never
        // mute the whole-mix classifier path.
        let combinedLow = max(low, stemLow)
        let combinedHigh = max(high, stemHigh)
        rumble.setRumble(low: combinedLow, high: combinedHigh)
        lastTick = Date()
    }

    func stop() {
        lock.lock()
        envelope = 0
        targetEnvelope = 0
        currentCategory = nil
        stemLow = 0
        stemHigh = 0
        lock.unlock()
        rumble.setRumble(low: 0, high: 0)
        rumble.stop()
    }
}
