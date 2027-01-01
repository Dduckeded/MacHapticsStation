import Foundation

// MARK: - Main UI sections
//
// The post-setup main window is a 2x2 grid. Each tile slides to its own
// detail page (same slide-left transition language as the wizard).

enum MainSection: String, CaseIterable, Identifiable {
    case addController       // 左上：选择手柄
    case flydigiSettings     // 右上：飞智震动引擎设置
    case enhancedSettings    // 左下：强化引擎设置
    case launchGame          // 右下：启动游戏

    var id: String { rawValue }

    var title: String {
        switch self {
        case .addController: return "选择手柄"
        case .flydigiSettings: return "飞智震动引擎设置"
        case .enhancedSettings: return "强化引擎"
        case .launchGame: return "启动游戏"
        }
    }

    var iconSystemName: String {
        switch self {
        case .addController: return "plus.circle.fill"
        case .flydigiSettings: return "waveform"
        case .enhancedSettings: return "bolt.fill"
        case .launchGame: return "play.circle.fill"
        }
    }
}

// MARK: - X-Haptics engine settings (Flydigi)
//
// Subset of FlydigiLoopback's StationModel surface, for the settings page.
// The real implementation (Core/XHapticsSettings/) ports the engine client,
// presets and config sync from FlydigiLoopback.

/// Editable X-Haptics engine configuration shown in the settings page.
struct XHapticsDraft: Codable, Equatable {
    /// Realtime audio haptics master switch.
    var enabled: Bool
    /// Grip DSP mode id (from engine profiles).
    var gripMode: String
    /// Grip intensity 0...1.
    var gripGain: Double
    /// Trigger DSP mode id.
    var triggerMode: String
    /// Trigger intensity 0...1.
    var triggerGain: Double
    /// Duck background audio on strong haptics.
    var voiceSuppression: Bool
    /// Master switch for controller-idle auto-sleep (`runtime.gripActiveHoldSec` > 0).
    var autoSleep: Bool
    /// Idle wait before audio haptics fade out, in seconds. Default 900 matches the engine.
    var autoSleepHoldSec: Int

    static let neutral = XHapticsDraft(
        enabled: true, gripMode: "", gripGain: 0.5,
        triggerMode: "", triggerGain: 0.5,
        voiceSuppression: false, autoSleep: true, autoSleepHoldSec: 900
    )
}

/// A selectable engine preset (official built-in or user-saved).
struct PresetItem: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let builtin: Bool
}

/// View-model contract for the Flydigi engine settings page.
protocol XHapticsSettingsModel: ObservableObject {
    var engineOnline: Bool { get }
    var statusText: String { get }
    var busy: Bool { get }
    var presets: [PresetItem] { get }
    var selectedPresetID: String { get set }
    var draft: XHapticsDraft { get set }
    var gripModeOptions: [String] { get }
    var triggerModeOptions: [String] { get }

    func refresh() async
    func startEngine() async
    func stopEngine() async
    func saveCustomPreset(named: String)
    func deleteSelectedPreset()
}

// MARK: - Enhanced engine (强化引擎) preferences

/// How deeply the offline analyzer digs into a game.
enum UnpackScheme: String, Codable, CaseIterable, Identifiable {
    case middlewareBanks   // only Wwise/FMOD banks
    case looseAudio        // only loose audio files
    case everything        // banks + loose + deep scan

    var id: String { rawValue }

    var title: String {
        switch self {
        case .middlewareBanks: return "仅中间件音效库（Wwise / FMOD）"
        case .looseAudio: return "仅散装音频文件"
        case .everything: return "全面扫描（音效库 + 散装 + 深度扫描）"
        }
    }
}

/// User-tunable options for the enhanced engine, persisted locally.
struct EnhancedEnginePreferences: Codable, Equatable {
    var presetName: String
    var unpackScheme: UnpackScheme
    /// Train acoustic prototypes from decodable audio (slower, better).
    var trainAcousticPrototypes: Bool
    /// Cap prototypes stored per category.
    var maxPrototypesPerCategory: Int
    /// Classify ambient sounds at all (they barely rumble).
    var includeAmbient: Bool
    /// Auto-detect the game process at runtime; otherwise capture default output.
    var autoDetectGameProcess: Bool
    /// Extra user keywords per category (merged over defaults).
    var customKeywords: [String: [String]]

    static let balanced = EnhancedEnginePreferences(
        presetName: "balanced", unpackScheme: .everything,
        trainAcousticPrototypes: true, maxPrototypesPerCategory: 200,
        includeAmbient: true, autoDetectGameProcess: true, customKeywords: [:]
    )
    static let aggressive = EnhancedEnginePreferences(
        presetName: "aggressive", unpackScheme: .everything,
        trainAcousticPrototypes: true, maxPrototypesPerCategory: 400,
        includeAmbient: false, autoDetectGameProcess: true, customKeywords: [:]
    )
    static let precise = EnhancedEnginePreferences(
        presetName: "precise", unpackScheme: .middlewareBanks,
        trainAcousticPrototypes: true, maxPrototypesPerCategory: 120,
        includeAmbient: false, autoDetectGameProcess: true, customKeywords: [:]
    )
    static let fast = EnhancedEnginePreferences(
        presetName: "fast", unpackScheme: .looseAudio,
        trainAcousticPrototypes: false, maxPrototypesPerCategory: 60,
        includeAmbient: false, autoDetectGameProcess: false, customKeywords: [:]
    )

    static let presetNames: [(name: String, title: String)] = [
        ("balanced", "均衡"), ("aggressive", "激进"), ("precise", "精准"), ("fast", "快速")
    ]
}

// MARK: - 强化引擎 offline analysis
//
// Implemented by Core/EnhancedEngine/ProfileBuildService; observed by the
// 强化引擎 page to show live progress and the final result.

@MainActor
protocol ProfileAnalyzing: ObservableObject {
    /// Overall progress 0...1 while a build runs.
    var progress: Double { get }
    /// Simplified-Chinese status line for the settings page.
    var statusText: String { get }
    /// True while a build is running.
    var isBuilding: Bool { get }
    @discardableResult
    func buildProfile(
        for gameURL: URL,
        preferences: EnhancedEnginePreferences,
        displayName: String?
    ) async throws -> GameProfile
    func cancel()
}

// MARK: - Game launcher
//
// Implemented on top of the ported OpenJoystickDriver (latest upstream,
// MIT OR Apache-2.0) in Core/GameLauncher/.

// MARK: - Per-game input backend

/// Which virtual gamepad persona a game is launched with. Mirrors the
/// persona set offered by OpenJoystickDriver 0.9.3, plus `.off`.
enum GameInputBackend: String, Codable, CaseIterable, Identifiable {
    /// Automatic: detect the best persona for the game/controller
    /// combination (delegates to OJD's automatic selection). The default.
    case auto
    /// For Steam and SDL games.
    case steamSdl
    /// Generic HID gamepad.
    case genericHid
    /// For Apple Game Controller games.
    case appleGameController
    /// For older Unity games.
    case legacyUnity
    /// For DualSense games.
    case dualSense
    /// No injection at all.
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动（检测最佳选项）"
        case .steamSdl: return "适用于 Steam 和 SDL 游戏"
        case .genericHid: return "通用 HID 游戏手柄"
        case .appleGameController: return "适用于 Apple Game Controller 游戏"
        case .legacyUnity: return "适用于较旧的 Unity 游戏"
        case .dualSense: return "适用于 DualSense 游戏"
        case .off: return "关闭（不注入）"
        }
    }

    /// Compact label for the in-row menu button.
    var shortTitle: String {
        switch self {
        case .auto: return "自动"
        case .steamSdl: return "Steam/SDL"
        case .genericHid: return "通用 HID"
        case .appleGameController: return "GameController"
        case .legacyUnity: return "旧 Unity"
        case .dualSense: return "DualSense"
        case .off: return "关闭"
        }
    }

    /// Migration from the pre-persona encoding.
    var migratedRawValue: String? {
        switch self {
        case .auto: return nil
        case .steamSdl: return "sdl"
        case .appleGameController: return "gameController"
        default: return nil
        }
    }
}

/// Per-game Flydigi engine support level for the launch-page badge.
enum FlydigiSupport: String, Codable, Hashable {
    /// Officially optimized vibration for this game (the engine's per-game list).
    case official
    /// Not officially optimized, but the generic audio-driven mode works
    /// (any game with sound, engine available).
    case compatible
    /// The Flydigi engine is unavailable (not installed / driver incomplete).
    case incompatible
}

/// A launchable game with per-engine support hints for the UI.
/// Badges only — no explanatory subtitle text per product decision.
struct GameEntry: Identifiable, Hashable {
    var id: String
    var name: String
    var bundleURL: URL
    /// Flydigi engine support level for the badge (official/compatible/incompatible).
    var flydigiSupport: FlydigiSupport = .compatible
    /// True when an enhanced-engine profile exists for this game.
    var enhancedAdapted: Bool = false
    /// Per-game virtual gamepad injection choice (default: automatic).
    var inputBackend: GameInputBackend = .auto
}

/// View-model contract for the launch-game page.
protocol GameLaunching: ObservableObject {
    var games: [GameEntry] { get }
    var scanning: Bool { get }
    var launchingGameID: String? { get }
    var statusText: String { get }

    func scanGames() async
    func launch(_ game: GameEntry) async
    /// OJD-style options surface (populated as the port lands).
    var optionGroups: [LauncherOptionGroup] { get }
    func setOption(_ key: String, value: String) async
    /// Change a game's virtual gamepad injection backend (persisted).
    func setInputBackend(_ backend: GameInputBackend, for game: GameEntry) async
}

extension GameLaunching {
    /// Default no-op so conformances stay source-compatible.
    func setInputBackend(_ backend: GameInputBackend, for game: GameEntry) async {}
}

/// A group of OJD-derived launcher options shown in the UI.
struct LauncherOptionGroup: Identifiable, Hashable {
    var id: String
    var title: String
    var options: [LauncherOption]
}

struct LauncherOption: Identifiable, Hashable {
    var id: String
    var title: String
    var tooltip: String
    var choices: [String]
    var selected: String
}
