import CoreML
import Foundation

// MARK: - NN backend slot: CoreML stem separator
//
// EXPECTED MODEL CONTRACT (for the future trained model):
//
//   File: Contents/Resources/AudioSeparation/stem-separator.mlmodelc
//         (compiled; the .mlpackage is converted at build time — see
//         Tools/convert-stem-model.py)
//   Size budget: ≤ 10 MB (quantized). The app bundle is already ~120 MB;
//   do not ship a multi-hundred-MB model.
//
//   Input  — "pcm": MLMultiArray float32, shape [2048]
//             48 kHz mono PCM chunk, range −1…1. The separator feeds fixed
//             2048-sample (≈ 42.7 ms) chunks in order; the model MUST be
//             causal/streaming (output depends only on current + past
//             chunks) or must accept internal zero-padding on the first
//             chunk. A Waveformer-style block-streaming model (MIT, ~10 ms
//             blocks, < 20 ms e2e — per the reference survey) fits this
//             contract after export.
//
//   Output — "stem_levels": MLMultiArray float32, shape [4]
//             Per-stem energy for the chunk, order
//             [vocals, drums, bass, other], each 0…1 (same dB convention as
//             StemEnergySample.levels).
//             Optional second output "stem_transients" [4] (0…1) may carry
//             per-stem onset strength; when absent, transients are 0.
//
//   License note: the model weights must be compatible with this app
//   (non-commercial CC BY-NC distribution that already bundles LGPL
//   ffmpeg). MIT/BSD/Apache-2.0 trained weights are preferred; the
//   reference survey’s candidates (Waveformer MIT, causal Conv-TasNet MIT,
//   GTCRN MIT) all qualify once retrained/exported.
//
// This class is fully implemented against that contract but ships DORMANT:
// `isAvailable` is false until a model is bundled, and the settings
// backend "auto" then starts using it with no other code changes.

final class CoreMLStemInference: AudioStemInference {
    let name = "coreml"
    /// True only when the bundled model loaded successfully.
    private(set) var isAvailable = false
    /// Chunk algorithmic latency (2048 samples) + a small scheduling margin.
    let latencyHint: TimeInterval = Double(CoreMLStemInference.chunkSamples) / AudioFeatureSpec.sampleRate + 0.005

    static let chunkSamples = 2048
    static let modelResourcePath = "AudioSeparation/stem-separator.mlmodelc"

    private let model: MLModel?
    private let stems: [AudioStem] = [.vocals, .drums, .bass, .other]

    init(bundle: Bundle = .main) {
        guard let url = bundle.url(forResource: "stem-separator", withExtension: "mlmodelc", subdirectory: "AudioSeparation") else {
            model = nil
            return
        }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            model = try MLModel(contentsOf: url, configuration: config)
            isAvailable = true
        } catch {
            fputs("[stem-separation] CoreML model load failed: \(error.localizedDescription)\n", stderr)
            model = nil
        }
    }

    func reset() {
        // A stateless-per-chunk contract: nothing to reset. Streaming models
        // converted with internal state handle continuity themselves.
    }

    func infer(_ chunk: [Float]) -> [StemEnergySample] {
        guard let model, chunk.count == Self.chunkSamples else { return [] }

        let inputArray: MLMultiArray
        do {
            inputArray = try MLMultiArray(shape: [Self.chunkSamples as NSNumber], dataType: .float32)
            for (index, sample) in chunk.enumerated() {
                inputArray[index] = NSNumber(value: sample)
            }
        } catch {
            return []
        }

        guard let prediction = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "pcm": inputArray,
        ])) else { return [] }

        let levelsArray = prediction.featureValue(for: "stem_levels")?.multiArrayValue
        let transientsArray = prediction.featureValue(for: "stem_transients")?.multiArrayValue

        var levels: [AudioStem: Float] = [:]
        var transients: [AudioStem: Float] = [:]
        for (index, stem) in stems.enumerated() {
            let level = levelsArray.map { min(1, max(0, $0[index].floatValue)) } ?? 0
            let transient = transientsArray.map { min(1, max(0, $0[index].floatValue)) } ?? 0
            levels[stem] = level
            transients[stem] = transient
        }

        // The model reports one sample per chunk; the separator's hop grid
        // (512 samples) interpolates by repeating — the mapper's envelopes
        // smooth this. A future streaming model can output per-hop values
        // by increasing the output shape; this decoder reads element 0 of
        // each hop-sized row when the output is 2-D. Kept simple: 1-D here.
        let hopCount = max(1, Self.chunkSamples / AudioFeatureSpec.hopLength)
        return (0..<hopCount).map { _ in
            StemEnergySample(levels: levels, transients: transients, usesModel: true)
        }
    }
}
