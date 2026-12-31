import Combine
import Foundation

// MARK: - Enhanced engine profile build service
//
// Wraps the existing offline pipeline (Core/Profile: GameScanner,
// WwiseBankParser, FMODBankParser, RMDPReader, FeatureTrainer) into an async
// service the settings page can drive, applying `EnhancedEnginePreferences`
// on top of it.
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
    /// Total bytes of Northlight `.rmdp` content a single build may extract
    /// (soundbanks + media) before it stops with what it has.
    private static let rmdpExtractionBudget: Int64 = 2_000_000_000

    /// Bank kinds parsed for event names, per unpack scheme.
    private static func bankKinds(for scheme: UnpackScheme) -> [GameAudioKind] {
        switch scheme {
        case .middlewareBanks, .everything: return [.wwiseBank, .fmodStrings, .fmodBank]
        case .looseAudio: return []
        }
    }

    /// Decodable audio kinds fed to the acoustic trainer, per unpack scheme
    /// (P0.3 scheme honesty): the middleware scheme trains every kind of
    /// middleware media it can actually reach — loose/extracted `.wem` and
    /// `.fsb` sample banks — instead of only loose `.wem`. `.pck`/`.fsb`
    /// assets were magic-verified by the scanner (AKPK/FSB5), so counting
    /// them here reflects what can genuinely be found.
    private static func trainingKinds(for scheme: UnpackScheme) -> [GameAudioKind] {
        switch scheme {
        case .middlewareBanks: return [.wwiseMedia, .fmodSamples]
        case .looseAudio: return [.looseAudio]
        case .everything: return [.looseAudio, .wwiseMedia, .fmodSamples]
        }
    }

    static func build(
        gameURL: URL,
        preferences: EnhancedEnginePreferences,
        displayName: String? = nil,
        report: (Double, String) -> Void
    ) throws -> GameProfile {
        try Task.checkCancellation()

        let gameName = displayName ?? Self.displayName(for: gameURL)
        let gameID = Self.slug(gameName)
        let keywords = EnhancedEngineStore.mergedKeywords(preferences.customKeywords)
        let cacheSalt = FeatureCache.salt(preferences: preferences, keywords: keywords)

        // 1. Scan (incremental — P1.6) ---------------------------------------
        let scan: GameScanResult
        if let cached = ScanCache.load(gameURL: gameURL, scheme: preferences.unpackScheme, gameID: gameID) {
            scan = cached
        } else {
            do {
                scan = try GameScanner.scan(gameURL)
            } catch {
                throw ProfileBuildError.scanFailed(gameURL, error)
            }
            ScanCache.store(scan, gameURL: gameURL, scheme: preferences.unpackScheme, gameID: gameID)
        }

        let bankKinds = bankKinds(for: preferences.unpackScheme)
        let audioKinds = trainingKinds(for: preferences.unpackScheme)
        var diagnostics = BuildDiagnostics()
        let session = ExtractionSession(budgetBytes: rmdpExtractionBudget)
        defer { session.finish() }

        // 2. Gather assets -----------------------------------------------------
        // Banks to parse for names: loose banks first (with their scan
        // relative paths as labels), then banks extracted from Northlight packs.
        var bankAssets: [(url: URL, label: String, cacheKey: String)] = []
        for kind in bankKinds {
            for asset in scan[kind] {
                bankAssets.append((asset.url, asset.relativePath, fileIdentity(asset, salt: cacheSalt)))
            }
        }
        var candidates: [TrainingCandidate] = []
        for kind in audioKinds {
            for asset in scan[kind] {
                candidates.append(TrainingCandidate.file(asset, salt: cacheSalt))
            }
        }

        // 3. Northlight packs (P1.1) ------------------------------------------
        // Control keeps every bank inside `.rmdp` packs; the `.bin` index is
        // parsed (never a magic scan of the multi-GB data) and only the
        // audio entries are pulled out. Unparseable pack variants are
        // counted warnings, not errors.
        if preferences.unpackScheme != .looseAudio, !scan.rmdpPacks.isEmpty {
            report(0.08, "正在解析 Northlight 资源包…")
            let packs = scan.rmdpPacks.sorted { fileSize(of: $0) < fileSize(of: $1) }
            for (index, pack) in packs.enumerated() {
                try Task.checkCancellation()
                let bin = pack.deletingPathExtension().appendingPathExtension("bin")
                do {
                    let entries = try RMDPReader.entries(binURL: bin)
                    let banks = entries.filter { $0.path.lowercased().hasSuffix(".bnk") && RMDPReader.isAudioEntry($0) }
                    let media = entries.filter { $0.path.lowercased().hasSuffix(".wem") && RMDPReader.isAudioEntry($0) }
                    guard !banks.isEmpty || !media.isEmpty else { continue }
                    // Banks are extracted eagerly (they feed name parsing and
                    // embedded-media extraction); media is extracted lazily
                    // per training candidate so cached files are never re-read.
                    if !banks.isEmpty {
                        let directory = session.packDirectory(for: pack)
                        let result = try RMDPReader.extract(banks, from: pack, to: directory, budgetBytes: session.budget)
                        session.spend(result.bytes)
                        diagnostics.rmdpBytesExtracted += result.bytes
                        for pair in result.extracted {
                            bankAssets.append((pair.url, label(of: pair.entry.path), rmdpIdentity(bin: bin, entry: pair.entry, salt: cacheSalt)))
                        }
                    }
                    for entry in media {
                        candidates.append(TrainingCandidate.packEntry(
                            pack: pack, bin: bin, entry: entry, salt: cacheSalt))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    diagnostics.rmdpPacksFailed += 1
                }
                report(0.08 + 0.02 * Double(index + 1) / Double(max(1, packs.count)), "正在解析 Northlight 资源包…")
            }
        }

        // 4. Found-asset guard ---------------------------------------------------
        // `.pck`/`.fsb` only count when the scanner verified their magic
        // (AKPK/FSB5); packs count when the scheme digs into middleware.
        let verifiedContainers = scan[.wwisePackage].count + scan[.fmodSamples].count
        let packAudioAvailable = preferences.unpackScheme != .looseAudio && !scan.rmdpPacks.isEmpty
        guard !bankAssets.isEmpty || !candidates.isEmpty || verifiedContainers > 0 || packAudioAvailable else {
            throw ProfileBuildError.noAudioAssets(scheme: preferences.unpackScheme, path: gameURL.path)
        }
        report(0.10, "正在解析音效库…")

        // 5. Parse middleware banks (names + embedded media, P1.4) ------------
        var categorizer = KeywordCategorizer(keywords: keywords)
        for (index, bank) in bankAssets.enumerated() {
            try Task.checkCancellation()
            let isWwise = bank.url.pathExtension.lowercased() == "bnk"
            do {
                let names = try isWwise ? WwiseBankParser.parse(bank.url) : FMODBankParser.parse(bank.url)
                for name in names { categorizer.record(name.name) }
            } catch {
                // Corrupt/encrypted banks surface in the final status (P0.4)
                // instead of failing silently.
                diagnostics.unreadableBanks += 1
            }
            if isWwise, preferences.trainAcousticPrototypes {
                for medium in WwiseBankParser.extractEmbeddedMedia(from: bank.url, to: session.mediaDirectory) {
                    candidates.append(TrainingCandidate.embeddedMedia(
                        medium, bankLabel: bank.label, bankCacheKey: bank.cacheKey))
                }
            }
            // 0.10 → 0.45 across the bank list.
            report(0.10 + 0.35 * Double(index + 1) / Double(max(1, bankAssets.count)), "正在解析音效库…")
        }
        report(0.45, "正在分类音频事件…")

        // 6. Classify event names + audio paths (P0.1) ---------------------------
        // Labels carry the path, not just the file stem, so `music/Snowy`
        // categorizes as music and FMOD `event:/Music/...` paths keep their
        // folder tokens.
        for index in candidates.indices {
            candidates[index].category = categorizer.record(candidates[index].pathLabel)
            let ext = candidates[index].fileExtension.lowercased()
            if ["ogg", "oga", "flac", "wem"].contains(ext) {
                diagnostics.ffmpegOnlyCandidates += 1
            }
        }
        report(0.5, "正在分类音频事件…")

        // 7. Train acoustic prototypes (cache + haptic-priority sampling) -------
        var prototypes: [String: [[Float]]] = [:]
        // Resolve an ffmpeg binary for Ogg/FLAC/Wwise-Vorbis decode. Detection
        // only — analysis must not surprise-download; the engine install step
        // (AdaptiveEngine.install → FFmpegManager.ensureAvailable) owns
        // installing/updating ffmpeg. When no binary exists, Ogg/FLAC are
        // skipped as before and the final status notes it.
        let ffmpeg = FFmpegManager.bestAvailable()?.url
        if preferences.trainAcousticPrototypes, preferences.maxPrototypesPerCategory > 0 {
            report(0.5, "正在训练声学原型…")
            var featureCache = FeatureCache(salt: cacheSalt, gameID: gameID)
            let limit = preferences.maxPrototypesPerCategory
            let groups = trainingGroups(candidates, includeAmbient: preferences.includeAmbient)
                .map { TrainingGroup(category: $0.category, files: prioritized($0.files, limit: limit)) }
            let total = max(1, groups.reduce(0) { $0 + $1.files.count })
            var done = 0
            var reservoirs: [HapticCategory: FeatureTrainer.PrototypeReservoir] = [:]
            for group in groups {
                for candidate in group.files {
                    try Task.checkCancellation()
                    let features: AudioFileFeatures
                    if let cached = featureCache.features(for: candidate.cacheKey) {
                        features = cached
                        diagnostics.cachedFiles += 1
                    } else {
                        guard let url = try session.materialize(candidate) else {
                            // Extraction budget exhausted or entry out of range.
                            diagnostics.extractionSkipped += 1
                            continue
                        }
                        features = try FeatureTrainer.features(inFile: url, ffmpeg: ffmpeg)
                        featureCache.store(features, for: candidate.cacheKey)
                    }
                    diagnostics.record(features, extension: candidate.fileExtension.lowercased())
                    if case .vectors = features.outcome, !features.vectors.isEmpty {
                        var reservoir = reservoirs[group.category] ?? FeatureTrainer.PrototypeReservoir(limit: limit)
                        for vector in features.vectors { reservoir.insert(vector) }
                        reservoirs[group.category] = reservoir
                    }
                    done += 1
                    // 0.52 → 0.92 across all candidates.
                    report(0.52 + 0.40 * Double(done) / Double(total), "正在训练声学原型…")
                }
            }
            for (category, reservoir) in reservoirs where !reservoir.vectors.isEmpty {
                prototypes[category.rawValue] = reservoir.vectors
            }
            featureCache.save()
        }

        // 8. Assemble + write ----------------------------------------------------
        let keywordTable = categorizer.categoryKeywords
        var profile = GameProfile(
            gameID: gameID,
            gameName: gameName,
            createdAt: Date(),
            featureSpecVersion: AudioFeatureSpec.version,
            categoryKeywords: keywordTable,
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
        report(1, diagnostics.finalStatus(
            ffmpegAvailable: ffmpeg != nil,
            foundAudio: categorizer.counts.values.reduce(0, +) > 0 || !candidates.isEmpty
        ))
        return profile
    }

    // MARK: - Training candidates

    /// One trainable audio file, carrying everything the pipeline needs: its
    /// on-disk or in-pack source, its path-aware label, and a stable cache key.
    private struct TrainingCandidate {
        enum Source {
            /// A file already on disk (scanned loose audio, or WEM media
            /// embedded in a parsed bank and extracted to the temp directory).
            case file(URL)
            /// A file inside a Northlight pack, extracted on demand.
            case packEntry(rmdp: URL, bin: URL, entry: RMDPPackEntry)
        }
        let source: Source
        /// Path-aware categorization label (P0.1), also used for cache identity.
        let pathLabel: String
        let fileSize: Int64
        let cacheKey: String
        var category: HapticCategory = .other

        var fileURL: URL? {
            switch source {
            case .file(let url): return url
            case .packEntry: return nil
            }
        }

        var fileExtension: String {
            switch source {
            case .file(let url): return FeatureTrainer.effectiveExtension(of: url)
            case .packEntry(_, _, let entry): return (entry.path as NSString).pathExtension
            }
        }

        private init(source: Source, pathLabel: String, fileSize: Int64, cacheKey: String) {
            self.source = source
            self.pathLabel = pathLabel
            self.fileSize = fileSize
            self.cacheKey = cacheKey
        }

        /// A scanned loose/embedded asset.
        static func file(_ asset: GameAudioAsset, salt: String) -> TrainingCandidate {
            TrainingCandidate(
                source: .file(asset.url),
                pathLabel: asset.relativePath,
                fileSize: asset.size,
                cacheKey: fileIdentity(asset, salt: salt)
            )
        }

        /// WEM media embedded in a parsed bank.
        static func embeddedMedia(
            _ medium: WwiseBankParser.EmbeddedMedia,
            bankLabel: String,
            bankCacheKey: String
        ) -> TrainingCandidate {
            let size = (try? medium.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            return TrainingCandidate(
                source: .file(medium.url),
                pathLabel: "\(bankLabel)/wem\(medium.id)",
                fileSize: size,
                cacheKey: "\(bankCacheKey)|media|\(medium.id)"
            )
        }

        /// A Wwise bank or media file inside a Northlight pack.
        static func packEntry(pack: URL, bin: URL, entry: RMDPPackEntry, salt: String) -> TrainingCandidate {
            TrainingCandidate(
                source: .packEntry(rmdp: pack, bin: bin, entry: entry),
                pathLabel: label(of: entry.path),
                fileSize: Int64(entry.size),
                cacheKey: rmdpIdentity(bin: bin, entry: entry, salt: salt)
            )
        }
    }

    private struct TrainingGroup {
        let category: HapticCategory
        let files: [TrainingCandidate]
    }

    // MARK: - Identity helpers (P1.6 cache keys)

    /// Stable identity for a file on disk: path + size + mtime, salted with
    /// the training-affecting preferences.
    private static func fileIdentity(_ asset: GameAudioAsset, salt: String) -> String {
        let modified = (try? asset.url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate)?.timeIntervalSince1970 ?? 0
        return FeatureCache.key(path: asset.url.path, size: asset.size, modified: modified, salt: salt)
    }

    /// Stable identity for a pack entry: the pack's `.bin` index + the
    /// entry's path and size (temp locations change between builds).
    private static func rmdpIdentity(bin: URL, entry: RMDPPackEntry, salt: String) -> String {
        FeatureCache.key(packIndex: bin.path, entryPath: entry.path, size: Int64(entry.size), salt: salt)
    }

    /// Categorization label for a package path: extension stripped,
    /// "/"-separated.
    private static func label(of path: String) -> String {
        let ns = path as NSString
        return ns.deletingPathExtension
    }

    // MARK: - Haptic-priority sampling (P0.5)

    /// When a category holds far more files than its prototype cap needs,
    /// keep the most haptic-relevant ones: short, sfx-like clips first;
    /// music/voice/dialogue and very large (long) clips last. Uniform
    /// reservoir sampling alone let long music/ambient tracks dominate.
    private static func prioritized(_ files: [TrainingCandidate], limit: Int) -> [TrainingCandidate] {
        let ranked = rank(files)
        let cap = max(64, limit * 4)
        return ranked.count > cap ? Array(ranked.prefix(cap)) : ranked
    }

    private static func rank(_ files: [TrainingCandidate]) -> [TrainingCandidate] {
        var ranked: [(score: Int, index: Int, file: TrainingCandidate)] = []
        ranked.reserveCapacity(files.count)
        for (index, file) in files.enumerated() {
            var score = 0
            let label = file.pathLabel.lowercased()
            if file.category == .music || file.category == .voice { score += 2 }
            if label.contains("music") || label.contains("bgm") || label.contains("theme")
                || label.contains("song") || label.contains("dialog") || label.contains("voice")
                || label.contains("speech") || label.contains("/vo/") {
                score += 2
            }
            switch file.fileSize {
            case 4_000_000...: score += 2          // minutes-long clips
            case 1_000_000..<4_000_000: score += 1
            case 1...262_143: score -= 1           // short sfx-like clips
            default: break
            }
            ranked.append((score, index, file))
        }
        ranked.sort { $0.score == $1.score ? $0.index < $1.index : $0.score < $1.score }
        return ranked.map(\.file)
    }

    /// Groups training files by category, preserving first-seen order.
    private static func trainingGroups(
        _ files: [TrainingCandidate], includeAmbient: Bool
    ) -> [TrainingGroup] {
        var order: [HapticCategory] = []
        var byCategory: [HapticCategory: [TrainingCandidate]] = [:]
        for file in files {
            if !includeAmbient, file.category == .ambient { continue }
            if byCategory[file.category] == nil { order.append(file.category) }
            byCategory[file.category, default: []].append(file)
        }
        return order.map { TrainingGroup(category: $0, files: byCategory[$0] ?? []) }
    }

    // MARK: - Extraction session (P1.1)

    /// Owns the temporary extraction directory, the pack-extraction byte
    /// budget and lazily materialized pack entries.
    private final class ExtractionSession {
        private let fileManager = FileManager.default
        private var budgetRemaining: Int64
        /// Per-pack subdirectory of the temp root, created on demand.
        private var packDirectories: [String: URL] = [:]
        private var readers: [String: RMDPReader.PackDataReader] = [:]
        private var materialized: [String: URL] = [:]
        private(set) lazy var mediaDirectory: URL = {
            let url = workDirectory.appending(path: "bank-media", directoryHint: .isDirectory)
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }()
        let workDirectory: URL

        init(budgetBytes: Int64) {
            budgetRemaining = budgetBytes
            workDirectory = FileManager.default.temporaryDirectory
                .appending(path: "mhs-analysis-\(UUID().uuidString)", directoryHint: .isDirectory)
            try? fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        }

        var budget: Int64 { budgetRemaining }

        func spend(_ bytes: Int64) { budgetRemaining -= bytes }

        func packDirectory(for pack: URL) -> URL {
            let key = pack.lastPathComponent
            if let cached = packDirectories[key] { return cached }
            let url = workDirectory
                .appending(path: "packs", directoryHint: .isDirectory)
                .appending(path: key, directoryHint: .isDirectory)
            packDirectories[key] = url
            return url
        }

        /// Returns the candidate's file on disk, extracting pack entries on
        /// demand within the remaining budget. Nil when the budget is
        /// exhausted or the entry cannot be read (counted upstream).
        func materialize(_ candidate: TrainingCandidate) throws -> URL? {
            if let url = candidate.fileURL { return url }
            guard case .packEntry(let rmdp, let bin, let entry) = candidate.source else { return nil }
            if let cached = materialized[candidate.cacheKey] { return cached }
            let size = Int64(entry.size)
            guard size > 0, budgetRemaining >= size else { return nil }
            let readerKey = bin.path
            let reader: RMDPReader.PackDataReader
            if let cached = readers[readerKey] {
                reader = cached
            } else {
                reader = try RMDPReader.PackDataReader(rmdpURL: rmdp)
                readers[readerKey] = reader
            }
            guard let data = reader.read(entry) else { return nil }
            let directory = packDirectory(for: rmdp)
            let destination = RMDPReader.destination(for: entry.path, under: directory)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            materialized[candidate.cacheKey] = destination
            budgetRemaining -= size
            return destination
        }

        /// Removes the temporary extraction directory (never fails a build).
        func finish() {
            readers.removeAll()
            try? fileManager.removeItem(at: workDirectory)
        }
    }

    // MARK: - Diagnostics (P0.4)

    /// Everything the final builder status reports: unreadable banks,
    /// skipped/undecodable files, unsupported extensions, pack failures.
    private struct BuildDiagnostics {
        var unreadableBanks = 0
        var rmdpPacksFailed = 0
        var rmdpBytesExtracted: Int64 = 0
        var extractionSkipped = 0
        var unsupportedByExtension: [String: Int] = [:]
        var ffmpegSkippedByExtension: [String: Int] = [:]
        var ffmpegDecodedByExtension: [String: Int] = [:]
        var decodeFailures = 0
        var filesWithoutUsableFrames = 0
        var trainedFiles = 0
        var cachedFiles = 0
        var ffmpegOnlyCandidates = 0

        mutating func record(_ features: AudioFileFeatures, extension ext: String) {
            switch features.outcome {
            case .vectors:
                trainedFiles += 1
                if ["ogg", "oga", "flac", "wem"].contains(ext) {
                    ffmpegDecodedByExtension[ext, default: 0] += 1
                }
            case .unsupportedExtension(let unsupported):
                unsupportedByExtension[unsupported, default: 0] += 1
            case .ffmpegSkipped(let unsupported):
                ffmpegSkippedByExtension[unsupported, default: 0] += 1
            case .decodeFailed:
                decodeFailures += 1
            case .noUsableFrames:
                filesWithoutUsableFrames += 1
            }
        }

        /// The final Simplified-Chinese status line (P0.4): success plus the
        /// honest caveats — what was decoded, what was skipped and why.
        func finalStatus(ffmpegAvailable: Bool, foundAudio: Bool) -> String {
            var notes: [String] = []
            if !foundAudio {
                notes.append("未找到可训练的音频内容")
            } else {
                let decoded = ffmpegDecodedByExtension.values.reduce(0, +)
                if decoded > 0 {
                    let formats = ffmpegDecodedByExtension.keys.sorted().map { ".\($0)" }.joined(separator: "、")
                    notes.append("ffmpeg 已解码 \(decoded) 个 \(formats) 文件")
                } else if !ffmpegAvailable, ffmpegOnlyCandidates > 0 {
                    notes.append("未检测到 ffmpeg，已跳过 \(ffmpegOnlyCandidates) 个 Ogg/FLAC/Wwise 音频")
                }
                let skipped = ffmpegSkippedByExtension.values.reduce(0, +)
                if skipped > 0 {
                    let formats = ffmpegSkippedByExtension.keys.sorted().map { ".\($0)" }.joined(separator: "、")
                    notes.append("\(skipped) 个 \(formats) 无法解码已跳过")
                }
                let unsupported = unsupportedByExtension.values.reduce(0, +)
                if unsupported > 0 {
                    let formats = unsupportedByExtension.keys.sorted().map { ".\($0)" }.joined(separator: "、")
                    notes.append("\(unsupported) 个 \(formats) 格式不支持已跳过")
                }
                if cachedFiles > 0 { notes.append("复用 \(cachedFiles) 个文件缓存") }
            }
            if unreadableBanks > 0 { notes.append("\(unreadableBanks) 个音效库解析失败") }
            if rmdpPacksFailed > 0 { notes.append("\(rmdpPacksFailed) 个 Northlight 资源包无法解析") }
            return notes.isEmpty ? "适配完成" : "适配完成（\(notes.joined(separator: "，"))）"
        }
    }

    // MARK: - Names

    /// File size in bytes (0 when unreadable).
    private static func fileSize(of url: URL) -> Int64 {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Int64(size)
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
