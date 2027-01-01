import AppKit
import Foundation

/// Publishes the game-audio tap target for the X-Haptics engine's CoreAudio
/// bridge (`winecoreaudio.so`, see `NativeBridge/TapScope.h`). When a game is
/// launched through Station, the engine's process tap is re-scoped to that
/// game's audio only, so notifications, music, and other apps no longer drive
/// the controller. Games launched outside Station are never targeted — the
/// tap stays on the global mix.
///
/// Contract with the bridge: Station writes `Engine/tap-process.json`
/// (`{"pid": <int>, "bundleID": "<string?>", "updatedMs": <epoch ms>}`) when a
/// launch succeeds; the bridge polls the file about once a second, resolves
/// the PID to its HAL process object, verifies the bundle ID (PID-reuse
/// guard), and hot-swaps its aggregate device's tap. An absent, cleared, or
/// stale file — including one left behind by a crashed Station — falls back
/// to the global mix because the bridge re-validates process liveness
/// itself.
@MainActor
enum GameAudioTapTarget {
    /// The game the tap currently targets. The most recent Station launch
    /// wins; when that game exits the tap returns to the global mix even if
    /// an older Station-launched game is still running (documented choice —
    /// re-targeting an older game on exit would surprise more than it helps).
    private static var targetedPID: Int?

    static var stateFileURL: URL {
        XHapticsInstallConfig.current.support.appending(path: "tap-process.json")
    }

    struct Payload: Codable {
        var pid: Int
        var bundleID: String?
        var updatedMs: Int
    }

    /// Records `pid` as the game whose audio the engine tap should capture.
    /// Best-effort: a failure here never blocks the launch, and the bridge
    /// treats an unusable file as "no target" (global mix).
    static func activate(pid: pid_t, bundleID: String?) {
        targetedPID = Int(pid)
        let url = stateFileURL
        // Only write inside an existing engine support directory; a fresh
        // install creates it, and a never-installed station should not grow
        // stray folders.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path,
                                             isDirectory: &isDirectory), isDirectory.boolValue else { return }
        let payload = Payload(pid: Int(pid), bundleID: bundleID,
                              updatedMs: Int(Date().timeIntervalSince1970 * 1000))
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Clears the target when the tracked game exits. Other processes
    /// terminating — including older Station-launched games — leave it alone.
    static func handleTermination(of pid: pid_t) {
        guard targetedPID == Int(pid) else { return }
        targetedPID = nil
        try? FileManager.default.removeItem(at: stateFileURL)
    }

    /// Starts observing app terminations. Called once from
    /// `GameLauncherModel.init`; also covers a game crash, which surfaces as
    /// a normal termination notification.
    static func startWatching() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { @MainActor in handleTermination(of: pid) }
        }
    }
}
