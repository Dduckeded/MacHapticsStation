import Foundation

// MARK: - Incremental analysis cache (强化引擎)
//
// Re-analysing a game used to rescan, reparse and retrain everything. Two
// caches under `~/Library/Application Support/MacHapticsStation/EnhancedEngine/cache/`
// make repeat builds incremental (P1.6):
//
//   * `scan-<gameID>.json`  — the GameScanner result, reused while the
//     scanned root's modification time is unchanged;
//   * `features-<gameID>.json` — per-file acoustic feature vectors keyed by
//     file identity (path+size+mtime, or a stable pack-entry identity for
//     files extracted from Northlight `.rmdp` packs) salted with the
//     preferences that affect training.
//
// Both are crash-safe: writes are atomic, and a corrupt or unreadable cache
// is discarded, falling back to a full rescan/recompute.

enum AnalysisCache {
    /// `…/MacHapticsStation/EnhancedEngine/cache/`
    static func directory(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("MacHapticsStation", isDirectory: true)
            .appendingPathComponent("EnhancedEngine", isDirectory: true)
            .appendingPathComponent("cache", isDirectory: true)
    }
}

// MARK: - Scan result cache

enum ScanCache {
    private struct CachedScan: Codable {
        let gamePath: String
        let scheme: String
        let rootModified: TimeInterval
        let result: GameScanResult
    }

    /// Returns the cached scan for this game/scheme when the scanned root's
    /// modification time is unchanged, else nil. A corrupt cache counts as
    /// a miss (full rescan).
    static func load(gameURL: URL, scheme: UnpackScheme, gameID: String) -> GameScanResult? {
        let url = AnalysisCache.directory().appending(path: "scan-\(safe(gameID)).json")
        guard let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedScan.self, from: data),
              cached.gamePath == gameURL.standardizedFileURL.path,
              cached.scheme == scheme.rawValue,
              let root = cached.result.scannedRoot,
              rootModified(root) == cached.rootModified else { return nil }
        return cached.result
    }

    /// Atomically stores the scan result (best effort — caching failures
    /// must never fail a build).
    static func store(_ result: GameScanResult, gameURL: URL, scheme: UnpackScheme, gameID: String) {
        guard let root = result.scannedRoot else { return }
        let cached = CachedScan(
            gamePath: gameURL.standardizedFileURL.path,
            scheme: scheme.rawValue,
            rootModified: rootModified(root),
            result: result
        )
        let url = AnalysisCache.directory().appending(path: "scan-\(safe(gameID)).json")
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func rootModified(_ root: URL) -> TimeInterval {
        (try? root.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
            .timeIntervalSince1970 ?? 0
    }

    /// File-system-safe cache file name component.
    static func safe(_ gameID: String) -> String {
        let cleaned = gameID.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? Character($0) : "-"
        }
        return String(cleaned)
    }
}

// MARK: - Per-file feature cache

/// Feature vectors per training file, keyed by a stable identity salted with
/// the training-affecting preferences. Loaded once per build, written once
/// at the end (atomically); a corrupt file simply starts an empty cache.
struct FeatureCache {
    struct Entry: Codable {
        /// 29-dim frame vectors (0…64 per file).
        let vectors: [[Float]]
        /// `AudioFeatureOutcome` encoded as text (see `Self.encode`).
        let outcome: String
    }

    private(set) var entries: [String: Entry] = [:]
    private let fileURL: URL

    /// `salt` carries the preferences that affect training (unpack scheme,
    /// prototype caps, ambient handling, keyword table) so a preference
    /// change cannot reuse stale entries.
    init(salt: String, gameID: String) {
        fileURL = AnalysisCache.directory()
            .appending(path: "features-\(ScanCache.safe(gameID)).json")
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([String: Entry].self, from: data) {
            // Entries from other salts are simply never looked up.
            entries = stored
        }
        _ = salt // the salt is part of every key, not the file name
    }

    /// Stable cache key for a file on disk.
    static func key(path: String, size: Int64, modified: TimeInterval, salt: String) -> String {
        "\(salt)|file|\(path)|\(size)|\(modified)"
    }

    /// Stable cache key for a file extracted from a Northlight pack — the
    /// temp location changes every build, so identity comes from the pack
    /// index file plus the entry's path and size.
    static func key(packIndex: String, entryPath: String, size: Int64, salt: String) -> String {
        "\(salt)|rmdp|\(packIndex)|\(entryPath)|\(size)"
    }

    /// Salt from everything besides the file itself that affects training.
    static func salt(preferences: EnhancedEnginePreferences, keywords: [HapticCategory: [String]]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ text: String) {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01B3
            }
        }
        mix("v1")
        mix(preferences.unpackScheme.rawValue)
        mix(String(preferences.trainAcousticPrototypes))
        mix(String(preferences.maxPrototypesPerCategory))
        mix(String(preferences.includeAmbient))
        for category in HapticCategory.allCases {
            mix(category.rawValue)
            for keyword in keywords[category] ?? [] { mix(keyword) }
        }
        return String(hash, radix: 16)
    }

    /// Cached features for `key`, or nil on a miss.
    func features(for key: String) -> AudioFileFeatures? {
        guard let entry = entries[key] else { return nil }
        return AudioFileFeatures(vectors: entry.vectors, outcome: decode(entry.outcome))
    }

    /// Records features under `key` (kept in memory; `save()` persists).
    mutating func store(_ features: AudioFileFeatures, for key: String) {
        entries[key] = Entry(vectors: features.vectors, outcome: encode(features.outcome))
    }

    /// Atomically writes the cache (best effort).
    func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: - Outcome coding

    private func encode(_ outcome: AudioFeatureOutcome) -> String {
        switch outcome {
        case .vectors: return "ok"
        case .unsupportedExtension(let ext): return "unsupported:\(ext)"
        case .ffmpegSkipped(let ext): return "skip:\(ext)"
        case .decodeFailed: return "failed"
        case .noUsableFrames: return "noframes"
        }
    }

    private func decode(_ text: String) -> AudioFeatureOutcome {
        guard let separator = text.firstIndex(of: ":") else {
            switch text {
            case "ok": return .vectors(0)
            case "failed": return .decodeFailed
            default: return .noUsableFrames
            }
        }
        let kind = String(text[..<separator])
        let detail = String(text[text.index(after: separator)...])
        switch kind {
        case "unsupported": return .unsupportedExtension(detail)
        case "skip": return .ffmpegSkipped(detail)
        default: return .noUsableFrames
        }
    }
}
