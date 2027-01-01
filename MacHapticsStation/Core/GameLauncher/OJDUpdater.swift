import Foundation

/// Installs or upgrades OpenJoystickDriver so the launcher bridge can use its 0.9 CLI
/// contract. The 0.9.3 app is BUNDLED inside Mac Haptics Station
/// (`Contents/Resources/payloads/ojd-0.9.3.zip`, MIT OR Apache-2.0): a missing
/// or outdated install is replaced by extracting the bundled zip — no network.
/// The GitLab download path runs ONLY when upstream publishes a release NEWER
/// than the bundled one. The new app is copied over `/Applications` with a dated
/// backup of the previous version. OJD's own support directory is never touched; the new app
/// manages its configuration. After a successful copy the host service is started so virtual
/// pads can be published. DriverKit approval is never bypassed: when the bundled Xbox USB
/// extension needs (re)approval, the outcome says where to click in System Settings.
enum OJDUpdater {
    // Bump `pinnedVersion` when a newer release is confirmed against the bridge contract,
    // and re-bundle `Resources/payloads/ojd-<version>.zip` (see Resources/payloads/).
    // Discovery first asks the GitLab releases API for the newest release of the same 0.9
    // family; on any network or parsing failure the bundled payload is used as-is.
    static let pinnedVersion = "0.9.3"
    static let projectWebPath = "xte/openjoystickdriver/OpenJoystickDriver"
    static let projectAPIID = "xte%2Fopenjoystickdriver%2FOpenJoystickDriver"
    static let releasesAPIURL = URL(string: "https://gitlab.com/api/v4/projects/\(projectAPIID)/releases?per_page=30")!

    static var pinnedDMGURL: URL {
        URL(string: "https://gitlab.com/\(projectWebPath)/-/releases/\(pinnedVersion)/downloads/OpenJoystickDriver-\(pinnedVersion)-macOS.dmg")!
    }

    /// The OJD app zip carried inside the .app
    /// (`Contents/Resources/payloads/ojd-0.9.3.zip`, packed with
    /// `ditto -c -k --keepParent` so the code signature survives). Installing
    /// from it never touches the network. nil in dev builds without payloads.
    static var bundledPayloadURL: URL? {
        Bundle.main.resourceURL?.appending(path: "payloads/ojd-\(pinnedVersion).zip")
    }

    /// Where to approve the optional Xbox USB system extension. Surfaced verbatim in statusText.
    static let dextApprovalHint =
        "如需 Xbox USB 扩展，请在 系统设置 → 通用 → 登录项与扩展（或 隐私与安全性 → 系统扩展）中批准 OpenJoystickDriver"

    private static let appURL = URL(fileURLWithPath: "/Applications/OpenJoystickDriver.app")
    private static let supportURL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/MacHapticsStation")
    private static var backupURL: URL { supportURL.appending(path: "ojd-backup") }
    private static var downloadURL: URL { supportURL.appending(path: "ojd-update") }

    struct Progress: Sendable {
        enum Phase: String, Sendable { case checking, downloading, quitting, extracting, mounting, replacing, verifying }
        let phase: Phase
        /// nil while the total is unknown.
        let fraction: Double?
        let message: String

        init(_ phase: Phase, _ message: String, fraction: Double? = nil) {
            self.phase = phase
            self.fraction = fraction
            self.message = message
        }
    }

    struct Outcome: Sendable {
        let fromVersion: String?
        let toVersion: String
        let backupURL: URL?
        let needsDextApproval: Bool
        let serviceRunning: Bool

        var status: String {
            let change = fromVersion.map { "OpenJoystickDriver 已从 \($0) 更新至 \(toVersion)" }
                ?? "OpenJoystickDriver \(toVersion) 已安装"
            var parts = [change]
            if !serviceRunning {
                parts.append("服务未能启动，游戏仍可打开但不会注入虚拟手柄")
            }
            if needsDextApproval { parts.append(OJDUpdater.dextApprovalHint) }
            return parts.joined(separator: "；")
        }
    }

    struct Release: Sendable {
        let version: String
        let dmg: URL
    }

    enum UpdateError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    /// True when `/Applications/OpenJoystickDriver.app` is absent or not executable.
    /// A same-or-newer family already on disk is left alone.
    static func installNeeded(on installation: OJDBridge.Installation) -> Bool {
        installation.version == nil || installation.executable == nil
    }

    /// An outdated install (present but older than the bridge's 0.9.3 contract) is upgraded in
    /// place. A newer family (for example 0.10) is left for the user, never downgraded.
    static func updateNeeded(on installation: OJDBridge.Installation) -> Bool {
        guard let version = installation.version, installation.executable != nil,
              !installation.compatible else { return false }
        return version.compare(OJDBridge.sourceVersion, options: .numeric) == .orderedAscending
    }

    /// Missing or outdated installs need the bundled 0.9.3 payload (or a newer 0.9.x).
    static func setupNeeded(on installation: OJDBridge.Installation) -> Bool {
        installNeeded(on: installation) || updateNeeded(on: installation)
    }

    /// Detects the installed OJD and installs or updates it only when `setupNeeded(on:)` says so.
    /// Returns nil when a same-or-newer usable install is already present.
    static func setupIfNeeded(onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> Outcome? {
        let installation = OJDBridge.installation()
        guard setupNeeded(on: installation) else { return nil }
        return try await install(installation: installation, onProgress: onProgress)
    }

    /// Detects the installed OJD and updates it only when `updateNeeded(on:)` says so.
    /// Returns nil when no update was required. Prefer `setupIfNeeded` so a missing install
    /// is also covered.
    static func updateIfNeeded(onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> Outcome? {
        try await setupIfNeeded(onProgress: onProgress)
    }

    /// Replaces the installed app even when it is current or missing.
    static func forceUpdate(onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> Outcome {
        try await install(installation: OJDBridge.installation(), onProgress: onProgress)
    }

    /// Newest GitLab release within the pinned release family, or nil (the
    /// caller then uses the bundled payload / pinned values as-is).
    private static func queryLatestRelease() async -> Release? {
        struct APIRelease: Decodable {
            struct Assets: Decodable {
                struct Link: Decodable {
                    let name: String
                    let directAssetURL: String

                    private enum CodingKeys: String, CodingKey { case name, directAssetURL = "direct_asset_url" }
                }
                let links: [Link]
            }
            let tagName: String
            let assets: Assets

            private enum CodingKeys: String, CodingKey { case tagName = "tag_name", assets }
        }
        guard let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: releasesAPIURL)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([APIRelease].self, from: data) else { return nil }
        let family = pinnedVersion.split(separator: ".")
        let tags = list.map(\.tagName).filter {
            $0.split(separator: ".").prefix(2).elementsEqual(family.prefix(2))
        }
        guard let newest = tags.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }),
              newest.compare(pinnedVersion, options: .numeric) != .orderedAscending else { return nil }
        let link = list.first { $0.tagName == newest }?.assets.links
            .first { $0.directAssetURL.hasSuffix("-macOS.dmg") }?.directAssetURL
        let dmg = link.flatMap(URL.init(string:))
            ?? URL(string: "https://gitlab.com/\(projectWebPath)/-/releases/\(newest)/downloads/OpenJoystickDriver-\(newest)-macOS.dmg")
        guard let dmg else { return nil }
        return Release(version: newest, dmg: dmg)
    }

    /// Installs OJD from the bundled zip when the app carries one and upstream
    /// has nothing newer; the GitLab DMG download runs only for a strictly
    /// newer upstream release (or a dev build without the bundled payload).
    private static func install(installation: OJDBridge.Installation,
                                 onProgress: (@Sendable (Progress) -> Void)?) async throws -> Outcome {
        onProgress?(.init(.checking, "正在检查 OpenJoystickDriver 最新版本"))
        // Upstream is only asked to detect a NEWER release than the bundled
        // one; on network failure (nil) the bundled payload is used as-is.
        if let upstream = await queryLatestRelease(),
           upstream.version.compare(pinnedVersion, options: .numeric) == .orderedDescending {
            return try await installFromDMG(release: upstream, installation: installation, onProgress: onProgress)
        }
        if let outcome = try await installFromBundled(installation: installation, onProgress: onProgress) {
            return outcome
        }
        // Dev build without the bundled payload: fall back to the pinned DMG.
        return try await installFromDMG(release: Release(version: pinnedVersion, dmg: pinnedDMGURL),
                                        installation: installation, onProgress: onProgress)
    }

    /// Extracts the bundled `OpenJoystickDriver.app` zip and installs it — no
    /// network. Returns nil when this build carries no payload (dev builds).
    private static func installFromBundled(installation: OJDBridge.Installation,
                                            onProgress: (@Sendable (Progress) -> Void)?) async throws -> Outcome? {
        guard let payload = bundledPayloadURL,
              FileManager.default.isReadableFile(atPath: payload.path) else { return nil }
        let files = FileManager.default
        let staging = files.temporaryDirectory
            .appending(path: "mhs-ojd-payload-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: staging) }
        onProgress?(.init(.extracting, "正在解包随附的 OpenJoystickDriver \(pinnedVersion)"))
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        // ditto -x -k restores the AppleDouble entries the payload zip carries.
        try runChecked("/usr/bin/ditto", ["-x", "-k", payload.path, staging.path], timeout: 120,
                       label: "解包随附的 OpenJoystickDriver")
        let newApp = staging.appending(path: "OpenJoystickDriver.app")
        guard files.fileExists(atPath: newApp.path) else {
            throw UpdateError.message("随附的 OpenJoystickDriver 安装包中没有应用")
        }
        // Direct plist read, same as the DMG path.
        let info = plist(at: newApp.appending(path: "Contents/Info.plist"))
        guard let version = info?["CFBundleShortVersionString"] as? String,
              version.compare(pinnedVersion, options: .numeric) != .orderedAscending else {
            throw UpdateError.message("随附的 OpenJoystickDriver 版本不符（应为 \(pinnedVersion)）")
        }
        return try await replaceInstalledApp(with: newApp, version: version,
                                             installation: installation, onProgress: onProgress)
    }

    /// Downloads the release DMG with byte-level progress and installs it.
    private static func installFromDMG(release: Release,
                                       installation: OJDBridge.Installation,
                                       onProgress: (@Sendable (Progress) -> Void)?) async throws -> Outcome {
        let files = FileManager.default
        try files.createDirectory(at: downloadURL, withIntermediateDirectories: true)
        let archive = downloadURL.appending(path: "OpenJoystickDriver-\(release.version)-macOS.dmg")
        let expected = await expectedBytes(of: release.dmg)
        try await download(release.dmg, expected: expected, to: archive, onProgress: onProgress)

        onProgress?(.init(.mounting, "正在挂载 OpenJoystickDriver 安装映像"))
        let mount = try attach(archive)
        defer { detach(mount) }
        let newApp = mount.appending(path: "OpenJoystickDriver.app")
        // Direct plist read: the mount point path is stable, and Bundle(url:) caches by path.
        let info = plist(at: newApp.appending(path: "Contents/Info.plist"))
        guard let version = info?["CFBundleShortVersionString"] as? String,
              version.compare(release.version, options: .numeric) != .orderedAscending else {
            throw UpdateError.message("安装映像中没有找到 OpenJoystickDriver \(release.version)")
        }
        return try await replaceInstalledApp(with: newApp, version: version,
                                             installation: installation, onProgress: onProgress)
    }

    /// Shared tail of both install paths: quit the running app, keep a dated
    /// backup when replacing an existing install, copy the new app over
    /// `/Applications`, verify the signature, verify the installed version
    /// through the bridge, then start the host service.
    private static func replaceInstalledApp(with newApp: URL, version: String,
                                            installation: OJDBridge.Installation,
                                            onProgress: (@Sendable (Progress) -> Void)?) async throws -> Outcome {
        let files = FileManager.default
        try await quitRunningApp(onProgress: onProgress)

        // Keep a dated backup of the old app; the new app manages its own support directory.
        var backup: URL?
        if files.fileExists(atPath: appURL.path) {
            try files.createDirectory(at: Self.backupURL, withIntermediateDirectories: true)
            let stamp = DateFormatter(format: "yyyy-MM-dd-HHmmss").string(from: Date())
            let destination = Self.backupURL
                .appending(path: "OpenJoystickDriver-\(installation.version ?? "unknown")-\(stamp).app")
            try files.moveItem(at: appURL, to: destination)
            backup = destination
        }

        do {
            onProgress?(.init(.replacing, "正在安装 OpenJoystickDriver \(version)"))
            // ditto preserves symlinks, extended attributes and the code signature.
            try runChecked("/usr/bin/ditto", [newApp.path, appURL.path], timeout: 180,
                           label: "安装 OpenJoystickDriver")
            try runChecked("/usr/bin/codesign", ["--verify", appURL.path], timeout: 60,
                           label: "验证 OpenJoystickDriver 签名")
        } catch {
            // Put the previous version back so the user is never left without an install.
            if let backup { try? files.moveItem(at: backup, to: appURL) }
            throw error
        }

        onProgress?(.init(.verifying, "正在验证 OpenJoystickDriver \(version)"))
        let updated = OJDBridge.installation()
        guard updated.version == version, updated.executable != nil else {
            throw UpdateError.message("OpenJoystickDriver 安装后验证失败（检测到 \(updated.version ?? "未安装")）")
        }
        onProgress?(.init(.verifying, "正在启动 OpenJoystickDriver 服务"))
        let serviceRunning = OJDBridge.ensureServiceRunning(on: updated)
        // Re-read after the host starts: the Xbox USB dext may register on first launch.
        let ready = OJDBridge.installation()
        return Outcome(fromVersion: installation.version, toVersion: version, backupURL: backup,
                       needsDextApproval: needsDextApproval(ready), serviceRunning: serviceRunning)
    }

    /// The optional Xbox USB DriverKit extension must be (re)approved by the user whenever the
    /// registered build does not match the newly bundled one. Only the hint is surfaced; the
    /// virtual gamepad itself is user-space and needs no approval.
    private static func needsDextApproval(_ installation: OJDBridge.Installation) -> Bool {
        guard let bundled = installation.bundledExtensionBuild else { return false }
        return installation.extensionBuild != bundled
    }

    // MARK: Download

    private static func expectedBytes(of url: URL) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }

    /// Streams the DMG to disk without buffering it in memory. A finished download is kept in
    /// the support directory and reused across retries; failed transfers start over.
    private static func download(_ source: URL, expected: Int64?, to destination: URL,
                                 onProgress: (@Sendable (Progress) -> Void)?) async throws {
        if (try? verifyArchive(destination, expected: expected)) != nil {
            onProgress?(.init(.downloading, "已下载 OpenJoystickDriver 安装映像", fraction: 1))
            return
        }
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }

        for attempt in 1...3 {
            try Task.checkCancellation()
            let delegate = ArchiveDelegate(source: source, destination: destination)
            do {
                for try await received in delegate.start() {
                    onProgress?(.init(.downloading, byteStatus(received, total: delegate.total),
                                      fraction: fraction(received, total: delegate.total)))
                }
                try Task.checkCancellation()
                try verifyArchive(destination, expected: expected)
                return
            } catch {
                try Task.checkCancellation()
                if attempt == 3 { throw UpdateError.message("下载 OpenJoystickDriver 失败：\(error.localizedDescription)") }
                if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    /// A DMG ends with a 512-byte UDIF trailer whose first four bytes are `koly`.
    private static func verifyArchive(_ file: URL, expected: Int64?) throws {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize.map(Int64.init) else {
            throw UpdateError.message("下载的 OpenJoystickDriver 安装映像无效")
        }
        if let expected, size != expected {
            throw UpdateError.message("下载的安装映像大小不符（应为 \(expected) 字节，实际 \(size) 字节）")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(max(0, size - 512)))
        guard try handle.read(upToCount: 4) == Data("koly".utf8) else {
            throw UpdateError.message("下载的文件不是 macOS 安装映像")
        }
    }

    private static func fraction(_ received: Int64, total: Int64) -> Double? {
        total > 0 ? min(1, Double(received) / Double(total)) : nil
    }

    private static func byteStatus(_ received: Int64, total: Int64) -> String {
        let receivedText = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        guard total > 0 else { return "已下载 \(receivedText)" }
        return "正在下载 OpenJoystickDriver：\(receivedText) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
    }

    // MARK: Install steps

    /// Asks the running app to quit gracefully and waits; falls back to terminating its
    /// processes if it is still running after the timeout. A no-op when nothing is running.
    private static func quitRunningApp(onProgress: (@Sendable (Progress) -> Void)?) async throws {
        func stillRunning() -> Bool {
            guard let result = try? run("/usr/bin/pgrep", ["-lf", appURL.path], timeout: 10),
                  result.status == 0 else { return false }
            return !result.output.isEmpty
        }
        guard stillRunning() else { return }
        onProgress?(.init(.quitting, "正在退出运行中的 OpenJoystickDriver"))
        _ = try? run("/usr/bin/osascript", ["-e", "quit app \"OpenJoystickDriver\""], timeout: 15)
        for _ in 0..<8 where stillRunning() { try await Task.sleep(for: .seconds(1)) }
        for signal in ["-TERM", "-KILL"] {
            guard stillRunning() else { return }
            _ = try? run("/usr/bin/pkill", [signal, "-f", appURL.path], timeout: 10)
            for _ in 0..<3 where stillRunning() { try await Task.sleep(for: .seconds(1)) }
        }
        if stillRunning() {
            throw UpdateError.message("无法退出运行中的 OpenJoystickDriver，请手动退出后重试")
        }
    }

    private static func attach(_ archive: URL) throws -> URL {
        let result = try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-plist", archive.path],
                             timeout: 90)
        guard result.status == 0,
              let plist = try? PropertyListSerialization.propertyList(from: result.output, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw UpdateError.message("挂载 OpenJoystickDriver 安装映像失败")
        }
        let mounts = entities.compactMap { $0["mount-point"] as? String }.filter { !$0.isEmpty }
        guard let mount = mounts.first else {
            throw UpdateError.message("安装映像中没有可用的卷")
        }
        return URL(fileURLWithPath: mount)
    }

    private static func detach(_ mount: URL) {
        // The image is read-only, so forcing the detach cannot corrupt data.
        if (try? run("/usr/bin/hdiutil", ["detach", mount.path], timeout: 30))?.status != 0 {
            _ = try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path], timeout: 30)
        }
    }

    private static func plist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dictionary
    }

    // MARK: Processes

    /// Reads the pipe before waiting (like LauncherCommand) so large output cannot deadlock
    /// the child, with a per-command timeout instead of the bridge's fixed short one.
    private static func run(_ executable: String, _ arguments: [String],
                            timeout: TimeInterval) throws -> LauncherCommand.Result {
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
        return LauncherCommand.Result(status: process.terminationStatus, output: data)
    }

    private static func runChecked(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                                   label: String) throws {
        let result = try run(executable, arguments, timeout: timeout)
        if result.status != 0 {
            throw UpdateError.message("\(label)失败（退出码 \(result.status)）")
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

/// URLSession download delegate modeled on Core/XHapticsInstaller's EngineDownload: byte-level
/// progress throttled to 200 ms, straight to disk, https redirects only.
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
                throw OJDUpdater.UpdateError.message("下载失败（HTTP \(status)）：\(source.lastPathComponent)")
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
            continuation?.finish(throwing: OJDUpdater.UpdateError.message("下载未完成：\(source.lastPathComponent)"))
        }
    }
}
