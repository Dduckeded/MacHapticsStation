import Accelerate
import Foundation

// MARK: - Baseline separator: causal streaming HPSS-style spectral split
//
// This is the shippable BASELINE backend (no weights, pure vDSP). It
// implements the same `AudioStemInference` protocol a converted neural
// model would, so the pipeline is testable end-to-end today and the NN can
// slot in later without touching transport or mapping code.
//
// Algorithm (per the reference survey’s recommended causal-DSP route):
//   • STFT identical to RealtimeAnalyzer: 1024-sample frames, hop 512,
//     symmetric Hann, packed real FFT, power = 0.25·|X|² (DC/Nyquist not
//     doubled) — 48 kHz mono.
//   • Harmonic estimate H[bin] = median of |X[bin]| over the current frame
//     and the previous 16 frames (CAUSAL time median — standard HPSS uses a
//     centered window; we only look back). Steady tones (bass notes, vocal
//     formants, sustained pads) survive this median.
//   • Percussive estimate P[bin] = median of |X[bin±2]| within the current
//     frame (frequency median — inherently causal). Broadband transients
//     (drums, gunshots, impacts) survive this.
//   • Wiener-style masks: hMask = H²/(H²+P²+ε), pMask = 1−hMask.
//   • Stem powers (windowed power summed over bins, split by mask):
//       bass   = hMask · power, bins covering 20–250 Hz
//       vocals = hMask · power, bins covering 250–4000 Hz (speech band)
//       other  = hMask · power, bins covering 4000–16000 Hz
//       drums  = pMask · power, all bins 20–16000 Hz (broadband transients)
//   • Per-stem RMS via the windowed-Parseval constant (Hann, N=1024):
//     rms = sqrt(power / 49152), then the app-wide dB mapping
//     clamp((20·log10(rms)+60)/60, 0, 1).
//   • Drums transient strength = positive percussive spectral flux
//     (Σ max(0, pPower−pPowerPrev) / 8192, clamped) — the “sharp impact”
//     signal for the haptic mapper.
//
// Known limits (documented honestly): this is band+HPSS approximation, not
// learned separation — a bass-heavy explosion will leak into `bass`, and
// harmonic SFX (engine drones) land in `vocals`/`other` by band. It still
// gives the haptic mapper far more structure than the whole mix: transients
// vs sustained low vs sustained mid are separated with causal, millisecond
// DSP. The CoreML backend (CoreMLStemInference) replaces exactly this
// class when a trained model is bundled.

final class SpectralStemInference: AudioStemInference {
    let name = "spectral-hpss"
    let isAvailable = true
    /// One STFT frame of algorithmic latency (energy emitted at frame end).
    let latencyHint: TimeInterval = Double(AudioFeatureSpec.frameLength) / AudioFeatureSpec.sampleRate

    private let frameLength = AudioFeatureSpec.frameLength
    private let hopLength = AudioFeatureSpec.hopLength
    private let binCount = AudioFeatureSpec.frameLength / 2 + 1
    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup
    private let hann: [Float]

    /// Causal time-median window: current frame + 16 previous ≈ 181 ms.
    private let medianFrames = 17
    /// Frequency-median half-width. 17 bins total — wide enough to reject a
    /// Hann main lobe (~4 bins) from steady tones, matching standard HPSS.
    private let frequencyMedianHalfWidth = 8
    private var history: [[Float]] = []   // magnitudes, oldest first
    private var historyCapacity: Int { medianFrames - 1 }

    // Band bin ranges (inclusive lower, exclusive upper).
    private let bassRange: Range<Int>
    private let vocalRange: Range<Int>
    private let otherRange: Range<Int>
    private let fullRange: Range<Int>

    /// Windowed-Parseval normalization, empirically calibrated so a
    /// full-scale steady sine reads its true RMS (verify with the harness
    /// `--calib` mode; derived start point 8/(N²·0.375), measured
    /// correction 0.7021 on this machine's vDSP scaling).
    private let powerToMS: Float = Float(8.0 / (Double(AudioFeatureSpec.frameLength) * Double(AudioFeatureSpec.frameLength) * 0.375)) * 0.7021

    private var pending: [Float] = []
    private var previousPercussivePower: [Float]?

    // Scratch buffers (single-queue use only).
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var power: [Float]
    private var magnitude: [Float]
    private var harmonic: [Float]
    private var percussive: [Float]
    private var hMask: [Float]
    private var medianScratch: [Float]

    init() {
        let n = frameLength
        log2n = vDSP_Length(n.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("vDSP_create_fftsetup failed")
        }
        fftSetup = setup
        hann = (0..<n).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n - 1))) }

        let binHz = AudioFeatureSpec.sampleRate / Double(n)
        let bins = AudioFeatureSpec.frameLength / 2 + 1
        func bin(_ hz: Double) -> Int { max(1, min(bins - 1, Int(hz / binHz))) }
        let low = bin(AudioFeatureSpec.bandLow)
        let bassEnd = bin(250)
        let vocalEnd = bin(4000)
        let high = min(bin(AudioFeatureSpec.bandHigh) + 1, binCount)
        bassRange = low..<bassEnd
        vocalRange = bassEnd..<vocalEnd
        otherRange = vocalEnd..<high
        fullRange = low..<high

        // rms² = S · 8 / (N² · mean(w²)); mean(w²) = 3/8 for Hann.
        // (powerToMS is a calibrated constant — see its declaration.)

        windowed = [Float](repeating: 0, count: n)
        real = [Float](repeating: 0, count: n / 2)
        imaginary = [Float](repeating: 0, count: n / 2)
        power = [Float](repeating: 0, count: binCount)
        magnitude = [Float](repeating: 0, count: binCount)
        harmonic = [Float](repeating: 0, count: binCount)
        percussive = [Float](repeating: 0, count: binCount)
        hMask = [Float](repeating: 0, count: binCount)
        medianScratch = [Float](repeating: 0, count: medianFrames)
        pending.reserveCapacity(n * 2)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func reset() {
        pending.removeAll(keepingCapacity: true)
        history.removeAll(keepingCapacity: true)
        previousPercussivePower = nil
    }

    func infer(_ chunk: [Float]) -> [StemEnergySample] {
        pending.append(contentsOf: chunk)
        var samples: [StemEnergySample] = []
        while pending.count >= frameLength {
            let frame = Array(pending.prefix(frameLength))
            pending.removeFirst(hopLength)
            samples.append(analyzeFrame(frame))
        }
        return samples
    }

    // MARK: - Frame analysis

    private func analyzeFrame(_ frame: [Float]) -> StemEnergySample {
        let n = frameLength
        let half = n / 2
        let freqHalf = frequencyMedianHalfWidth

        // Window + packed real FFT (same conventions as RealtimeAnalyzer).
        frame.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_vmul(base, 1, hann, 1, &windowed, 1, vDSP_Length(n))
        }
        real.withUnsafeMutableBufferPointer { realBuf in
            imaginary.withUnsafeMutableBufferPointer { imagBuf in
                guard let realBase = realBuf.baseAddress, let imagBase = imagBuf.baseAddress else { return }
                var fft = DSPSplitComplex(realp: realBase, imagp: imagBase)
                windowed.withUnsafeBufferPointer { buffer in
                    buffer.baseAddress?.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &fft, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fftSetup, &fft, 1, log2n, FFTDirection(FFT_FORWARD))
                power[0] = 0.25 * realBuf[0] * realBuf[0]
                power[half] = 0.25 * imagBuf[0] * imagBuf[0]
                for bin in 1..<half {
                    power[bin] = 0.25 * (realBuf[bin] * realBuf[bin] + imagBuf[bin] * imagBuf[bin])
                }
            }
        }
        for bin in 0..<binCount {
            magnitude[bin] = sqrt(power[bin])
        }

        // Harmonic estimate: causal time median (current + past frames).
        for bin in 0..<binCount {
            medianScratch[0] = magnitude[bin]
            for (index, past) in history.enumerated() where index < historyCapacity {
                medianScratch[index + 1] = past[bin]
            }
            let count = 1 + min(history.count, historyCapacity)
            let slice = medianScratch[0..<count].sorted()
            harmonic[bin] = slice[count / 2]
        }

        // Percussive estimate: frequency median within the current frame.
        // Edge bins get a clamped window; the lower-middle element avoids
        // picking up the main lobe at the band edges.
        for bin in 0..<binCount {
            let lo = max(0, bin - freqHalf)
            let hi = min(binCount - 1, bin + freqHalf)
            var local = [Float](repeating: 0, count: hi - lo + 1)
            for i in lo...hi {
                local[i - lo] = magnitude[i]
            }
            local.sort()
            percussive[bin] = local[(local.count - 1) / 2]
        }

        // Wiener-style masks, sharpened (exponent 2): the soft mask's skirt
        // bins otherwise leak a few % of steady-tone power into the
        // percussive stem. Sharpening keeps main-lobe bins ≈ 1 and pushes
        // skirt bins toward 0; masks still partition power exactly
        // (h² + (1−h²) = 1).
        for bin in 0..<binCount {
            let h = harmonic[bin] * harmonic[bin]
            let p = percussive[bin] * percussive[bin]
            let soft = h / (h + p + 1e-10)
            hMask[bin] = soft * soft
        }

        // Per-stem power sums.
        var stemPower: [AudioStem: Float] = [
            .bass: maskedPower(hMask, range: bassRange),
            .vocals: maskedPower(hMask, range: vocalRange),
            .other: maskedPower(hMask, range: otherRange),
        ]
        // Percussive mask = 1 − hMask over the full band.
        var drumsPower: Float = 0
        for bin in fullRange {
            drumsPower += (1 - hMask[bin]) * power[bin]
        }
        stemPower[.drums] = drumsPower

        // Percussive flux → drums transient strength. SuperFlux-style
        // max-filtering (compare each bin against the max of the previous
        // frame's ±1 neighbors) so pitch slides / phase beating of steady
        // tones don't register as onsets — same trick the reference survey
        // credits Haptic Buddy with.
        var transient: Float = 0
        if let previous = previousPercussivePower {
            var flux: Float = 0
            for bin in fullRange {
                let current = (1 - hMask[bin]) * power[bin]
                let lo = max(fullRange.lowerBound, bin - 1)
                let hi = min(fullRange.upperBound - 1, bin + 1)
                var neighborhood: Float = 0
                for i in lo...hi where previous[i] > neighborhood {
                    neighborhood = previous[i]
                }
                let delta = current - neighborhood
                if delta > 0 { flux += delta }
            }
            transient = min(1, flux / 8192)
        }
        var percussivePowerNow = [Float](repeating: 0, count: binCount)
        for bin in fullRange {
            percussivePowerNow[bin] = (1 - hMask[bin]) * power[bin]
        }
        previousPercussivePower = percussivePowerNow

        // Update the causal history with the current magnitudes.
        history.append(magnitude)
        if history.count > historyCapacity {
            history.removeFirst(history.count - historyCapacity)
        }

        // RMS + app-wide dB mapping.
        var levels: [AudioStem: Float] = [:]
        for (stem, value) in stemPower {
            let rms = sqrt(max(0, value) * powerToMS)
            levels[stem] = min(1, max(0, (20 * log10(rms + 1e-10) + 60) / 60))
        }
        return StemEnergySample(
            levels: levels,
            transients: [.drums: transient],
            usesModel: false
        )
    }

    private func maskedPower(_ mask: [Float], range: Range<Int>) -> Float {
        var sum: Float = 0
        for bin in range {
            sum += mask[bin] * power[bin]
        }
        return sum
    }
}
