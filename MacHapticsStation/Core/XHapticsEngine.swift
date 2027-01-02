import Darwin
import Foundation

// MARK: - X-Haptics engine (Flydigi official engine via Wine)
//
// Adapted from FlydigiLoopback/MacSpaceStation/EngineClient.swift.
// Uses the same HTTP API contract with an independently installed Wine prefix.

enum EngineError: LocalizedError {
    case offline
    case timeout
    case message(String)

    var errorDescription: String? {
        switch self {
        case .offline: return "引擎未运行"
        case .timeout: return "引擎没有响应"
        case .message(let text): return text
        }
    }
}

/// HTTP client for the local xHaptics engine API (http://127.0.0.1:18757).
final class XHapticsClient {
    static let base = URL(string: "http://127.0.0.1:18757")!
    private var token: String?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 3
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    func connect(timeout: TimeInterval = 2.5) async throws {
        try await Task.detached { try XHapticsLauncher.requireOwnListener() }.value
        var req = URLRequest(url: Self.base.appending(path: "/api/engine/version"))
        req.timeoutInterval = timeout
        req.setValue("space-station-web", forHTTPHeaderField: "X-Client-Name")
        req.setValue("1", forHTTPHeaderField: "X-Protocol-Version")
        req.setValue("https://space_station.flydigi.com", forHTTPHeaderField: "Origin")
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw EngineError.timeout
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw EngineError.offline }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let access = obj?["accessToken"] as? String else { throw EngineError.offline }
        token = access
    }

    func get(_ path: String) async throws -> [String: Any] {
        try await send(path, method: "GET", body: nil)
    }

    func put(_ path: String, body: [String: Any]) async throws -> [String: Any] {
        try await send(path, method: "PUT", body: body)
    }

    private func send(_ path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        guard let token else { throw EngineError.offline }
        var req = URLRequest(url: Self.base.appending(path: path))
        req.timeoutInterval = 2.5
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("space-station-web", forHTTPHeaderField: "X-Client-Name")
        req.setValue("1", forHTTPHeaderField: "X-Protocol-Version")
        req.setValue("https://space_station.flydigi.com", forHTTPHeaderField: "Origin")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw EngineError.timeout
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            let message = obj["message"] as? String ?? "请求失败 \(code)"
            throw EngineError.message(message)
        }
        return obj
    }
}

// MARK: - Install locations

struct XHapticsInstallConfig {
    let support: URL
    var wineRoot: URL { support.appending(path: "Wine") }
    var prefix: URL { support.appending(path: "prefix") }
    var bridge: URL { support.appending(path: "xinput-bridge") }
    var lockFile: URL { support.appending(path: "engine.lock") }
    var installMarker: URL { support.appending(path: "installed") }
    var wineBinary: URL { wineRoot.appending(path: "bin/wine") }
    var wineServer: URL { wineRoot.appending(path: "bin/wineserver") }
    var audioModule: URL { wineRoot.appending(path: "lib/wine/x86_64-unix/winecoreaudio.so") }
    var audioOriginal: URL { audioModule.deletingLastPathComponent().appending(path: "coreaudio-original.so") }
    var winebusModule: URL { wineRoot.appending(path: "lib/wine/x86_64-unix/winebus.so") }
    var engineDir: URL { prefix.appending(path: "drive_c/Program Files/Flydigi/Engine") }
    var engineExecutable: URL { engineDir.appending(path: "xHaptics Engine.exe") }
    var xinputDLL: URL { engineDir.appending(path: "xinput1_4.dll") }

    var hasLocalPaths: Bool {
        // Resolve the system's Application Support location, but do not follow
        // symlinks placed at the app's Engine or MacHapticsStation directories.
        let parent = support.deletingLastPathComponent()
        let expected = parent.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: parent.lastPathComponent).appending(path: support.lastPathComponent).path
        guard support.resolvingSymlinksInPath().path == expected else { return false }
        return [wineRoot, wineBinary, wineServer, prefix, bridge, engineDir, engineExecutable,
                xinputDLL, audioModule, audioOriginal, installMarker,
                support.appending(path: "install.log"), support.appending(path: ".install-work"),
                support.appending(path: "loopback.log"), support.appending(path: "xinput-bridge.log"),
                support.appending(path: "prewarm.log")].allSatisfy {
            $0.resolvingSymlinksInPath().path.hasPrefix(expected + "/")
        }
    }

    var hasRequiredFiles: Bool {
        let files = FileManager.default
        return WineFetcher.isUsable(wineRoot)
            && files.isExecutableFile(atPath: bridge.path)
            && [engineExecutable, xinputDLL, audioOriginal].allSatisfy { files.isReadableFile(atPath: $0.path) }
    }

    var isComplete: Bool {
        hasLocalPaths && FileManager.default.fileExists(atPath: installMarker.path) && hasRequiredFiles
    }

    static var current: XHapticsInstallConfig {
        XHapticsInstallConfig(support: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation/Engine"))
    }

    // Legacy fallback location for explicit migration tooling only. The app never
    // loads it, including when the station-specific install is missing.
    static var legacyFallbackConfigFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/FlydigiMac/config.json")
    }

    var wineEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("WINE") && !$0.key.hasPrefix("DYLD_") && $0.key != "CX_ROOT"
        }
        env["WINEPREFIX"] = prefix.path
        env["PATH"] = wineRoot.appending(path: "bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        env["DYLD_FALLBACK_LIBRARY_PATH"] = wineRoot.appending(path: "lib").path
        env["WINEMSYNC"] = "1"
        env["WINEDEBUG"] = "-all"
        // Explicit tap-target state path for winecoreaudio.so (its default
        // resolves to the same file via HOME; see NativeBridge/TapScope.m).
        env["FD_TAP_STATE"] = support.appending(path: "tap-process.json").path
        return env
    }
}

// MARK: - Process management

/// Tracks the in-flight `wineserver -p` prewarm so launch, settings refresh,
/// and a real engine start share one process and never overlap a second copy.
private final class WinePrewarm: @unchecked Sendable {
    private let condition = NSCondition()
    private var process: Process?
    private var active = false

    /// Marks prewarm as running. Returns false when another caller already owns it.
    func claim() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if active { return false }
        active = true
        process = nil
        return true
    }

    func attach(_ process: Process) {
        condition.lock()
        self.process = process
        condition.unlock()
    }

    func finish() {
        condition.lock()
        process = nil
        active = false
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilIdle() {
        condition.lock()
        while active { condition.wait() }
        condition.unlock()
    }

    func terminateIfRunning() {
        condition.lock()
        let running = process
        condition.unlock()
        if let running, running.isRunning { running.terminate() }
    }
}

enum XHapticsLauncher {
    private static let config = XHapticsInstallConfig.current
    private static let inspector = EngineProcessInspector(config: config)
    private static let prewarm = WinePrewarm()
    static let foreignInstanceMessage = "端口 18757 已被其他进程占用（可能是另一个飞智引擎实例），请先停止它"

    static func engineRunning() -> Bool { !inspector.enginePIDs().isEmpty }

    /// Kick off Wine/Rosetta/prefix warmup after launch. No-ops when the
    /// X-Haptics engine is not installed, and never blocks the caller.
    static func prewarmAtLaunch() {
        guard config.isComplete else { return }
        Task.detached(priority: .utility) { warmServer() }
    }

    /// Starts a persistent wineserver for this prefix (`wineserver -p`).
    /// Does not launch the Flydigi engine UI. Safe to call from any thread.
    static func warmServer() {
        // App-update path: bring the verbatim-copied components in step with
        // the app bundle while nothing is running (no-op when hashes match).
        // Best-effort — prewarm must never fail.
        _ = try? EngineComponentSync().syncComponents()
        guard config.isComplete else { return }
        if inspector.serverRunning() { return }
        if !prewarm.claim() {
            prewarm.waitUntilIdle()
            return
        }
        defer { prewarm.finish() }
        // Serialize with install/start/stop. If a real start already holds the
        // lock, skip: that path warms the server itself.
        guard let lock = try? EngineFileLock(config.lockFile) else { return }
        defer { lock.unlock() }
        guard inspector.portState() != .foreign else { return }
        if inspector.serverRunning() { return }
        runPrewarm()
    }

    /// Lets a real engine start/stop absorb an in-flight prewarm instead of
    /// failing the non-blocking engine lock.
    static func waitForPrewarm() {
        prewarm.waitUntilIdle()
    }

    /// Stops the wineserver launcher if the app quits mid-prewarm. A wineserver
    /// that has already daemonized is left running, matching FlydigiLoopback.
    static func cancelPrewarm() {
        prewarm.terminateIfRunning()
    }

    static func start() throws {
        waitForPrewarm()
        try refuseForeignListener()
        // App-update path: replace stale or missing verbatim components
        // (bridge, audio module, XInput DLL) with the bundled ones before
        // anything launches. No-op unless the engine was installed before
        // and is idle; repairs run before the completeness check so a
        // missing component does not brick the start.
        try EngineComponentSync().syncComponents()
        guard config.isComplete else { throw EngineError.message("本站尚未安装飞智 X-Haptics 引擎") }
        warmServer()
        let lock = try EngineFileLock(config.lockFile)
        defer { lock.unlock() }
        try refuseForeignListener()
        let state = config.prefix.appending(path: "drive_c/flydigi-xinput.bin")
        let bridges = inspector.bridgePIDs()
        if bridges.isEmpty || !bridgeStateFresh(state) {
            for pid in bridges { kill(pid, SIGTERM) }
            try spawn(config.bridge, [state.path], log: "xinput-bridge.log", env: config.wineEnvironment)
        }
        if engineRunning() {
            HapticsForwardingService.shared.engineSessionStarted()
            return
        }
        var env = config.wineEnvironment
        env["WINEDLLOVERRIDES"] = "winemenubuilder.exe=d;winebrowser.exe=d;xinput1_4=n;xinput1_3=n;xinput9_1_0=n;d3d11=b;dxgi=b"
        try spawn(config.wineBinary, [#"C:\Program Files\Flydigi\Engine\xHaptics Engine.exe"#],
                  log: "loopback.log", env: env)
        // Compatibility layer for non-Flydigi pads rides the engine session.
        HapticsForwardingService.shared.engineSessionStarted()
    }

    static func refuseForeignListener() throws {
        if inspector.portState() == .foreign { throw EngineError.message(foreignInstanceMessage) }
    }

    static func requireOwnListener() throws {
        switch inspector.portState() {
        case .available: throw EngineError.offline
        case .foreign: throw EngineError.message(foreignInstanceMessage)
        case .own: break
        }
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func spawn(_ binary: URL, _ args: [String], log: String, env: [String: String]) throws {
        let command = ([binary.path] + args).map(quote).joined(separator: " ")
        let output = quote(config.support.appending(path: log).path)
        let status = try EngineTool.run("/bin/zsh", ["-fc", "/usr/bin/nohup \(command) </dev/null >> \(output) 2>&1 &!"],
                                        environment: env, cwd: config.support)
        if status != 0 { throw EngineError.message("启动命令失败，请查看 \(log)") }
    }

    static func stop(killServer: Bool = false) {
        waitForPrewarm()
        // The forwarding layer must not outlive the engine session.
        HapticsForwardingService.shared.engineSessionStopped()
        guard config.isComplete, let lock = try? EngineFileLock(config.lockFile) else { return }
        defer { lock.unlock() }
        let initial = inspector.enginePIDs().union(inspector.bridgePIDs())
        for pid in initial { kill(pid, SIGTERM) }
        if killServer {
            // Wine selects its server by prefix, not by global process name.
            _ = try? EngineTool.run(config.wineServer.path, ["-k"], environment: config.wineEnvironment, cwd: config.support)
        }
        guard !initial.isEmpty else { return }
        Thread.sleep(forTimeInterval: 0.4)
        for pid in initial.intersection(inspector.enginePIDs().union(inspector.bridgePIDs())) { kill(pid, SIGKILL) }
    }

    private static func bridgeStateFresh(_ state: URL) -> Bool {
        guard let data = try? Data(contentsOf: state), data.count >= 30 else { return false }
        let updated = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 22, as: UInt64.self)) }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        return now >= updated && now - updated < 2000
    }

    private static func runPrewarm() {
        let log = config.support.appending(path: "prewarm.log")
        let task = Process()
        task.executableURL = config.wineServer
        task.arguments = ["-p"]
        task.environment = config.wineEnvironment
        task.currentDirectoryURL = config.support
        task.standardInput = FileHandle.nullDevice
        let logged = openLog(log)
        let output = logged ?? FileHandle.nullDevice
        defer { if logged != nil { try? output.close() } }
        task.standardOutput = output
        task.standardError = output
        prewarm.attach(task)
        do {
            try task.run()
            task.waitUntilExit()
            appendLog(output, "wineserver -p exited \(task.terminationStatus)\n")
        } catch {
            appendLog(output, "wineserver -p failed: \(error.localizedDescription)\n")
        }
    }

    private static func openLog(_ log: URL) -> FileHandle? {
        if !FileManager.default.fileExists(atPath: log.path) {
            _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: log) else { return nil }
        _ = try? handle.seekToEnd()
        let stamp = ISO8601DateFormatter().string(from: Date())
        appendLog(handle, "[\(stamp)] wineserver -p\n")
        return handle
    }

    private static func appendLog(_ handle: FileHandle, _ text: String) {
        guard handle !== FileHandle.nullDevice, let data = text.data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
    }

}

// MARK: - HapticEngine conformance

/// Flydigi X-Haptics running in the station's independent Wine environment.
final class XHapticsEngine: HapticEngine {
    let choice: EngineChoice = .xhaptics
    private let client = XHapticsClient()

    var isInstalled: Bool { XHapticsInstallConfig.current.isComplete }

    var isRunning: Bool { XHapticsLauncher.engineRunning() }

    func install(onProgress: @escaping (Double, String) -> Void) async throws {
        try await EngineInstaller().install(onProgress: onProgress)
    }

    func start() async throws {
        try await Task.detached { try XHapticsLauncher.start() }.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            do {
                try await client.connect(timeout: 1.5)
                XHapticsIdleSleepWatcher.shared.start()
                return
            } catch EngineError.message(let text) where text == XHapticsLauncher.foreignInstanceMessage {
                throw EngineError.message(text)
            } catch { }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw EngineError.message("引擎启动超时，请查看 loopback.log")
    }

    func stop() {
        XHapticsIdleSleepWatcher.shared.stop()
        XHapticsLauncher.stop(killServer: false)
    }
}
