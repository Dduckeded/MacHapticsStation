import Combine
import Foundation

// MARK: - Enhanced engine profile build service
//
// Wraps the existing offline pipeline (Core/Profile: GameScanner,
// WwiseBankParser, FMODBankParser, FeatureTrainer) into an async service the
// settings page can drive, applying `EnhancedEnginePreferences` on top of it.
//
// All heavy work runs off the main actor (Task.detached). Progress and status
// text are published on the main actor, so SwiftUI can bind to them directly.

enum ProfileBuildError: LocalizedError {
    case alreadyRunning
    case noAudioAssets(scheme: UnpackScheme, path: String)
    case scanFailed(URL, Error)
    case writeFailed(URL, Error)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "已有分析任务正在进行"
        case .noAudioAssets(let scheme, let path):
            switch scheme {
            case .middlewareBanks:
                return "在“\(path)”中未找到 Wwise / FMOD 音效库文件"
            case .looseAudio:
                return "在“\(path)”中未找到散装音频文件"
            case .everything:
                return "在“\(path)”中未找到可分析的音频资源"
            }
        case .scanFailed(let url, let error):
            return "无法扫描“\(url.path)”：\(error.localizedDescription)"
        case .writeFailed(let url, let error):
            return "无法写入“\(url.path)”：\(error.localizedDescription)"
        }
    }
}

@MainActor
final class ProfileBuildService: ObservableObject, ProfileAnalyzing {
    /// Overall progress 0...1 (monotonically increasing while a build runs).
    @Published var progress: Double = 0
    /// Simplified-Chinese status line for the settings page.
    @Published var statusText: String = ""
    /// True while `buildProfile` is running.
    @Published private(set) var isBuilding = false

    private var task: Task<GameProfile, Error>?
    /// Guards against late progress hops from a finished/cancelled build.
    private var generation = 0

    init() {}

    /// Runs the offline analysis for `gameURL` with the given preferences,
    /// writes the result to `GameProfile.profileURL(gameID:)` and returns it.
    ///
    /// - Parameter displayName: optional override for the stored game name;
    ///   defaults to the bundle display name (or folder name).
    @discardableResult
    func buildProfile(
        for gameURL: URL,
        preferences: EnhancedEnginePreferences,
        displayName: String? = nil
    ) async throws -> GameProfile {
        guard !isBuilding else { throw ProfileBuildError.alreadyRunning }

        generation += 1
        let token = generation
        isBuilding = true
        progress = 0
        statusText = "正在扫描游戏文件…"

        let normalized = EnhancedEngineStore.normalized(preferences)
        let work = Task.detached(priority: .userInitiated) { [weak self] () throws -> GameProfile in
            try ProfileBuilder.build(
                gameURL: gameURL,
                preferences: normalized,
                displayName: displayName
            ) { fraction, text in
                // Worker thread → main actor. Progress hops are FIFO, but the
                // token keeps a straggler from an older build out of the UI.
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.report(fraction, text)
                }
            }
        }
        task = work

        do {
            let profile = try await work.value
            task = nil
            isBuilding = false
            report(1, "适配完成")
            return profile
        } catch {
            task = nil
            isBuilding = false
            if error is CancellationError {
                statusText = "分析已取消"
            } else {
                statusText = error.localizedDescription
            }
            throw error
        }
    }

    /// Cancels the running analysis (no-op when idle).
    func cancel() {
        task?.cancel()
    }

    private func report(_ fraction: Double, _ text: String) {
        progress = max(progress, min(1, max(0, fraction)))
        statusText = text
    }
}

// MARK: - Pure pipeline

/// Non-isolated implementation of the offline pipeline with the enhanced-engine
/// preferences applied. Kept free of actor isolation so it can run on any
/// background thread; every Core/Profile type is used read-only.
enum ProfileBuilder {
    /// Bank kinds parsed for event names, per unpack scheme.
    private static func bankKinds(for scheme: UnpackScheme) -> [GameAudioKind] {
        switch scheme {
        case .middlewareBanks, .everything: return [.wwiseBank, .fmodStrings, .fmodBank]
        case .looseAudio: return []
        }
    }

    /// Decodable audio kinds fed to the acoustic trainer, per unpack scheme.
    private static func trainingKinds(for scheme: UnpackScheme) -> [GameAudioKind] {
        switch scheme {
        case .middlewareBanks: return [.wwiseMedia]
        case .looseAudio: return [.looseAudio]
        case .everything: return [.looseAudio, .wwiseMedia]
        }
    }

    static func build(
        gameURL: URL,
        preferences: EnhancedEnginePreferences,
        displayName: String? = nil,
        report: (Double, String) -> Void
    ) throws -> GameProfile {
        try Task.checkCancellation()

        // 1. Scan -------------------------------------------------------------
        let scan: GameScanResult
        do {
            scan = try GameScanner.scan(gameURL)
        } catch {
            throw ProfileBuildError.scanFailed(gameURL, error)
        }

        let bankKinds = bankKinds(for: preferences.unpackScheme)
        let audioKinds = trainingKinds(for: preferences.unpackScheme)
        let bankAssets = bankKinds.flatMap { scan[$0] }
        let audioAssets = audioKinds.flatMap { scan[$0] }
        guard !bankAssets.isEmpty || !audioAssets.isEmpty else {
            throw ProfileBuildError.noAudioAssets(scheme: preferences.unpackScheme, path: gameURL.path)
        }
        report(0.08, "正在解析音效库…")

        // 2. Parse middleware banks ------------------------------------------
        var parsedNames: [BankSoundName] = []
        var seenNames: Set<String> = []
        for (index, asset) in bankAssets.enumerated() {
            try Task.checkCancellation()
            let isWwise = asset.url.pathExtension.lowercased() == "bnk"
            let names = (try? (isWwise ? WwiseBankParser.parse(asset.url) : FMODBankParser.parse(asset.url))) ?? []
            for entry in names where seenNames.insert(entry.name.lowercased()).inserted {
                parsedNames.append(entry)
            }
            // 0.10 → 0.45 across the bank list.
            report(0.10 + 0.35 * Double(index + 1) / Double(max(1, bankAssets.count)), "正在解析音效库…")
        }
        report(0.45, "正在分类音频事件…")

        // 3. Classify event names + audio file names -------------------------
        var categorizer = KeywordCategorizer(keywords: EnhancedEngineStore.mergedKeywords(preferences.customKeywords))
        for entry in parsedNames {
            categorizer.record(entry.name)
        }
        var trainingFiles: [AudioTrainingFile] = []
        trainingFiles.reserveCapacity(audioAssets.count)
        for asset in audioAssets {
            try Task.checkCancellation()
            let name = asset.url.deletingPathExtension().lastPathComponent
            let category = categorizer.record(name)
            trainingFiles.append(AudioTrainingFile(url: asset.url, category: category))
        }
        report(0.5, "正在分类音频事件…")

        // 4. Train acoustic prototypes ---------------------------------------
        var prototypes: [String: [[Float]]] = [:]
        // Resolve an ffmpeg binary for Ogg/FLAC/Wwise-Vorbis decode. Detection
        // only — analysis must not surprise-download; the engine install step
        // (AdaptiveEngine.install → FFmpegManager.ensureAvailable) owns
        // installing/updating ffmpeg. When no binary exists, Ogg/FLAC are
        // skipped as before and the final status notes it.
        let ffmpeg = FFmpegManager.bestAvailable()?.url
        var ffmpegDecoded: [String: Int] = [:]
        if preferences.trainAcousticPrototypes, preferences.maxPrototypesPerCategory > 0 {
            report(0.5, "正在训练声学原型…")
            let groups = trainingGroups(trainingFiles, includeAmbient: preferences.includeAmbient)
            let batches = groups.map { group in
                batches(for: group.files, limit: preferences.maxPrototypesPerCategory)
            }
            let total = max(1, batches.reduce(0) { $0 + $1.count })
            var done = 0
            for (group, chunks) in zip(groups, batches) {
                for chunk in chunks {
                    try Task.checkCancellation()
                    let result = try FeatureTrainer.train(chunk, ffmpeg: ffmpeg)
                    for (ext, count) in result.ffmpegDecodedFilesByExtension {
                        ffmpegDecoded[ext, default: 0] += count
                    }
                    let limit = preferences.maxPrototypesPerCategory
                    if let vectors = result.prototypes[group.category.rawValue], !vectors.isEmpty {
                        let existing = prototypes[group.category.rawValue] ?? []
                        prototypes[group.category.rawValue] = Array((existing + vectors).prefix(limit))
                    }
                    done += 1
                    // 0.52 → 0.92 across all batches.
                    report(0.52 + 0.40 * Double(done) / Double(total), "正在训练声学原型…")
                }
            }
        }

        // 5. Assemble + write -------------------------------------------------
        let gameName = displayName ?? Self.displayName(for: gameURL)
        let gameID = Self.slug(gameName)
        let keywords = categorizer.categoryKeywords
        var profile = GameProfile(
            gameID: gameID,
            gameName: gameName,
            createdAt: Date(),
            featureSpecVersion: AudioFeatureSpec.version,
            categoryKeywords: keywords,
            prototypes: prototypes,
            hapticGains: Dictionary(uniqueKeysWithValues: ProfileDefaults.gains.map { ($0.key.rawValue, $0.value) })
        )

        if !preferences.includeAmbient {
            profile.prototypes.removeValue(forKey: HapticCategory.ambient.rawValue)
            profile.categoryKeywords.removeValue(forKey: HapticCategory.ambient.rawValue)
        }
        if !preferences.trainAcousticPrototypes {
            profile.prototypes = [:]
        }

        report(0.95, "正在写入适配文件…")
        let output = GameProfile.profileURL(gameID: gameID)
        do {
            try FileManager.default.createDirectory(
                at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(profile).write(to: output, options: .atomic)
        } catch {
            throw ProfileBuildError.writeFailed(output, error)
        }
        // Final status notes ffmpeg usage: decoded Ogg/FLAC when a binary was
        // available, or the formats skipped when none was.
        let ffmpegOnlyExtensions = Set(["ogg", "oga", "flac", "wem"])
        let ffmpegCandidateCount = trainingFiles
            .filter { ffmpegOnlyExtensions.contains($0.url.pathExtension.lowercased()) }.count
        var finalStatus = "适配完成"
        if !ffmpegDecoded.isEmpty {
            let decoded = ffmpegDecoded.values.reduce(0, +)
            let formats = ffmpegDecoded.keys.sorted().map { ".\($0)" }.joined(separator: "、")
            finalStatus = "适配完成（ffmpeg 已解码 \(decoded) 个 \(formats) 文件）"
        } else if ffmpeg == nil, ffmpegCandidateCount > 0 {
            finalStatus = "适配完成（未检测到 ffmpeg，已跳过 \(ffmpegCandidateCount) 个 Ogg/FLAC/Wwise 音频）"
        }
        report(1, finalStatus)
        return profile
    }

    // MARK: - Helpers

    private struct TrainingGroup {
        let category: HapticCategory
        let files: [AudioTrainingFile]
    }

    /// `FeatureTrainer` keeps at most 200 prototypes per `train()` call. To
    /// honour larger `maxPrototypesPerCategory` values (aggressive = 400)
    /// without touching Core/Profile, the files are split into
    /// ceil(limit / 200) contiguous batches and the per-batch reservoirs are
    /// concatenated. Each batch still uses the trainer's deterministic
    /// reservoir sampling, so the extra vectors cover *more* files rather than
    /// duplicating the same ones.
    private static let trainerPrototypeLimit = 200

    static func batches(for files: [AudioTrainingFile], limit: Int) -> [[AudioTrainingFile]] {
        guard !files.isEmpty else { return [] }
        let needed = max(1, Int((Double(limit) / Double(trainerPrototypeLimit)).rounded(.up)))
        let count = min(needed, files.count)
        guard count > 1 else { return [files] }

        var result: [[AudioTrainingFile]] = []
        result.reserveCapacity(count)
        let size = files.count / count
        let remainder = files.count % count
        var start = 0
        for index in 0..<count {
            let length = size + (index < remainder ? 1 : 0)
            result.append(Array(files[start..<(start + length)]))
            start += length
        }
        return result
    }

    /// Groups training files by category, preserving first-seen order.
    private static func trainingGroups(_ files: [AudioTrainingFile], includeAmbient: Bool) -> [TrainingGroup] {
        var order: [HapticCategory] = []
        var byCategory: [HapticCategory: [AudioTrainingFile]] = [:]
        for file in files {
            if !includeAmbient, file.category == .ambient { continue }
            if byCategory[file.category] == nil { order.append(file.category) }
            byCategory[file.category, default: []].append(file)
        }
        return order.map { TrainingGroup(category: $0, files: byCategory[$0] ?? []) }
    }

    /// Bundle display name, else the `.app` / folder name.
    static func displayName(for gameURL: URL) -> String {
        if gameURL.pathExtension.lowercased() == "app",
           let bundle = Bundle(url: gameURL) {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = bundle.object(forInfoDictionaryKey: key) as? String,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return name
                }
            }
        }
        return gameURL.pathExtension.lowercased() == "app"
            ? gameURL.deletingPathExtension().lastPathComponent
            : gameURL.lastPathComponent
    }

    /// Same slug rules as Tools/build-profile.swift, so the launcher's
    /// profile lookup (GameLauncher/GameScanner) matches generated profiles.
    static func slug(_ name: String) -> String {
        let parts = name.lowercased().precomposedStringWithCanonicalMapping.unicodeScalars.split {
            !CharacterSet.alphanumerics.contains($0)
        }
        let slug = parts.map { String(String.UnicodeScalarView($0)) }.joined(separator: "-")
        return slug.isEmpty ? "game" : slug
    }
}

// MARK: - Keyword categorizer with user keywords
//
// Same matching rules as Core/Profile/SemanticCategorizer (longest keyword
// first, case-insensitive substring match over the normalized name) but with
// the caller's keyword table — ProfileDefaults overlaid with the user's
// customKeywords. Living here keeps SemanticCategorizer untouched.

struct KeywordCategorizer {
    private let rules: [(keyword: String, category: HapticCategory)]
    private let keywords: [HapticCategory: [String]]
    private var categories: [String: HapticCategory] = [:]
    private(set) var counts: [HapticCategory: Int] = [:]

    init(keywords: [HapticCategory: [String]]) {
        self.keywords = keywords
        let rules = HapticCategory.allCases.flatMap { category in
            (keywords[category] ?? []).map { ($0.lowercased(), category) }
        }
        // Stable sort preserves category/default order for equally long matches.
        self.rules = rules.sorted { $0.0.count > $1.0.count }
    }

    @discardableResult
    mutating func record(_ name: String) -> HapticCategory {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let category = categories[key] { return category }
        let category = rules.first { key.contains($0.keyword) }?.category ?? .other
        if !key.isEmpty {
            categories[key] = category
            counts[category, default: 0] += 1
        }
        return category
    }

    /// Keyword table for `GameProfile.categoryKeywords`: the effective rules
    /// followed by the game-specific names seen during this build.
    var categoryKeywords: [String: [String]] {
        var gameSpecific: [HapticCategory: [String]] = [:]
        for (name, category) in categories { gameSpecific[category, default: []].append(name) }
        return Dictionary(uniqueKeysWithValues: HapticCategory.allCases.map { category in
            let base = keywords[category] ?? []
            let existing = Set(base.map { $0.lowercased() })
            let names = (gameSpecific[category] ?? []).filter { !existing.contains($0) }.sorted()
            return (category.rawValue, base + names)
        })
    }
}
