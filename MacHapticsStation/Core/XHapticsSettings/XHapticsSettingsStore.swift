import Combine
import Foundation

/// Settings-page model for the Flydigi X-Haptics engine.
/// Ports StationModel status polling, revisioned config push, presets,
/// local DSP profile discovery, and offline config-file fallback.
@MainActor
final class XHapticsSettingsModelImpl: ObservableObject, @preconcurrency XHapticsSettingsModel {
    @Published private(set) var engineOnline = false
    @Published private(set) var statusText = "正在检查驱动"
    @Published private(set) var busy = false
    @Published private(set) var presets: [PresetItem] = []
    @Published var selectedPresetID: String = "" {
        didSet {
            guard !hydrating, oldValue != selectedPresetID else { return }
            applySelectedPreset()
        }
    }
    @Published var draft: XHapticsDraft = XHapticsDraftMapping.draft(from: XHapticsDraftMapping.defaultEngineConfig()) {
        didSet {
            guard !hydrating, oldValue != draft else { return }
            fullConfig = XHapticsDraftMapping.apply(draft, to: fullConfig)
            handleDraftChange(from: oldValue, to: draft)
        }
    }
    @Published private(set) var gripModeOptions: [String] = XHapticsDraftMapping.fallbackGripModes
    @Published private(set) var triggerModeOptions: [String] = XHapticsDraftMapping.fallbackTriggerModes

    private let client = XHapticsClient()
    private var fullConfig: [String: Any] = XHapticsDraftMapping.defaultEngineConfig()
    private var savedConfig: [String: Any] = XHapticsDraftMapping.defaultEngineConfig()
    private var revision = 0
    private var loadedConfig = false
    private var hydrating = false
    private var syncing = false
    private var pendingSliderSync = false
    private var sliderTask: Task<Void, Never>?
    private var pendingWaitSync = false
    private var waitTask: Task<Void, Never>?
    private var builtinConfigs: [String: [String: Any]] = [:]
    private var customConfigs: [String: [String: Any]] = [:]
    private var customNames: [String: String] = [:]

    init() {
        reloadPresets()
        loadLocalProfiles()
        loadLocalConfig()
        XHapticsIdleSleepWatcher.shared.start()
    }

    func refresh() async {
        await flushPendingWaitSync()
        await refreshStatus(reloadConfig: true)
        if engineOnline || XHapticsLauncher.engineRunning() {
            XHapticsIdleSleepWatcher.shared.start()
            await repushAutoSleepIfNeeded()
        }
        if !engineOnline {
            Task.detached { XHapticsLauncher.warmServer() }
        }
    }

    func startEngine() async {
        busy = true
        statusText = "正在启动驱动"
        do {
            if XHapticsLauncher.engineRunning() {
                statusText = "正在重启上次的驱动进程"
                await Task.detached { XHapticsLauncher.stop(killServer: true) }.value
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            await Task.detached { XHapticsLauncher.warmServer() }.value
            try await Task.sleep(nanoseconds: 500_000_000)
            try await Task.detached { try XHapticsLauncher.start() }.value
            var ready = false
            var sawEngine = false
            var engineExited = false
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline {
                try await Task.sleep(nanoseconds: 250_000_000)
                if XHapticsLauncher.engineRunning() {
                    sawEngine = true
                    statusText = "正在等待引擎响应"
                    do {
                        try await client.connect(timeout: 0.8)
                        ready = true
                        break
                    } catch {
                        statusText = "正在等待引擎响应"
                    }
                } else if sawEngine {
                    engineExited = true
                    break
                } else {
                    statusText = "正在启动驱动"
                }
            }
            await refresh()
            if ready {
                await pushDraft(announce: false)
                XHapticsIdleSleepWatcher.shared.start()
                statusText = "已连接本地引擎"
            } else if engineExited || !XHapticsLauncher.engineRunning() {
                statusText = "引擎启动后退出，请查看 loopback.log"
            }
        } catch {
            statusText = error.localizedDescription
        }
        busy = false
    }

    func stopEngine() async {
        busy = true
        XHapticsIdleSleepWatcher.shared.stop()
        await Task.detached { XHapticsLauncher.stop(killServer: false) }.value
        try? await Task.sleep(nanoseconds: 250_000_000)
        await refresh()
        busy = false
    }

    func saveCustomPreset(named: String) {
        let name = named.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = UUID().uuidString
        let replaced = customNames.filter { $0.value == name }.map(\.key)
        for oldID in replaced {
            customConfigs.removeValue(forKey: oldID)
            customNames.removeValue(forKey: oldID)
        }
        customConfigs[id] = fullConfig
        customNames[id] = name
        persistCustomPresets()
        reloadPresets()
        hydrating = true
        selectedPresetID = id
        hydrating = false
        statusText = "已保存预设 \(name)"
    }

    func deleteSelectedPreset() {
        guard let preset = presets.first(where: { $0.id == selectedPresetID }), !preset.builtin else { return }
        customConfigs.removeValue(forKey: preset.id)
        customNames.removeValue(forKey: preset.id)
        persistCustomPresets()
        reloadPresets()
        hydrating = true
        selectedPresetID = ""
        hydrating = false
        statusText = "已删除预设 \(preset.name)"
    }

    // MARK: - Status / config

    private func refreshStatus(reloadConfig: Bool) async {
        if gripModeOptions == XHapticsDraftMapping.fallbackGripModes
            || triggerModeOptions == XHapticsDraftMapping.fallbackTriggerModes {
            loadLocalProfiles()
        }
        let running = XHapticsLauncher.engineRunning()
        guard running else {
            engineOnline = false
            loadLocalProfiles()
            if !syncing { loadLocalConfig() }
            statusText = "驱动未运行"
            return
        }
        do {
            try await client.connect()
            _ = try await client.get("/api/xhaptics/status")
            try await loadRemoteProfiles()
            if reloadConfig || !loadedConfig {
                try await loadRemoteConfig()
            }
            engineOnline = true
            if shouldReplaceStatus(statusText) {
                statusText = "已连接本地引擎"
            }
        } catch {
            engineOnline = false
            loadLocalProfiles()
            if !syncing { loadLocalConfig() }
            statusText = XHapticsLauncher.engineRunning() ? "引擎没有响应" : "驱动未运行"
        }
    }

    private func loadRemoteConfig() async throws {
        let snap = try await client.get("/api/v1/xhaptics/realtime-audio/configurations/global")
        guard let config = snap["config"] as? [String: Any] else {
            throw EngineError.message("配置为空")
        }
        applyLoadedConfig(config, revision: snap["revision"] as? Int ?? revision)
    }

    private func loadLocalConfig() {
        guard let engineRoot = XHapticsEngineDataRoot.url() else {
            if !loadedConfig {
                applyLoadedConfig(XHapticsDraftMapping.defaultEngineConfig(), revision: 0)
            }
            return
        }
        let file = engineRoot.appending(path: "realtime-audio/configurations/global.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if !loadedConfig {
                applyLoadedConfig(XHapticsDraftMapping.defaultEngineConfig(), revision: 0)
            }
            return
        }
        let config = (obj["config"] as? [String: Any]) ?? obj
        applyLoadedConfig(config, revision: obj["revision"] as? Int ?? revision)
    }

    private func writeLocalConfig() throws {
        guard let engineRoot = XHapticsEngineDataRoot.url() else {
            throw EngineError.message("未找到本地引擎配置目录")
        }
        let dir = engineRoot.appending(path: "realtime-audio/configurations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "global.json")
        var outgoing = fullConfig
        outgoing["id"] = "global"
        let nextRevision = revision + 1
        let snapshot: [String: Any] = [
            "config": outgoing,
            "revision": nextRevision,
        ]
        let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: file, options: .atomic)
        revision = nextRevision
        fullConfig = outgoing
    }

    /// When the engine stores 0 (toggle OFF, or toggle ON + instant wait 0),
    /// keep the last slider wait so turning the master switch back on restores
    /// the user's timeout, including 0.
    private func draftPreservingHold(from config: [String: Any]) -> XHapticsDraft {
        XHapticsDraftMapping.draft(from: config, preservingHoldSec: draft.autoSleepHoldSec)
    }

    private func applyLoadedConfig(_ config: [String: Any], revision: Int) {
        hydrating = true
        fullConfig = config
        savedConfig = config
        self.revision = revision
        var next = draftPreservingHold(from: config)
        if let intent = XHapticsAutoSleepIntent.loadIfPresent() {
            next.autoSleep = intent.autoSleep
            next.autoSleepHoldSec = intent.holdSec
        } else {
            XHapticsAutoSleepIntent.save(autoSleep: next.autoSleep, holdSec: next.autoSleepHoldSec)
        }
        draft = next
        fullConfig = XHapticsDraftMapping.apply(draft, to: fullConfig)
        loadedConfig = true
        hydrating = false
        ensureCurrentModesListed()
    }

    private func handleDraftChange(from old: XHapticsDraft, to new: XHapticsDraft) {
        // Wait-slider ticks only update the draft. Intent save + engine PUT
        // wait until the drag pauses, otherwise every step writes a file and
        // hits the network.
        if XHapticsDraftMapping.onlyWaitSliderChanged(from: old, to: new) {
            scheduleWaitSync()
            return
        }
        // Toggle and other edits send immediately, including any wait that
        // was still sitting in the debounce window.
        cancelWaitTask()
        if pendingWaitSync || old.autoSleep != new.autoSleep || old.autoSleepHoldSec != new.autoSleepHoldSec {
            pendingWaitSync = false
            XHapticsAutoSleepIntent.save(autoSleep: new.autoSleep, holdSec: new.autoSleepHoldSec)
        }
        if XHapticsDraftMapping.onlySlidersChanged(from: old, to: new) {
            scheduleSliderSync()
        } else {
            Task { await pushDraft(announce: true) }
        }
    }

    /// If the engine still reports a different `gripActiveHoldSec` than the
    /// settings-page wait, push the draft again. Live GET showed the stored
    /// field can sit at 0 while the session keeps its previous timeout.
    private func repushAutoSleepIfNeeded() async {
        let intended = draft.autoSleep ? XHapticsDraftMapping.clampHoldSec(draft.autoSleepHoldSec) : 0
        let engineHold = XHapticsDraftMapping.engineHoldSec(savedConfig)
        guard intended != engineHold else { return }
        fullConfig = XHapticsDraftMapping.apply(draft, to: fullConfig)
        await pushDraft(announce: false)
    }

    private func scheduleSliderSync() {
        pendingSliderSync = true
        sliderTask?.cancel()
        sliderTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.pushDraft(announce: false)
        }
    }

    /// Coalesce wait-slider ticks. The task always reads the live draft when
    /// it fires, so the last value is what gets saved and PUT. Cancelling a
    /// previous task only drops that timer; `pendingWaitSync` stays set until
    /// `commitWaitSync` actually sends.
    private func scheduleWaitSync() {
        pendingWaitSync = true
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.commitWaitSync()
        }
    }

    private func cancelWaitTask() {
        waitTask?.cancel()
        waitTask = nil
    }

    /// Send any coalesced wait immediately. Used when the debounce fires, and
    /// before refresh reloads config so a mid-drag value cannot be overwritten
    /// by a stale intent file or engine snapshot.
    private func flushPendingWaitSync() async {
        cancelWaitTask()
        guard pendingWaitSync else { return }
        // Persist first so a concurrent refresh cannot reload the previous wait.
        XHapticsAutoSleepIntent.save(autoSleep: draft.autoSleep, holdSec: draft.autoSleepHoldSec)
        fullConfig = XHapticsDraftMapping.apply(draft, to: fullConfig)
        while syncing {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        await commitWaitSync()
    }

    private func commitWaitSync() async {
        guard pendingWaitSync else { return }
        if syncing {
            return
        }
        pendingWaitSync = false
        waitTask = nil
        XHapticsAutoSleepIntent.save(autoSleep: draft.autoSleep, holdSec: draft.autoSleepHoldSec)
        fullConfig = XHapticsDraftMapping.apply(draft, to: fullConfig)
        await pushDraft(announce: false)
    }

    private func pushDraft(announce: Bool) async {
        if syncing {
            if pendingWaitSync {
                return
            }
            pendingSliderSync = true
            return
        }
        syncing = true
        pendingSliderSync = false
        let outgoing = fullConfig
        do {
            if engineOnline || XHapticsLauncher.engineRunning() {
                if !engineOnline { try await client.connect() }
                try await putConfig(outgoing)
                engineOnline = true
            } else {
                try writeLocalConfig()
            }
            savedConfig = fullConfig
            loadedConfig = true
            XHapticsIdleSleepWatcher.shared.noteConfigPushed()
            if announce {
                statusText = engineOnline ? "已同步到全局" : "已保存本地设置"
            } else if shouldReplaceStatus(statusText) {
                statusText = engineOnline ? "已连接本地引擎" : "驱动未运行"
            }
        } catch {
            if engineOnline {
                do {
                    try writeLocalConfig()
                    savedConfig = fullConfig
                    statusText = "引擎同步失败，已写入本地配置"
                } catch {
                    statusText = error.localizedDescription
                }
            } else {
                statusText = error.localizedDescription
            }
        }
        syncing = false
        if pendingWaitSync {
            await commitWaitSync()
        } else if pendingSliderSync || !XHapticsDraftMapping.configsEqual(fullConfig, savedConfig) {
            let sliderOnly = pendingSliderSync
            pendingSliderSync = false
            if sliderOnly {
                scheduleSliderSync()
            } else if !XHapticsDraftMapping.configsEqual(fullConfig, savedConfig) {
                await pushDraft(announce: true)
            }
        }
    }

    private func putConfig(_ outgoing: [String: Any]) async throws {
        var config = outgoing
        config["id"] = "global"
        let path = "/api/v1/xhaptics/realtime-audio/configurations/global"
        let requestedHold = XHapticsDraftMapping.engineHoldSec(config)
        do {
            let snap = try await client.put(path, body: ["config": config, "expectedRevision": revision])
            try await adoptPutResult(snap, outgoing: config, requestedHold: requestedHold, path: path)
        } catch {
            let snap = try await client.get(path)
            revision = snap["revision"] as? Int ?? revision
            let retry = try await client.put(path, body: ["config": config, "expectedRevision": revision])
            try await adoptPutResult(retry, outgoing: config, requestedHold: requestedHold, path: path)
        }
    }

    private func adoptPutResult(
        _ snap: [String: Any],
        outgoing: [String: Any],
        requestedHold: Int,
        path: String
    ) async throws {
        revision = snap["revision"] as? Int ?? revision
        var saved = (snap["config"] as? [String: Any]) ?? outgoing
        if XHapticsDraftMapping.engineHoldSec(saved) != requestedHold {
            saved = XHapticsDraftMapping.write(saved, ["runtime", "gripActiveHoldSec"], requestedHold)
            saved["id"] = "global"
            let retry = try await client.put(path, body: ["config": saved, "expectedRevision": revision])
            revision = retry["revision"] as? Int ?? revision
            saved = (retry["config"] as? [String: Any]) ?? saved
            if XHapticsDraftMapping.engineHoldSec(saved) != requestedHold {
                saved = XHapticsDraftMapping.write(saved, ["runtime", "gripActiveHoldSec"], requestedHold)
            }
        }
        hydrating = true
        fullConfig = saved
        var next = draftPreservingHold(from: saved)
        next.autoSleep = draft.autoSleep
        next.autoSleepHoldSec = draft.autoSleepHoldSec
        draft = next
        hydrating = false
    }

    // MARK: - Presets

    private func applySelectedPreset() {
        guard let config = config(forPresetID: selectedPresetID) else { return }
        var next = config
        next["enabled"] = draft.enabled
        next["id"] = "global"
        hydrating = true
        fullConfig = next
        draft = XHapticsDraftMapping.draft(from: next)
        hydrating = false
        ensureCurrentModesListed()
        Task { await pushDraft(announce: true) }
    }

    private func config(forPresetID id: String) -> [String: Any]? {
        if let builtin = builtinConfigs[id] { return builtin }
        return customConfigs[id]
    }

    private func reloadPresets() {
        let builtins = XHapticsPresetCatalog.builtins()
        builtinConfigs = Dictionary(uniqueKeysWithValues: builtins.map { ($0.item.id, $0.config) })
        let custom = XHapticsPresetCatalog.loadCustom()
        customConfigs = Dictionary(uniqueKeysWithValues: custom.map { ($0.item.id, $0.config) })
        customNames = Dictionary(uniqueKeysWithValues: custom.map { ($0.item.id, $0.item.name) })
        presets = builtins.map(\.item) + custom.map(\.item)
    }

    private func persistCustomPresets() {
        let stored = customConfigs.keys.sorted().compactMap { id -> XHapticsStoredPreset? in
            guard let config = customConfigs[id] else { return nil }
            let name = customNames[id] ?? "自定义"
            return XHapticsStoredPreset(item: PresetItem(id: id, name: name, builtin: false), config: config)
        }
        XHapticsPresetCatalog.saveCustom(stored)
    }

    // MARK: - Profiles

    private func loadRemoteProfiles() async throws {
        let obj = try await client.get("/api/v1/xhaptics/realtime-audio/resources")
        let modules = obj["modules"] as? [String: [[String: Any]]] ?? [:]
        let grip = profileIDs(module: "grip_dsp", items: modules["grip_dsp"] ?? [])
        let trigger = profileIDs(module: "trigger_dsp", items: modules["trigger_dsp"] ?? [])
        if !grip.isEmpty { gripModeOptions = grip }
        if !trigger.isEmpty { triggerModeOptions = trigger }
        if grip.isEmpty || trigger.isEmpty { loadLocalProfiles() }
        ensureCurrentModesListed()
    }

    private func loadLocalProfiles() {
        guard let engineRoot = XHapticsEngineDataRoot.url() else {
            gripModeOptions = XHapticsDraftMapping.fallbackGripModes
            triggerModeOptions = XHapticsDraftMapping.fallbackTriggerModes
            ensureCurrentModesListed()
            return
        }
        let root = engineRoot.appending(path: "realtime-audio/resources")
        guard let selectionData = try? Data(contentsOf: root.appending(path: "selection.json")),
              let selection = try? JSONSerialization.jsonObject(with: selectionData) as? [String: Any],
              let current = selection["current"] as? String else {
            gripModeOptions = XHapticsDraftMapping.fallbackGripModes
            triggerModeOptions = XHapticsDraftMapping.fallbackTriggerModes
            ensureCurrentModesListed()
            return
        }
        let profileRoot = root.appending(path: current).appending(path: "dsp_profiles")
        let grip = localProfileIDs(module: "grip_dsp", directory: profileRoot.appending(path: "grip_dsp"))
        let trigger = localProfileIDs(module: "trigger_dsp", directory: profileRoot.appending(path: "trigger_dsp"))
        gripModeOptions = grip.isEmpty ? XHapticsDraftMapping.fallbackGripModes : grip
        triggerModeOptions = trigger.isEmpty ? XHapticsDraftMapping.fallbackTriggerModes : trigger
        ensureCurrentModesListed()
    }

    private func localProfileIDs(module: String, directory: URL) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> (String, String)? in
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let raw = obj["id"] as? String ?? url.deletingPathExtension().lastPathComponent
            let id = raw.contains("/") ? raw : "\(module)/\(raw)"
            let name = obj["displayName"] as? String ?? raw
            return (id, name)
        }
        .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
        .map(\.0)
    }

    private func profileIDs(module: String, items: [[String: Any]]) -> [String] {
        items.compactMap { item -> (String, String)? in
            let raw = item["id"] as? String ?? ""
            guard !raw.isEmpty else { return nil }
            let id = raw.contains("/") ? raw : "\(module)/\(raw)"
            let name = item["displayName"] as? String ?? raw
            return (id, name)
        }
        .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
        .map(\.0)
    }

    private func ensureCurrentModesListed() {
        if !draft.gripMode.isEmpty, !gripModeOptions.contains(draft.gripMode) {
            gripModeOptions.append(draft.gripMode)
        }
        if !draft.triggerMode.isEmpty, !triggerModeOptions.contains(draft.triggerMode) {
            triggerModeOptions.append(draft.triggerMode)
        }
    }

    private func shouldReplaceStatus(_ status: String) -> Bool {
        status == "正在检查驱动"
            || status == "已连接本地引擎"
            || status == "驱动未运行"
            || status.hasPrefix("引擎")
            || status.hasPrefix("驱动")
            || status.hasPrefix("已同步")
            || status.hasPrefix("已保存")
            || status.hasPrefix("正在")
    }
}

// MARK: - Engine data root (ported from FlydigiLoopback InstallConfig)

enum XHapticsEngineDataRoot {
    static func url(prefix: URL = XHapticsInstallConfig.current.prefix) -> URL? {
        let users = prefix.appending(path: "drive_c/users")
        let names = (try? FileManager.default.contentsOfDirectory(at: users, includingPropertiesForKeys: nil)) ?? []
        let candidates = names.map {
            $0.appending(path: "AppData/Roaming/Flydigi/xHaptics Engine")
        }.filter { FileManager.default.fileExists(atPath: $0.path) }
        return candidates.max { lhs, rhs in
            configDate(lhs) < configDate(rhs)
        }
    }

    private static func configDate(_ root: URL) -> Date {
        let file = root.appending(path: "realtime-audio/configurations/global.json")
        return (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

// MARK: - Preset catalog (official builtins + local custom JSON)

struct XHapticsStoredPreset {
    var item: PresetItem
    var config: [String: Any]
}

enum XHapticsPresetCatalog {
    static var url: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "xhaptics-presets.json")
    }

    static func builtins() -> [XHapticsStoredPreset] {
        [
            make("官方默认", XHapticsDraftMapping.defaultEngineConfig()),
            make("声感灵敏", audioSensitive()),
            make("全感饱满", fullTexture()),
            make("纯净原生", pureNative()),
        ]
    }

    static func loadCustom() -> [XHapticsStoredPreset] {
        guard let data = try? Data(contentsOf: url),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return array.compactMap { obj in
            guard let id = obj["id"] as? String,
                  let name = obj["name"] as? String,
                  let config = obj["config"] as? [String: Any] else { return nil }
            return XHapticsStoredPreset(
                item: PresetItem(id: id, name: name, builtin: false),
                config: config
            )
        }
    }

    static func saveCustom(_ presets: [XHapticsStoredPreset]) {
        let payload: [[String: Any]] = presets.map { preset in
            [
                "id": preset.item.id,
                "name": preset.item.name,
                "builtin": false,
                "config": preset.config,
            ]
        }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func make(_ name: String, _ config: [String: Any]) -> XHapticsStoredPreset {
        XHapticsStoredPreset(
            item: PresetItem(id: "builtin-" + name, name: name, builtin: true),
            config: config
        )
    }

    /// Ported from FlydigiLoopback `PresetStore.audioSensitive()`.
    private static func audioSensitive() -> [String: Any] {
        var config = XHapticsDraftMapping.defaultEngineConfig()
        config["grip"] = ["mix": [
            "fusion": ["enabled": false, "gain": 0.8, "profile": "fusion_dsp/texture-high"],
            "grip": ["enabled": true, "gain": 0.7, "profile": "grip_dsp/hpss-sensitive"],
            "handoverMs": 70,
        ]]
        config["trigger"] = ["mix": [
            "fusion": ["enabled": false, "gain": 0.6667, "leftWeight": 0.2, "profile": "fusion_dsp/texture-high", "rightWeight": 0.8],
            "handoverMs": 70,
            "trigger": ["enabled": true, "gain": 0.7, "profile": "trigger_dsp/hpss-sensitive"],
        ]]
        config["voiceVad"] = ["enabled": true, "profile": "voice_vad/relaxed"]
        config["displayName"] = ["zh": "声感灵敏", "en": "Audio sensitive"]
        return config
    }

    /// Ported from FlydigiLoopback `PresetStore.fullTexture()`.
    private static func fullTexture() -> [String: Any] {
        var config = XHapticsDraftMapping.defaultEngineConfig()
        config["grip"] = ["mix": [
            "fusion": ["enabled": true, "gain": 0.85, "profile": "fusion_dsp/texture-max"],
            "grip": ["enabled": true, "gain": 0.55, "profile": "grip_dsp/hpss-full-texture"],
            "handoverMs": 70,
        ]]
        config["voiceVad"] = ["enabled": true, "profile": "voice_vad/balanced"]
        config["displayName"] = ["zh": "全感饱满", "en": "Full texture"]
        return config
    }

    /// Ported from FlydigiLoopback `PresetStore.pureNative()`.
    private static func pureNative() -> [String: Any] {
        var config = XHapticsDraftMapping.defaultEngineConfig()
        config["grip"] = ["mix": [
            "fusion": ["enabled": true, "gain": 0.8, "profile": "fusion_dsp/native-first"],
            "grip": ["enabled": false, "gain": 0.3, "profile": "grip_dsp/hpss-balanced"],
            "handoverMs": 70,
        ]]
        config["trigger"] = ["mix": [
            "fusion": ["enabled": true, "gain": 0.6667, "leftWeight": 0.2, "profile": "fusion_dsp/native-first", "rightWeight": 0.8],
            "handoverMs": 70,
            "trigger": ["enabled": false, "gain": 0.5333, "profile": "trigger_dsp/hpss-punch"],
        ]]
        config["displayName"] = ["zh": "纯净原生", "en": "Pure native"]
        return config
    }
}
