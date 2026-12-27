import Foundation

// MARK: - Self-developed adaptive haptics engine
//
// Live pipeline (Core/Runtime):
//   game / default-output audio → CoreAudio Process Tap
//   → 20 ms FFT features (AudioFeatureSpec)
//   → kNN classifier against the newest game profile (heuristic fallback)
//   → per-category rumble gains → Flydigi APEX 6 HID (or log-only output)
//
// install() stays a local registration step with no external dependencies.

/// The self-developed adaptive haptics engine.
final class AdaptiveEngine: HapticEngine {
    let choice: EngineChoice = .adaptive

    private let runtime = AdaptiveRuntime()

    private static var supportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation")
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: Self.supportRoot.appending(path: "adaptive-engine.json").path)
    }

    var isRunning: Bool {
        runtime.isRunning
    }

    func install(onProgress: @escaping (Double, String) -> Void) async throws {
        onProgress(0.2, "正在准备自研引擎")
        try await Task.sleep(nanoseconds: 300_000_000)
        onProgress(0.7, "正在注册自研引擎")
        let root = Self.supportRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker: [String: Any] = ["engine": "adaptive", "version": 0, "status": "placeholder"]
        let data = try JSONSerialization.data(withJSONObject: marker, options: [.prettyPrinted])
        try data.write(to: root.appending(path: "adaptive-engine.json"), options: .atomic)
        try await Task.sleep(nanoseconds: 300_000_000)
        onProgress(1.0, "自研自适应引擎已就绪")
    }

    func start() async throws {
        runtime.profileURL = AdaptiveRuntime.newestProfileURL()
        if let pid = GameProcessFinder.detectTargetPID() {
            runtime.targetPID = pid
        } else {
            runtime.targetPID = nil
        }
        try runtime.start()
    }

    func stop() {
        runtime.stop()
    }
}
