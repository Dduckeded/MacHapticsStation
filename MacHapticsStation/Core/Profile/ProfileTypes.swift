import Foundation

// MARK: - Haptic categories

enum HapticCategory: String, Codable, CaseIterable, Identifiable {
    case explosion
    case gunshot
    case impact
    case footstep
    case vehicle
    case ui
    case music
    case voice
    case ambient
    case other

    var id: String { rawValue }
}

// MARK: - Audio feature vector spec (v1)
//
// SHARED CONTRACT between the offline trainer (Core/Profile) and the
// runtime analyzer (Core/Runtime). Both sides MUST implement exactly this
// spec; `featureSpecVersion` in GameProfile guards mismatches.
//
// Input : mono Float32, 48000 Hz
// Frame : 1024 samples (~21.3 ms), hop 512, Hann window
// FFT   : power spectrum (squared magnitude)
// Bands : 24 log-spaced bands from 20 Hz to 16000 Hz
//   dim 0..23 : 10*log10(band power + 1e-10) per band, then the 24-dim
//               band vector is mean-subtracted and L2-normalized
//   dim 24    : spectral flux vs previous frame
//               (L2 norm of the raw band-energy difference; 0 on the
//               first frame)
//   dim 25    : log2(spectral centroid in Hz + 1)
//   dim 26    : log2(85% spectral rolloff frequency + 1)
//   dim 27    : RMS mapped to 0...1:
//               clamp((20*log10(rms + 1e-10) + 60) / 60, 0, 1)
//               (0 dBFS -> 1, -60 dBFS -> 0)
//   dim 28    : zero-crossing rate 0...1 (crossings / 1023)
// Total: 29 dimensions, order fixed as above.
//
// FFT details for parity between offline trainer and runtime analyzer:
// symmetric Hann window, one-sided DFT with power = squared magnitude
// (DC and Nyquist bins not doubled).

enum AudioFeatureSpec {
    static let version = 1
    static let sampleRate: Double = 48000
    static let frameLength = 1024
    static let hopLength = 512
    static let bandCount = 24
    static let bandLow: Double = 20
    static let bandHigh: Double = 16000
    static let dimension = 29
}

// MARK: - Haptic mapping

/// How one audio category maps to controller rumble.
struct HapticGains: Codable, Hashable {
    /// Low-frequency motor intensity 0...1.
    var lowGain: Double
    /// High-frequency motor intensity 0...1.
    var highGain: Double
    /// Seconds to reach full intensity.
    var attack: Double
    /// Seconds to decay back to zero.
    var release: Double
}

// MARK: - Game profile

/// Per-game adaptation profile produced by the offline builder
/// (Core/Profile) and consumed by the runtime pipeline (Core/Runtime).
struct GameProfile: Codable {
    var gameID: String
    var gameName: String
    var createdAt: Date
    var featureSpecVersion: Int
    /// Event / sound-name keywords per category (merged with defaults).
    /// Keys are HapticCategory rawValues.
    var categoryKeywords: [String: [String]]
    /// kNN prototype vectors per category. Each prototype is a
    /// 29-dim AudioFeatureSpec vector (unit-normalized band part).
    /// Keys are HapticCategory rawValues.
    var prototypes: [String: [[Float]]]
    /// Per-category haptic mapping; missing categories use defaults.
    /// Keys are HapticCategory rawValues.
    var hapticGains: [String: HapticGains]

    static func profilesDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation/profiles")
    }

    static func profileURL(gameID: String) -> URL {
        profilesDirectory().appending(path: "\(gameID).json")
    }
}

// MARK: - Defaults

enum ProfileDefaults {
    /// Keyword rules for classifying event / sound names.
    static let keywords: [HapticCategory: [String]] = [
        .explosion: ["explosion", "explode", "bomb", "blast", "grenade", "rocket", "爆炸"],
        .gunshot: ["gun", "shot", "shoot", "rifle", "pistol", "shotgun", "cannon", "fire_", "枪", "炮"],
        .impact: ["impact", "hit", "punch", "crash", "smash", "break", "collide", "clash", "打击", "撞击"],
        .footstep: ["footstep", "step", "walk", "run", "foot", "脚步"],
        .vehicle: ["engine", "vehicle", "car", "motor", "drive", "skid", "引擎", "载具"],
        .ui: ["ui", "menu", "button", "click", "select", "confirm", "cancel", "界面", "按钮"],
        .music: ["music", "bgm", "theme", "song", "track", "ost", "音乐"],
        .voice: ["voice", "dialog", "dialogue", "speech", "talk", "npc", "vo_", "语音", "对话"],
        .ambient: ["amb", "ambient", "wind", "rain", "noise", "room", "环境"],
        .other: [],
    ]

    /// Default category → rumble mapping.
    static let gains: [HapticCategory: HapticGains] = [
        .explosion: HapticGains(lowGain: 1.0, highGain: 0.55, attack: 0.01, release: 0.35),
        .gunshot: HapticGains(lowGain: 0.55, highGain: 0.9, attack: 0.005, release: 0.12),
        .impact: HapticGains(lowGain: 0.7, highGain: 0.6, attack: 0.008, release: 0.18),
        .footstep: HapticGains(lowGain: 0.25, highGain: 0.2, attack: 0.01, release: 0.1),
        .vehicle: HapticGains(lowGain: 0.5, highGain: 0.25, attack: 0.15, release: 0.4),
        .ui: HapticGains(lowGain: 0.12, highGain: 0.3, attack: 0.004, release: 0.06),
        .music: HapticGains(lowGain: 0.18, highGain: 0.12, attack: 0.2, release: 0.5),
        .voice: HapticGains(lowGain: 0.05, highGain: 0.05, attack: 0.1, release: 0.3),
        .ambient: HapticGains(lowGain: 0.08, highGain: 0.05, attack: 0.3, release: 0.8),
        .other: HapticGains(lowGain: 0.3, highGain: 0.3, attack: 0.02, release: 0.2),
    ]
}
