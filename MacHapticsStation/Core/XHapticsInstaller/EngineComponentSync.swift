import CryptoKit
import Foundation

/// Keeps the verbatim-copied engine components under
/// `~/Library/Application Support/MacHapticsStation/Engine` in step with the
/// app bundle. `EngineInstaller.install()` early-returns once the install
/// marker exists, so an app UPDATE used to leave stale components behind —
/// a critical xinput-bridge fix shipped in a new bundle never reached an
/// already-installed engine. The sync compares each verbatim component
/// (xinput-bridge, winecoreaudio.so, xinput1_4.dll) between the bundle and
/// the install by file size + SHA256 and copies the bundled one over when
/// they differ, restoring it when it is missing on disk.
///
/// The binaries carry no version markers, so hash equality is the only
/// signal: the bundle is the source of truth for these components and
/// always wins when hashes differ. Deliberately NOT synced: winebus.so
/// (binary-patched at install time, so its hash legitimately differs from
/// any stock module), the Wine tree, the Flydigi engine itself, and the
/// prefix (user data). Never deletes anything except this sync's own
/// superseded backups.
struct EngineComponentSync {
    /// What one sync pass did. Empty arrays mean everything already matched.
    struct Report: Equatable, Sendable {
        /// Installed copies that differed from the bundle and were replaced.
        var replaced: [String] = []
        /// Components that were missing on disk and were restored from the bundle.
        var restored: [String] = []
        var isEmpty: Bool { replaced.isEmpty && restored.isEmpty }
    }

    let config: XHapticsInstallConfig
    let resources: URL
    let inspector: EngineProcessInspector

    init(config: XHapticsInstallConfig = .current,
         resources: URL = Bundle.main.resourceURL!.appending(path: "XHaptics"),
         inspector: EngineProcessInspector? = nil) {
        self.config = config
        self.resources = resources
        self.inspector = inspector ?? EngineProcessInspector(config: config)
    }

    /// Brings the installed components in step with the bundle. Returns nil
    /// when the sync was skipped (engine never installed, engine or bridge
    /// running, or the bundle carries no XHaptics resources — dev builds);
    /// otherwise a report of what changed. Idempotent: a pass with matching
    /// hashes touches nothing. Throws only when a component needed replacing
    /// and the replace failed (the previous file is rolled back first).
    @discardableResult
    func syncComponents() throws -> Report? {
        let files = FileManager.default
        // Only sync installs that completed before (marker + path safety).
        // hasRequiredFiles is deliberately NOT required: a missing component
        // is exactly what this pass must repair.
        guard config.hasLocalPaths,
              files.fileExists(atPath: config.installMarker.path),
              files.isReadableFile(atPath: resources.appending(path: "xinput-bridge").path) else { return nil }
        // Never touch files a running engine or bridge may have mapped; the
        // next start (which always syncs first) picks the changes up.
        guard inspector.enginePIDs().isEmpty, inspector.bridgePIDs().isEmpty else {
            log("跳过组件同步：引擎或桥接正在运行")
            return nil
        }
        var report = Report()
        for component in components {
            guard let bundled = fingerprint(component.bundled) else {
                log("警告：应用缺少 \(component.name)，已跳过")
                continue
            }
            if let installed = fingerprint(component.installed), installed == bundled { continue }
            let restored = !files.fileExists(atPath: component.installed.path)
            try replace(component)
            if restored { report.restored.append(component.name) } else { report.replaced.append(component.name) }
        }
        if !report.isEmpty {
            log("组件同步完成：更新 \(report.replaced.joined(separator: "、"))，恢复 \(report.restored.joined(separator: "、"))")
        }
        return report
    }

    // MARK: - Components

    private struct Component {
        let name: String
        let bundled: URL
        let installed: URL
        /// Force the executable bit after copy (Mach-O images Wine execs/loads).
        let executable: Bool
    }

    /// The verbatim-copied components only — the same set `EngineInstaller`
    /// copies straight from the bundle at install time.
    private var components: [Component] {
        [
            Component(name: "xinput-bridge", bundled: resources.appending(path: "xinput-bridge"),
                      installed: config.bridge, executable: true),
            Component(name: "winecoreaudio.so", bundled: resources.appending(path: "winecoreaudio.so"),
                      installed: config.audioModule, executable: true),
            Component(name: "xinput1_4.dll", bundled: resources.appending(path: "xinput1_4.dll"),
                      installed: config.xinputDLL, executable: false),
        ]
    }

    // MARK: - Replace

    /// Backs up the installed copy (when present), copies the bundled one
    /// over atomically, and verifies Mach-O code signatures. On failure the
    /// previous file is put back so the install is never left half-updated.
    private func replace(_ component: Component) throws {
        let files = FileManager.default
        let hadPrevious = files.fileExists(atPath: component.installed.path)
        var backup: URL?
        if hadPrevious { backup = try backUpInstalled(component) }
        do {
            try copyAtomically(component.bundled, to: component.installed, executable: component.executable)
            if Self.isMachO(component.bundled) {
                try verifySignature(of: component.installed, name: component.name)
            }
            if backup != nil { pruneOldBackups(of: component) }
            if hadPrevious {
                log("\(component.name)：与应用不同，已更新（备份 \(backup!.lastPathComponent)）")
            } else {
                log("\(component.name)：缺失，已从应用恢复")
            }
        } catch {
            // Roll back to the previous state; a component left missing by a
            // crash here is restored by the next sync pass.
            if let backup {
                try? files.removeItem(at: component.installed)
                try? files.moveItem(at: backup, to: component.installed)
            } else if !hadPrevious {
                try? files.removeItem(at: component.installed)
            }
            log("错误：更新 \(component.name) 失败（\(error.localizedDescription)），已回滚")
            throw error
        }
    }

    /// Size + SHA256 of a small file; nil when missing, a symlink, or not a
    /// regular file (all treated as "needs replacing").
    private func fingerprint(_ url: URL) -> (size: Int, sha256: String)? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize,
              let data = try? Data(contentsOf: url) else { return nil }
        return (size, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Copy to a temporary sibling then rename into place (same pattern as
    /// `EngineInstaller.copyAtomically`): a crash mid-copy never leaves a
    /// truncated component, and a process that already mapped the old file
    /// keeps running against the old inode.
    private func copyAtomically(_ source: URL, to destination: URL, executable: Bool) throws {
        let files = FileManager.default
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destination.deletingLastPathComponent()
            .appending(path: ".\(UUID().uuidString).component-sync")
        defer { try? files.removeItem(at: temporary) }
        // The ordinary file copy retains executable bits and code signatures.
        try files.copyItem(at: source, to: temporary)
        if executable {
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporary.path)
        }
        if Darwin.rename(temporary.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// `codesign --verify` on a copied Mach-O image (the bundle's binaries
    /// are ad-hoc signed). PE files (xinput1_4.dll) are not codesign-able
    /// and are excluded by the caller.
    private func verifySignature(of binary: URL, name: String) throws {
        let status = try EngineTool.run("/usr/bin/codesign", ["--verify", binary.path], log: logFile)
        guard status == 0 else {
            throw EngineError.message("\(name) 签名校验失败（退出码 \(status)）")
        }
    }

    /// True for Mach-O images (endianness-safe magic check on the first
    /// four bytes, fat binaries included).
    private static func isMachO(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
        try? handle.close()
        let magics: Set<[UInt8]> = [
            [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF],
            [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE],
            [0xCA, 0xFE, 0xBA, 0xBE],
        ]
        return magics.contains([UInt8](magic))
    }

    // MARK: - Backups

    private var backupDirectory: URL { config.support.appending(path: "component-backups") }

    /// Dated backup of the installed component (same convention as
    /// OJDUpdater / FFmpegManager). Only the newest backup per component is
    /// kept; nothing outside `component-backups` is ever removed.
    private func backUpInstalled(_ component: Component) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        let stamp = DateFormatter(format: "yyyy-MM-dd-HHmmss").string(from: Date())
        var destination = backupDirectory.appending(path: "\(component.name)-\(stamp)")
        var suffix = 1
        while files.fileExists(atPath: destination.path) {
            destination = backupDirectory.appending(path: "\(component.name)-\(stamp)-\(suffix)")
            suffix += 1
        }
        try files.moveItem(at: component.installed, to: destination)
        return destination
    }

    private func pruneOldBackups(of component: Component) {
        let files = FileManager.default
        let prefix = component.name + "-"
        let backups = ((try? files.contentsOfDirectory(atPath: backupDirectory.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }.sorted()
        // Dated stamps sort lexicographically; keep the newest, drop the rest.
        for stale in backups.dropLast(1) {
            try? files.removeItem(at: backupDirectory.appending(path: stale))
        }
    }

    // MARK: - Logging

    private var logFile: URL { config.support.appending(path: "install.log") }

    /// Appends a timestamped line to install.log (same style as prewarm.log).
    private func log(_ text: String) {
        let files = FileManager.default
        if !files.fileExists(atPath: logFile.path) {
            _ = files.createFile(atPath: logFile.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: logFile) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? handle.write(contentsOf: Data("[\(stamp)] component-sync: \(text)\n".utf8))
    }
}

private extension DateFormatter {
    convenience init(format: String) {
        self.init()
        dateFormat = format
        locale = Locale(identifier: "en_US_POSIX")
    }
}
