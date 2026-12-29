import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// How the last finished analysis ended.
enum AnalysisOutcome {
    case success(GameProfile)
    case failure(String)
}

/// Which keyword list the editor edits: `.none` means no custom keywords are
/// added (built-in keywords only), a category targets that category's list.
enum KeywordTarget: Hashable {
    case none
    case category(HapticCategory)

    /// Storage key inside `EnhancedEnginePreferences.customKeywords`;
    /// nil for `.none` (nothing is stored).
    var storageKey: String? {
        switch self {
        case .none: return nil
        case .category(let category): return category.rawValue
        }
    }

    var displayTitle: String {
        switch self {
        case .none: return "无（不额外添加）"
        case .category(let category): return category.displayTitle
        }
    }
}

/// State behind the 强化引擎 page. It outlives the page, so the chosen game,
/// the preferences and the analysis result survive going back to the grid.
@MainActor
final class EnhancedSettingsModel: ObservableObject {
    @Published var preferences: EnhancedEnginePreferences {
        didSet {
            if preferences != oldValue { savePreferences(preferences) }
        }
    }
    @Published var gameURL: URL? {
        didSet {
            // A result (and its 重试) belongs to the previously chosen game.
            guard gameURL != oldValue else { return }
            analysisOutcome = nil
            analysisCancelled = false
        }
    }
    @Published var analysisOutcome: AnalysisOutcome?
    @Published private(set) var analysisRunning = false
    @Published private(set) var analysisCancelled = false
    @Published private(set) var cancelRequested = false
    @Published var keywordTarget: KeywordTarget = .none
    @Published var newKeyword = ""

    private let savePreferences: (EnhancedEnginePreferences) -> Void
    /// What 重试 runs again.
    private var lastRequest: (gameURL: URL, preferences: EnhancedEnginePreferences)?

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

    // MARK: Analysis

    func startAnalysis<Analyzer: ProfileAnalyzing>(with analyzer: Analyzer) {
        guard let gameURL else { return }
        run((gameURL, preferences), with: analyzer)
    }

    func retryAnalysis<Analyzer: ProfileAnalyzing>(with analyzer: Analyzer) {
        guard let lastRequest else { return }
        run(lastRequest, with: analyzer)
    }

    func cancelAnalysis<Analyzer: ProfileAnalyzing>(with analyzer: Analyzer) {
        cancelRequested = true
        analyzer.cancel()
    }

    private func run<Analyzer: ProfileAnalyzing>(
        _ request: (gameURL: URL, preferences: EnhancedEnginePreferences),
        with analyzer: Analyzer
    ) {
        guard !analysisRunning, !analyzer.isBuilding else { return }
        lastRequest = request
        analysisRunning = true
        analysisOutcome = nil
        analysisCancelled = false
        cancelRequested = false
        Task {
            do {
                let profile = try await analyzer.buildProfile(
                    for: request.gameURL, preferences: request.preferences, displayName: nil)
                analysisOutcome = .success(profile)
            } catch is CancellationError {
                analysisCancelled = true
            } catch {
                analysisOutcome = .failure(error.localizedDescription)
            }
            analysisRunning = false
        }
    }

    // MARK: Keywords

    var keywords: [String] {
        preferences.customKeywords[keywordTarget.storageKey ?? ""] ?? []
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
        guard let key = keywordTarget.storageKey else { return }
        preferences.customKeywords[key] = list.isEmpty ? nil : list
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

/// 强化引擎: presets, unpack scheme, advanced options and offline analysis.
struct EnhancedSettingsPage<Analyzer: ProfileAnalyzing>: View {
    @ObservedObject var model: EnhancedSettingsModel
    /// Runs the offline analysis; nil leaves the button disabled.
    var analyzer: Analyzer?

    private let analysisID = "analysis"

    var body: some View {
        ScrollViewReader { scroll in
            PageScroll {
                basics
                advanced
                keywordEditor
                analysis {
                    // The progress and result grow below the button; keep them in view.
                    DispatchQueue.main.async {
                        withAnimation { scroll.scrollTo(analysisID, anchor: .bottom) }
                    }
                }
                .id(analysisID)
            }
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
            SettingRow(title: "关键词目标") {
                Picker("关键词目标", selection: $model.keywordTarget) {
                    Text("无（不额外添加）").tag(KeywordTarget.none)
                    ForEach(HapticCategory.allCases) { category in
                        let count = model.preferences.customKeywords[category.rawValue]?.count ?? 0
                        Text(count > 0 ? "\(category.displayTitle)（\(count)）" : category.displayTitle)
                            .tag(KeywordTarget.category(category))
                    }
                }
                .labelsHidden()
                .frame(width: 200, alignment: .trailing)
            }
            .help("选择“无”则不添加任何自定义关键词，分析时仅使用内置关键词")

            if model.keywordTarget == .none {
                Text("不添加自定义关键词，分析时仅使用内置关键词分类")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if case .category(let category) = model.keywordTarget,
                   let defaults = ProfileDefaults.keywords[category], !defaults.isEmpty {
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

    private func analysis(reveal: @escaping () -> Void) -> some View {
        SettingsCard(title: "选择要解包的游戏") {
            HStack(spacing: 12) {
                Button("选择游戏…", action: chooseGame)
                    .disabled(model.analysisRunning)
                    .help("选择要分析的游戏，分析进行中无法更换")
                Text(model.gameURL?.path ?? "尚未选择")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.gameURL?.path ?? "选择游戏的 .app 或安装文件夹")
            }

            if let analyzer {
                AnalysisControls(model: model, analyzer: analyzer, reveal: reveal)
            } else {
                HStack(spacing: 12) {
                    Button("开始分析") {}
                        .buttonStyle(.borderedProminent)
                        .disabled(true)
                    Text("分析功能尚未接入")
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

/// The start / cancel buttons, live progress and result of the analysis.
/// A separate view so that it can observe the (optional) analyzer.
private struct AnalysisControls<Analyzer: ProfileAnalyzing>: View {
    @ObservedObject var model: EnhancedSettingsModel
    @ObservedObject var analyzer: Analyzer
    /// Scrolls the page so that new content is visible.
    let reveal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            buttons
            if analyzer.isBuilding {
                progress
            } else if let outcome = model.analysisOutcome {
                result(outcome)
            }
        }
        .onChange(of: analyzer.isBuilding) { reveal() }
        .onChange(of: model.analysisRunning) { reveal() }
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            Button(analyzer.isBuilding ? "分析中…" : "开始分析") {
                model.startAnalysis(with: analyzer)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.gameURL == nil || analyzer.isBuilding)
            .help("按当前设置分析所选游戏的音频，生成强化引擎适配")

            if analyzer.isBuilding {
                Button("取消") { model.cancelAnalysis(with: analyzer) }
                    .disabled(model.cancelRequested)
                    .help("停止本次分析")
            } else if model.gameURL == nil {
                caption("请先选择要解包的游戏")
            } else if model.analysisCancelled {
                caption("分析已取消")
            }
        }
    }

    private var progress: some View {
        let fraction = min(1, max(0, analyzer.progress))
        return VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .accessibilityLabel("分析进度")
            HStack(spacing: 8) {
                caption(model.cancelRequested ? "正在取消…" : analyzer.statusText)
                Spacer(minLength: 0)
                caption("\(Int(fraction * 100))%")
                    .monospacedDigit()
            }
        }
        .help("分析在后台进行，返回主界面不会中断")
    }

    @ViewBuilder
    private func result(_ outcome: AnalysisOutcome) -> some View {
        switch outcome {
        case .success(let profile):
            resultCard(icon: "checkmark.circle.fill", color: .green, title: "适配完成") {
                Text(profile.gameName)
                caption("在“启动游戏”页点击“扫描游戏”，该游戏会显示“强化引擎 ✓”")
            }
        case .failure(let message):
            resultCard(icon: "exclamationmark.triangle.fill", color: .red, title: "分析失败") {
                caption(message)
                    .textSelection(.enabled)
                Button("重试") { model.retryAnalysis(with: analyzer) }
                    .controlSize(.small)
                    .help("对同一游戏用相同设置重新分析")
            }
        }
    }

    private func resultCard<Content: View>(
        icon: String, color: Color, title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                content()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: RowMetrics.cornerRadius, style: .continuous)
                .fill(color.opacity(0.1))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
