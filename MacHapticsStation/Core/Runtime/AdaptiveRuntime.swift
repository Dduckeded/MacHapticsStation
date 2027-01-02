import AppKit
import Foundation

// MARK: - Live adaptive pipeline
//
//   ProcessTap → RealtimeAnalyzer → HapticClassifier → HapticOutput
//
// AdaptiveEngine owns one AdaptiveRuntime while the user is playing.

enum AdaptiveRuntimeError: LocalizedError {
    case alreadyRunning
    case tapFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "Adaptive runtime is already running"
        case .tapFailed(let message):
            return message
        }
    }
}

/// Snapshot of the latest analyzed hop, used by the smoke-test CLI.
struct RuntimeObservation {
    var rms: Float
    var category: HapticCategory
    var flux: Float
    var centroidHz: Float
    var features: [Float]
}

final class AdaptiveRuntime: @unchecked Sendable {
    var targetPID: pid_t?
    var profileURL: URL?

    private let lock = NSLock()
    private let tap = ProcessTap()
    private let analyzer = RealtimeAnalyzer()
    private var classifier = HapticClassifier(profile: nil)
    private var output: HapticOutput?
    // Additive stem-separation layer (Core/AudioSeparation/). Feature-flagged
    // off by default; no-op unless StemSeparationSettings.enabled is true.
    private let stemSeparation = StemSeparationRuntime()
    private var running = false
    private var hopRemainder: [Float] = []
    private var latest = RuntimeObservation(
        rms: 0,
        category: .ambient,
        flux: 0,
        centroidHz: 0,
        features: [Float](repeating: 0, count: AudioFeatureSpec.dimension)
    )
    private var intervalRMSSum: Float = 0
    private var intervalRMSCount: Int = 0
    private var intervalRMSPeak: Float = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var latestObservation: RuntimeObservation {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// Peak linear RMS of tap chunks since the previous call.
    func consumeIntervalRMS() -> Float {
        lock.lock()
        defer { lock.unlock() }
        let value = intervalRMSCount > 0 ? intervalRMSPeak : latest.rms
        intervalRMSSum = 0
        intervalRMSCount = 0
        intervalRMSPeak = 0
        return value
    }

    func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            throw AdaptiveRuntimeError.alreadyRunning
        }
        lock.unlock()

        let profile = loadProfile()
        classifier = HapticClassifier(profile: profile)
        analyzer.reset()
        hopRemainder.removeAll(keepingCapacity: true)

        let rumble: RumbleOutput
        if FlydigiRumbleOutput.isPadConnected() {
            rumble = FlydigiRumbleOutput()
        } else {
            rumble = LogRumbleOutput()
        }
        output = HapticOutput(rumble: rumble)

        // Start the (optional) stem-separation layer before the tap so it is
        // ready for the first audio. Degrades to "off" on any failure.
        if let output {
            stemSeparation.start(sink: output)
        }

        tap.onAudio = { [weak self] samples in
            self?.handleAudio(samples)
        }

        do {
            if let pid = targetPID {
                do {
                    try tap.start(pid: pid)
                } catch {
                    // Game may not be a CoreAudio client yet — fall back to the default mix.
                    try tap.startDefault()
                }
            } else {
                try tap.startDefault()
            }
        } catch {
            tap.onAudio = nil
            stemSeparation.stop()
            output?.stop()
            output = nil
            throw AdaptiveRuntimeError.tapFailed(error.localizedDescription)
        }

        lock.lock()
        running = true
        lock.unlock()
    }

    func stop() {
        tap.onAudio = nil
        tap.stop()
        stemSeparation.stop()
        output?.stop()
        output = nil
        analyzer.reset()
        lock.lock()
        running = false
        hopRemainder.removeAll()
        lock.unlock()
    }

    // MARK: - Pipeline

    private func handleAudio(_ samples: [Float]) {
        // Feed the additive stem-separation layer first (async, non-blocking;
        // no-op when the feature flag is off).
        stemSeparation.push(samples)

        var sumSq: Float = 0
        for sample in samples {
            sumSq += sample * sample
        }
        let chunkRMS = samples.isEmpty ? 0 : sqrt(sumSq / Float(samples.count))

        hopRemainder.append(contentsOf: samples)
        let hop = AudioFeatureSpec.hopLength
        let dt = Double(hop) / AudioFeatureSpec.sampleRate

        while hopRemainder.count >= hop {
            let chunk = Array(hopRemainder.prefix(hop))
            hopRemainder.removeFirst(hop)
            let vectors = analyzer.push(chunk)
            for features in vectors {
                let category = classifier.classify(features)
                let gains = classifier.gains(for: category)
                let active = features[27] > 0.04
                output?.update(category: category, gains: gains, active: active, dt: dt)

                let centroidHz = exp2(features[25]) - 1
                lock.lock()
                latest = RuntimeObservation(
                    rms: chunkRMS,
                    category: category,
                    flux: features[24],
                    centroidHz: centroidHz,
                    features: features
                )
                intervalRMSSum += chunkRMS
                intervalRMSCount += 1
                intervalRMSPeak = max(intervalRMSPeak, chunkRMS)
                lock.unlock()
            }
        }
    }

    private func loadProfile() -> GameProfile? {
        let url: URL?
        if let profileURL {
            url = profileURL
        } else {
            url = Self.newestProfileURL()
        }
        guard let url, let data = try? Data(contentsOf: url) else { return nil }

        let iso = JSONDecoder()
        iso.dateDecodingStrategy = .iso8601
        if let profile = try? iso.decode(GameProfile.self, from: data) {
            return profile
        }
        let fallback = JSONDecoder()
        return try? fallback.decode(GameProfile.self, from: data)
    }

    static func newestProfileURL() -> URL? {
        let directory = GameProfile.profilesDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let jsons = files.filter { $0.pathExtension.lowercased() == "json" }
        return jsons.max { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return l < r
        }
    }
}

// MARK: - Frontmost / known game process

enum GameProcessFinder {
    /// Apps that are never treated as the haptic target.
    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.Safari",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.apple.dt.Xcode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode",
        "local.machaptics.station",
        "com.apple.loginwindow"
    ]

    private static let gameNameTokens: [String] = [
        "wine", "wine64", "wineserver", "crossover", "cxstart",
        "steam", "heroic", "whisky", "playcover", "game",
        "unity", "unreal", "epicgames"
    ]

    /// Frontmost game-like process if detectable; otherwise a running known
    /// game helper; otherwise nil (caller should tap the default device).
    static func detectTargetPID() -> pid_t? {
        if let front = NSWorkspace.shared.frontmostApplication,
           isGameLike(front),
           processIsAudioClient(front.processIdentifier) {
            return front.processIdentifier
        }

        for app in NSWorkspace.shared.runningApplications {
            guard isGameLike(app) else { continue }
            if processIsAudioClient(app.processIdentifier) {
                return app.processIdentifier
            }
        }
        return nil
    }

    private static func isGameLike(_ app: NSRunningApplication) -> Bool {
        if app.activationPolicy != .regular && app.activationPolicy != .accessory {
            return false
        }
        if let bundle = app.bundleIdentifier?.lowercased() {
            if ignoredBundleIDs.contains(bundle) { return false }
            if bundle.contains("game") || bundle.contains("steam") { return true }
        }
        let name = (app.localizedName ?? app.bundleIdentifier ?? "").lowercased()
        if ignoredBundleIDs.contains(app.bundleIdentifier ?? "") { return false }
        if gameNameTokens.contains(where: { name.contains($0) }) { return true }
        // A regular frontmost app that is not on the ignore list is treated
        // as the play target when it is already producing audio.
        return app.activationPolicy == .regular
            && app.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier
            && !isIgnored(app)
    }

    private static func isIgnored(_ app: NSRunningApplication) -> Bool {
        if let bundle = app.bundleIdentifier, ignoredBundleIDs.contains(bundle) {
            return true
        }
        let name = (app.localizedName ?? "").lowercased()
        let ignoredNames = ["finder", "safari", "terminal", "cursor", "xcode", "mac haptics station"]
        return ignoredNames.contains(where: { name.contains($0) })
    }

    private static func processIsAudioClient(_ pid: pid_t) -> Bool {
        (try? ProcessTap.processObjectID(for: pid)) != nil
    }
}
