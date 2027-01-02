import Foundation

/// User-facing enable surface for the future UI. No AppKit / SwiftUI here.
struct PSEmulationConfig: Codable, Equatable, Sendable {
    /// Master switch. Off by default so a Station launch does not change OJD.
    var enabled = false
    /// When true, game launches force OJD's `DualSenseCompatible` persona.
    var applyOnGameLaunch = true
    /// Fold adaptive-trigger effects into grip rumble on pads that have no trigger motors.
    var translateTriggersToRumble = true
    /// Honour DualSense compatible-rumble halving.
    var applyCompatibleRumbleHalving = true
    var rumbleGain: Float = 1
    /// Open the physical pad and write rumble. Must stay false while a game is running
    /// unless the user asked to drive the pad.
    var allowHardwareOutput = false
    /// Open the virtual DualSense HID device and listen for game output reports.
    /// Opening HID can prompt for Input Monitoring, so this stays off until asked.
    var listenForGameOutput = false
    /// Skip disguise when the physical pad is already a DualSense / DualShock.
    var skipWhenPhysicalPadIsPlayStation = true

    static let `default` = PSEmulationConfig()
}

/// Persists `PSEmulationConfig` under Station's Application Support folder.
final class PSEmulationStore: @unchecked Sendable {
    static let shared = PSEmulationStore()

    private let lock = NSLock()
    private let url: URL

    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "MacHapticsStation", directoryHint: .isDirectory)
        url = root.appending(path: "ps-emulation.json")
    }

    func load() -> PSEmulationConfig {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(PSEmulationConfig.self, from: data) else {
            return .default
        }
        return config
    }

    func save(_ config: PSEmulationConfig) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(config)
        try data.write(to: url, options: .atomic)
    }
}
