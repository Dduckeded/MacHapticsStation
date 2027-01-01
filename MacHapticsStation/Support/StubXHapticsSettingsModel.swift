import Foundation

/// Simulated X-Haptics engine for UI testing until Core/XHapticsSettings/ is wired in.
@MainActor
final class StubXHapticsSettingsModel: @preconcurrency XHapticsSettingsModel {
    @Published private(set) var engineOnline = false
    @Published private(set) var statusText = "模拟引擎：点击“启动引擎”"
    @Published private(set) var busy = false
    @Published private(set) var presets: [PresetItem] = [
        PresetItem(id: "default", name: "默认", builtin: true),
        PresetItem(id: "shooter", name: "射击增强", builtin: true),
        PresetItem(id: "racing", name: "竞速", builtin: true),
    ]
    @Published var selectedPresetID = "default" {
        didSet {
            if selectedPresetID != oldValue, let preset = drafts[selectedPresetID] {
                draft = preset
            }
        }
    }
    @Published var draft: XHapticsDraft

    let gripModeOptions = ["均衡融合", "低频增强", "冲击优先"]
    let triggerModeOptions = ["关闭", "后坐力", "引擎轰鸣"]

    private var drafts: [String: XHapticsDraft]

    init() {
        let base = XHapticsDraft(
            enabled: true, gripMode: "均衡融合", gripGain: 0.6,
            triggerMode: "关闭", triggerGain: 0.5,
            voiceSuppression: false, autoSleep: true, autoSleepHoldSec: 900
        )
        var shooter = base
        shooter.gripMode = "冲击优先"
        shooter.triggerMode = "后坐力"
        shooter.triggerGain = 0.8
        var racing = base
        racing.gripMode = "低频增强"
        racing.triggerMode = "引擎轰鸣"

        draft = base
        drafts = ["default": base, "shooter": shooter, "racing": racing]
    }

    func refresh() async {}

    func startEngine() async {
        await transition(to: true, pending: "正在启动引擎…", finished: "模拟引擎已启动")
    }

    func stopEngine() async {
        await transition(to: false, pending: "正在停止引擎…", finished: "模拟引擎已停止")
    }

    func saveCustomPreset(named name: String) {
        let preset = PresetItem(id: UUID().uuidString, name: name, builtin: false)
        presets.append(preset)
        drafts[preset.id] = draft
        selectedPresetID = preset.id
    }

    func deleteSelectedPreset() {
        guard let preset = presets.first(where: { $0.id == selectedPresetID }), !preset.builtin else { return }
        presets.removeAll { $0.id == preset.id }
        drafts[preset.id] = nil
        selectedPresetID = "default"
    }

    private func transition(to online: Bool, pending: String, finished: String) async {
        guard !busy else { return }
        busy = true
        statusText = pending
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        engineOnline = online
        statusText = finished
        busy = false
    }
}
