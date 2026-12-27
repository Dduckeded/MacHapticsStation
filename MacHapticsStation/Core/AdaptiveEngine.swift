import Foundation

// MARK: - Self-developed adaptive haptics engine (placeholder)
//
// ARCHITECTURE NOTE (for the backend team):
// This engine is the "自研自适应算法引擎" option. The real DSP design is
// pending product requirements from the project owner. The skeleton below
// fixes the integration surface NOW so the wizard, settings UI and engine
// manager can be built against it:
//
//   install()  -> registers the engine locally (no external dependencies)
//   start()    -> TODO: create CoreAudio Process Tap, run adaptive DSP,
//                 deliver rumble to controllers over HID
//   stop()     -> TODO: tear down tap + HID output
//
// Planned pipeline (subject to the owner's requirements):
//   system audio -> CoreAudio Process Tap -> adaptive DSP
//     (band splitting, transient detection, auto-gain)
//   -> per-controller HID force-feedback output (standard rumble reports,
//     works with generic HID gamepads, not just Flydigi hardware)

/// The self-developed adaptive haptics engine.
/// Currently a functional placeholder: it "installs" instantly and
/// start/stop are no-ops. Real DSP lands here once requirements arrive.
final class AdaptiveEngine: HapticEngine {
    let choice: EngineChoice = .adaptive

    private static var supportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation")
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: Self.supportRoot.appending(path: "adaptive-engine.json").path)
    }

    var isRunning: Bool {
        // TODO: report the real DSP pipeline state.
        false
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
        // TODO: real pipeline (Process Tap -> adaptive DSP -> HID output).
    }

    func stop() {
        // TODO: tear down pipeline.
    }
}
