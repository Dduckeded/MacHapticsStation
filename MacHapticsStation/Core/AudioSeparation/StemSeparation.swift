import Foundation

// MARK: - Real-time stem separation (分轨) for finer haptics
//
// DESIGN — written up front so the constraints are reviewable in-code.
//
// Reference (user-provided, 2027-01-02):
//   https://rosy-otter-rp2quk.pages.grok.bot/ — “游戏实时音频震动：低延迟分轨方案调研”
//   A survey of open-source source-separation models and audio-to-haptics
//   projects for exactly this use case (game audio → controller vibration).
//   Its verified findings:
//     • No ready-made open model does “low latency + game-SFX stems”.
//       Offline 3-stem models (BandIt / MRX / CDX23 / TIGER-DnR, all trained
//       on the DnR speech/music/sfx dataset) infer 6–12 s chunks — seconds
//       of latency. Separatit (real-time music stem app, Apple Silicon)
//       still has 337–577 ms engine latency. Neither fits haptics.
//     • The only verified causal-streaming open model with weights is
//       Waveformer (MIT, ~10 ms per block, < 20 ms end-to-end, CPU-viable),
//       but its pretrained targets are 41 FSDKaggle2018 environmental-sound
//       classes — not music/SFX/voice stems. Using it for stems requires
//       retraining on game audio (targets = SFX, interference = music+voice).
//     • Recommended pragmatic path: causal DSP now (HPSS + multiband
//       spectral-flux onset detection, à la Moonlight Audio Haptics SDK /
//       Haptic Buddy), causal NN later.
//
// This module implements exactly that recommendation:
//
//   1. `AudioStemInference` — a clearly-separated model-inference protocol.
//      Two implementations ship:
//        • `SpectralStemInference` (BASELINE, ships enabled): causal
//          streaming HPSS-style DSP separator. STFT (1024/512 @ 48 kHz, same
//          constants as RealtimeAnalyzer), per-bin time-median (harmonic)
//          vs frequency-median (percussive) decomposition with Wiener-like
//          masks, then band mapping to 4 stems (vocals / drums / bass /
//          other). No weights, pure vDSP. This is the “spectral band
//          splitting stand-in” the task allows — it implements the same
//          protocol a real NN would.
//        • `CoreMLStemInference` (NN SLOT, ships dormant): loads a converted
//          CoreML model from Contents/Resources/AudioSeparation/ when one
//          is bundled. The expected model I/O contract is documented on the
//          class. `Tools/convert-stem-model.py` is the build-time conversion
//      Selection is by settings (`backend: auto|spectral|coreml`); `auto`
//      uses CoreML only when a bundled model is present and loads.
//
//   2. `StreamingStemSeparator` — transport: accepts arbitrary-size PCM
//      chunks (the ProcessTap delivers mono 48 kHz Float32 in IOProc-sized
//      pieces), batches into fixed chunks (default 2048 samples ≈ 42.7 ms),
//      runs inference on a background serial queue, applies an anti-backlog
//      drop policy, and emits a per-hop (10.67 ms) per-stem energy time
//      series. Cancellation-safe: stop() drains the queue.
//
//   3. `StemHapticMapper` — per-stem → motor mapping (documented table in
//      the class). Drums → sharp impacts, bass → sustained grip, vocals →
//      suppressed, other → balanced. Per-stem attack/release envelopes.
//
//   4. `StemSeparationRuntime` — lifecycle + feature flag. Off by default
//      (StemSeparationSettings.enabled = false) so the existing whole-mix
//      classifier pipeline is untouched until the user opts in.
//
// LATENCY BUDGET (target < 80–100 ms end-to-end added by separation):
//   • Baseline spectral separator: algorithmic latency = one STFT frame
//     (1024/48000 ≈ 21.3 ms; energy is emitted when a frame completes and
//     is attributed to the frame). The time-median uses only PAST frames
//     (causal), so it adds discrimination lag (~170 ms for a sound to be
//     fully classified “harmonic”) but no additional algorithmic latency;
//     transient (drums) response is immediate. Measured per-hop inference
//     cost on this machine: see Tools/test-stem-separation.swift --bench
//     (sub-millisecond; numbers printed by the harness).
//   • CoreML path (future model): chunk 2048 samples (42.7 ms) + inference
//     time + ≤ 1 chunk queueing ⇒ ~50–90 ms, inside budget for a small
//     model. A Waveformer-style truly-streaming model would be 10–20 ms.
//   • Motor update cadence: the mapper output is applied by HapticOutput on
//     its existing per-hop tick (≤ 10.7 ms additional).
//
// MODEL SIZE: no model ships. The baseline is code-only (~0 B). The CoreML
// slot is sized for a small quantized model (≤ 10 MB budget; the app bundle
// is already ~120 MB and the task forbids a multi-hundred-MB model).
//
// WHAT REMAINS TO SLOT IN THE REAL MODEL:
//   • Train (or fine-tune) a causal streaming separator on game audio —
//     Waveformer (MIT) skeleton, targets = SFX vs music+voice, or a causal
//     Conv-TasNet trained on DnR. Use BandIt/TIGER-DnR offline to generate
//     reference stems for evaluation (per the reference’s phased plan).
//   • Export to CoreML per Tools/convert-stem-model.py (coremltools; not
//     installed on this machine at implementation time — noted there).
//   • Bundle as Contents/Resources/AudioSeparation/stem-separator.mlmodelc
//     and flip settings.backend to auto/coreml. No other code changes.

// MARK: - Stems

/// The four standard music-separation stems. The haptic mapping treats
/// “drums” as broadband transients (also catches gunshots/impacts) and
/// “bass” as sustained low frequency.
enum AudioStem: String, Codable, CaseIterable, Identifiable, Sendable {
    case vocals
    case drums
    case bass
    case other

    var id: String { rawValue }
}

// MARK: - Per-hop stem energy

/// Energy snapshot for one hop (512 samples ≈ 10.67 ms) of audio.
/// All values are 0...1 using the app-wide dB convention
/// (clamp((20·log10(rms)+60)/60)) so they line up with feature dim 27.
struct StemEnergySample: Sendable {
    /// Point-in-time per-stem loudness (RMS-derived).
    var levels: [AudioStem: Float]
    /// Per-stem transient (onset) strength for the hop — percussive flux.
    /// Currently only `drums` carries a value; other stems are 0.
    var transients: [AudioStem: Float]
    /// True when the sample came from the NN backend.
    var usesModel: Bool
}

// MARK: - Inference protocol

/// Model-inference seam for stem separation.
///
/// Implementations may be stateful (streaming); `reset()` returns them to
/// their initial state. All methods are called on the separator's single
/// background queue, so implementations need no internal locking.
///
/// Input is mono 48 kHz Float32 PCM (the ProcessTap format — see
/// Core/Runtime/ProcessTap.swift, which downmixes the HAL tap to exactly
/// this). Output is one `StemEnergySample` per 512-sample hop contained in
/// the chunk, in order.
protocol AudioStemInference: AnyObject {
    /// Human-readable backend name for logs/diagnostics.
    var name: String { get }
    /// Whether the backend is ready (model loaded for NN backends).
    var isAvailable: Bool { get }
    /// Estimated algorithmic latency in seconds (for diagnostics).
    var latencyHint: TimeInterval { get }
    func reset()
    /// Process one contiguous PCM chunk (length ≥ 1, arbitrary; the
    /// separator batches to ~2048 samples before calling).
    func infer(_ chunk: [Float]) -> [StemEnergySample]
}

// MARK: - Settings (feature flag)

/// Persisted settings for the stem-separation layer.
/// Stored at ~/Library/Application Support/MacHapticsStation/stem-separation.json.
/// The future UI (Enhanced settings page) should expose:
///   enabled, masterGain, per-stem gains, backend, vocalSuppression.
struct StemSeparationSettings: Codable, Equatable {
    /// Feature flag. OFF by default — the whole-mix classifier pipeline
    /// keeps working unchanged until this is enabled.
    var enabled = false
    /// Overall multiplier for the stem layer (0...2).
    var masterGain = 1.0
    /// Per-stem multipliers (0...2). Defaults: all 1.0.
    var stemGains: [String: Double] = [
        AudioStem.vocals.rawValue: 1.0,
        AudioStem.drums.rawValue: 1.0,
        AudioStem.bass.rawValue: 1.0,
        AudioStem.other.rawValue: 1.0,
    ]
    /// "auto" (CoreML when bundled, else spectral), "spectral", "coreml".
    var backend = "auto"
    /// Extra attenuation of the vocals stem before mapping (0...1).
    /// 0 = fully suppress vocals-driven vibration (recommended default).
    var vocalSuppression = 0.85

    static let `default` = StemSeparationSettings()

    var resolvedBackend: String {
        backend.isEmpty ? "auto" : backend
    }
}

/// Load/save for StemSeparationSettings, mirroring EnhancedEngineStore.
/// Missing/corrupt file → defaults (feature off).
final class StemSeparationSettingsStore {
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = support
                .appendingPathComponent("MacHapticsStation", isDirectory: true)
                .appendingPathComponent("stem-separation.json", isDirectory: false)
        }
    }

    func load() -> StemSeparationSettings {
        guard let data = try? Data(contentsOf: fileURL),
              let settings = try? JSONDecoder().decode(StemSeparationSettings.self, from: data)
        else { return .default }
        return settings
    }

    @discardableResult
    func save(_ settings: StemSeparationSettings) -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(settings)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
