import Foundation

// Offline harness for the stem-separation pipeline (Core/AudioSeparation/).
// No controller, no audio tap, no UI — pure CPU on files/synthetic input.
//
// Build & run:
//   cd /path/to/MacHapticsStation
//   xcrun swiftc -O --target arm64-apple-macosx14.2 \
//     Tools/test-stem-separation.swift \
//     MacHapticsStation/Core/AudioSeparation/*.swift \
//     MacHapticsStation/Core/Profile/ProfileTypes.swift \
//     -o /tmp/mhs-test-stem
//   /tmp/mhs-test-stem --synth          # synthetic mix sanity (PASS/FAIL)
//   /tmp/mhs-test-stem --bench         # per-chunk inference timing
//   /tmp/mhs-test-stem --wav file.wav   # per-stem summary for a 48 kHz WAV
//                                      # (convert with the bundled ffmpeg:
//                                      # ffmpeg-audio-minimal -i in.ogg -ar 48000 -ac 1 -c:a pcm_s16le out.wav)

@main
struct TestStemSeparation {
    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        let args = CommandLine.arguments
        if args.contains("--synth") {
            runSynth()
        } else if args.contains("--bench") {
            runBench()
        } else if args.contains("--calib") {
            runCalib()
        } else if args.contains("--pipeline") {
            runPipeline()
        } else if let index = args.firstIndex(of: "--wav"), index + 1 < args.count {
            runWav(path: args[index + 1])
        } else {
            fputs("usage: test-stem-separation --synth | --bench | --wav <file.wav>\n", stderr)
            exit(2)
        }
    }

    // MARK: - Helpers

    /// Collect stem samples synchronously from a PCM buffer using the
    /// baseline inference directly (deterministic, no queue).
    static func runThrough(_ pcm: [Float], inference: AudioStemInference = SpectralStemInference()) -> [StemEnergySample] {
        var all: [StemEnergySample] = []
        var carry: [Float] = []
        // Feed in IOProc-sized pieces (like the real tap) to exercise the
        // inference's internal buffering across odd chunk boundaries.
        var start = 0
        while start < pcm.count {
            let end = min(start + 743, pcm.count) // odd sizes on purpose
            carry.append(contentsOf: pcm[start..<end])
            if carry.count >= CoreMLStemInference.chunkSamples {
                let chunk = Array(carry.prefix(CoreMLStemInference.chunkSamples))
                carry.removeFirst(CoreMLStemInference.chunkSamples)
                all.append(contentsOf: inference.infer(chunk))
            }
            start = end
        }
        if !carry.isEmpty {
            all.append(contentsOf: inference.infer(carry))
        }
        return all
    }

    static func mean(_ values: [Float]) -> Float {
        values.isEmpty ? 0 : values.reduce(0, +) / Float(values.count)
    }

    static func peak(_ values: [Float]) -> Float {
        values.max() ?? 0
    }

    // MARK: - Synthetic mix sanity

    static func runSynth() {
        let sampleRate = Float(AudioFeatureSpec.sampleRate)
        func seconds(_ s: Float) -> Int { Int(s * sampleRate) }

        // Four 2-second segments, each dominated by one stem-like source:
        //   1. bass        : 60 Hz sine, steady
        //   2. vocals      : 300 Hz + 700 Hz + 1.2 kHz (formant-ish), steady
        //   3. drums       : white-noise bursts (60 ms, every 400 ms) — broadband transients
        //   4. other       : 6 kHz steady tone (high harmonic band)
        var pcm: [Float] = []
        var phase: Float = 0
        let inc: (Float) -> Float = { 2 * Float.pi * $0 / sampleRate }

        for _ in 0..<seconds(2) { // bass
            phase += inc(60)
            pcm.append(0.8 * sin(phase))
        }
        for _ in 0..<seconds(2) { // vocals
            phase += inc(300)
            let a = sin(phase)
            phase += inc(700)
            let b = 0.7 * sin(phase)
            phase += inc(1200)
            let c = 0.5 * sin(phase)
            pcm.append(0.35 * (a + b + c))
        }
        var drumsNoise: UInt32 = 12345 // xorshift for reproducibility
        for i in 0..<seconds(2) { // drums
            let t = Float(i % Int(0.4 * sampleRate)) / sampleRate
            if t < 0.06 {
                drumsNoise ^= drumsNoise << 13
                drumsNoise ^= drumsNoise >> 17
                drumsNoise ^= drumsNoise << 5
                pcm.append(0.7 * (Float(drumsNoise % 20001) / 10000 - 1))
            } else {
                pcm.append(0)
            }
        }
        for _ in 0..<seconds(2) { // other
            phase += inc(6000)
            pcm.append(0.6 * sin(phase))
        }

        let samples = runThrough(pcm)
        let perSegment = samples.count / 4
        print("synthetic mix: 8.0 s → \(samples.count) hop samples (expect ≈ \(Int(8.0 * sampleRate / Float(AudioFeatureSpec.hopLength))))")
        print()

        let names = ["bass-only (60 Hz sine)", "vocals-ish (300/700/1200 Hz)", "drums (noise bursts)", "other (6 kHz tone)"]
        var failures: [String] = []
        for (segment, name) in names.enumerated() {
            let slice = Array(samples[(segment * perSegment)..<((segment + 1) * perSegment)])
            // Skip the first 300 ms of each segment (median warm-up).
            let warm = Array(slice.dropFirst(Int(0.3 * sampleRate / Float(AudioFeatureSpec.hopLength))))
            let lines = AudioStem.allCases.map { stem in
                (stem, mean(warm.map { $0.levels[stem] ?? 0 }), peak(warm.map { $0.levels[stem] ?? 0 }))
            }
            print("segment \(segment + 1): \(name)")
            for (stem, meanLevel, peakLevel) in lines.sorted(by: { $0.1 > $1.1 }) {
                print(String(format: "    %-7s mean=%.3f peak=%.3f", (stem.rawValue as NSString).utf8String!, meanLevel, peakLevel))
            }
            let top = lines.max { $0.1 < $1.1 }!
            let expected: AudioStem = [.bass, .vocals, .drums, .other][segment]
            if top.0 != expected {
                failures.append("segment \(segment + 1): expected \(expected.rawValue) to dominate, got \(top.0.rawValue) (mean \(top.1))")
            }
        }

        // Drums transient check: bursts must produce clearly non-zero transients.
        let drumsSlice = Array(samples[(2 * perSegment)..<(3 * perSegment)])
        let transientPeak = peak(drumsSlice.map { $0.transients[.drums] ?? 0 })
        let transientMean = mean(drumsSlice.map { $0.transients[.drums] ?? 0 })
        print()
        print(String(format: "drums transient: peak=%.3f mean=%.3f", transientPeak, transientMean))
        if transientPeak < 0.3 {
            failures.append("drums transient peak \(transientPeak) < 0.3 — onset detection too weak")
        }

        // Bass-only segment must not trigger drums transients after the
        // initial onset has passed (skip the same 300 ms warm-up).
        let warmHops = Int(0.3 * sampleRate / Float(AudioFeatureSpec.hopLength))
        if CommandLine.arguments.contains("--debug-flux") {
            let slice = Array(samples[warmHops..<(perSegment + warmHops)])
            let transients = slice.map { $0.transients[.drums] ?? 0 }
            let drums = slice.map { $0.levels[.drums] ?? 0 }
            print("debug: first 60 hops of bass segment after warm-up (transient | drums level):")
            for i in 0..<min(60, transients.count) {
                print(String(format: "  hop %2d: t=%.3f d=%.3f", i, transients[i], drums[i]))
            }
            let sortedT = transients.sorted().reversed()
            print("debug: top-10 transients: \(sortedT.prefix(10).map { String(format: "%.3f", $0) }.joined(separator: ", "))")
        }
        // Bass-only segment must not trigger drums transients after the
        // initial onset has passed. Exclude the final 3 hops: the 1024-sample
        // STFT frame at the segment boundary already contains the next
        // segment's onset (a genuine transient), which is not bass leakage.
        let bassSlice = Array(samples[warmHops..<(perSegment - 3)])
        let bassTransients = bassSlice.map { $0.transients[.drums] ?? 0 }
        let bassTransientPeak = peak(bassTransients)
        if let maxIndex = bassTransients.firstIndex(of: bassTransientPeak) {
            print(String(format: "debug: bass-segment transient peak %.3f at hop %d of %d", bassTransientPeak, warmHops + maxIndex, perSegment))
        }
        print(String(format: "bass segment drums-transient peak=%.3f (should be low)", bassTransientPeak))
        if bassTransientPeak > 0.3 {
            failures.append("steady bass leaks into drums transients (peak \(bassTransientPeak))")
        }

        print()
        if failures.isEmpty {
            print("SYNTH TEST: PASS — per-stem outputs differ meaningfully")
        } else {
            print("SYNTH TEST: FAIL")
            for failure in failures { print("  ✗ \(failure)") }
            exit(1)
        }
    }

    // MARK: - Calibration

    /// Feeds a full-scale 220 Hz sine (true RMS = 0.707, expected level
    /// 0.915) and prints the measured level plus the powerToMS correction
    /// factor for SpectralStemInference.
    static func runCalib() {
        let sampleRate = Float(AudioFeatureSpec.sampleRate)
        let pcm = (0..<Int(2 * sampleRate)).map { i in
            sin(2 * Float.pi * 220 * Float(i) / sampleRate)
        }
        let samples = runThrough(pcm)
        let warm = Array(samples.dropFirst(Int(0.3 * sampleRate / Float(AudioFeatureSpec.hopLength))))
        let bass = peak(warm.map { $0.levels[.bass] ?? 0 })
        let rms = pow(10, (bass * 60 - 60) / 20)
        let expected: Float = 0.7071
        let factor = (expected / rms) * (expected / rms)
        print(String(format: "calib: full-scale 220 Hz sine → bass level %.3f (rms %.3f, expected %.3f)", bass, rms, expected))
        print(String(format: "  powerToMS correction factor: %.4f (multiply the constant by this)", factor))
    }

    // MARK: - Full pipeline (async runtime + mapper + sink)

    /// Drives StemSeparationRuntime exactly like AdaptiveRuntime does:
    /// start(sink:) → push() tap-sized chunks → stop(), with the feature
    /// flag enabled via a temp settings file. Prints the motor levels the
    /// haptic layer would emit per synthetic segment.
    static func runPipeline() {
        final class RecordingSink: StemHapticSink {
            var low: Float = 0
            var high: Float = 0
            var cleared = false
            func setStemLayer(low: Float, high: Float) {
                self.low = low
                self.high = high
            }
            func clearStemLayer() {
                cleared = true
                low = 0
                high = 0
            }
        }

        // Enabled settings in a temp store.
        let settingsURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mhs-stem-test-\(UUID().uuidString).json")
        var settings = StemSeparationSettings.default
        settings.enabled = true
        settings.backend = "spectral"
        let store = StemSeparationSettingsStore(fileURL: settingsURL)
        precondition(store.save(settings), "settings save failed")
        defer { try? FileManager.default.removeItem(at: settingsURL) }

        let runtime = StemSeparationRuntime(settingsStore: store)
        let sink = RecordingSink()
        runtime.start(sink: sink)
        precondition(runtime.activeBackend == "spectral-hpss", "backend = \(runtime.activeBackend ?? "nil")")

        // Same synthetic mix as --synth: bass / vocals / drums / other,
        // 2 s each.
        let sampleRate = Float(AudioFeatureSpec.sampleRate)
        var pcm: [Float] = []
        var phase: Float = 0
        for _ in 0..<Int(2 * sampleRate) {
            phase += 2 * Float.pi * 60 / sampleRate
            pcm.append(0.8 * sin(phase))
        }
        for _ in 0..<Int(2 * sampleRate) {
            phase += 2 * Float.pi * 300 / sampleRate
            let a = sin(phase)
            phase += 2 * Float.pi * 700 / sampleRate
            pcm.append(0.35 * (a + 0.7 * sin(phase)))
        }
        var noise: UInt32 = 999
        for i in 0..<Int(2 * sampleRate) {
            let t = Float(i % Int(0.4 * sampleRate)) / sampleRate
            if t < 0.06 {
                noise ^= noise << 13
                noise ^= noise >> 17
                noise ^= noise << 5
                pcm.append(0.7 * (Float(noise % 20001) / 10000 - 1))
            } else {
                pcm.append(0)
            }
        }
        for _ in 0..<Int(2 * sampleRate) {
            phase += 2 * Float.pi * 6000 / sampleRate
            pcm.append(0.6 * sin(phase))
        }

        // Push in ~10 ms tap-sized pieces with real-time pacing so the
        // background queue, drop policy and envelopes behave as live.
        let piece = Int(0.0107 * sampleRate)
        var start = 0
        let t0 = Date()
        while start < pcm.count {
            let end = min(start + piece, pcm.count)
            runtime.push(Array(pcm[start..<end]))
            start = end
            Thread.sleep(forTimeInterval: 0.0107)
        }
        // Let the queue drain.
        Thread.sleep(forTimeInterval: 0.2)
        let sinkLow = sink.low
        let sinkHigh = sink.high
        let diagnostics = runtime.diagnostics
        runtime.stop()
        let elapsed = Date().timeIntervalSince(t0)

        print(String(format: "pipeline: %.1f s audio in %.1f s wall (%.2f× real time)", Double(pcm.count) / Double(AudioFeatureSpec.sampleRate), elapsed, elapsed / (Double(pcm.count) / Double(AudioFeatureSpec.sampleRate))))
        if let diagnostics {
            print(String(format: "  backend=%@ chunks=%d dropped=%d avg-inference=%.3f ms latency-hint=%.1f ms",
                         diagnostics.backend, diagnostics.processedChunks, diagnostics.droppedChunks, diagnostics.averageInferenceMS, diagnostics.latencyHint * 1000))
        } else {
            print("  no diagnostics — runtime not running?")
        }
        print(String(format: "  final motor levels after 'other' segment: low=%.3f high=%.3f (other stem → balanced)", sinkLow, sinkHigh))
        print(String(format: "  sink cleared on stop: %@", sink.cleared ? "yes" : "no"))
        if sinkLow <= 0 || sinkHigh <= 0 {
            print("PIPELINE TEST: FAIL — sink never received motor levels")
            exit(1)
        }
        if !sink.cleared {
            print("PIPELINE TEST: FAIL — stop() did not clear the sink")
            exit(1)
        }
        print("PIPELINE TEST: PASS")
    }

    // MARK: - Benchmark

    static func runBench() {
        let inference = SpectralStemInference()
        let sampleRate = Float(AudioFeatureSpec.sampleRate)
        let pcm = (0..<Int(20 * sampleRate)).map { i in
            sin(2 * Float.pi * Float(i) * 220 / sampleRate) * 0.5
        }
        // Push in 20 ms pieces like a real tap, measure per-chunk infer cost.
        var chunkTimes: [Double] = []
        let piece = Int(0.02 * sampleRate)
        var start = 0
        let chunkSamples = CoreMLStemInference.chunkSamples
        var carry: [Float] = []
        while start < pcm.count {
            let end = min(start + piece, pcm.count)
            carry.append(contentsOf: pcm[start..<end])
            while carry.count >= chunkSamples {
                let chunk = Array(carry.prefix(chunkSamples))
                carry.removeFirst(chunkSamples)
                let before = CFAbsoluteTimeGetCurrent()
                let samples = inference.infer(chunk)
                let elapsed = CFAbsoluteTimeGetCurrent() - before
                if !samples.isEmpty { chunkTimes.append(elapsed) }
            }
            start = end
        }
        let audioSeconds = Double(pcm.count) / AudioFeatureSpec.sampleRate
        print(String(format: "benchmark: %.1f s audio, %d chunks of %d samples", audioSeconds, chunkTimes.count, chunkSamples))
        print(String(format: "  avg per-chunk inference: %.3f ms", (chunkTimes.reduce(0, +) / Double(max(chunkTimes.count, 1))) * 1000))
        let sorted = chunkTimes.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
        print(String(format: "  p95: %.3f ms   max: %.3f ms", p95 * 1000, (chunkTimes.max() ?? 0) * 1000))
        print(String(format: "  real-time factor: %.4f (must be < 1)", (chunkTimes.reduce(0, +)) / audioSeconds))
        print(String(format: "  algorithmic latency budget: %.1f ms (one STFT frame)", 1000 * Double(AudioFeatureSpec.frameLength) / AudioFeatureSpec.sampleRate))
    }

    // MARK: - WAV file

    static func runWav(path: String) {
        guard let data = FileManager.default.contents(atPath: path) else {
            fputs("cannot read \(path)\n", stderr)
            exit(1)
        }
        guard let pcm = decodeWav(data) else {
            fputs("unsupported WAV (need PCM s16le or f32le)\n", stderr)
            exit(1)
        }
        let samples = runThrough(pcm)
        let duration = Double(pcm.count) / AudioFeatureSpec.sampleRate
        print(String(format: "%@: %.1f s, %d hop samples", (path as NSString).lastPathComponent, duration, samples.count))
        for stem in AudioStem.allCases {
            let levels = samples.map { $0.levels[stem] ?? 0 }
            print(String(format: "  %-7s mean=%.3f peak=%.3f", (stem.rawValue as NSString).utf8String!, mean(levels), peak(levels)))
        }
        let transients = samples.map { $0.transients[.drums] ?? 0 }
        print(String(format: "  drums-transient mean=%.3f peak=%.3f", mean(transients), peak(transients)))

        // Time series (1 row per second) for eyeballing.
        print("  per-second stem levels (vocals/drums/bass/other):")
        let perSecond = max(1, Int(AudioFeatureSpec.sampleRate / Double(AudioFeatureSpec.hopLength)))
        for second in 0..<(samples.count / perSecond) {
            let slice = Array(samples[(second * perSecond)..<((second + 1) * perSecond)])
            let v = mean(slice.map { $0.levels[.vocals] ?? 0 })
            let d = mean(slice.map { $0.levels[.drums] ?? 0 })
            let b = mean(slice.map { $0.levels[.bass] ?? 0 })
            let o = mean(slice.map { $0.levels[.other] ?? 0 })
            print(String(format: "    t=%2ds  v=%.2f d=%.2f b=%.2f o=%.2f", second, v, d, b, o))
        }
    }

    /// Minimal WAV reader: PCM 16-bit or float32, mono/stereo, any rate
    /// (linear-resampled to 48 kHz mono).
    static func decodeWav(_ data: Data) -> [Float]? {
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard data.count > 44, data[0] == 0x52, data[1] == 0x49 else { return nil }
        var offset = 12
        var format: Int?, channels: Int?, rate: Int?, bits: Int?
        var pcmStart = -1, pcmLength = 0
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<offset + 4], encoding: .ascii) ?? ""
            let size = u32(offset + 4)
            if id == "fmt " {
                format = u16(offset + 8)
                channels = u16(offset + 10)
                rate = u32(offset + 12)
                bits = u16(offset + 22)
            } else if id == "data" {
                pcmStart = offset + 8
                pcmLength = min(size, data.count - pcmStart)
                break
            }
            offset += 8 + size + (size & 1)
        }
        guard let f = format, let c = channels, let r = rate, let b = bits, pcmStart >= 0 else { return nil }
        guard f == 1 || f == 3, b == 16 || b == 32 else { return nil }

        var mono: [Float] = []
        mono.reserveCapacity(pcmLength / (c * b / 8))
        var i = pcmStart
        let bytesPerFrame = c * b / 8
        while i + bytesPerFrame <= pcmStart + pcmLength {
            var sum: Float = 0
            for _ in 0..<c {
                if b == 16 {
                    let raw = Int16(bitPattern: UInt16(u16(i)))
                    sum += Float(raw) / 32768
                    i += 2
                } else {
                    var f32: Float = 0
                    withUnsafeMutableBytes(of: &f32) { dest in
                        dest.copyBytes(from: data[i..<i + 4])
                    }
                    sum += f32
                    i += 4
                }
            }
            mono.append(sum / Float(c))
        }

        // Linear resample to 48 kHz.
        let target = Float(AudioFeatureSpec.sampleRate)
        if Float(r) == target { return mono }
        let ratio = target / Float(r)
        var out: [Float] = []
        out.reserveCapacity(Int(Float(mono.count) * ratio))
        var position: Float = 0
        while Int(position) + 1 < mono.count {
            let index = Int(position)
            let frac = position - Float(index)
            out.append(mono[index] * (1 - frac) + mono[index + 1] * frac)
            position += 1 / ratio
        }
        return out
    }
}
