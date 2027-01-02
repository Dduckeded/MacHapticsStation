import Foundation

// MARK: - Stem separation lifecycle
//
// Owns the streaming separator + haptic mapper and ties them to the
// Enhanced Engine realtime session:
//   • `start(sink:)` is called by AdaptiveRuntime.start() (the realtime
//     session start point — AdaptiveEngine.start() → AdaptiveRuntime).
//   • `push(_:)` is called from AdaptiveRuntime.handleAudio on the tap
//     queue; it is a no-op unless the feature flag is on, and never blocks.
//   • `stop()` is called by AdaptiveRuntime.stop(); it drains the separator
//     queue and clears the sink's stem layer.
//
// The whole-mix classifier path (RealtimeAnalyzer → HapticClassifier →
// HapticOutput) is NOT touched: this layer only ADDS motor intensity via
// HapticOutput's stem layer (max-combined inside HapticOutput.update).
//
// Feature flag: StemSeparationSettings.enabled — default false. Stored at
// ~/Library/Application Support/MacHapticsStation/stem-separation.json.
// The future UI should expose: enabled, masterGain, per-stem gains,
// backend (auto/spectral/coreml), vocalSuppression.

final class StemSeparationRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private var separator: StreamingStemSeparator?
    private var mapper: StemHapticMapper?
    private weak var sink: StemHapticSink?
    private var settings = StemSeparationSettings.default
    private var running = false

    private let settingsStore: StemSeparationSettingsStore

    init(settingsStore: StemSeparationSettingsStore = StemSeparationSettingsStore()) {
        self.settingsStore = settingsStore
    }

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return settings.enabled
    }

    var activeBackend: String? {
        lock.lock()
        defer { lock.unlock() }
        return running ? separator?.backendName : nil
    }

    /// Latest diagnostics for the future UI (nil when not running).
    var diagnostics: StreamingStemSeparator.Diagnostics? {
        lock.lock()
        defer { lock.unlock() }
        return running ? separator?.diagnostics() : nil
    }

    // MARK: - Lifecycle

    /// Starts the layer if (and only if) the feature flag is enabled.
    /// Safe to call on every realtime-session start; failures degrade to
    /// “layer off”, never to a session error.
    func start(sink: StemHapticSink) {
        let loaded = settingsStore.load()
        lock.lock()
        settings = loaded
        lock.unlock()
        guard loaded.enabled else { return }

        let inference: AudioStemInference
        let coreML = CoreMLStemInference()
        switch loaded.resolvedBackend {
        case "coreml":
            inference = coreML.isAvailable ? coreML : SpectralStemInference()
        case "spectral":
            inference = SpectralStemInference()
        default: // "auto"
            inference = coreML.isAvailable ? coreML : SpectralStemInference()
        }

        let separator = StreamingStemSeparator(inference: inference)
        let mapper = StemHapticMapper(
            masterGain: Float(loaded.masterGain),
            stemGains: loaded.stemGains.reduce(into: [:]) { result, entry in
                if let stem = AudioStem(rawValue: entry.key) {
                    result[stem] = Float(entry.value)
                }
            },
            vocalSuppression: Float(loaded.vocalSuppression)
        )

        let hop = AudioFeatureSpec.hopLength
        let dt = Double(hop) / AudioFeatureSpec.sampleRate
        // Capture mapper and sink directly (no self access) so the closure
        // never races stop()'s property writes on the separator queue. The
        // strong sink reference is fine: stop() drops the separator, which
        // releases this closure.
        separator.onSamples = { samples in
            var latest: (low: Float, high: Float)?
            for sample in samples {
                latest = mapper.update(sample, dt: dt)
            }
            if let latest {
                sink.setStemLayer(low: latest.low, high: latest.high)
            }
        }

        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        self.sink = sink
        self.separator = separator
        self.mapper = mapper
        running = true
        lock.unlock()

        separator.start()
    }

    func stop() {
        lock.lock()
        let separator = self.separator
        let sink = self.sink
        let mapper = self.mapper
        self.separator = nil
        self.mapper = nil
        self.sink = nil
        running = false
        lock.unlock()
        // Drain the separator queue outside the runtime lock, then reset.
        separator?.stop()
        mapper?.reset()
        sink?.clearStemLayer()
    }

    // MARK: - Input (tap queue)

    /// Forward tap PCM. No-op (cheap early-out) when the layer is off.
    func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        let separator = running ? self.separator : nil
        lock.unlock()
        separator?.push(samples)
    }
}
