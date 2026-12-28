import SwiftUI

/// 启动游戏: the scanned game list and OJD-derived launcher options.
struct LaunchGamePage<Launcher: GameLaunching>: View {
    @ObservedObject var launcher: Launcher

    var body: some View {
        PageScroll {
            toolbar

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
        let notes = [game.flydigiSupportNote, game.enhancedSupportNote].compactMap { $0 }

        return StationRow(
            leading: .symbol("gamecontroller"),
            title: game.name,
            subtitle: notes.isEmpty ? nil : notes.joined(separator: "\n")
        ) {
            VStack(alignment: .trailing, spacing: 4) {
                supportBadge("飞智引擎", note: game.flydigiSupportNote)
                supportBadge("强化引擎", note: game.enhancedSupportNote)
            }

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

    /// The note's leading ✓ / ✗ decides the badge; anything else is unknown.
    private func supportBadge(_ engine: String, note: String?) -> some View {
        switch note?.first {
        case "✓": return Badge(text: "\(engine) ✓", color: .green)
        case "✗": return Badge(text: "\(engine) ✗", color: .red)
        default: return Badge(text: "\(engine) ？")
        }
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
