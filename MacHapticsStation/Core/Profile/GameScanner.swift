import Foundation

enum GameAudioKind: String, CaseIterable {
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
        case "wav", "ogg", "mp3", "m4a", "caf", "aiff", "flac": self = .looseAudio
        default: return nil
        }
    }
}

struct GameAudioAsset {
    let url: URL
    let size: Int64
}

struct GameScanResult {
    fileprivate var assets: [GameAudioKind: [GameAudioAsset]] = [:]
    fileprivate(set) var winePrefixes: [URL] = []
    fileprivate(set) var unreadableEntries = 0

    subscript(kind: GameAudioKind) -> [GameAudioAsset] { assets[kind] ?? [] }
    var fileCount: Int { assets.values.reduce(0) { $0 + $1.count } }
}

enum GameScanner {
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

        let skipped = Set([".git", "frameworks", "__macosx"])
        var result = GameScanResult()
        if root.lastPathComponent.lowercased() == "drive_c" {
            result.winePrefixes.append(root.deletingLastPathComponent())
        }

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
                        guard depth < maxDepth, !skipped.contains(name) else { continue }
                        let children = try manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: Array(keys))
                        directories.append((children, depth + 1))
                    } else if values.isRegularFile == true, let kind = GameAudioKind(url: entry) {
                        let asset = GameAudioAsset(url: entry, size: Int64(values.fileSize ?? 0))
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
        return result
    }
}
