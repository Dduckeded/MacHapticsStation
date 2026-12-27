import Accelerate
import Foundation

// MARK: - Streaming AudioFeatureSpec v1 analyzer
//
// Implements the shared 29-dim contract in ProfileTypes.swift and matches
// the offline extractor in Core/Profile/FeatureTrainer.swift:
//   • 1024-sample frames, hop 512
//   • symmetric Hann: 0.5 - 0.5 * cos(2π n / (N-1))
//   • packed real FFT (vDSP_fft_zrip); power = 0.25 * |X|² so DC/Nyquist
//     are not doubled and the 2× packed scaling is undone
//   • 24 log-spaced bands 20 Hz–16 kHz
//   • flux = L2 of raw band-energy difference; 0 on the first frame
//   • centroid / 85% rolloff from the power spectrum
//   • RMS of the unwindowed frame, mapped with (dB + 60) / 60
//   • ZCR = sign changes / 1023

final class RealtimeAnalyzer: @unchecked Sendable {
    private let fftLength = AudioFeatureSpec.frameLength
    private let hopLength = AudioFeatureSpec.hopLength
    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup
    private let hann: [Float]
    private let bandIndices: [Int]
    private let hzPerBin: Float

    private var pending: [Float] = []
    private var previousBandEnergy: [Float]?
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]

    init() {
        let n = AudioFeatureSpec.frameLength
        log2n = vDSP_Length(n.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("vDSP_create_fftsetup failed")
        }
        fftSetup = setup

        hann = (0..<n).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n - 1))) }

        let bandRatio = log(AudioFeatureSpec.bandHigh / AudioFeatureSpec.bandLow)
        let binHz = AudioFeatureSpec.sampleRate / Double(n)
        bandIndices = (0...n / 2).map { bin in
            let frequency = Double(bin) * binHz
            guard frequency >= AudioFeatureSpec.bandLow, frequency <= AudioFeatureSpec.bandHigh else { return -1 }
            return min(
                AudioFeatureSpec.bandCount - 1,
                Int(log(frequency / AudioFeatureSpec.bandLow) / bandRatio * Double(AudioFeatureSpec.bandCount))
            )
        }
        hzPerBin = Float(AudioFeatureSpec.sampleRate) / Float(n)
        windowed = [Float](repeating: 0, count: n)
        real = [Float](repeating: 0, count: n / 2)
        imaginary = real
        pending.reserveCapacity(n * 2)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func reset() {
        pending.removeAll(keepingCapacity: true)
        previousBandEnergy = nil
    }

    /// Push hop-sized (or arbitrary) 48 kHz mono chunks. Returns one 29-dim
    /// vector for every completed frame position.
    func push(_ samples: [Float]) -> [[Float]] {
        pending.append(contentsOf: samples)
        var frames: [[Float]] = []
        while pending.count >= fftLength {
            let frame = Array(pending.prefix(fftLength))
            frames.append(analyzeFrame(frame))
            pending.removeFirst(hopLength)
        }
        return frames
    }

    /// Offline helper: analyze a contiguous 48 kHz mono buffer.
    static func analyze(frames samples: [Float]) -> [[Float]] {
        let analyzer = RealtimeAnalyzer()
        return analyzer.push(samples)
    }

    // MARK: - Frame

    private func analyzeFrame(_ frame: [Float]) -> [Float] {
        let count = fftLength
        let half = count / 2
        frame.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_vmul(base, 1, hann, 1, &windowed, 1, vDSP_Length(count))
        }

        var spectrum = [Float](repeating: 0, count: half + 1)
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
                spectrum[0] = 0.25 * realBuf[0] * realBuf[0]
                spectrum[half] = 0.25 * imagBuf[0] * imagBuf[0]
                for bin in 1..<half {
                    spectrum[bin] = 0.25 * (realBuf[bin] * realBuf[bin] + imagBuf[bin] * imagBuf[bin])
                }
            }
        }

        var bands = [Float](repeating: 0, count: AudioFeatureSpec.bandCount)
        var totalPower: Float = 0
        var moment: Float = 0
        for (bin, power) in spectrum.enumerated() {
            let band = bandIndices[bin]
            if band >= 0 { bands[band] += power }
            totalPower += power
            moment += Float(bin) * power
        }

        let flux: Float
        if let previous = previousBandEnergy {
            flux = sqrt(zip(bands, previous).reduce(Float(0)) { sum, pair in
                let delta = pair.0 - pair.1
                return sum + delta * delta
            })
        } else {
            flux = 0
        }
        previousBandEnergy = bands

        var output = bands.map { 10 * log10($0 + 1e-10) }
        let mean = output.reduce(0, +) / Float(output.count)
        for i in output.indices { output[i] -= mean }
        let length = sqrt(output.reduce(0) { $0 + $1 * $1 })
        if length > 0 {
            for i in output.indices { output[i] /= length }
        }

        var rolloff = 0
        if totalPower > 0 {
            var cumulative: Float = 0
            for bin in spectrum.indices {
                cumulative += spectrum[bin]
                if cumulative >= 0.85 * totalPower {
                    rolloff = bin
                    break
                }
            }
        }
        let centroid = totalPower > 0 ? moment / totalPower * hzPerBin : 0

        var rms: Float = 0
        frame.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(count))
        }
        let rmsScale = min(1, max(0, (20 * log10(rms + 1e-10) + 60) / 60))

        var transitions = 0
        for i in 1..<count where (frame[i - 1] < 0) != (frame[i] < 0) {
            transitions += 1
        }

        output.append(contentsOf: [
            flux,
            log2(centroid + 1),
            log2(Float(rolloff) * hzPerBin + 1),
            rmsScale,
            Float(transitions) / Float(count - 1)
        ])
        return output
    }
}
