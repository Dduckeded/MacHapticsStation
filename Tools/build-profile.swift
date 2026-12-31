import Darwin
import Foundation

@main
enum BuildProfile {
    private static let usage = "Usage: build-profile <path-to-game> [--name \"Game Name\"]"

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--help"] || args == ["-h"] {
            print(usage)
            return
        }
        do {
            guard let path = args.first, !path.isEmpty, !path.hasPrefix("--"),
                  args.count == 1 || (args.count == 3 && args[1] == "--name" &&
                    !args[2].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else {
                throw BuildError(message: usage)
            }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            try build(gameURL: url, displayName: args.count == 3 ? args[2] : nil)
        } catch {
            FileHandle.standardError.write(Data("build-profile: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func build(gameURL: URL, displayName: String?) throws {
        let scan: GameScanResult
        do {
            scan = try GameScanner.scan(gameURL)
        } catch {
            throw BuildError(message: "Cannot scan '\(gameURL.path)': \(error.localizedDescription)")
        }
        guard scan.fileCount > 0 else {
            let skipped = scan.unreadableEntries == 0 ? "" : " (\(scan.unreadableEntries) unreadable entries)"
            throw BuildError(message: "No supported audio assets found in '\(gameURL.path)'\(skipped).")
        }

        var parsedNames = Set<BankSoundName>()
        var unreadableBanks = 0
        for kind in [GameAudioKind.wwiseBank, .fmodStrings, .fmodBank] {
            for asset in scan[kind] {
                do {
                    parsedNames.formUnion(try kind == .wwiseBank
                        ? WwiseBankParser.parse(asset.url)
                        : FMODBankParser.parse(asset.url))
                } catch {
                    unreadableBanks += 1
                }
            }
        }

        var semantics = SemanticCategorizer()
        for entry in parsedNames { semantics.record(entry.name) }
        var trainingFiles: [AudioTrainingFile] = []
        for asset in scan[.looseAudio] + scan[.wwiseMedia] {
            // Path-aware label (P0.1): the file's path relative to the scan
            // root, so `music/Snowy` keeps its `music` token.
            let category = semantics.record(asset.relativePath)
            trainingFiles.append(AudioTrainingFile(url: asset.url, category: category))
        }
        let training = try FeatureTrainer.train(trainingFiles)

        let folderName = gameURL.pathExtension.lowercased() == "app"
            ? gameURL.deletingPathExtension().lastPathComponent : gameURL.lastPathComponent
        let gameID = slug(folderName)
        let profile = GameProfile(
            gameID: gameID,
            gameName: displayName ?? folderName,
            createdAt: Date(),
            featureSpecVersion: AudioFeatureSpec.version,
            categoryKeywords: semantics.categoryKeywords,
            prototypes: training.prototypes,
            hapticGains: Dictionary(uniqueKeysWithValues: ProfileDefaults.gains.map { ($0.key.rawValue, $0.value) })
        )
        let output = GameProfile.profileURL(gameID: gameID)
        do {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(profile).write(to: output, options: .atomic)
        } catch {
            throw BuildError(message: "Cannot write '\(output.path)': \(error.localizedDescription)")
        }

        print("Game: \(profile.gameName) (\(profile.gameID))")
        print("Audio assets: \(scan.fileCount)")
        for kind in GameAudioKind.allCases {
            print("  \(kind.rawValue): \(scan[kind].count)")
        }
        if !scan.rmdpPacks.isEmpty { print("Northlight packs detected: \(scan.rmdpPacks.count)") }
        if !scan.winePrefixes.isEmpty { print("Wine prefixes detected: \(scan.winePrefixes.count)") }
        if scan.unreadableEntries > 0 { print("Unreadable scan entries: \(scan.unreadableEntries)") }
        if unreadableBanks > 0 { print("Unreadable banks: \(unreadableBanks)") }
        print("Bank names extracted: \(parsedNames.count)")
        print("Categories (distinct names / prototypes):")
        for category in HapticCategory.allCases {
            print("  \(category.rawValue): \(semantics.counts[category, default: 0]) / \(training.prototypes[category.rawValue]?.count ?? 0)")
        }
        print("Audio files decoded: \(training.decodedFiles)")
        print("Decoded files without usable frames: \(training.filesWithoutUsableFrames)")
        print("Audio decode failures: \(training.failedFiles)")
        let skipped = training.unsupportedFilesByExtension.sorted(by: { $0.key < $1.key })
        let details = skipped.map { ".\($0.key): \($0.value)" }.joined(separator: ", ")
        print("Unsupported audio files skipped: \(skipped.reduce(0) { $0 + $1.value })" +
              (details.isEmpty ? "" : " (\(details))"))
        print("Profile: \(output.path)")
    }

    private static func slug(_ name: String) -> String {
        let parts = name.lowercased().precomposedStringWithCanonicalMapping.unicodeScalars.split {
            !CharacterSet.alphanumerics.contains($0)
        }
        let slug = parts.map { String(String.UnicodeScalarView($0)) }.joined(separator: "-")
        return slug.isEmpty ? "game" : slug
    }

    private struct BuildError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
