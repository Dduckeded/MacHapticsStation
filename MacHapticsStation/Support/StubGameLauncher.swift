import Foundation

/// Fake launcher for UI testing until Core/GameLauncher/ is wired in: a scan finds three games.
@MainActor
final class StubGameLauncher: @preconcurrency GameLaunching {
    @Published private(set) var games: [GameEntry] = []
    @Published private(set) var scanning = false
    @Published private(set) var launchingGameID: String?
    @Published private(set) var statusText = "模拟启动器"
    @Published private(set) var optionGroups: [LauncherOptionGroup] = [
        LauncherOptionGroup(id: "output", title: "虚拟手柄", options: [
            LauncherOption(
                id: "output.profile", title: "模拟手柄类型",
                tooltip: "游戏看到的手柄型号",
                choices: ["Xbox 360", "Xbox One", "DualSense"], selected: "Xbox 360"
            ),
            LauncherOption(
                id: "output.rumble", title: "转发游戏震动",
                tooltip: "把游戏自带的震动指令传给手柄",
                choices: ["开启", "关闭"], selected: "开启"
            ),
        ]),
        LauncherOptionGroup(id: "input", title: "输入", options: [
            LauncherOption(
                id: "input.deadzone", title: "摇杆死区",
                tooltip: "忽略摇杆中心附近的微小偏移",
                choices: ["无", "5%", "10%", "15%"], selected: "5%"
            ),
        ]),
    ]

    static let sampleGames: [GameEntry] = [
        GameEntry(
            id: "stub.racing", name: "Asphalt Demo",
            bundleURL: URL(fileURLWithPath: "/Applications/Asphalt Demo.app"),
            flydigiSupport: .official,
            enhancedAdapted: false,
            inputBackend: .auto
        ),
        GameEntry(
            id: "stub.shooter", name: "Star Shooter",
            bundleURL: URL(fileURLWithPath: "/Applications/Star Shooter.app"),
            flydigiSupport: .compatible,
            enhancedAdapted: true,
            inputBackend: .steamSdl
        ),
        GameEntry(
            id: "stub.platformer", name: "像素冒险",
            bundleURL: URL(fileURLWithPath: "/Applications/Pixel Adventure.app"),
            flydigiSupport: .incompatible,
            enhancedAdapted: false,
            inputBackend: .legacyUnity
        ),
    ]

    func scanGames() async {
        guard !scanning else { return }
        scanning = true
        statusText = "正在扫描游戏…"
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        games = Self.sampleGames
        statusText = "找到 \(games.count) 个游戏（模拟数据）"
        scanning = false
    }

    func launch(_ game: GameEntry) async {
        guard launchingGameID == nil else { return }
        launchingGameID = game.id
        statusText = "正在启动 \(game.name)…"
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        statusText = "已模拟启动 \(game.name)"
        launchingGameID = nil
    }

    func setInputBackend(_ backend: GameInputBackend, for game: GameEntry) async {
        guard let index = games.firstIndex(where: { $0.id == game.id }) else { return }
        games[index].inputBackend = backend
    }

    func setOption(_ key: String, value: String) async {
        for group in optionGroups.indices {
            if let option = optionGroups[group].options.firstIndex(where: { $0.id == key }) {
                optionGroups[group].options[option].selected = value
            }
        }
    }
}
