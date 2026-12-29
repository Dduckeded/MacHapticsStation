import Foundation

/// The subset of upstream Settings.plist used by `ojd virtual launch`. Station-only fields live in
/// a separate plist so this settings layer can still be read by OJD.
struct LauncherOJDSettings: Sendable {
    static let apiVersion = "openjoystickdriver/v1alpha7"

    struct LaunchSetting: Decodable, Sendable {
        var sdlGameControllerBackend = false
        var environment: [String: String] = [:]
        var arguments: [String] = []

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            sdlGameControllerBackend = try values.decodeIfPresent(Bool.self, forKey: .sdlGameControllerBackend) ?? false
            environment = try values.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
            arguments = try values.decodeIfPresent([String].self, forKey: .arguments) ?? []
            guard environment.allSatisfy({ entry in
                entry.key.range(of: "[A-Za-z_][A-Za-z0-9_]*", options: .regularExpression)
                    == (entry.key.startIndex..<entry.key.endIndex)
                    && !entry.value.utf8.contains(0)
            }), !arguments.contains(where: { $0.utf8.contains(0) }) else {
                throw SettingsError.invalidLaunchSetting
            }
        }

        private enum CodingKeys: String, CodingKey { case sdlGameControllerBackend, environment, arguments }
    }

    var launchSettings: [String: LaunchSetting] = [:]

    fileprivate init() {}

    fileprivate init(document: [String: Any]) throws {
        guard document["apiVersion"] as? String == Self.apiVersion,
              document["kind"] as? String == "Settings" else { throw SettingsError.unsupportedVersion }
        if let settings = document["launchSettings"] {
            let data = try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)
            launchSettings = try PropertyListDecoder().decode([String: LaunchSetting].self, from: data)
        }
    }
}

private enum SettingsError: LocalizedError {
    case unsupportedVersion, invalidLaunchSetting, invalidBundle

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion: return "OJD 设置文件版本不受支持"
        case .invalidLaunchSetting: return "游戏启动参数或环境变量无效"
        case .invalidBundle: return "请选择可启动的 macOS 游戏应用"
        }
    }
}

actor LauncherSettingsStore {
    struct Preferences: Codable, Sendable {
        var useOJDMappings = true
        var manualGames: [LaunchableGameScanner.ManualGame] = []
        /// Per-game virtual gamepad backend, keyed by OJD's launch setting key (bundle ID or
        /// resolved executable path). A missing key means the default, `.auto`.
        var inputBackends: [String: GameInputBackend] = [:]
        /// Persona overrides Station applied to OJD per controller model (`vvvv-pppp` → OJD
        /// persona raw value, e.g. "DualSenseCompatible"), so a later `.auto` launch clears
        /// exactly its own choices and never one the user set in OJD itself.
        var appliedPersonaOverrides: [String: String] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            useOJDMappings = try values.decodeIfPresent(Bool.self, forKey: .useOJDMappings) ?? true
            manualGames = try values.decodeIfPresent([LaunchableGameScanner.ManualGame].self,
                                                     forKey: .manualGames) ?? []
            // Decode as raw strings so the pre-persona values ("sdl", "gameController")
            // migrate through `GameInputBackend.migratedRawValue` instead of failing the
            // whole preferences file.
            let rawBackends = try values.decodeIfPresent([String: String].self, forKey: .inputBackends) ?? [:]
            inputBackends = rawBackends.mapValues(Self.migrate)
            appliedPersonaOverrides = try values.decodeIfPresent([String: String].self,
                                                                 forKey: .appliedPersonaOverrides) ?? [:]
        }

        /// Maps a persisted raw value to a backend, migrating the pre-persona encoding
        /// ("sdl" → `.steamSdl`, "gameController" → `.appleGameController`); unknown values
        /// fall back to the default, `.auto`.
        static func migrate(_ rawValue: String) -> GameInputBackend {
            GameInputBackend(rawValue: rawValue)
                ?? GameInputBackend.allCases.first { $0.migratedRawValue == rawValue }
                ?? .auto
        }
    }

    struct Snapshot: Sendable {
        var preferences = Preferences()
        var ojd = LauncherOJDSettings()
        var errors: [String] = []
    }

    private let directory: URL

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/MacHapticsStation/launcher")) {
        self.directory = directory
    }

    func snapshot() -> Snapshot {
        var current = Snapshot()
        do { current.preferences = try preferences() }
        catch { current.errors.append("无法读取 Launcher.plist：\(error.localizedDescription)") }
        do { current.ojd = try LauncherOJDSettings(document: ojdDocument()) }
        catch { current.errors.append("无法读取 Settings.plist：\(error.localizedDescription)") }
        return current
    }

    func setMappingEnabled(_ enabled: Bool) throws -> Snapshot {
        var current = try preferences()
        current.useOJDMappings = enabled
        try writePreferences(current)
        return snapshot()
    }

    func setGameControllerBackend(_ enabled: Bool, for key: String) throws -> Snapshot {
        var document = try ojdDocument()
        // Validate before writing and preserve all other OJD keys, including ones we don't use.
        _ = try LauncherOJDSettings(document: document)
        var settings = document["launchSettings"] as? [String: [String: Any]] ?? [:]
        var entry = settings[key] ?? [:]
        if enabled {
            entry["sdlGameControllerBackend"] = true
        } else {
            entry.removeValue(forKey: "sdlGameControllerBackend")
        }
        settings[key] = entry
        document["launchSettings"] = settings
        let data = try PropertyListSerialization.data(fromPropertyList: document, format: .xml, options: 0)
        try write(data, named: "Settings.plist")
        return snapshot()
    }

    /// Persists a game's input backend in Station's own Launcher.plist. The choice takes
    /// effect at launch: `GameLauncherModel.launchContext` applies the persona through OJD and
    /// mirrors the derived SDL GameController backend hint into OJD's per-app launch setting,
    /// so OJD's own `virtual launch` of the game matches a Station launch. `.off` is
    /// Station-only and never touches OJD's settings.
    func setInputBackend(_ backend: GameInputBackend, for key: String) throws -> Snapshot {
        var current = try preferences()
        current.inputBackends[key] = backend
        try writePreferences(current)
        return snapshot()
    }

    /// Records which persona overrides Station applied to OJD per controller model, and
    /// forgets the given models' records (reset to automatic, or superseded by the user's own
    /// OJD choice). Read back at the next launch as `prepareLaunch`'s `recordedOverrides`.
    func updateAppliedPersonaOverrides(applied: [String: String], removedModelKeys: [String]) throws {
        guard !applied.isEmpty || !removedModelKeys.isEmpty else { return }
        var current = try preferences()
        for (modelKey, persona) in applied { current.appliedPersonaOverrides[modelKey] = persona }
        for modelKey in removedModelKeys { current.appliedPersonaOverrides.removeValue(forKey: modelKey) }
        try writePreferences(current)
    }

    func addGame(at url: URL, name: String?) throws {
        guard let bundle = LaunchableGameScanner.resolveGameURL(url).flatMap(LaunchableGameScanner.launchableBundle(at:))
        else { throw SettingsError.invalidBundle }
        var current = try preferences()
        let path = bundle.bundleURL.path
        let manual = LaunchableGameScanner.ManualGame(path: path, name: name)
        current.manualGames.removeAll { $0.path == path }
        current.manualGames.append(manual)
        try writePreferences(current)
    }

    func removeGame(at url: URL) throws {
        var current = try preferences()
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let count = current.manualGames.count
        current.manualGames.removeAll { $0.path == path }
        if current.manualGames.count != count { try writePreferences(current) }
    }

    private func preferences() throws -> Preferences {
        guard let data = try read("Launcher.plist") else { return Preferences() }
        return try PropertyListDecoder().decode(Preferences.self, from: data)
    }

    private func ojdDocument() throws -> [String: Any] {
        guard let data = try read("Settings.plist") else {
            return ["apiVersion": LauncherOJDSettings.apiVersion, "kind": "Settings"]
        }
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let document = plist as? [String: Any] else { throw SettingsError.unsupportedVersion }
        return document
    }

    private func read(_ name: String) throws -> Data? {
        do { return try Data(contentsOf: directory.appending(path: name)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func writePreferences(_ value: Preferences) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try write(encoder.encode(value), named: "Launcher.plist")
    }

    private func write(_ data: Data, named name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appending(path: name), options: .atomic)
    }
}
