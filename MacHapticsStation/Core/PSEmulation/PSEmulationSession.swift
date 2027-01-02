import Foundation

/// Start/stop lifecycle for PS disguise. The future UI talks to this type.
///
/// Identity and input: OJD `DualSenseCompatible` (physical pad → virtual DualSense).
/// Output: parse game DualSense reports and translate rumble / trigger effects
/// onto the physical pad's rumble sink.
final class PSEmulationSession: @unchecked Sendable {
    static let shared = PSEmulationSession()

    struct Status: Equatable, Sendable {
        var running = false
        var personaActive = false
        var lastError: String?
        var lastRumble = DualSenseRumbleTranslator.Intensities.zero
        var reportsHandled = 0
        var physicalPadIsPlayStation = false
    }

    private let lock = NSLock()
    private let store: PSEmulationStore
    private var config: PSEmulationConfig
    private var sink: PSEmulationRumbleSinking
    private var monitor: PSEmulationOutputMonitor?
    private var recordedOverrides: [String: String] = [:]
    private var appliedPersona = false
    private(set) var status = Status()

    init(store: PSEmulationStore = .shared,
         sink: PSEmulationRumbleSinking? = nil) {
        self.store = store
        let loaded = store.load()
        self.config = loaded
        self.sink = sink ?? PSEmulationLogRumbleSink()
    }

    var currentConfig: PSEmulationConfig {
        lock.lock()
        defer { lock.unlock() }
        return config
    }

    func updateConfig(_ config: PSEmulationConfig) throws {
        lock.lock()
        self.config = config
        lock.unlock()
        try store.save(config)
    }

    /// Launch helper: when disguise is enabled, games should see DualSense.
    func preferredLaunchBackend(_ requested: GameInputBackend) -> GameInputBackend {
        let config = currentConfig
        guard config.enabled, config.applyOnGameLaunch, requested != .off else { return requested }
        return .dualSense
    }

    /// Enables disguise. Persona switching talks to OJD and must not run while
    /// the user is already in a game. Hardware listen/output stay off unless
    /// the config flags allow them.
    @discardableResult
    func start(physicalVendorID: Int? = nil, physicalProductID: Int? = nil,
               recordedOverrides: [String: String] = [:]) -> Status {
        lock.lock()
        defer { lock.unlock() }

        var next = Status()
        next.physicalPadIsPlayStation = DualSenseHID.isSonyPlayStationPad(
            vendorID: physicalVendorID, productID: physicalProductID)

        guard config.enabled else {
            next.lastError = "PS disguise is disabled"
            status = next
            return status
        }

        if config.skipWhenPhysicalPadIsPlayStation, next.physicalPadIsPlayStation {
            next.running = true
            next.personaActive = true
            next.lastError = nil
            status = next
            return status
        }

        let installation = OJDBridge.installation()
        let snap = PSEmulationOJD.snapshot(on: installation)
        if let report = snap.report, PSEmulationOJD.isDualSensePersonaActive(report) {
            next.personaActive = true
        } else if installation.compatible {
            // Mutates OJD. Callers must not invoke start() during a live game.
            let application = PSEmulationOJD.applyDualSensePersona(
                recordedOverrides: recordedOverrides, on: installation)
            self.recordedOverrides = recordedOverrides.merging(application.appliedOverrides) { _, new in new }
            appliedPersona = application.changed
            next.personaActive = application.failures.isEmpty
            if !application.failures.isEmpty {
                next.lastError = application.failures.joined(separator: "; ")
            }
        } else {
            next.lastError = snap.error ?? "OpenJoystickDriver is not available"
        }

        if config.allowHardwareOutput {
            sink = PSEmulationFlydigiRumbleSink(allowHardwareOutput: true)
        }

        if config.listenForGameOutput {
            let monitor = PSEmulationOutputMonitor()
            monitor.onReport = { [weak self] state in
                self?.handle(state)
            }
            monitor.start()
            self.monitor = monitor
            if let error = monitor.lastError, next.lastError == nil {
                next.lastError = error
            }
        }

        next.running = next.lastError == nil || next.personaActive
        status = next
        return status
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        monitor?.stop()
        monitor = nil
        sink.stop()
        if appliedPersona {
            _ = PSEmulationOJD.restoreAutomaticPersona(recordedOverrides: recordedOverrides)
            appliedPersona = false
        }
        status = Status()
    }

    /// Offline / test path: parse a game output report and update the rumble sink.
    @discardableResult
    func ingestOutputReport(_ bytes: [UInt8]) -> DualSenseRumbleTranslator.Intensities? {
        guard let state = try? DualSenseOutputReportParser.parse(bytes) else { return nil }
        return handle(state)
    }

    @discardableResult
    func handle(_ state: DualSenseOutputState) -> DualSenseRumbleTranslator.Intensities {
        lock.lock()
        let options = DualSenseRumbleTranslator.Options(
            translateTriggersToRumble: config.translateTriggersToRumble,
            applyCompatibleRumbleHalving: config.applyCompatibleRumbleHalving,
            masterGain: config.rumbleGain
        )
        lock.unlock()
        let intensities = DualSenseRumbleTranslator.translate(state, options: options)
        sink.apply(intensities)
        lock.lock()
        status.lastRumble = intensities
        status.reportsHandled += 1
        lock.unlock()
        return intensities
    }
}
