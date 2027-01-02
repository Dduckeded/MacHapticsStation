import Foundation

// MARK: - Streaming transport: PCM in → per-hop stem energy out
//
// Sits between the ProcessTap callback (arbitrary-size mono 48 kHz Float32
// chunks, delivered on the tap's queue) and an `AudioStemInference`
// backend. Responsibilities:
//
//   • Buffering to fixed inference chunks (default 2048 samples ≈ 42.7 ms —
//     matches CoreMLStemInference.chunkSamples; the spectral baseline is
//     chunk-size agnostic).
//   • Running inference OFF the tap queue on a dedicated serial background
//     queue (qos .userInteractive) so the audio callback never blocks.
//   • Anti-backlog policy: if inference falls behind (e.g. thermal
//     throttling) and more than `maxQueuedChunks` chunks are pending, the
//     OLDEST audio is dropped. Haptics must stay timely, not complete.
//   • Cancellation-safe stop(): a generation counter invalidates in-flight
//     work; stop() then synchronously drains the queue.
//
// Latency contribution: ≤ one chunk of buffering (42.7 ms) + inference
// time + queueing — inside the 80–100 ms end-to-end budget for the
// baseline (which usually drains faster than real time; see the harness
// --bench numbers).

final class StreamingStemSeparator: @unchecked Sendable {
    /// Called on the separator's background queue with ordered per-hop
    /// samples (512 samples ≈ 10.67 ms each). Keep it cheap.
    var onSamples: (([StemEnergySample]) -> Void)?

    let chunkSamples: Int
    /// Drop-oldest threshold: pending audio beyond this many chunks is
    /// discarded (anti-lag). 8 chunks ≈ 341 ms of slack.
    private let maxQueuedChunks = 8

    private let inference: AudioStemInference
    private let queue = DispatchQueue(label: "local.machaptics.station.stemsep", qos: .userInteractive)
    private let lock = NSLock()
    private var buffer: [Float] = []
    private var generation = 0
    private var running = false
    private var scheduled = false

    /// Cumulative diagnostics (read via snapshot).
    private var droppedChunks = 0
    private var processedChunks = 0
    private var totalInferenceSeconds: Double = 0

    init(inference: AudioStemInference, chunkSamples: Int = CoreMLStemInference.chunkSamples) {
        self.inference = inference
        self.chunkSamples = max(AudioFeatureSpec.hopLength, chunkSamples)
    }

    var backendName: String { inference.name }
    var isAvailable: Bool { inference.isAvailable }

    struct Diagnostics: Sendable {
        var backend: String
        var processedChunks: Int
        var droppedChunks: Int
        var averageInferenceMS: Double
        var latencyHint: TimeInterval
    }

    func diagnostics() -> Diagnostics {
        lock.lock()
        defer { lock.unlock() }
        let average = processedChunks > 0 ? totalInferenceSeconds / Double(processedChunks) * 1000 : 0
        return Diagnostics(
            backend: inference.name,
            processedChunks: processedChunks,
            droppedChunks: droppedChunks,
            averageInferenceMS: average,
            latencyHint: inference.latencyHint
        )
    }

    // MARK: - Lifecycle

    func start() {
        lock.lock()
        generation += 1
        buffer.removeAll(keepingCapacity: true)
        inference.reset()
        running = true
        scheduled = false
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        generation += 1
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
        // Drain anything already enqueued so callbacks can't fire after stop.
        queue.sync {}
    }

    // MARK: - Input

    /// Push arbitrary-size PCM (mono 48 kHz Float32). Non-blocking: copies
    /// into the buffer and schedules one processing pass on the queue.
    func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        buffer.append(contentsOf: samples)
        // Anti-backlog: drop whole oldest chunks beyond the threshold.
        let maxSamples = maxQueuedChunks * chunkSamples
        if buffer.count > maxSamples {
            let excess = buffer.count - maxSamples
            let drop = (excess / chunkSamples) * chunkSamples
            if drop > 0 {
                buffer.removeFirst(drop)
                droppedChunks += drop / chunkSamples
            }
        }
        let needsSchedule = !scheduled
        if needsSchedule { scheduled = true }
        let currentGeneration = generation
        lock.unlock()

        guard needsSchedule else { return }
        queue.async { [weak self] in
            self?.drain(generation: currentGeneration)
        }
    }

    // MARK: - Processing (separator queue only)

    private func drain(generation: Int) {
        while true {
            lock.lock()
            let stillRunning = running && generation == self.generation
            guard stillRunning, buffer.count >= chunkSamples else {
                scheduled = false
                lock.unlock()
                return
            }
            let chunk = Array(buffer.prefix(chunkSamples))
            buffer.removeFirst(chunkSamples)
            lock.unlock()

            let started = CFAbsoluteTimeGetCurrent()
            let samples = inference.infer(chunk)
            let elapsed = CFAbsoluteTimeGetCurrent() - started

            lock.lock()
            let stillValid = running && generation == self.generation
            if stillValid {
                processedChunks += 1
                totalInferenceSeconds += elapsed
            }
            lock.unlock()

            guard stillValid else { return }
            if !samples.isEmpty {
                onSamples?(samples)
            }
        }
    }
}
