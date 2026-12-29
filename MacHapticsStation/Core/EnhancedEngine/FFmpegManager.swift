import Foundation

// MARK: - ffmpeg manager for the enhanced engine (强化引擎)
//
// The offline analyzer (Core/Profile/FeatureTrainer.swift) can only decode
// what AVFoundation supports (wav/caf/aiff/mp3/m4a). Ogg/Vorbis and FLAC —
// the dominant formats in many games' loose audio — are skipped without an
// ffmpeg binary. This manager owns that binary:
//
//   * a managed copy lives in
//     ~/Library/Application Support/MacHapticsStation/ffmpeg/ffmpeg,
//     downloaded at install time (never bundled into the app or the repo);
//   * system installs (PATH, Homebrew, /usr/local) are detected and used
//     when they are new enough, but never modified unless Homebrew owns them;
//   * the pinned build is the newest macOS static build from evermeet.cx
//     (GPLv3, see docs/NOTICE-ffmpeg.md).
//
// Download/install patterns follow Core/XHapticsInstaller's fetchers and
// Core/GameLauncher/OJDUpdater.swift: byte-level progress, retries, atomic
// install with a dated backup of the previous managed binary.
//
// NOTE: evermeet.cx ships x86_64 static builds; on Apple Silicon they run
// through Rosetta 2. The post-install `ffmpeg -version` verification fails
// cleanly when Rosetta is missing, and callers degrade gracefully (the
// engine works without ffmpeg, it just decodes fewer formats).

/// Installs, updates and locates the ffmpeg binary used to decode
/// Ogg/Vorbis, FLAC (and best-effort Wwise `.wem`) audio during training.
enum FFmpegManager {
    // MARK: Pinned build (evermeet.cx static macOS build)

    /// Newest evermeet.cx build at the time of writing. Bump together with
    /// `pinnedZipURL` after verifying https://evermeet.cx/ffmpeg/ .
    static let pinnedVersion = "9.1"
    /// Direct zip of the pinned build (redirects to the evermeet mirror).
    static let pinnedZipURL = URL(string: "https://evermeet.cx/ffmpeg/ffmpeg-\(pinnedVersion).zip")!
    /// Human-readable source page for the pinned build.
    static let pinnedBuildPage = URL(string: "https://evermeet.cx/ffmpeg/")!

    // MARK: Errors

    enum FFmpegError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    // MARK: Locations

    static var supportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation")
    }
    /// `…/MacHapticsStation/ffmpeg` — our managed install directory.
    static var managedDirectory: URL { supportRoot.appending(path: "ffmpeg") }
    /// `…/MacHapticsStation/ffmpeg/ffmpeg` — the managed binary itself.
    static var managedBinaryURL: URL { managedDirectory.appending(path: "ffmpeg") }
    /// Dated backups of previous managed binaries (only the newest is kept).
    static var backupDirectory: URL { managedDirectory.appending(path: "backup") }
    /// Download staging for the pinned zip (a finished download is reused).
    static var downloadDirectory: URL { managedDirectory.appending(path: "download") }

    // MARK: Detection

    /// Where an installation was found.
    enum Source: String, Sendable {
        case managed = "本地管理"
        case path = "PATH"
        case homebrew = "Homebrew"
        case usrLocal = "/usr/local"
    }

    /// A working ffmpeg binary with its parsed version.
    struct Installation: Sendable {
        let url: URL
        let version: String
        let source: Source
    }

    /// First working installation in priority order (managed → PATH →
    /// /opt/homebrew → /usr/local), or nil when no ffmpeg exists.
    static func detect() -> Installation? { detectAll().first }

    /// All working installations, in priority order, deduplicated by path.
    static func detectAll() -> [Installation] {
        var candidates: [(URL, Source)] = [(managedBinaryURL, .managed)]
        for directory in pathDirectories() { candidates.append((directory.appending(path: "ffmpeg"), .path)) }
        candidates.append((URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"), .homebrew))
        candidates.append((URL(fileURLWithPath: "/usr/local/bin/ffmpeg"), .usrLocal))

        var seen: Set<String> = []
        var result: [Installation] = []
        for (url, source) in candidates {
            let key = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(key).inserted else { continue }
            if let installation = installation(at: url, source: source) { result.append(installation) }
        }
        return result
    }

    /// The managed copy, if present and runnable.
    static func detectManaged() -> Installation? {
        installation(at: managedBinaryURL, source: .managed)
    }

    /// The newest installation across all locations (resolution order for the
    /// binary we use: newest available among managed/system).
    static func bestAvailable() -> Installation? {
        let all = detectAll()
        guard let first = all.first else { return nil }
        return all.dropFirst().reduce(first) { best, next in
            isVersion(next.version, atLeast: best.version) ? next : best
        }
    }

    /// Runs `url -version` and parses the first line (`ffmpeg version
    /// 9.1-tessus …` → `9.1`). Returns nil when the binary is missing,
    /// not executable, or does not report a version.
    static func installation(at url: URL, source: Source) -> Installation? {
        guard FileManager.default.isExecutableFile(atPath: url.path),
              let version = version(of: url) else { return nil }
        return Installation(url: url, version: version, source: source)
    }

    /// Version reported by `binary -version` (first line), with any
    /// `-suffix` stripped (`9.1-tessus` → `9.1`).
    static func version(of binary: URL) -> String? {
        guard let result = try? run(binary.path, ["-version"], timeout: 20),
              result.status == 0,
              let firstLine = String(data: result.output.prefix(while: { $0 != 0x0A }),
                                     encoding: .utf8) else { return nil }
        return parseVersionLine(firstLine)
    }

    /// `ffmpeg version <token> …` → the numeric part of `<token>`.
    static func parseVersionLine(_ line: String) -> String? {
        guard let range = line.range(of: "version") else { return nil }
        let remainder = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard let token = remainder.split(separator: " ").first, !token.isEmpty else { return nil }
        let base = token.split(separator: "-").first.map(String.init) ?? String(token)
        return base.isEmpty ? nil : base
    }

    /// Numeric-aware comparison (`9.1` ≥ `7.4.4`, `10.0` ≥ `9.1`).
    static func isVersion(_ version: String, atLeast pinned: String) -> Bool {
        version.compare(pinned, options: .numeric) != .orderedAscending
    }

    /// Directories of the current PATH, most-specific first preserved order.
    private static func pathDirectories() -> [URL] {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return path.split(separator: ":").compactMap { entry -> URL? in
            let string = String(entry)
            guard !string.isEmpty else { return nil }
            return URL(fileURLWithPath: string)
        }
    }

    // MARK: Update policy

    /// Returns a usable ffmpeg URL, installing/updating as the owner decided:
    ///
    ///   * nothing anywhere            → install the latest managed build;
    ///   * managed older than pinned   → replace it (dated backup kept);
    ///   * system older than pinned    → Homebrew-owned: `brew upgrade ffmpeg`
    ///                                    (best effort, never forced) and also
    ///                                    keep the managed copy current;
    ///                                    manual install: never touched, the
    ///                                    managed copy is installed/refreshed
    ///                                    and preferred;
    ///   * any binary ≥ pinned         → use it directly, no download;
    ///   * resolution                  → newest among managed/system.
    static func ensureAvailable(onProgress: (@Sendable (Double, String) -> Void)? = nil) async throws -> URL {
        onProgress?(0.05, "正在检查 ffmpeg…")
        let system = detectAll().first { $0.source != .managed }

        // A binary at or above the pinned version is good enough: use the
        // newest one directly without downloading anything.
        if let best = bestAvailable(), isVersion(best.version, atLeast: pinnedVersion) {
            onProgress?(1, "ffmpeg 已就绪（版本 \(best.version)，\(best.source.rawValue)）")
            return best.url
        }

        // Everything present is older than the pinned build (or nothing is).
        // A Homebrew-owned system copy is upgraded in place, best effort.
        if let system {
            _ = await upgradeHomebrewIfNeeded(system, onProgress: onProgress)
        }

        // Keep our managed copy current: installs when absent, replaces when
        // older (dated backup). A manual system install is never touched.
        let managedURL = try await installLatest(onProgress: onProgress)

        // Resolution order: the newest binary among managed / system.
        if let best = bestAvailable() {
            onProgress?(1, "ffmpeg 已就绪（版本 \(best.version)，\(best.source.rawValue)）")
            return best.url
        }
        return managedURL
    }

    // MARK: Install

    /// Downloads the pinned evermeet.cx build, unzips it into the managed
    /// directory (keeping one dated backup of the previous managed binary)
    /// and verifies it runs. Returns the new managed installation.
    static func installLatest(onProgress: (@Sendable (Double, String) -> Void)? = nil) async throws -> URL {
        onProgress?(0, "正在检查 ffmpeg 最新版本")
        let files = FileManager.default
        try files.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)
        let archive = downloadDirectory.appending(path: "ffmpeg-\(pinnedVersion).zip")
        let expected = await expectedBytes(of: pinnedZipURL)
        // 0 → 0.7 across the download.
        try await download(pinnedZipURL, expected: expected, to: archive) { fraction, text in
            onProgress?(0.7 * fraction, text)
        }

        // Keep one dated backup of the previous managed binary.
        var backup: URL?
        if files.fileExists(atPath: managedBinaryURL.path) {
            onProgress?(0.72, "正在备份旧版 ffmpeg…")
            try files.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            let oldVersion = version(of: managedBinaryURL) ?? "unknown"
            let stamp = DateFormatter(format: "yyyy-MM-dd-HHmmss").string(from: Date())
            let destination = backupDirectory.appending(path: "ffmpeg-\(oldVersion)-\(stamp)")
            // Only the newest backup is kept.
            for stale in (try? files.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)) ?? [] {
                try? files.removeItem(at: stale)
            }
            try files.moveItem(at: managedBinaryURL, to: destination)
            backup = destination
        }

        onProgress?(0.78, "正在安装 ffmpeg…")
        let staging = FileManager.default.temporaryDirectory
            .appending(path: "mhs-ffmpeg-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            // ditto restores permissions and the code signature from the zip.
            try runChecked("/usr/bin/ditto", ["-x", "-k", archive.path, staging.path],
                           timeout: 120, label: "解压 ffmpeg")
            let extracted = staging.appending(path: "ffmpeg")
            guard files.fileExists(atPath: extracted.path) else {
                throw FFmpegError.message("ffmpeg 压缩包中没有可执行文件")
            }
            try files.createDirectory(at: managedDirectory, withIntermediateDirectories: true)
            if files.fileExists(atPath: managedBinaryURL.path) { try files.removeItem(at: managedBinaryURL) }
            try files.moveItem(at: extracted, to: managedBinaryURL)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managedBinaryURL.path)
            // Downloaded archives can carry a quarantine attribute; a
            // quarantined unsigned x86_64 binary would be blocked on launch.
            _ = try? run("/usr/bin/xattr", ["-d", "com.apple.quarantine", managedBinaryURL.path], timeout: 15)
        } catch {
            // Never leave the user without a working managed binary.
            if let backup { try? files.moveItem(at: backup, to: managedBinaryURL) }
            try? files.removeItem(at: staging)
            throw error
        }
        try? files.removeItem(at: staging)

        onProgress?(0.9, "正在验证 ffmpeg…")
        guard let installed = detectManaged() else {
            if let backup { try? files.moveItem(at: backup, to: managedBinaryURL) }
            throw FFmpegError.message("ffmpeg 安装后验证失败（无法运行 \(managedBinaryURL.path)）")
        }
        onProgress?(1, "ffmpeg 已就绪（版本 \(installed.version)）")
        return installed.url
    }

    // MARK: Homebrew

    /// Homebrew executable, if installed (Apple Silicon then Intel prefix,
    /// then PATH).
    private static func brewURL() -> URL? {
        for path in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        for directory in pathDirectories() {
            let brew = directory.appending(path: "brew")
            if FileManager.default.isExecutableFile(atPath: brew.path) { return brew }
        }
        return nil
    }

    /// True when `system` is owned by Homebrew (`brew list --versions ffmpeg`
    /// succeeds), per the owner's update policy.
    private static func isHomebrewManaged(_ system: Installation, brew: URL) -> Bool {
        guard let result = try? run(brew.path, ["list", "--versions", "ffmpeg"], timeout: 60),
              result.status == 0,
              !result.output.isEmpty else { return false }
        return true
    }

    /// Best-effort `brew upgrade ffmpeg`: status is surfaced, a failure is
    /// never forced and never fatal (the managed copy is the fallback).
    private static func upgradeHomebrewIfNeeded(
        _ system: Installation,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async -> Bool {
        guard let brew = brewURL(), isHomebrewManaged(system, brew: brew) else { return false }
        onProgress?(0.1, "正在通过 Homebrew 升级 ffmpeg…（可能需要几分钟）")
        do {
            let result = try await runAsync(brew.path, ["upgrade", "ffmpeg"], timeout: 600)
            if result.status == 0 {
                onProgress?(0.5, "Homebrew ffmpeg 升级完成")
                return true
            }
            onProgress?(0.5, "Homebrew ffmpeg 升级失败（退出码 \(result.status)），将使用本地管理的 ffmpeg")
            return false
        } catch {
            onProgress?(0.5, "Homebrew ffmpeg 升级失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: Download

    /// Expected zip size via HEAD (follows the evermeet mirror redirect);
    /// nil when the server does not report it.
    private static func expectedBytes(of url: URL) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }

    /// Streams the zip to disk with byte-level progress and 3 retries. A
    /// finished, valid download at `destination` is reused as-is.
    private static func download(
        _ source: URL,
        expected: Int64?,
        to destination: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        if (try? verifyArchive(destination, expected: expected)) != nil {
            onProgress(1, "已下载 ffmpeg 安装包")
            return
        }
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }

        for attempt in 1...3 {
            try Task.checkCancellation()
            let delegate = ArchiveDelegate(source: source, destination: destination)
            do {
                for try await received in delegate.start() {
                    onProgress(delegate.fraction(received), delegate.byteStatus(received))
                }
                try Task.checkCancellation()
                try verifyArchive(destination, expected: expected)
                return
            } catch {
                try Task.checkCancellation()
                if attempt == 3 { throw FFmpegError.message("下载 ffmpeg 失败：\(error.localizedDescription)") }
                if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    /// A zip starts with `PK\x03\x04` (or `PK\x05\x06` when empty) and must
    /// match the announced size when the server reported one.
    private static func verifyArchive(_ file: URL, expected: Int64?) throws {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize.map(Int64.init), size > 4 else {
            throw FFmpegError.message("下载的 ffmpeg 安装包无效")
        }
        if let expected, size != expected {
            throw FFmpegError.message("ffmpeg 安装包大小不符（应为 \(expected) 字节，实际 \(size) 字节）")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let magic = try handle.read(upToCount: 4),
              magic == Data([0x50, 0x4B, 0x03, 0x04]) || magic == Data([0x50, 0x4B, 0x05, 0x06]) else {
            throw FFmpegError.message("下载的文件不是 zip 安装包")
        }
    }

    // MARK: Processes

    /// Runs a command, reading stdout before waiting (so large output cannot
    /// deadlock the child), with a per-command timeout.
    private static func run(_ executable: String, _ arguments: [String],
                            timeout: TimeInterval) throws -> (status: Int32, output: Data) {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let stop = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: stop)
        defer { stop.cancel() }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    private static func runChecked(_ executable: String, _ arguments: [String],
                                   timeout: TimeInterval, label: String) throws {
        let result = try run(executable, arguments, timeout: timeout)
        if result.status != 0 {
            throw FFmpegError.message("\(label)失败（退出码 \(result.status)）")
        }
    }

    /// `run` off the cooperative thread (Homebrew can take minutes).
    private static func runAsync(_ executable: String, _ arguments: [String],
                                 timeout: TimeInterval) async throws -> (status: Int32, output: Data) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try run(executable, arguments, timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// URLSession download delegate modeled on Core/XHapticsInstaller's
/// EngineDownload / OJDUpdater's ArchiveDelegate: byte-level progress
/// throttled to 200 ms, straight to disk, https redirects only.
private final class ArchiveDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let source: URL
    private let destination: URL
    private(set) var total: Int64 = 0
    private var written: Int64 = 0
    private var continuation: AsyncThrowingStream<Int64, Error>.Continuation?
    private var result: Result<Void, Error>?
    private var lastUpdate = ContinuousClock.now

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    func start() -> AsyncThrowingStream<Int64, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 60 * 60
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.continuation = continuation
            continuation.onTermination = { @Sendable state in
                if case .cancelled = state { session.invalidateAndCancel() }
            }
            session.downloadTask(with: self.source).resume()
            session.finishTasksAndInvalidate()
        }
    }

    func fraction(_ received: Int64) -> Double {
        total > 0 ? min(1, Double(received) / Double(total)) : 0
    }

    func byteStatus(_ received: Int64) -> String {
        let receivedText = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        guard total > 0 else { return "正在下载 ffmpeg：\(receivedText)" }
        let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "正在下载 ffmpeg：\(receivedText) / \(totalText)"
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        written = totalBytesWritten
        if total == 0, totalBytesExpectedToWrite > 0 { total = totalBytesExpectedToWrite }
        let now = ContinuousClock.now
        if lastUpdate.duration(to: now) >= .milliseconds(200) {
            continuation?.yield(totalBytesWritten)
            lastUpdate = now
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
                throw FFmpegManager.FFmpegError.message("下载失败（HTTP \(status)）：\(source.lastPathComponent)")
            }
            if total == 0, response.expectedContentLength > 0 { total = response.expectedContentLength }
            try FileManager.default.moveItem(at: location, to: destination)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let error {
            continuation?.finish(throwing: error)
        } else if case .failure(let error) = result {
            continuation?.finish(throwing: error)
        } else if case .success = result {
            continuation?.yield(written)
            continuation?.finish()
        } else {
            continuation?.finish(throwing: FFmpegManager.FFmpegError.message("下载未完成：\(source.lastPathComponent)"))
        }
    }
}

private extension DateFormatter {
    convenience init(format: String) {
        self.init()
        dateFormat = format
        locale = Locale(identifier: "en_US_POSIX")
    }
}
