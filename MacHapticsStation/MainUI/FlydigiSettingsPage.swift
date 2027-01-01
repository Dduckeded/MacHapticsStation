import SwiftUI

private final class FlydigiPageState: ObservableObject {
    @Published var newPresetName = ""
    @Published var isConfirmingDelete = false
    @Published var autoSleepDetailsExpanded = false
}

/// 飞智震动引擎设置: engine status, presets and the editable draft.
struct FlydigiSettingsPage<Model: XHapticsSettingsModel>: View {
    @ObservedObject var model: Model
    @StateObject private var state = FlydigiPageState()

    var body: some View {
        PageScroll {
            status
            presets
            realtime
            grip
            trigger
            other
        }
        .task { await model.refresh() }
    }

    // MARK: - Status

    private var status: some View {
        SettingsCard {
            HStack(spacing: 10) {
                Circle()
                    .fill(model.engineOnline ? Color.green : Color.secondary)
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.engineOnline ? "引擎运行中" : "引擎未运行")
                        .font(.headline)
                    Text(model.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if model.busy {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("启动引擎") {
                    Task { await model.startEngine() }
                }
                .disabled(model.busy || model.engineOnline)
                Button("停止引擎") {
                    Task { await model.stopEngine() }
                }
                .disabled(model.busy || !model.engineOnline)
            }
        }
    }

    // MARK: - Presets

    private var selectedPreset: PresetItem? {
        model.presets.first { $0.id == model.selectedPresetID }
    }

    private var trimmedName: String {
        state.newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var presets: some View {
        let official = model.presets.filter(\.builtin)
        let custom = model.presets.filter { !$0.builtin }

        return SettingsCard(title: "预设") {
            SettingRow(title: "当前预设") {
                Picker("当前预设", selection: $model.selectedPresetID) {
                    // Keeps the picker valid while nothing matches the selection.
                    if selectedPreset == nil {
                        Text("未选择").tag(model.selectedPresetID)
                    }
                    Section("官方预设") {
                        ForEach(official) { Text($0.name).tag($0.id) }
                    }
                    if !custom.isEmpty {
                        Section("我的预设") {
                            ForEach(custom) { Text($0.name).tag($0.id) }
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 220, alignment: .trailing)

                Button("删除", role: .destructive) {
                    state.isConfirmingDelete = true
                }
                .disabled(selectedPreset?.builtin != false)
                .help("删除当前选中的自定义预设（官方预设不可删除）")
            }

            HStack(spacing: 8) {
                TextField("自定义预设名称", text: $state.newPresetName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(savePreset)
                Button("保存为预设", action: savePreset)
                    .disabled(trimmedName.isEmpty)
            }
        }
        .disabled(model.busy)
        .confirmationDialog(
            "删除预设“\(selectedPreset?.name ?? "")”？",
            isPresented: $state.isConfirmingDelete
        ) {
            Button("删除", role: .destructive) { model.deleteSelectedPreset() }
            Button("取消", role: .cancel) {}
        }
    }

    private func savePreset() {
        guard !trimmedName.isEmpty, !model.busy else { return }
        model.saveCustomPreset(named: trimmedName)
        state.newPresetName = ""
    }

    // MARK: - Draft

    private var realtime: some View {
        SettingsCard {
            SwitchRow(title: "启用实时音频触觉", isOn: $model.draft.enabled)
        }
        .disabled(model.busy)
    }

    private var grip: some View {
        SettingsCard(title: "握把") {
            modeRow("握把模式", selection: $model.draft.gripMode, options: model.gripModeOptions)
            gainRow($model.draft.gripGain, label: "握把强度")
        }
        .disabled(model.busy)
    }

    private var trigger: some View {
        SettingsCard(title: "扳机") {
            modeRow("扳机模式", selection: $model.draft.triggerMode, options: model.triggerModeOptions)
            gainRow($model.draft.triggerGain, label: "扳机强度")
        }
        .disabled(model.busy)
    }

    private var other: some View {
        SettingsCard(title: "其他") {
            SwitchRow(title: "人声抑制", isOn: $model.draft.voiceSuppression)
                .help("强震动时压低背景声音的影响")
            SwitchRow(title: "自动休眠", isOn: $model.draft.autoSleep)
                .help("手柄无操作达到等待时间后，音频震动会淡出。关闭后把引擎等待时间设为 0 秒，即使手柄闲置也会继续震动。默认开启，等待 900 秒，与原先行为相同。")

            DisclosureGroup(isExpanded: $state.autoSleepDetailsExpanded) {
                autoSleepDetails
            } label: {
                Text("详细设置")
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.autoSleepDetailsExpanded.toggle()
                    }
            }
            .help("调整自动休眠的等待时间。引擎只提供这一个可写参数。")
        }
        .disabled(model.busy)
    }

    private var autoSleepDetails: some View {
        SettingRow(title: "休眠等待时间") {
            Slider(
                value: autoSleepHold,
                in: Double(XHapticsDraftMapping.minHoldSec)...Double(XHapticsDraftMapping.maxHoldSec),
                step: Double(XHapticsDraftMapping.holdSecStep)
            ) { Text("休眠等待时间") }
                .labelsHidden()
                .frame(width: 220)
            Text(holdLabel(model.draft.autoSleepHoldSec))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .trailing)
        }
        .help("手柄无操作达到该时间后进入休眠。最短 1 秒（约等于瞬间休眠），范围 1–3600 秒，默认 900 秒（15 分钟）。0 由总开关的“关闭”使用（引擎把 0 视为关闭自动休眠）。")
        .disabled(!model.draft.autoSleep)
        .padding(.top, 4)
    }

    private var autoSleepHold: Binding<Double> {
        Binding(
            get: { Double(model.draft.autoSleepHoldSec) },
            set: { model.draft.autoSleepHoldSec = XHapticsDraftMapping.clampHoldSec(Int($0.rounded())) }
        )
    }

    private func holdLabel(_ seconds: Int) -> String {
        if seconds >= 60, seconds % 60 == 0 {
            return "\(seconds / 60) 分钟"
        }
        return "\(seconds) 秒"
    }

    private func modeRow(_ title: String, selection: Binding<String>, options: [String]) -> some View {
        SettingRow(title: title) {
            Picker(title, selection: selection) {
                if !options.contains(selection.wrappedValue) {
                    Text("未选择").tag(selection.wrappedValue)
                }
                ForEach(options, id: \.self) { Text(modeTitle($0)).tag($0) }
            }
            .labelsHidden()
            .frame(width: 220, alignment: .trailing)
        }
    }

    /// Engine mode ids look like "grip_dsp/hpss-balanced"; the contract carries no titles.
    private func modeTitle(_ id: String) -> String {
        let name = id.split(separator: "/").last.map(String.init) ?? id
        let known = [
            "hpss-balanced": "均衡",
            "hpss-full-texture": "饱满质感",
            "hpss-rounded": "圆润",
            "hpss-sensitive": "灵敏",
            "hpss-sharp": "锐利",
            "hpss-punch": "冲击",
            "hpss-vehicle": "载具",
            "v1-x-grip-textured-pulse-v2": "纹理脉冲",
            "v2-x-grip-wide-dynamic-v1.07": "宽动态",
        ]
        return known[name] ?? name
    }

    private func gainRow(_ value: Binding<Double>, label: String) -> some View {
        SettingRow(title: "强度") {
            Slider(value: value, in: 0...1) { Text(label) }
                .labelsHidden()
                .frame(width: 260)
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}
