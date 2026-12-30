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
        onProgress(0.15, "正在准备自研引擎")
        try await Task.sleep(nanoseconds: 300_000_000)
        onProgress(0.4, "正在注册自研引擎")
        let root = Self.supportRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker: [String: Any] = ["engine": "adaptive", "version": 0, "status": "placeholder"]
        let data = try JSONSerialization.data(withJSONObject: marker, options: [.prettyPrinted])
        try data.write(to: root.appending(path: "adaptive-engine.json"), options: .atomic)
        try await Task.sleep(nanoseconds: 300_000_000)

        // ffmpeg (owner's decision: the minimal LGPL build bundled in the app
        // is extracted into the staging directory
        // ~/Library/Application Support/MacHapticsStation/payloads/ and
        // verified with `-version` — the normal path never downloads; the
        // evermeet download is a dev-build last resort) so the offline
        // analyzer can decode Ogg/Vorbis, FLAC and best-effort Wwise `.wem`.
        // Best effort: the engine works without it, it just trains on fewer
        // formats, so a failure degrades to a status note, never an error.
        do {
            _ = try await FFmpegManager.ensureAvailable { fraction, text in
                onProgress(0.45 + 0.45 * min(max(0, fraction), 1), text)
            }
        } catch {
            onProgress(0.9, "未安装 ffmpeg：Ogg/FLAC 等音频将不参与训练（自研引擎仍可正常使用）")
        }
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
