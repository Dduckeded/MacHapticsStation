import Foundation

enum GameAudioKind: String, CaseIterable, Codable {
    case wwiseBank = "Wwise .bnk"
    case wwiseMedia = "Wwise .wem"
    case wwisePackage = "Wwise .pck"
    case fmodBank = "FMOD .bank"
    case fmodSamples = "FMOD .fsb"
    case fmodStrings = "FMOD .strings.bank"
    case looseAudio = "Loose audio"

    fileprivate init?(url: URL) {
        switch url.pathExtension.lowercased() {
        case "bnk": self = .wwiseBank
        case "wem": self = .wwiseMedia
        case "pck": self = .wwisePackage
        case "bank":
            self = url.lastPathComponent.lowercased().hasSuffix(".strings.bank") ? .fmodStrings : .fmodBank
        case "fsb": self = .fmodSamples
        case "wav", "ogg", "oga", "mp3", "m4a", "caf", "aiff", "aif", "flac": self = .looseAudio
        default: return nil
        }
    }
}

struct GameAudioAsset: Codable {
    let url: URL
    let size: Int64
    /// Path used for keyword categorization (P0.1): the file's location
    /// relative to the scan root, extension stripped, "/"-separated — e.g.
    /// `Resources/data/music/Snowy`. For resolved asset-object stores
    /// (Minecraft) this is the original name from the asset index, e.g.
    /// `minecraft/sounds/ambient/cave/cave1`.
    let relativePath: String
}

struct GameScanResult: Codable {
    fileprivate var assets: [GameAudioKind: [GameAudioAsset]] = [:]
    fileprivate(set) var winePrefixes: [URL] = []
    fileprivate(set) var unreadableEntries = 0
    /// Northlight `.rmdp` packs (Remedy: Control) seen while scanning, each
    /// with a sibling `.bin` directory index. Not audio themselves; the
    /// profile builder extracts the Wwise banks/media they contain.
    fileprivate(set) var rmdpPacks: [URL] = []
    /// The directory the scan actually walked (the `.app` pick's `Contents/`).
    fileprivate(set) var scannedRoot: URL?

    subscript(kind: GameAudioKind) -> [GameAudioAsset] { assets[kind] ?? [] }
    var fileCount: Int { assets.values.reduce(0) { $0 + $1.count } }
}

enum GameScanner {
    /// Directory names (lowercased) that never hold game audio — skipping
    /// them keeps scans of `.app` bundles fast and avoids code-signature
    /// noise. `MacOS`/`PlugIns` hold executables and app extensions;
    /// `_CodeSignature` is pure metadata.
    private static let skippedDirectories = Set([
        ".git", "frameworks", "__macosx", "macos", "_codesignature", "plugins"
    ])
    /// Extensions recognized as loose audio. `.oga`/`.aif` join the list
    /// (the trainer already decodes both).
    private static let looseExtensions: Set<String> = [
        "wav", "ogg", "oga", "mp3", "m4a", "caf", "aiff", "aif", "flac"
    ]

    static func scan(_ gameURL: URL, maxDepth: Int = 32) throws -> GameScanResult {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var root = gameURL.resolvingSymlinksInPath()
        if root.pathExtension.lowercased() == "app" {
            let contents = root.appending(path: "Contents", directoryHint: .isDirectory)
            if (try? contents.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                root = contents
            }
        }

        var result = GameScanResult()
        result.scannedRoot = root
        if root.lastPathComponent.lowercased() == "drive_c" {
            result.winePrefixes.append(root.deletingLastPathComponent())
        }

        // Minecraft-style asset stores: audio sits as extensionless
        // SHA-1-named objects under `assets/objects/` with the real names
        // only in `assets/indexes/*.json`. Resolve them up front so the walk
        // below (which only keys off extensions) still finds them.
        resolveMinecraftAssets(root: root, into: &result)

        // Listing the root directly makes a missing, non-directory, or unreadable
        // game path a hard error, while allowing partially readable subtrees.
        var directories: [(entries: [URL], depth: Int)] = [
            (try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)), 0)
        ]
        while let (entries, depth) = directories.popLast() {
            for entry in entries {
                do {
                    let values = try entry.resourceValues(forKeys: keys)
                    // Wine's dosdevices and some bundles contain links out of the scan root.
                    guard values.isSymbolicLink != true else { continue }
                    if values.isDirectory == true {
                        let name = entry.lastPathComponent.lowercased()
                        if name == "drive_c" { result.winePrefixes.append(entry.deletingLastPathComponent()) }
                        guard depth < maxDepth, !skippedDirectories.contains(name) else { continue }
                        let children = try manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: Array(keys))
                        directories.append((children, depth + 1))
                    } else if values.isRegularFile == true {
                        let name = entry.lastPathComponent.lowercased()
                        if name.hasSuffix(".rmdp") {
                            // Northlight pack data; the `.bin` sibling is its directory index.
                            let bin = entry.deletingPathExtension().appendingPathExtension("bin")
                            if manager.fileExists(atPath: bin.path) { result.rmdpPacks.append(entry) }
                            continue
                        }
                        guard let kind = GameAudioKind(url: entry) else { continue }
                        // `.pck` collides with Godot packages; only Wwise
                        // packs (AKPK magic) are audio containers (P0.6).
                        // `.fsb` is verified the same way (FSB5 magic).
                        if kind == .wwisePackage, !hasMagic("AKPK", at: entry) { continue }
                        if kind == .fmodSamples, !hasMagic("FSB5", at: entry) { continue }
                        let asset = GameAudioAsset(
                            url: entry,
                            size: Int64(values.fileSize ?? 0),
                            relativePath: relativePath(of: entry, root: root)
                        )
                        result.assets[kind, default: []].append(asset)
                    }
                } catch {
                    result.unreadableEntries += 1
                }
            }
        }
        for kind in GameAudioKind.allCases {
            result.assets[kind]?.sort { $0.url.path < $1.url.path }
        }
        result.winePrefixes.sort { $0.path < $1.path }
        result.rmdpPacks.sort { $0.path < $1.path }
        return result
    }

    // MARK: - Helpers

    /// `true` when the first bytes of `url` equal `magic` (ASCII).
    private static func hasMagic(_ magic: String, at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4) else { return false }
        return head == Data(magic.utf8)
    }

    /// Path of `url` under `root` without its extension, "/"-separated — the
    /// categorization label (P0.1). Falls back to the file name when the
    /// file is not actually under `root`.
    private static func relativePath(of url: URL, root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        var relative = filePath.hasPrefix(rootPath + "/")
            ? String(filePath.dropFirst(rootPath.count + 1))
            : url.lastPathComponent
        let ext = url.pathExtension
        if !ext.isEmpty, relative.lowercased().hasSuffix("." + ext.lowercased()) {
            relative = String(relative.dropLast(ext.count + 1))
        }
        return relative
    }

    // MARK: - Minecraft asset objects (P0.2)

    /// Minecraft stores sounds as extensionless SHA-1-named objects under
    /// `assets/objects/<2-hex>/<hash>`; only `assets/indexes/*.json` maps
    /// them back to names like `minecraft/sounds/ambient/cave/cave1.ogg`.
    /// When both sides exist, every `.ogg`/`.oga` index entry whose object
    /// starts with the `OggS` magic becomes a loose-audio asset labeled
    /// with its original index name.
    private static func resolveMinecraftAssets(root: URL, into result: inout GameScanResult) {
        let manager = FileManager.default
        for base in [root, root.appending(path: "assets", directoryHint: .isDirectory)] {
            let indexes = base.appending(path: "indexes", directoryHint: .isDirectory)
            let objects = base.appending(path: "objects", directoryHint: .isDirectory)
            guard manager.fileExists(atPath: indexes.path),
                  manager.fileExists(atPath: objects.path) else { continue }
            var byHash: [String: (name: String, size: Int64)] = [:]
            guard let indexFiles = try? manager.contentsOfDirectory(
                at: indexes, includingPropertiesForKeys: [.fileSizeKey]) else { return }
            for indexFile in indexFiles.sorted(by: { $0.path < $1.path }) where indexFile.pathExtension.lowercased() == "json" {
                let values = try? indexFile.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                // A hostile or accidental huge "index" must not stall the scan.
                guard values?.isRegularFile == true, (values?.fileSize ?? 0) > 0, (values?.fileSize ?? 0) < 20_000_000 else { continue }
                guard let data = try? Data(contentsOf: indexFile),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let objectMap = json["objects"] as? [String: Any] else { continue }
                for (name, info) in objectMap {
                    let lower = name.lowercased()
                    guard lower.hasSuffix(".ogg") || lower.hasSuffix(".oga"),
                          let entry = info as? [String: Any],
                          let hash = entry["hash"] as? String, hash.count == 40,
                          byHash[hash] == nil else { continue }
                    let size = (entry["size"] as? Int).map(Int64.init) ?? 0
                    byHash[hash] = (name, size)
                }
            }
            guard !byHash.isEmpty else { return }
            for (hash, info) in byHash {
                let objectURL = objects
                    .appending(path: String(hash.prefix(2)), directoryHint: .isDirectory)
                    .appending(path: hash)
                let values = try? objectURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                // Sniff the OggS magic: the objects are extensionless, so the
                // container must confirm it is really Vorbis audio.
                guard hasMagic("OggS", at: objectURL) else { continue }
                var label = info.name.replacingOccurrences(of: "\\", with: "/")
                if let dot = label.lastIndex(of: "."), label.distance(from: dot, to: label.endIndex) <= 5 {
                    label = String(label[..<dot])
                }
                let asset = GameAudioAsset(
                    url: objectURL,
                    size: Int64(values?.fileSize ?? 0) > 0 ? Int64(values!.fileSize!) : info.size,
                    relativePath: label
                )
                result.assets[.looseAudio, default: []].append(asset)
            }
            return
        }
    }
}
