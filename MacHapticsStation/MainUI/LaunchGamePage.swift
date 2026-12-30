import SwiftUI
import UniformTypeIdentifiers

/// `GameLaunching` doesn't declare the manual-add entry point, so the page asks for it separately.
@MainActor
private protocol ManualGameAdding {
    func addGame(at url: URL, name: String?) async throws
}

extension GameLauncherModel: ManualGameAdding {}

private final class ManualAddStatus: ObservableObject {
    @Published var error: String?
}

/// 启动游戏: the scanned game list and OJD-derived launcher options.
struct LaunchGamePage<Launcher: GameLaunching>: View {
    @ObservedObject var launcher: Launcher
    @StateObject private var manualAdd = ManualAddStatus()

    var body: some View {
        PageScroll {
            toolbar

            if let error = manualAdd.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if launcher.games.isEmpty {
                empty
            } else {
                VStack(spacing: RowMetrics.spacing) {
                    ForEach(launcher.games) { row($0) }
                }
            }

            ForEach(launcher.optionGroups) { optionCard($0) }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(launcher.statusText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            if launcher.scanning {
                ProgressView()
                    .controlSize(.small)
            }
            Button("扫描游戏") {
                Task { await launcher.scanGames() }
            }
            .disabled(launcher.scanning)
            if let adder = launcher as? any ManualGameAdding {
                Button("添加游戏…") { chooseGame(for: adder) }
                    .help("手动添加扫描没有识别到的游戏")
            }
        }
    }

    @MainActor
    private func chooseGame(for adder: any ManualGameAdding) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application, .folder]
        panel.message = "选择游戏的 .app 或安装文件夹"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        let finish: (NSApplication.ModalResponse) -> Void = { [manualAdd] response in
            guard response == .OK, let url = panel.url else { return }
            manualAdd.error = nil
            Task {
                do {
                    try await adder.addGame(at: url, name: nil)
                } catch {
                    manualAdd.error = "添加失败：\(error.localizedDescription)"
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(launcher.scanning ? "正在扫描游戏…" : "还没有游戏，点击“扫描游戏”查找")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    private func row(_ game: GameEntry) -> some View {
        StationRow(leading: .symbol("gamecontroller"), title: game.name) {
            // Tighter than the row's own spacing, to leave room for the game name.
            HStack(spacing: 6) {
                supportBadge("强化引擎", supported: game.enhancedAdapted, help: "是否已生成强化引擎适配档案")
                flydigiBadge(game.flydigiSupport)
            }

            backendMenu(game)

            Button {
                Task { await launcher.launch(game) }
            } label: {
                ZStack {
                    Text("启动")
                        .opacity(launcher.launchingGameID == game.id ? 0 : 1)
                    if launcher.launchingGameID == game.id {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 44)
            }
            .disabled(launcher.launchingGameID != nil)
            .accessibilityLabel("启动 \(game.name)")
        }
    }

    /// Compact per-game input backend selector: short label on the row, full titles in the menu.
    private func backendMenu(_ game: GameEntry) -> some View {
        Menu {
            Picker("输入后端", selection: Binding(
                get: { game.inputBackend },
                set: { backend in Task { await launcher.setInputBackend(backend, for: game) } }
            )) {
                ForEach(GameInputBackend.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(game.inputBackend.shortTitle)
        }
        .fixedSize()
        // Same slot width in every row (fits the longest short title), so the badges stay aligned.
        .frame(width: 144, alignment: .trailing)
        .help("""
            自动 = 启动时自动检测最适合该游戏和手柄的虚拟手柄类型（默认）
            其他类型 = 使用名称所示的虚拟手柄
            关闭 = 不注入虚拟手柄
            """)
        .accessibilityLabel("\(game.name) 输入后端")
        .accessibilityValue(game.inputBackend.shortTitle)
    }

    /// ✓ is positive; ✗ stays neutral, since a game without special support is not an error.
    private func supportBadge(_ engine: String, supported: Bool, help: String) -> some View {
        Badge(text: "\(engine) \(supported ? "✓" : "✗")", color: supported ? .green : .secondary)
            .help(help)
            .accessibilityLabel("\(engine)：\(supported ? "是" : "否")")
    }

    /// Three states, told apart by symbol as well as color.
    private func flydigiBadge(_ support: FlydigiSupport) -> some View {
        let (symbol, color, help, state): (String, Color, String, String) = switch support {
        case .official: ("✓", .green, "飞智官方为该游戏提供专项震动优化", "专项优化")
        case .compatible: ("◐", .yellow, "未专项优化，通用音频震动模式可正常使用", "通用模式可用")
        case .incompatible: ("✗", .red, "飞智引擎不可用（未安装或驱动不完整）", "不可用")
        }
        return Badge(text: "飞智引擎 \(symbol)", color: color)
            .help(help)
            .accessibilityLabel("飞智引擎：\(state)")
    }

    private func optionCard(_ group: LauncherOptionGroup) -> some View {
        SettingsCard(title: group.title) {
            ForEach(group.options) { option in
                SettingRow(title: option.title) {
                    Picker(option.title, selection: Binding(
                        get: { option.selected },
                        set: { value in Task { await launcher.setOption(option.id, value: value) } }
                    )) {
                        if !option.choices.contains(option.selected) {
                            Text("未选择").tag(option.selected)
                        }
                        ForEach(option.choices, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 220, alignment: .trailing)
                }
                .help(option.tooltip)
            }
        }
    }
}
