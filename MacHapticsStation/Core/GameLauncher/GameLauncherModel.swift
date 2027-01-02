import AppKit
import Combine

@MainActor
final class GameLauncherModel: ObservableObject, @preconcurrency GameLaunching {
    @Published private(set) var games: [GameEntry] = []
    @Published private(set) var scanning = false
    @Published private(set) var launchingGameID: String?
    @Published private(set) var statusText = "扫描以查找已安装的游戏"
    @Published private var settings = LauncherSettingsStore.Snapshot()
    private let store: LauncherSettingsStore
    private var settingKeys: [String: String] = [:]
    private var scanAgain = false
    private var statusRevision = 0
    /// One automatic install/update attempt per model lifetime so a failed copy is not retried on every scan.
    private var ojdSetupAttempted = false
    /// Appended to the scan status after an install or update ran (result and any approval hint).
    private var ojdSetupNote: String?

    init(store: LauncherSettingsStore = LauncherSettingsStore()) {
        self.store = store
        // Game-audio scoping: clear the engine's tap target when the tracked
        // game exits (see GameAudioTapTarget).
        GameAudioTapTarget.startWatching()
    }

    var optionGroups: [LauncherOptionGroup] {
        [LauncherOptionGroup(id: "ojd-mapping", title: "OpenJoystickDriver", options: [
            LauncherOption(id: "ojd.mapping", title: "启动时传入虚拟手柄映射",
                tooltip: "从运行中的 OJD 读取虚拟手柄的 SDL 映射。关闭后不会更改 OJD 本身的状态。",
                choices: ["开启", "关闭"], selected: settings.preferences.useOJDMappings ? "开启" : "关闭")
        ])]
    }

    func scanGames() async {
        if scanning {
            scanAgain = true
            return
        }
        scanning = true
        defer { scanning = false }
        repeat {
            scanAgain = false
            let revision = launchingGameID == nil ? beginStatus("正在扫描已安装的游戏") : nil
            let loaded = await store.snapshot()
            let probe = Task.detached(priority: .utility) { OJDBridge.installation() }
            let (entries, keys) = await Task.detached(priority: .utility) {
                let apps = loaded.ojd.launchSettings.keys.compactMap { key -> URL? in
                    if key.hasPrefix("/") {
                        var url = URL(fileURLWithPath: key)
                        while url.pathComponents.count > 1 {
                            if url.pathExtension.lowercased() == "app" { return url }
                            url.deleteLastPathComponent()
                        }
                        return nil
                    }
                    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: key)
                }
                let entries = LaunchableGameScanner.scan(manualGames: loaded.preferences.manualGames,
                                                         configuredApps: apps)
                let keys = entries.reduce(into: [String: String]()) { keys, game in
                    if let bundle = Bundle(url: game.bundleURL) {
                        keys[game.id] = LaunchableGameScanner.launchSettingKey(for: bundle)
                    }
                }
                return (entries, keys)
            }.value
            let installation = await probe.value
            var currentInstallation = installation
            // A missing OJD is installed from the bundled payload, and an outdated install is
            // upgraded in place, before the scan reports its status.
            if let revision, !ojdSetupAttempted, OJDUpdater.setupNeeded(on: installation) {
                ojdSetupAttempted = true
                currentInstallation = (await setupOJDIfNeeded(revision, installation: installation)) ?? installation
            }
            settingKeys = keys
            // Read after discovery so an option saved during the scan isn't replaced by old state.
            settings = await store.snapshot()
            let backends = settings.preferences.inputBackends
            games = entries.map { entry in
                guard let key = keys[entry.id], let backend = backends[key] else { return entry }
                var updated = entry
                updated.inputBackend = backend
                return updated
            }
            if let revision {
                finishStatus(join(["找到 \(entries.count) 款游戏", currentInstallation.status, ojdSetupNote]
                    .compactMap { $0 } + settings.errors), revision)
            }
        } while scanAgain && !Task.isCancelled
    }

    func launch(_ game: GameEntry) async {
        guard launchingGameID == nil else { return }
        launchingGameID = game.id
        defer { launchingGameID = nil }
        let revision = beginStatus("正在启动 \(game.name)")
        var snapshot = await store.snapshot()
        // Persona injection needs OJD. If it is still missing (scan skipped or a previous
        // install failed), try once more before preparing the launch environment. `.off`
        // and mapping-disabled launches leave OJD alone.
        if game.inputBackend != .off, snapshot.preferences.useOJDMappings {
            let installation = await Task.detached(priority: .utility) { OJDBridge.installation() }.value
            if OJDUpdater.setupNeeded(on: installation) {
                _ = await setupOJDIfNeeded(revision, installation: installation)
                snapshot = await store.snapshot()
            }
        }
        guard let context = await Self.launchContext(for: game.bundleURL, backend: game.inputBackend,
                                                     snapshot: snapshot, store: store) else {
            finishStatus("无法启动 \(game.name)：游戏应用已移除或不可执行", revision)
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let wasRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == context.url.path
        }
        if !wasRunning {
            configuration.arguments = context.arguments
            configuration.environment = context.environment
        }
        do {
            let running = try await NSWorkspace.shared.openApplication(at: context.url, configuration: configuration)
            // The game is Station-launched: scope the engine's audio tap to
            // this process so only the game drives the controller. Applies
            // to every backend, including `.off` and already-running games.
            GameAudioTapTarget.activate(pid: running.processIdentifier,
                                        bundleID: running.bundleIdentifier ?? context.appID)
            // `.off` skips every injection step: no virtual mapping environment, no OJD profile
            // lookup — the app is simply opened plainly.
            guard let preparation = context.preparation else {
                finishStatus(join(["已打开 \(game.name)", "未注入虚拟手柄"] + snapshot.errors), revision)
                return
            }
            let appID = running.bundleIdentifier ?? context.appID
            let profile = await Task.detached(priority: .utility) {
                OJDBridge.profileStatus(for: appID, on: preparation.installation)
            }.value
            let runningNote = wasRunning && (!context.arguments.isEmpty || !context.environment.isEmpty)
                ? "游戏已在运行；启动参数和映射仅在重新启动游戏后生效" : nil
            finishStatus(join(["已打开 \(game.name)", preparation.installation.status, ojdSetupNote,
                               preparation.personaNote, runningNote ?? preparation.status, profile]
                              .compactMap { $0 } + snapshot.errors), revision)
        } catch {
            finishStatus("无法启动 \(game.name)：\(error.localizedDescription)", revision)
        }
    }

    func setOption(_ key: String, value: String) async {
        let revision = statusRevision
        do {
            if key == "ojd.mapping", ["开启", "关闭"].contains(value) {
                settings = try await store.setMappingEnabled(value == "开启")
            }
        } catch {
            finishStatus("无法保存启动设置：\(error.localizedDescription)", revision)
        }
    }

    func setInputBackend(_ backend: GameInputBackend, for game: GameEntry) async {
        let revision = statusRevision
        let bundleURL = game.bundleURL
        // The scan caches the key; fall back to resolving it from the bundle for unscanned entries.
        var key = settingKeys[game.id]
        if key == nil {
            key = await Task.detached(priority: .userInitiated) {
                LaunchableGameScanner.launchableBundle(at: bundleURL)
                    .map { LaunchableGameScanner.launchSettingKey(for: $0) }
            }.value
        }
        guard let key else {
            finishStatus("无法保存 \(game.name) 的输入后端：游戏应用已移除或不可执行", revision)
            return
        }
        do {
            settings = try await store.setInputBackend(backend, for: key)
            settingKeys[game.id] = key
            if let index = games.firstIndex(where: { $0.id == game.id }) {
                games[index].inputBackend = backend
            }
        } catch {
            finishStatus("无法保存输入后端设置：\(error.localizedDescription)", revision)
        }
    }

    /// Entry points for a future file-picker UI. Only Station's manual list is changed.
    func addGame(at url: URL, name: String? = nil) async throws {
        try await store.addGame(at: url, name: name)
        await scanGames()
    }

    func removeManualGame(at url: URL) async throws {
        try await store.removeGame(at: url)
        await scanGames()
    }

    struct LaunchContext: Sendable {
        let url: URL
        let appID: String?
        let arguments: [String]
        let environment: [String: String]
        /// nil when the game's backend is `.off`: no virtual mapping environment is prepared.
        let preparation: OJDBridge.LaunchPreparation?
    }

    /// Resolves everything needed to open a game: OJD launch arguments/environment and the
    /// virtual gamepad preparation. A persona backend is applied to the connected controllers
    /// through OJD before the game opens; `.auto` inspects the game bundle and applies a
    /// detected persona when one is recognized, otherwise it forces no persona and only clears
    /// overrides Station itself applied earlier; `.off` skips OJD entirely and opens the app
    /// plainly. Which overrides Station applied is recorded (and the derived SDL backend hint
    /// mirrored into OJD's per-app launch setting) through `store`. Separate from `launch(_:)`
    /// so the branching can be exercised without opening anything.
    nonisolated static func launchContext(for bundleURL: URL, backend: GameInputBackend,
                                          snapshot: LauncherSettingsStore.Snapshot,
                                          store: LauncherSettingsStore? = nil) async -> LaunchContext? {
        await Task.detached(priority: .userInitiated) {
            guard let bundle = LaunchableGameScanner.launchableBundle(at: bundleURL) else { return nil }
            guard backend != .off else {
                return LaunchContext(url: bundle.bundleURL, appID: bundle.bundleIdentifier,
                                     arguments: [], environment: [:], preparation: nil)
            }
            let key = LaunchableGameScanner.launchSettingKey(for: bundle)
            let setting = snapshot.ojd.launchSettings[key] ?? .init()
            // PS disguise, when enabled in PSEmulationStore, forces the DualSense
            // persona so DualSense-aware games see 054C:0CE6. Default config is off.
            let launchBackend = PSEmulationSession.shared.preferredLaunchBackend(backend)
            let preparation = OJDBridge.prepareLaunch(
                environment: setting.environment, backend: launchBackend,
                recordedOverrides: snapshot.preferences.appliedPersonaOverrides,
                bundleURL: bundle.bundleURL,
                useOJD: snapshot.preferences.useOJDMappings)
            if let application = preparation.personaApplication {
                let applied = application.appliedOverrides
                let removed = application.resetModelKeys + application.staleModelKeys
                if !applied.isEmpty || !removed.isEmpty {
                    try? await store?.updateAppliedPersonaOverrides(applied: applied, removedModelKeys: removed)
                }
            }
            // Mirror the SDL GameController backend hint the live personas call for, so OJD's
            // own `virtual launch` of this game matches a Station launch.
            if let hint = preparation.sdlGameControllerBackend,
               setting.sdlGameControllerBackend != hint {
                _ = try? await store?.setGameControllerBackend(hint, for: key)
            }
            return LaunchContext(
                url: bundle.bundleURL, appID: bundle.bundleIdentifier,
                arguments: setting.arguments,
                environment: preparation.environment,
                preparation: preparation
            )
        }.value
    }

    /// Installs a missing OJD or upgrades an outdated one so the bridge can use its 0.9 CLI
    /// contract, then re-detects the installation. Only statusText is touched; failures are
    /// nonfatal and the game still opens without virtual-pad injection.
    private func setupOJDIfNeeded(_ revision: Int, installation: OJDBridge.Installation) async -> OJDBridge.Installation? {
        let installing = OJDUpdater.installNeeded(on: installation)
        updateStatus(installing ? "未找到 OpenJoystickDriver，正在安装…" : "OJD 版本过旧，正在更新…", revision)
        do {
            let outcome = try await Task.detached(priority: .utility) {
                try await OJDUpdater.setupIfNeeded { progress in
                    Task { @MainActor in self.updateStatus(progress.message, revision) }
                }
            }.value
            guard let outcome else { return nil }
            ojdSetupNote = outcome.status
            updateStatus(outcome.status, revision)
            return await Task.detached(priority: .utility) { OJDBridge.installation() }.value
        } catch {
            let note = installing
                ? "OJD 安装失败：\(error.localizedDescription)"
                : "OJD 更新失败：\(error.localizedDescription)"
            ojdSetupNote = note
            updateStatus("\(note)；仍可正常启动游戏", revision)
            return nil
        }
    }

    private func beginStatus(_ message: String) -> Int {
        statusRevision += 1
        statusText = message
        return statusRevision
    }

    /// Replaces the status of an in-flight operation without invalidating other revisions.
    private func updateStatus(_ message: String, _ revision: Int) {
        if revision == statusRevision { statusText = message }
    }

    private func finishStatus(_ message: String, _ revision: Int) {
        if revision == statusRevision { statusText = message }
    }

    private func join(_ parts: [String]) -> String { parts.joined(separator: "；") }
}
