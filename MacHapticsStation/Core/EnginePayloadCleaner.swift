import Foundation

// MARK: - Post-install payload cleanup
//
// Engines the user did NOT select during setup may still have staged or
// downloaded install payloads on disk:
//
//   * 强化引擎 (adaptive) stages its bundled minimal ffmpeg under
//     ~/Library/Application Support/MacHapticsStation/payloads/ and, in dev
//     builds without payloads, may leave an evermeet download cache under
//     …/MacHapticsStation/ffmpeg/download/;
//   * 飞智引擎 (xhaptics) downloads the official setup executable and a Wine
//     archive into …/MacHapticsStation/Engine/.install-work/ — a complete
//     install removes that directory, so it only survives an interrupted
//     or failed install.
//
// This service reports and deletes exactly those payloads. It never touches
// anything inside the app bundle, the installed engine roots (the Engine/
// wine root and prefix, /Applications) or any other support files: every
// deletable site is a staging/cache location by construction, and
// `deletePayloads` re-derives that set from disk instead of trusting the
// payload ids it is handed.

/// Inspects and deletes install payloads for engines the user did NOT
/// install (see `EnginePayloadCleaning` in Core/Contracts.swift).
final class EnginePayloadCleaner: EnginePayloadCleaning {
    /// One deletable on-disk location, by construction never an installed
    /// engine root nor anything inside the app bundle.
    private struct PayloadSite {
        let url: URL
        let engine: EngineChoice
        /// True when the site is a staging directory inside the engine's
        /// support tree (deleted recursively, contents re-downloadable).
        let isDirectory: Bool
    }

    init() {}

    // MARK: EnginePayloadCleaning

    func deletablePayloads(for unselected: Set<EngineChoice>) -> [EnginePayload] {
        unselected
            .sorted { $0.rawValue < $1.rawValue }
            .flatMap { engine in
                Self.sites(for: engine).compactMap { site -> EnginePayload? in
                    guard let size = Self.sizeBytes(of: site.url) else { return nil }
                    return EnginePayload(id: site.url.path, engine: engine, sizeBytes: size)
                }
            }
    }

    func deletePayloads(_ payloads: [EnginePayload]) throws -> Int64 {
        guard !payloads.isEmpty else { return 0 }
        // Re-derive the deletable set from disk; a stale or foreign id can
        // never name anything outside the staging/cache locations.
        let allowed = Set(allSites().map(\.url.path))
        let files = FileManager.default
        var freed: Int64 = 0
        var failures: [String] = []
        for payload in payloads {
            let url = URL(fileURLWithPath: payload.id)
            guard allowed.contains(payload.id),
                  // A symlink could point outside the staging tree.
                  !((try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false),
                  let size = Self.sizeBytes(of: url) else { continue }
            do {
                try files.removeItem(at: url)
                freed += size
            } catch {
                failures.append(url.lastPathComponent)
            }
        }
        if !failures.isEmpty {
            throw CleanupError.message("无法删除：\(failures.joined(separator: "、"))")
        }
        return freed
    }

    enum CleanupError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    // MARK: Sites

    /// Every deletable site across all engines (superset check for deletes).
    private func allSites() -> [PayloadSite] {
        EngineChoice.allCases.flatMap { Self.sites(for: $0) }
    }

    /// Deletable staging/cache locations for one engine.
    private static func sites(for engine: EngineChoice) -> [PayloadSite] {
        switch engine {
        case .adaptive:
            return [
                // The bundled minimal ffmpeg extracted at install time.
                PayloadSite(url: FFmpegManager.bundledStagedBinaryURL, engine: engine, isDirectory: false),
                // evermeet download cache (dev-build fallback path only).
                PayloadSite(url: FFmpegManager.downloadDirectory, engine: engine, isDirectory: true),
            ]
        case .xhaptics:
            return [
                // Download cache of the official setup exe + Wine archive.
                // The installer removes .install-work on success, so this
                // only exists after an interrupted install; the installed
                // engine root around it is never touched.
                PayloadSite(url: XHapticsInstallConfig.current.support
                    .appending(path: ".install-work"), engine: engine, isDirectory: true),
            ]
        }
    }

    // MARK: Sizes

    /// Size of a file or a directory tree on disk; nil when it does not
    /// exist (an empty staging dir counts as 0 and is still deletable).
    private static func sizeBytes(of url: URL) -> Int64? {
        let files = FileManager.default
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]) else {
            return nil
        }
        if values.isDirectory == true {
            guard let enumerator = files.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
                return 0
            }
            var total: Int64 = 0
            for case let child as URL in enumerator {
                if let childValues = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   childValues.isRegularFile == true {
                    total += Int64(childValues.fileSize ?? 0)
                }
            }
            return total
        }
        guard values.isRegularFile == true else { return nil }
        return Int64(values.fileSize ?? 0)
    }
}
