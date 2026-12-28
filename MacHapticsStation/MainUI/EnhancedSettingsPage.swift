import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// State behind the 强化引擎 page. It outlives the page, so the chosen game
/// and the preferences survive going back to the grid.
final class EnhancedSettingsModel: ObservableObject {
    @Published var preferences: EnhancedEnginePreferences {
        didSet {
            if preferences != oldValue { savePreferences(preferences) }
        }
    }
    @Published var gameURL: URL?
    @Published var keywordCategory: HapticCategory = .explosion
    @Published var newKeyword = ""

    private let savePreferences: (EnhancedEnginePreferences) -> Void

    /// With the default closures, preferences are only kept in memory.
    init(
        loadPreferences: () -> EnhancedEnginePreferences = { .balanced },
        savePreferences: @escaping (EnhancedEnginePreferences) -> Void = { _ in }
    ) {
        self.savePreferences = savePreferences
        preferences = loadPreferences()
    }

    static func preset(named name: String) -> EnhancedEnginePreferences {
        switch name {
        case "aggressive": return .aggressive
        case "precise": return .precise
        case "fast": return .fast
        default: return .balanced
        }
    }

    /// The current preset's values, keeping the user's own keywords.
    private var pristinePreset: EnhancedEnginePreferences {
        var preset = Self.preset(named: preferences.presetName)
        preset.customKeywords = preferences.customKeywords
        return preset
    }

    var isModified: Bool { preferences != pristinePreset }

    func applyPreset(named name: String) {
        var preset = Self.preset(named: name)
        preset.customKeywords = preferences.customKeywords
        preferences = preset
    }

    func restorePreset() {
        preferences = pristinePreset
    }

    // MARK: Keywords

    var keywords: [String] {
        preferences.customKeywords[keywordCategory.rawValue] ?? []
    }

    /// Accepts one keyword or several separated by commas.
    func addKeywords() {
        var list = keywords
        for part in newKeyword.split(whereSeparator: { ",，、;；".contains($0) }) {
            let word = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty,
                  !list.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { continue }
            list.append(word)
        }
        setKeywords(list)
        newKeyword = ""
    }

    func removeKeyword(_ word: String) {
        setKeywords(keywords.filter { $0 != word })
    }

    private func setKeywords(_ list: [String]) {
        preferences.customKeywords[keywordCategory.rawValue] = list.isEmpty ? nil : list
    }
}

private extension HapticCategory {
    var displayTitle: String {
        switch self {
        case .explosion: return "爆炸"
        case .gunshot: return "枪声"
        case .impact: return "打击"
        case .footstep: return "脚步"
        case .vehicle: return "载具"
        case .ui: return "界面"
        case .music: return "音乐"
        case .voice: return "语音"
        case .ambient: return "环境音"
        case .other: return "其他"
        }
    }
}

/// 强化引擎设置: presets, unpack scheme, advanced options and offline analysis.
struct EnhancedSettingsPage: View {
    @ObservedObject var model: EnhancedSettingsModel
    var onAnalyze: ((URL, EnhancedEnginePreferences) -> Void)?

    var body: some View {
        PageScroll {
            basics
            advanced
            keywordEditor
            analysis
        }
    }

    private var basics: some View {
        SettingsCard {
            SettingRow(title: "预设配置") {
                Picker("预设配置", selection: Binding(
                    get: { model.preferences.presetName },
                    set: { model.applyPreset(named: $0) }
                )) {
                    ForEach(EnhancedEnginePreferences.presetNames, id: \.name) {
                        Text($0.title).tag($0.name)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280, alignment: .trailing)
            }

            if model.isModified {
                HStack {
                    Text("已在预设基础上修改")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复预设值") { model.restorePreset() }
                        .controlSize(.small)
                }
            }

            SettingRow(title: "解包方案") {
                Picker("解包方案", selection: $model.preferences.unpackScheme) {
                    ForEach(UnpackScheme.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 280, alignment: .trailing)
            }
        }
    }

    private var advanced: some View {
        SettingsCard(title: "高级选项") {
            SwitchRow(title: "声学原型训练", isOn: $model.preferences.trainAcousticPrototypes)
                .help("用可解码的游戏音频训练声音特征，识别更准，但分析更慢")

            SettingRow(title: "每类原型上限") {
                Slider(value: prototypeLimit, in: 20...500) { Text("每类原型上限") }
                    .labelsHidden()
                    .frame(width: 260)
                Text("\(model.preferences.maxPrototypesPerCategory)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
            .help("每种声音类别最多保存的样本数。越多越细致，占用也越大")
            .disabled(!model.preferences.trainAcousticPrototypes)

            SwitchRow(title: "环境音分类", isOn: $model.preferences.includeAmbient)
                .help("识别风声、雨声等环境音。这类声音几乎不震动")

            SwitchRow(title: "自动识别游戏进程", isOn: $model.preferences.autoDetectGameProcess)
                .help("运行时只采集游戏的声音；关闭后采集系统默认输出")
        }
    }

    private var prototypeLimit: Binding<Double> {
        Binding(
            get: { Double(model.preferences.maxPrototypesPerCategory) },
            // Snap to tens without drawing a tick mark for each step.
            set: { model.preferences.maxPrototypesPerCategory = Int(($0 / 10).rounded()) * 10 }
        )
    }

    // MARK: - Keywords

    private var keywordEditor: some View {
        SettingsCard(title: "自定义关键词") {
            SettingRow(title: "声音类别") {
                Picker("声音类别", selection: $model.keywordCategory) {
                    ForEach(HapticCategory.allCases) { category in
                        let count = model.preferences.customKeywords[category.rawValue]?.count ?? 0
                        Text(count > 0 ? "\(category.displayTitle)（\(count)）" : category.displayTitle)
                            .tag(category)
                    }
                }
                .labelsHidden()
                .frame(width: 180, alignment: .trailing)
            }
            .help("选择要编辑关键词的声音类别")

            if let defaults = ProfileDefaults.keywords[model.keywordCategory], !defaults.isEmpty {
                Text("默认关键词：" + defaults.joined(separator: "、"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("内置关键词始终生效，自定义关键词会追加在其后")
            }

            if model.keywords.isEmpty {
                Text("该类别暂无自定义关键词")
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(model.keywords, id: \.self) { keywordChip($0) }
                }
            }

            HStack(spacing: 8) {
                TextField("添加关键词（可用逗号分隔多个）", text: $model.newKeyword)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.addKeywords() }
                    .help("音效名称包含关键词时，归入所选类别")
                Button("添加") { model.addKeywords() }
                    .disabled(model.newKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("将关键词加入所选类别")
            }
        }
    }

    private func keywordChip(_ word: String) -> some View {
        HStack(spacing: 4) {
            Text(word)
                .lineLimit(1)
                .help(word)
            Spacer(minLength: 0)
            Button {
                model.removeKeyword(word)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("删除关键词")
            .accessibilityLabel("删除 \(word)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(0.1)))
    }

    // MARK: - Analysis

    private var analysisHint: String? {
        if onAnalyze == nil { return "分析功能尚未接入" }
        if model.gameURL == nil { return "请先选择要解包的游戏" }
        return nil
    }

    private var analysis: some View {
        SettingsCard(title: "选择要解包的游戏") {
            HStack(spacing: 12) {
                Button("选择游戏…", action: chooseGame)
                Text(model.gameURL?.path ?? "尚未选择")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.gameURL?.path ?? "选择游戏的 .app 或安装文件夹")
            }

            HStack(spacing: 12) {
                Button("开始分析") {
                    if let url = model.gameURL { onAnalyze?(url, model.preferences) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(analysisHint != nil)

                if let analysisHint {
                    Text(analysisHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @MainActor
    private func chooseGame() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application, .folder]
        panel.prompt = "选择"
        panel.message = "选择游戏的 .app 或安装文件夹"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        let finish: (NSApplication.ModalResponse) -> Void = { [model] response in
            if response == .OK, let url = panel.url { model.gameURL = url }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }
}
