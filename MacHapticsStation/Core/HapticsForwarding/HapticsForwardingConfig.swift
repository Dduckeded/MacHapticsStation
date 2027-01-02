import Foundation

// MARK: - Forwarding configuration
//
// Clean entry points for the future UI. Nothing here is wired to any view;
// the UI can load/save this struct and call
// `HapticsForwardingService.shared.updateConfig(_:)` to apply changes live.

struct HapticsForwardingConfig: Codable, Equatable {
    /// Master switch for the compatibility layer.
    var enabled: Bool = true
    /// Where the forwarded haptic stream comes from.
    var source: Source = .waveTelemetry
    /// Publish a virtual Flydigi pad so the engine has a target when no real
    /// Flydigi pad is attached. Requires the
    /// `com.apple.developer.hid.virtual.device` entitlement; auto-detects and
    /// no-ops (with a log line) when unavailable.
    var virtualPad: Bool = true
    /// Answer the engine's 0x53 motor-mapping write with an echoed 0xA3
    /// response. UNVERIFIED against real firmware — leave off to log first.
    var virtualPadEchoMapping: Bool = false
    /// Forward to every live non-Flydigi saved pad, or just the most recently
    /// attached one.
    var multiPadPolicy: MultiPadPolicy = .allActive
    /// Per-channel output gain.
    var gains: ChannelGains = .standard
    /// Intensity curve exponent (< 1 boosts quiet detail).
    var gamma: Float = 0.75
    /// Input deadzone per channel.
    var deadzone: Float = 0.02
    /// Cap for output updates per pad (GC path); the FF path always runs at
    /// its own lower cap.
    var maxOutputHz: Double = 60
    /// Stop all pad output after this much wave silence.
    var silenceTimeout: TimeInterval = 1.5
    /// Drive DualSense adaptive triggers from the engine's trigger channels
    /// (vibration mode). Semantically the closest match to the APEX 6's
    /// trigger motors.
    var dualSenseTriggerEffects: Bool = true
    /// Heuristic vibration frequency for DualSense trigger effects, 0...1.
    var dualSenseTriggerFrequency: Float = 0.35

    enum Source: String, Codable {
        /// Engine WebSocket wave telemetry (`diagnostics.wave.subscribe`) —
        /// all four channels, push-based.
        case waveTelemetry
        /// Parse motor packets written to the virtual Flydigi pad (only the
        /// 0x12 grip command is understood today; everything else is logged
        /// for protocol learning).
        case virtualPadPackets
    }

    enum MultiPadPolicy: String, Codable {
        case allActive
        case mostRecent
    }

    struct ChannelGains: Codable, Equatable {
        var trigger: Float = 1.0
        var grip: Float = 1.0
        static let standard = ChannelGains()
    }

    // MARK: Persistence

    init() {}

    /// Tolerant decoding: every field falls back to its default, so partial
    /// or older config files keep working.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        source = try c.decodeIfPresent(Source.self, forKey: .source) ?? source
        virtualPad = try c.decodeIfPresent(Bool.self, forKey: .virtualPad) ?? virtualPad
        virtualPadEchoMapping = try c.decodeIfPresent(Bool.self, forKey: .virtualPadEchoMapping) ?? virtualPadEchoMapping
        multiPadPolicy = try c.decodeIfPresent(MultiPadPolicy.self, forKey: .multiPadPolicy) ?? multiPadPolicy
        gains = try c.decodeIfPresent(ChannelGains.self, forKey: .gains) ?? gains
        gamma = try c.decodeIfPresent(Float.self, forKey: .gamma) ?? gamma
        deadzone = try c.decodeIfPresent(Float.self, forKey: .deadzone) ?? deadzone
        maxOutputHz = try c.decodeIfPresent(Double.self, forKey: .maxOutputHz) ?? maxOutputHz
        silenceTimeout = try c.decodeIfPresent(TimeInterval.self, forKey: .silenceTimeout) ?? silenceTimeout
        dualSenseTriggerEffects = try c.decodeIfPresent(Bool.self, forKey: .dualSenseTriggerEffects) ?? dualSenseTriggerEffects
        dualSenseTriggerFrequency = try c.decodeIfPresent(Float.self, forKey: .dualSenseTriggerFrequency) ?? dualSenseTriggerFrequency
    }

    static var url: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "haptics-forwarding.json")
    }

    static func load() -> HapticsForwardingConfig {
        guard let data = try? Data(contentsOf: url) else { return HapticsForwardingConfig() }
        let decoder = JSONDecoder()
        return (try? decoder.decode(HapticsForwardingConfig.self, from: data)) ?? HapticsForwardingConfig()
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: Self.url, options: .atomic)
    }
}
