import Foundation
import GameController
import IOKit
import IOKit.hid

// MARK: - Forwarding orchestrator
//
// The compatibility layer between the Flydigi X-Haptics engine and
// non-Flydigi pads. Started/stopped with the engine process session
// (hooked from XHapticsLauncher in Core/XHapticsEngine.swift):
//
//   engine session starts
//     ├─ scan saved + live pads → ForwardingRouter decision
//     ├─ Flydigi-only  → inactive (direct vendor-HID path unchanged)
//     └─ non-Flydigi   → active:
//          ├─ EngineWaveMonitor (ws://127.0.0.1:18758 diagnostics.wave)
//          ├─ optional FlydigiVirtualPad (entitlement-gated)
//          └─ best sink per target pad: GC haptics → IOKit FF → DualSense HID
//
// Frames from the engine stream are translated (HapticChannelTranslator)
// and applied to every target sink. A watchdog silences pads when waves
// stall and logs stream health every 30 s.

final class HapticsForwardingService: @unchecked Sendable {
    static let shared = HapticsForwardingService()

    private let queue = DispatchQueue(label: "local.machaptics.forwarding.service")
    private var config = HapticsForwardingConfig.load()
    private var translator = HapticChannelTranslator()
    private var monitor: EngineWaveMonitor?
    private var virtualPad: FlydigiVirtualPad?
    private var sinks: [(target: ForwardingTarget, sink: PadRumbleSink)] = []
    private var watchdog: DispatchSourceTimer?
    private var active = false
    private var lastFrameAt: Date?
    private var silenced = false
    private var lastApply = Date.distantPast
    private var lastStatsLog = Date.distantPast
    private var firstFrameAt: Date?
    private var frameCount = 0
    private let store: ControllerStoring

    /// Injectable for tests; the shared instance persists to the standard
    /// controllers.json.
    init(store: ControllerStoring = ControllerStore()) {
        self.store = store
        applyTranslatorConfig()
    }

    // MARK: Engine session hooks (called from XHapticsLauncher)

    func engineSessionStarted() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func engineSessionStopped() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    // MARK: UI entry points (future settings page)

    func updateConfig(_ newConfig: HapticsForwardingConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            self.config = newConfig
            newConfig.save()
            self.applyTranslatorConfig()
            if self.active {
                self.log("config updated; restarting forwarding")
                self.stopLocked()
                self.startLocked()
            }
        }
    }

    var currentConfig: HapticsForwardingConfig {
        queue.sync { config }
    }

    /// Short status line for logs / future UI.
    var statusSummary: String {
        queue.sync {
            guard active else { return "inactive" }
            let names = sinks.map { String(format: "%04X:%04X", $0.target.identity.vendorID, $0.target.identity.productID) }
            return "active → \(names.joined(separator: ", "))"
        }
    }

    private func applyTranslatorConfig() {
        translator = HapticChannelTranslator(
            gain: config.gains,
            gamma: config.gamma,
            deadzone: config.deadzone
        )
    }

    // MARK: Start / stop

    private func startLocked() {
        guard !active else { return }
        guard config.enabled else {
            log("forwarding disabled in config")
            return
        }

        let saved = store.load()
        let scanner = LivePadScanner()
        let vendorIDs = saved.compactMap(\.vendorID)
        let live = scanner.scan(additionalVendorIDs: vendorIDs).map(\.identity)
        let decision = ForwardingRouter.decide(saved: saved, live: live, config: config)
        guard decision.activate else {
            log("inactive: \(decision.reason)")
            return
        }
        log("activating: \(decision.reason)")

        // Re-scan keeping the IOHIDDevice references for sink construction.
        let livePads = scanner.scan(additionalVendorIDs: vendorIDs)
        let byID = Dictionary(uniqueKeysWithValues: livePads.map { ($0.identity.id, $0) })
        var usedGC = Set<ObjectIdentifier>()
        var built: [(ForwardingTarget, PadRumbleSink)] = []
        for target in decision.targets {
            guard let pad = byID[target.identity.id] else { continue }
            if let sink = makeSink(for: pad, usedGC: &usedGC) {
                built.append((target, sink))
            } else {
                log("no output path for \(target.identity.id)")
            }
        }
        guard !built.isEmpty else {
            log("inactive: no usable output sink")
            return
        }
        sinks = built
        for (_, sink) in sinks {
            log("sink ready: \(sink.sinkDescription)")
        }

        if config.virtualPad, !live.contains(where: \.isFlydigi) {
            let pad = FlydigiVirtualPad()
            pad.onLog = { [weak self] line in
                self?.queue.async { [weak self] in self?.log(line) }
            }
            pad.onPacket = { [weak self] packet in
                self?.queue.async { [weak self] in
                    self?.handlePacket(packet)
                }
            }
            pad.publish(echoMapping: config.virtualPadEchoMapping)
            virtualPad = pad
        } else if config.virtualPad {
            log("virtual pad skipped: a real Flydigi pad is attached")
        }

        if config.source == .waveTelemetry {
            let monitor = EngineWaveMonitor()
            monitor.onBatch = { [weak self] batch in
                self?.queue.async { [weak self] in
                    self?.handleWaveBatch(batch)
                }
            }
            monitor.onStateChange = { [weak self] state in
                self?.queue.async { [weak self] in self?.log("wave monitor: \(state)") }
            }
            monitor.start()
            self.monitor = monitor
        }

        active = true
        silenced = false
        frameCount = 0
        firstFrameAt = nil
        startWatchdog()
    }

    private func stopLocked() {
        guard active || monitor != nil || virtualPad != nil else { return }
        watchdog?.cancel()
        watchdog = nil
        monitor?.stop()
        monitor = nil
        virtualPad?.unpublish()
        virtualPad = nil
        for (_, sink) in sinks {
            sink.stopAll()
        }
        sinks = []
        active = false
        log("stopped")
    }

    // MARK: Sink selection

    private func makeSink(for pad: LivePad, usedGC: inout Set<ObjectIdentifier>) -> PadRumbleSink? {
        // 1. GameController + CoreHaptics (per-locality actuators, DualSense
        //    adaptive triggers).
        if let controller = GameControllerCorrelator.controller(for: pad, used: usedGC) {
            let sink = GameControllerHapticsSink(controller: controller, config: config, translator: translator)
            if sink.isReady {
                usedGC.insert(ObjectIdentifier(controller))
                return sink
            }
            log("GC haptics unusable for \(pad.identity.id): \(sink.lastError ?? "?")")
        }
        // 2. IOKit force feedback.
        let ff = ForceFeedbackRumbleSink(hidDevice: pad.device)
        if ff.isReady {
            return ff
        }
        // 3. DualSense raw HID output reports.
        if pad.identity.vendorID == 0x054C,
           pad.identity.productID == 0x0CE6 || pad.identity.productID == 0x0CE7 {
            let ds = DualSenseHIDRumbleSink(device: pad.device, translator: translator)
            if ds.isReady {
                return ds
            }
            log("DualSense HID unusable: \(ds.lastError ?? "?")")
        }
        return nil
    }

    // MARK: Frame pipeline

    private func handleWaveBatch(_ batch: WaveBatch) {
        guard active else { return }
        let frame = translator.frame(from: batch)
        applyFrame(frame)
    }

    private func handlePacket(_ packet: FlydigiMotorPacket) {
        guard active, config.source == .virtualPadPackets else { return }
        guard case .haptic(let low, let high) = packet.kind else { return }
        applyFrame(translator.frame(lowMotor: low, highMotor: high))
    }

    private func applyFrame(_ frame: HapticFrame) {
        let now = Date()
        if firstFrameAt == nil { firstFrameAt = now }
        lastFrameAt = now
        frameCount += 1
        if frame.isSilent() {
            if !silenced {
                for (_, sink) in sinks { sink.apply(PadActuatorLevels.zero) }
                silenced = true
            }
            return
        }
        silenced = false
        // Global rate cap across sinks (per-sink sinks throttle further).
        guard now.timeIntervalSince(lastApply) >= 1.0 / max(10, config.maxOutputHz) else { return }
        lastApply = now
        let levels = translator.levels(for: frame)
        for (_, sink) in sinks {
            sink.apply(levels)
        }
    }

    // MARK: Watchdog

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        timer.resume()
        watchdog = timer
    }

    private func tick() {
        guard active else { return }
        if let lastFrameAt, Date().timeIntervalSince(lastFrameAt) > config.silenceTimeout, !silenced {
            for (_, sink) in sinks { sink.stopAll() }
            silenced = true
            log("wave stream silent; pads stopped")
        }
        if Date().timeIntervalSince(lastStatsLog) >= 30 {
            lastStatsLog = Date()
            if let monitor, let first = firstFrameAt, frameCount > 1 {
                let elapsed = Date().timeIntervalSince(first)
                let rate = elapsed > 0 ? Double(frameCount) / elapsed : 0
                let stats = monitor.stats
                log(String(
                    format: "wave stream: %.1f batches/s, %d events, motor samples %d, packets %d, dropped %d",
                    rate, stats.events, stats.producedMotorSamples ?? -1, stats.sentMotorPackets ?? -1,
                    stats.droppedMotorSamples ?? -1
                ))
            } else if monitor != nil {
                log("wave stream: connected but no wave batches yet (engine session idle? no Flydigi target?)")
            }
        }
    }

    // MARK: Logging

    private static let logQueue = DispatchQueue(label: "local.machaptics.forwarding.log")
    private static var logFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation/forwarding.log")
    }

    private func log(_ line: String) {
        Self.logQueue.async {
            let url = Self.logFile
            let stamp = ISO8601DateFormatter().string(from: Date())
            let text = "[\(stamp)] [forwarding] \(line)\n"
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(text.utf8))
            }
        }
    }
}
