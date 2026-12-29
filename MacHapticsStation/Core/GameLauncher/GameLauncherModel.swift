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
    /// One automatic update attempt per model lifetime so a failed download is not retried on every scan.
    private var ojdUpdateAttempted = false
    /// Appended to the scan status after an update ran (result and any approval hint).
    private var ojdUpdateNote: String?

    init(store: LauncherSettingsStore = LauncherSettingsStore()) {
        self.store = store
    }

    var optionGroups: [LauncherOptionGroup] {
        var groups = [LauncherOptionGroup(id: "ojd-mapping", title: "OpenJoystickDriver", options: [
            LauncherOption(id: "ojd.mapping", title: "启动时传入虚拟手柄映射",
                tooltip: "从运行中的 OJD 读取虚拟手柄的 SDL 映射。关闭后不会更改 OJD 本身的状态。",
                choices: ["开启", "关闭"], selected: settings.preferences.useOJDMappings ? "开启" : "关闭")
        ])]
        var shown = Set<String>()
        let options: [LauncherOption] = games.compactMap { game in
            guard let key = settingKeys[game.id], shown.insert(key).inserted else { return nil }
            return LauncherOption(id: "ojd.sdl:\(key)", title: game.name,
                tooltip: "选择游戏的 SDL 输入后端。使用 Apple GameController 可能影响其他控制器；仅在启动新进程并传入虚拟手柄映射时生效。",
                choices: ["默认", "Apple GameController"],
                selected: settings.ojd.launchSettings[key]?.sdlGameControllerBackend == true
                    ? "Apple GameController" : "默认")
        }
        if !options.isEmpty {
            groups.append(LauncherOptionGroup(id: "ojd-sdl", title: "各游戏的 SDL 输入后端", options: options))
        }
        return groups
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
            // An outdated installed OJD is upgraded in place before the scan reports its status.
            if let revision, !ojdUpdateAttempted, OJDUpdater.updateNeeded(on: installation) {
                ojdUpdateAttempted = true
                currentInstallation = (await updateOJDIfNeeded(revision)) ?? installation
            }
            settingKeys = keys
            // Read after discovery so an option saved during the scan isn't replaced by old state.
            settings = await store.snapshot()
            games = entries
            if let revision {
                finishStatus(join(["找到 \(entries.count) 款游戏", currentInstallation.status, ojdUpdateNote]
                    .compactMap { $0 } + settings.errors), revision)
            }
        } while scanAgain && !Task.isCancelled
    }

    func launch(_ game: GameEntry) async {
        guard launchingGameID == nil else { return }
        launchingGameID = game.id
        defer { launchingGameID = nil }
        let revision = beginStatus("正在启动 \(game.name)")
        let snapshot = await store.snapshot()
        let bundleURL = game.bundleURL
        let context = await Task.detached(priority: .userInitiated) {
            guard let bundle = LaunchableGameScanner.launchableBundle(at: bundleURL) else { return nil as LaunchContext? }
            let key = LaunchableGameScanner.launchSettingKey(for: bundle)
            let setting = snapshot.ojd.launchSettings[key] ?? .init()
            return LaunchContext(
                url: bundle.bundleURL, appID: bundle.bundleIdentifier,
                arguments: setting.arguments,
                preparation: OJDBridge.prepareLaunch(environment: setting.environment,
                    gameControllerBackend: setting.sdlGameControllerBackend,
                    useOJD: snapshot.preferences.useOJDMappings)
            )
        }.value
        guard let context else {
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
            configuration.environment = context.preparation.environment
        }
        do {
            let running = try await NSWorkspace.shared.openApplication(at: context.url, configuration: configuration)
            let appID = running.bundleIdentifier ?? context.appID
            let installation = context.preparation.installation
            let profile = await Task.detached(priority: .utility) {
                OJDBridge.profileStatus(for: appID, on: installation)
            }.value
            let runningNote = wasRunning && (!context.arguments.isEmpty || !context.preparation.environment.isEmpty)
                ? "游戏已在运行；启动参数和映射仅在重新启动游戏后生效" : nil
            finishStatus(join(["已打开 \(game.name)", installation.status,
                               runningNote ?? context.preparation.status, profile].compactMap { $0 }
                              + snapshot.errors), revision)
        } catch {
            finishStatus("无法启动 \(game.name)：\(error.localizedDescription)", revision)
        }
    }

    func setOption(_ key: String, value: String) async {
        let revision = statusRevision
        do {
            if key == "ojd.mapping", ["开启", "关闭"].contains(value) {
                settings = try await store.setMappingEnabled(value == "开启")
            } else if key.hasPrefix("ojd.sdl:"), ["默认", "Apple GameController"].contains(value) {
                let app = String(key.dropFirst("ojd.sdl:".count))
                guard settingKeys.values.contains(app) else { return }
                settings = try await store.setGameControllerBackend(value == "Apple GameController", for: app)
            }
        } catch {
            finishStatus("无法保存启动设置：\(error.localizedDescription)", revision)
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

    private struct LaunchContext: Sendable {
        let url: URL
        let appID: String?
        let arguments: [String]
        let preparation: OJDBridge.LaunchPreparation
    }

    /// Upgrades an outdated installed OJD so the bridge can use its 0.9 CLI contract, then
    /// re-detects the installation. Only statusText is touched; failures are nonfatal.
    private func updateOJDIfNeeded(_ revision: Int) async -> OJDBridge.Installation? {
        updateStatus("OJD 版本过旧，正在更新…", revision)
        do {
            let outcome = try await Task.detached(priority: .utility) {
                try await OJDUpdater.updateIfNeeded { progress in
                    Task { @MainActor in self.updateStatus(progress.message, revision) }
                }
            }.value
            guard let outcome else { return nil }
            ojdUpdateNote = outcome.status
            updateStatus(outcome.status, revision)
            return await Task.detached(priority: .utility) { OJDBridge.installation() }.value
        } catch {
            let note = "OJD 更新失败：\(error.localizedDescription)"
            ojdUpdateNote = note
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
