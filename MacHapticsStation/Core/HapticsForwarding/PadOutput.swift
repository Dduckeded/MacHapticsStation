import CoreHaptics
import Foundation
import ForceFeedback
import GameController
import IOKit
import IOKit.hid

// MARK: - Output sinks
//
// One sink per physical pad, chosen by `PadOutputRouter` in priority order:
//   1. GameControllerHapticsSink — GCController + CHHapticEngine per
//      actuator locality (handles + triggers), plus DualSense adaptive
//      trigger vibration. Works for anything GC can see (Xbox, DualSense,
//      DualShock 4, Joy-Con, …).
//   2. ForceFeedbackRumbleSink — IOKit HID force feedback (the classic
//      ForceFeedback plug-in path SDL uses on macOS) for HID pads GC can't
//      drive.
//   3. DualSenseHIDRumbleSink — raw DualSense output reports (USB 0x02 /
//      BT 0x31 + CRC) when the pad is connected directly and neither of the
//      above could be set up.

protocol PadRumbleSink: AnyObject {
    /// Human-readable sink description for logs.
    var sinkDescription: String { get }
    var isReady: Bool { get }
    var lastError: String? { get }
    func apply(_ levels: PadActuatorLevels)
    func stopAll()
}

// MARK: - GameController + CoreHaptics

final class GameControllerHapticsSink: PadRumbleSink {
    private let controller: GCController
    private let config: HapticsForwardingConfig
    private let translator: HapticChannelTranslator
    private let lock = NSLock()

    private struct LocalityEngine {
        let locality: GCHapticsLocality
        let engine: CHHapticEngine
        let player: CHHapticPatternPlayer
    }

    private var engines: [LocalityEngine] = []
    private var dualSense: GCDualSenseGamepad?
    private(set) var lastError: String?
    private var lastNonSilent = Date.distantPast
    private var stopped = true

    var sinkDescription: String { "GameController haptics (\(controller.vendorName ?? "controller"))" }
    var isReady: Bool { !engines.isEmpty }

    init(controller: GCController, config: HapticsForwardingConfig, translator: HapticChannelTranslator) {
        self.controller = controller
        self.config = config
        self.translator = translator
        dualSense = controller.extendedGamepad as? GCDualSenseGamepad
        buildEngines()
    }

    private func buildEngines() {
        guard let haptics = controller.haptics else {
            lastError = "controller exposes no GCDeviceHaptics"
            return
        }
        let supported = haptics.supportedLocalities
        let wanted: [GCHapticsLocality] = [.leftHandle, .rightHandle, .leftTrigger, .rightTrigger]
        var targets = wanted.filter { supported.contains($0) }
        if targets.isEmpty {
            // Single-actuator (or unknown-locality) pads get the default
            // engine driven by the combined level.
            targets = supported.contains(.default) ? [.default] : []
        }
        for locality in targets {
            guard let engine = haptics.createEngine(withLocality: locality) else { continue }
            do {
                engine.isAutoShutdownEnabled = false
                try engine.start()
                let event = CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.55),
                    ],
                    relativeTime: 0,
                    duration: 3600
                )
                let pattern = try CHHapticPattern(events: [event], parameters: [])
                let player = try engine.makePlayer(with: pattern)
                try player.start(atTime: engine.currentTime)
                engines.append(LocalityEngine(locality: locality, engine: engine, player: player))
            } catch {
                lastError = "locality \(locality.rawValue): \(error.localizedDescription)"
            }
        }
        if engines.isEmpty && lastError == nil {
            lastError = "no usable haptic locality"
        }
    }

    func apply(_ levels: PadActuatorLevels) {
        lock.lock()
        defer { lock.unlock() }
        let silent = levels.combined < 0.015
        let now = Date()
        if !silent {
            lastNonSilent = now
        } else if now.timeIntervalSince(lastNonSilent) > config.silenceTimeout {
            stopLocked()
            return
        }

        if stopped, !silent {
            restartPlayers()
        }
        for target in engines {
            let value: Float
            switch target.locality {
            case .leftHandle: value = levels.leftHandle
            case .rightHandle: value = levels.rightHandle
            case .leftTrigger: value = levels.leftTrigger
            case .rightTrigger: value = levels.rightTrigger
            default: value = levels.combined
            }
            let parameter = CHHapticDynamicParameter(
                parameterID: .hapticIntensityControl,
                value: max(0, min(1, value)),
                relativeTime: 0
            )
            try? target.player.sendParameters([parameter], atTime: target.engine.currentTime)
        }
        applyDualSenseTriggers(levels: levels, silent: silent)
        stopped = silent
    }

    private func applyDualSenseTriggers(levels: PadActuatorLevels, silent: Bool) {
        guard config.dualSenseTriggerEffects, let dualSense else { return }
        let frequency = max(0, min(1, config.dualSenseTriggerFrequency))
        if silent || levels.leftTrigger < 0.015 {
            dualSense.leftTrigger.setModeOff()
        } else {
            dualSense.leftTrigger.setModeVibration(
                amplitudes: Self.uniformAmplitudes(levels.leftTrigger),
                frequency: frequency
            )
        }
        if silent || levels.rightTrigger < 0.015 {
            dualSense.rightTrigger.setModeOff()
        } else {
            dualSense.rightTrigger.setModeVibration(
                amplitudes: Self.uniformAmplitudes(levels.rightTrigger),
                frequency: frequency
            )
        }
    }

    /// Ten equal positional amplitudes (all trigger positions vibrate alike).
    private static func uniformAmplitudes(_ value: Float) -> GCDualSenseAdaptiveTrigger.PositionalAmplitudes {
        let v = max(0, min(1, value))
        return GCDualSenseAdaptiveTrigger.PositionalAmplitudes(values: (v, v, v, v, v, v, v, v, v, v))
    }

    private func restartPlayers() {
        for target in engines {
            try? target.player.start(atTime: target.engine.currentTime)
        }
    }

    private func stopLocked() {
        for target in engines {
            let zero = CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: 0, relativeTime: 0)
            try? target.player.sendParameters([zero], atTime: target.engine.currentTime)
            try? target.player.stop(atTime: target.engine.currentTime)
        }
        dualSense?.leftTrigger.setModeOff()
        dualSense?.rightTrigger.setModeOff()
        stopped = true
    }

    func stopAll() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }
}

// MARK: - IOKit ForceFeedback

/// Classic macOS force feedback (FFCreateDevice → sine effect), the same
/// path SDL's darwin joystick backend uses for HID pads. One periodic effect
/// whose magnitude is updated per frame; updates are throttled to ~20 Hz and
/// skipped when the change is imperceptible.
final class ForceFeedbackRumbleSink: PadRumbleSink {
    private let lock = NSLock()
    private var hidDevice: IOHIDDevice?
    private var device: FFDeviceObjectReference?
    private var effect: FFEffectObjectReference?
    private var effectStruct: FFEFFECT?
    private var periodic: UnsafeMutablePointer<FFPERIODIC>?
    private var axes: UnsafeMutablePointer<UInt32>?
    private var direction: UnsafeMutablePointer<Int32>?
    private(set) var lastError: String?
    private var lastMagnitude: Int32 = -1
    private var lastSend = Date.distantPast
    private let minInterval: TimeInterval = 0.05

    var sinkDescription: String { "IOKit force feedback" }
    var isReady: Bool { effect != nil }

    /// `hidDevice` is the pad's IOHIDDevice; it is opened (shared, output
    /// only — no Input Monitoring) so its force-feedback service can be
    /// used. A non-FF pad leaves this sink not-ready.
    init(hidDevice: IOHIDDevice) {
        self.hidDevice = hidDevice
        guard IOHIDDeviceOpen(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            lastError = "IOHIDDeviceOpen failed"
            return
        }
        let service = IOHIDDeviceGetService(hidDevice)
        guard service != 0 else {
            lastError = "no IOHID service"
            return
        }
        var deviceRef: FFDeviceObjectReference?
        guard FFCreateDevice(service, &deviceRef) == FF_OK, let deviceRef else {
            lastError = "FFCreateDevice failed (device has no force feedback)"
            return
        }
        device = deviceRef
        FFDeviceSendForceFeedbackCommand(deviceRef, FFCommandFlag(FFSFFC_RESET))
        FFDeviceSendForceFeedbackCommand(deviceRef, FFCommandFlag(FFSFFC_SETACTUATORSON))

        // SDL's CreateRumbleEffectData shape: 2-axis cartesian sine, 1 s
        // period, gain 10000, long duration.
        let periodicPtr = UnsafeMutablePointer<FFPERIODIC>.allocate(capacity: 1)
        periodicPtr.initialize(to: FFPERIODIC(dwMagnitude: 0, lOffset: 0, dwPhase: 0, dwPeriod: 1_000_000))
        periodic = periodicPtr
        let axesPtr = UnsafeMutablePointer<UInt32>.allocate(capacity: 2)
        axesPtr.initialize(repeating: 0, count: 2)
        axes = axesPtr
        let directionPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
        directionPtr.initialize(repeating: 0, count: 2)
        direction = directionPtr

        var struct_ = FFEFFECT()
        struct_.dwSize = UInt32(MemoryLayout<FFEFFECT>.size)
        struct_.dwFlags = UInt32(FFEFF_OBJECTOFFSETS) | UInt32(FFEFF_CARTESIAN)
        struct_.dwDuration = 3_600_000_000
        struct_.dwGain = 10_000
        struct_.dwTriggerButton = UInt32(FFEB_NOTRIGGER)
        struct_.cAxes = 2
        struct_.rgdwAxes = axesPtr
        struct_.rglDirection = directionPtr
        struct_.cbTypeSpecificParams = UInt32(MemoryLayout<FFPERIODIC>.size)
        struct_.lpvTypeSpecificParams = UnsafeMutableRawPointer(periodicPtr)

        var effectRef: FFEffectObjectReference?
        guard FFDeviceCreateEffect(deviceRef, Self.sineEffectID(), &struct_, &effectRef) == FF_OK,
              let effectRef else {
            lastError = "FFDeviceCreateEffect failed"
            return
        }
        effectStruct = struct_
        effect = effectRef
    }

    deinit {
        if let effect {
            FFEffectStop(effect)
            if let device { FFDeviceReleaseEffect(device, effect) }
        }
        periodic?.deallocate()
        axes?.deallocate()
        direction?.deallocate()
        if let device { FFReleaseDevice(device) }
        if let hidDevice { IOHIDDeviceClose(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone)) }
    }

    /// kFFEffectType_Sine_ID (E559C463-C5CD-11D6-8A1C-00039353BD00). The
    /// header defines it via a C macro, which Swift cannot import.
    static func sineEffectID() -> CFUUID {
        CFUUIDCreateFromString(nil, "E559C463-C5CD-11D6-8A1C-00039353BD00" as CFString)
    }

    func apply(_ levels: PadActuatorLevels) {
        lock.lock()
        defer { lock.unlock() }
        guard let effect, let periodic else { return }
        // FF has a single magnitude: the louder of the two motor channels.
        let magnitude = translatorLikeMagnitude(levels)
        let now = Date()
        let changed = abs(magnitude - lastMagnitude) >= 200
        if magnitude == 0, lastMagnitude == 0 { return }
        guard changed || now.timeIntervalSince(lastSend) >= minInterval * 4 else { return }
        guard now.timeIntervalSince(lastSend) >= minInterval else { return }
        periodic.pointee.dwMagnitude = UInt32(max(0, magnitude))
        var update = effectStruct!
        let result = FFEffectSetParameters(effect, &update, FFEffectParameterFlag(FFEP_TYPESPECIFICPARAMS))
        guard result == FF_OK else {
            lastError = "FFEffectSetParameters failed (0x\(String(result, radix: 16)))"
            return
        }
        FFEffectStart(effect, 1, 0)
        lastMagnitude = magnitude
        lastSend = now
    }

    /// 0...10000 DirectInput-scale magnitude from the two motor channels
    /// (SDL blends low+high the same way).
    private func translatorLikeMagnitude(_ levels: PadActuatorLevels) -> Int32 {
        let blend = 0.5 * (levels.lowMotor + levels.highMotor)
        return Int32((max(0, min(1, blend)) * 10_000).rounded())
    }

    func stopAll() {
        lock.lock()
        defer { lock.unlock() }
        guard let effect else { return }
        FFEffectStop(effect)
        lastMagnitude = 0
    }
}

// MARK: - DualSense raw HID

/// Raw DualSense output reports over an open IOHIDDevice. Rumble only —
/// trigger effects go through GameControllerHapticsSink when GC sees the
/// pad (the normal case), so this fallback folds trigger energy into the
/// fine rumble motor.
final class DualSenseHIDRumbleSink: PadRumbleSink {
    private let lock = NSLock()
    private let device: IOHIDDevice
    private let bluetooth: Bool
    private let translator: HapticChannelTranslator
    private var sequence: UInt8 = 0
    private var lastSend = Date.distantPast
    private(set) var lastError: String?
    private let minInterval: TimeInterval = 0.012

    var sinkDescription: String { "DualSense HID output (\(bluetooth ? "Bluetooth" : "USB"))" }
    var isReady: Bool { lastError == nil }

    init(device: IOHIDDevice, translator: HapticChannelTranslator) {
        self.device = device
        self.translator = translator
        let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? ""
        bluetooth = transport.lowercased().contains("bluetooth")
        // Shared open for output reports; does not require Input Monitoring.
        if IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) != kIOReturnSuccess {
            lastError = "IOHIDDeviceOpen failed"
        }
    }

    deinit {
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func apply(_ levels: PadActuatorLevels) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastSend) >= minInterval else { return }
        lastSend = now
        let report: [UInt8]
        if bluetooth {
            sequence = (sequence &+ 1) & 0x0F
            report = DualSenseOutputReport.bluetoothReport(
                sequence: sequence,
                rumbleLeft: translator.dualSenseRumbleByte(intensity: levels.lowMotor),
                rumbleRight: translator.dualSenseRumbleByte(intensity: levels.highMotor)
            )
        } else {
            report = DualSenseOutputReport.usbReport(
                rumbleLeft: translator.dualSenseRumbleByte(intensity: levels.lowMotor),
                rumbleRight: translator.dualSenseRumbleByte(intensity: levels.highMotor)
            )
        }
        let status = report.withUnsafeBufferPointer { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                CFIndex(report[0]),
                base,
                buffer.count
            )
        }
        if status != kIOReturnSuccess {
            lastError = String(format: "IOHIDDeviceSetReport failed (0x%08X)", status)
        }
    }

    func stopAll() {
        apply(PadActuatorLevels.zero)
    }
}
