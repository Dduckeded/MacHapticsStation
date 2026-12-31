import Accelerate
import AVFoundation
import Foundation

struct AudioTrainingFile {
    let url: URL
    let category: HapticCategory
}

/// Per-file outcome of a feature-extraction attempt, mirroring the counters
/// `FeatureTrainingResult` tracks for whole batches.
enum AudioFeatureOutcome: Equatable {
    case vectors(Int)
    case unsupportedExtension(String)
    case ffmpegSkipped(String)
    case decodeFailed
    case noUsableFrames

    var isVectors: Bool { if case .vectors = self { return true }; return false }
}

struct AudioFileFeatures {
    /// Quality-gated frame vectors (29-dim, `AudioFeatureSpec`), capped by
    /// the per-file reservoir limit.
    var vectors: [[Float]] = []
    var outcome: AudioFeatureOutcome = .noUsableFrames
}

struct FeatureTrainingResult {
    fileprivate(set) var prototypes: [String: [[Float]]] = [:]
    fileprivate(set) var decodedFiles = 0
    fileprivate(set) var unsupportedFilesByExtension: [String: Int] = [:]
    fileprivate(set) var failedFiles = 0
    fileprivate(set) var filesWithoutUsableFrames = 0
    /// Files decoded through ffmpeg (Ogg/FLAC/Wwise Vorbis), per extension.
    fileprivate(set) var ffmpegDecodedFilesByExtension: [String: Int] = [:]
    /// Files ffmpeg could not decode (notably some Wwise `.wem`), per extension.
    fileprivate(set) var ffmpegSkippedFilesByExtension: [String: Int] = [:]
}

enum FeatureTrainer {
    private static let supportedExtensions = Set(["wav", "caf", "aiff", "aif", "mp3", "m4a"])
    /// Extensions AVFoundation cannot read but the ffmpeg binary can decode:
    /// Ogg/Vorbis and FLAC. `.wem` is attempted best-effort — the BUNDLED
    /// minimal ffmpeg has no Wwise WEM demuxer, so only PCM-in-RIFF WEMs
    /// (which the plain wav demuxer happens to read) decode; Wwise Vorbis
    /// WEMs (fmt tag 0xFFFF, e.g. all of Control's) always fail and are
    /// counted as skipped, not errors (see docs/NOTICE-ffmpeg.md).
    private static let ffmpegExtensions = Set(["ogg", "oga", "flac", "wem"])
    private static let prototypeLimit = 200
    /// Frame vectors kept per file by `features(inFile:ffmpeg:)`.
    private static let perFileVectorLimit = 64
    private static let bufferFrames: AVAudioFrameCount = 8_192

    /// `ffmpeg` (optional) enables decoding of Ogg/Vorbis, FLAC and
    /// best-effort Wwise `.wem` files by transcoding them to temporary
    /// 48 kHz mono WAV files that feed the existing training path.
    static func train(_ files: [AudioTrainingFile], ffmpeg: URL? = nil) throws -> FeatureTrainingResult {
        var result = FeatureTrainingResult()
        var reservoirs: [HapticCategory: PrototypeReservoir] = [:]
        let extractor = try ProfileFrameFeatures()
        for file in files {
            try Task.checkCancellation()
            let ext = effectiveExtension(of: file.url)
            let resolved = try resolveSource(for: file.url, ffmpeg: ffmpeg)
            var transcode: URL?
            switch resolved {
            case .unsupported:
                result.unsupportedFilesByExtension[ext, default: 0] += 1
                continue
            case .undecodable:
                result.ffmpegSkippedFilesByExtension[ext, default: 0] += 1
                continue
            case .direct:
                break
            case .transcode(let wav):
                transcode = wav
                result.ffmpegDecodedFilesByExtension[ext, default: 0] += 1
            }
            defer { if let transcode { try? FileManager.default.removeItem(at: transcode) } }
            let source = transcode ?? file.url

            var reservoir = reservoirs[file.category] ?? PrototypeReservoir()
            var framer = SampleFramer()
            extractor.reset()
            func accept(_ samples: UnsafePointer<Float>) {
                let features = extractor.vector(samples)
                guard features[27] >= 0.02, features.allSatisfy(\.isFinite) else { return }
                reservoir.insert(features)
            }
            do {
                try readMono(source) { framer.append($0, frame: accept) }
                framer.finish(frame: accept)
                result.decodedFiles += 1
                if reservoir.seen == (reservoirs[file.category]?.seen ?? 0) {
                    result.filesWithoutUsableFrames += 1
                }
                reservoirs[file.category] = reservoir
            } catch {
                // Discard partially decoded training data from an unreadable/corrupt file.
                result.failedFiles += 1
            }
        }
        for (category, reservoir) in reservoirs where !reservoir.vectors.isEmpty {
            result.prototypes[category.rawValue] = reservoir.vectors
        }
        return result
    }

    /// Decodes one audio file and returns its quality-gated frame vectors,
    /// capped at 64 per file by the same deterministic reservoir sampling
    /// `train()` uses. Per-file problems (unsupported extension, undecodable
    /// container, corrupt audio) are reported through the outcome instead
    /// of thrown; only cancellation and setup failures throw. The caller
    /// owns nothing — no temporary file outlives the call.
    static func features(inFile url: URL, ffmpeg: URL? = nil) throws -> AudioFileFeatures {
        try Task.checkCancellation()
        let ext = effectiveExtension(of: url)
        let resolved = try resolveSource(for: url, ffmpeg: ffmpeg)
        var transcode: URL?
        switch resolved {
        case .unsupported:
            return AudioFileFeatures(vectors: [], outcome: .unsupportedExtension(ext))
        case .undecodable:
            return AudioFileFeatures(vectors: [], outcome: .ffmpegSkipped(ext))
        case .direct:
            break
        case .transcode(let wav):
            transcode = wav
        }
        defer { if let transcode { try? FileManager.default.removeItem(at: transcode) } }
        let source = transcode ?? url

        let extractor = try ProfileFrameFeatures()
        var reservoir = PrototypeReservoir(limit: perFileVectorLimit)
        var framer = SampleFramer()
        extractor.reset()
        func accept(_ samples: UnsafePointer<Float>) {
            let features = extractor.vector(samples)
            guard features[27] >= 0.02, features.allSatisfy(\.isFinite) else { return }
            reservoir.insert(features)
        }
        do {
            try readMono(source) { framer.append($0, frame: accept) }
            framer.finish(frame: accept)
        } catch {
            // Unreadable/corrupt file: no vectors, but not a build-stopping error.
            return AudioFileFeatures(vectors: [], outcome: .decodeFailed)
        }
        return AudioFileFeatures(
            vectors: reservoir.vectors,
            outcome: reservoir.vectors.isEmpty ? .noUsableFrames : .vectors(reservoir.vectors.count)
        )
    }

    /// Where a training file's decodable audio comes from.
    private enum ResolvedSource {
        /// The file itself (AVFoundation reads it directly).
        case direct
        /// A temporary 48 kHz mono WAV transcoded by ffmpeg (caller deletes).
        case transcode(URL)
        /// The extension is not decodable at all.
        case unsupported
        /// ffmpeg exists but could not decode the file (e.g. Wwise Vorbis WEM).
        case undecodable
    }

    private static func resolveSource(for url: URL, ffmpeg: URL?) throws -> ResolvedSource {
        let ext = effectiveExtension(of: url)
        if supportedExtensions.contains(ext) { return .direct }
        guard let ffmpeg, ffmpegExtensions.contains(ext) else { return .unsupported }
        do {
            return .transcode(try decodeWithFFmpeg(ffmpeg, from: url))
        } catch {
            return .undecodable
        }
    }

    /// The file's extension, lowercased; extensionless files (e.g.
    /// Minecraft's SHA-1-named asset objects) are identified by container
    /// magic instead — `OggS` counts as ogg and decodes through ffmpeg.
    static func effectiveExtension(of url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4) else { return "" }
        return head == Data("OggS".utf8) ? "ogg" : ""
    }

    /// Decodes `input` to a temporary 48 kHz mono WAV via
    /// `ffmpeg -i <in> -ar 48000 -ac 1 -f wav <out>`. The caller owns (and
    /// should delete) the returned file.
    private static func decodeWithFFmpeg(_ ffmpeg: URL, from input: URL) throws -> URL {
        try Task.checkCancellation()
        let output = FileManager.default.temporaryDirectory
            .appending(path: "mhs-train-\(UUID().uuidString).wav")
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y",
                             "-i", input.path, "-ar", "48000", "-ac", "1", "-f", "wav", output.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let stop = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120, execute: stop)
        defer { stop.cancel() }
        process.waitUntilExit()
        let values = try? output.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard process.terminationStatus == 0, values?.isRegularFile == true,
              let size = values?.fileSize, size > 44 else {
            try? FileManager.default.removeItem(at: output)
            throw CocoaError(.fileReadCorruptFile)
        }
        return output
    }

    private enum AudioReadError: Error {
        case invalidFormat
        case conversionFailed
    }

    private static func readMono(_ url: URL, consume: (UnsafeBufferPointer<Float>) -> Void) throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.channelCount > 0, format.sampleRate.isFinite, format.sampleRate > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: bufferFrames),
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                       channels: 1, interleaved: false) else { throw AudioReadError.invalidFormat }
        let fileLength = file.length

        func read(_ count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
            // Some AVAudioFile implementations throw eofErr if read is called at EOF.
            let remaining = fileLength - file.framePosition
            guard remaining > 0 else { return nil }
            let requestedFrames = min(remaining, AVAudioFramePosition(min(bufferFrames, count)))
            try file.read(into: input, frameCount: AVAudioFrameCount(requestedFrames))
            guard input.frameLength > 0, let channels = input.floatChannelData else { return nil }
            if format.channelCount == 1 { return input }
            guard let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: input.frameLength),
                  let samples = mixed.floatChannelData?[0] else { throw AudioReadError.invalidFormat }
            mixed.frameLength = input.frameLength
            let length = vDSP_Length(input.frameLength)
            vDSP_vclr(samples, 1, length)
            for channel in 0..<Int(format.channelCount) {
                vDSP_vadd(samples, 1, channels[channel], 1, samples, 1, length)
            }
            var weight = 1 / Float(format.channelCount)
            vDSP_vsmul(samples, 1, &weight, samples, 1, length)
            return mixed
        }
        func deliver(_ buffer: AVAudioPCMBuffer) {
            if buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] {
                consume(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            }
        }

        if mono.sampleRate == AudioFeatureSpec.sampleRate {
            while let next = try read(bufferFrames) { deliver(next) }
            return
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioFeatureSpec.sampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: bufferFrames) else {
            throw AudioReadError.invalidFormat
        }
        let source = ConverterSource(read: read)
        var emptyIterations = 0
        while true {
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { count, inputStatus in
                source.pull(count, status: inputStatus)
            }
            if let error = source.error ?? conversionError { throw error }
            if status == .error { throw AudioReadError.conversionFailed }
            deliver(output)
            if status == .endOfStream { return }
            emptyIterations = output.frameLength == 0 ? emptyIterations + 1 : 0
            if emptyIterations > 2 { throw AudioReadError.conversionFailed }
        }
    }

    /// AVAudioConverter calls its input closure synchronously during convert().
    private final class ConverterSource: @unchecked Sendable {
        private let read: (AVAudioFrameCount) throws -> AVAudioPCMBuffer?
        private var reachedEnd = false
        private(set) var error: Error?

        init(read: @escaping (AVAudioFrameCount) throws -> AVAudioPCMBuffer?) { self.read = read }

        func pull(_ count: AVAudioFrameCount,
                  status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            if !reachedEnd, count > 0 {
                do {
                    if let buffer = try read(count) {
                        status.pointee = .haveData
                        return buffer
                    }
                } catch {
                    self.error = error
                }
                reachedEnd = true
            }
            status.pointee = reachedEnd ? .endOfStream : .noDataNow
            return nil
        }
    }

    private struct SampleFramer {
        private var pending: [Float] = []
        private var hasFullFrame = false

        mutating func append(_ samples: UnsafeBufferPointer<Float>, frame: (UnsafePointer<Float>) -> Void) {
            let length = AudioFeatureSpec.frameLength
            pending.append(contentsOf: samples)
            var start = 0
            pending.withUnsafeBufferPointer { buffer in
                while start + length <= buffer.count, let base = buffer.baseAddress {
                    frame(base.advanced(by: start))
                    start += AudioFeatureSpec.hopLength
                }
            }
            if start > 0 {
                hasFullFrame = true
                pending.removeFirst(start)
            }
        }

        mutating func finish(frame: (UnsafePointer<Float>) -> Void) {
            // Pad a short clip once so that an entire sub-frame sound is still trainable.
            guard !hasFullFrame, !pending.isEmpty else { return }
            pending.append(contentsOf: repeatElement(0, count: AudioFeatureSpec.frameLength - pending.count))
            pending.withUnsafeBufferPointer { if let base = $0.baseAddress { frame(base) } }
        }
    }

    /// Deterministic reservoir over feature frames. `limit` caps the retained
    /// vectors (200 per `train()` batch; 64 per file for
    /// `features(inFile:)`).
    struct PrototypeReservoir {
        var seen = 0
        var vectors: [[Float]] = []
        private let limit: Int
        private var state: UInt64 = 0xD4EA_C620_9B12_A771

        init(limit: Int = prototypeLimit) {
            self.limit = max(1, limit)
        }

        mutating func insert(_ vector: [Float]) {
            seen += 1
            if vectors.count < limit {
                vectors.append(vector)
            } else {
                // Deterministic reservoir sampling: all frames, including late files,
                // have the same chance of being retained without storing them all.
                state &+= 0x9E37_79B9_7F4A_7C15
                var random = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
                random = (random ^ (random >> 27)) &* 0x94D0_49BB_1331_11EB
                random ^= random >> 31
                let index = Int(random % UInt64(seen))
                if index < limit { vectors[index] = vector }
            }
        }
    }
}

/// One stream of feature frames. Reset between unrelated clips so flux does not
/// compare the beginning of a file against the end of the preceding file.
final class ProfileFrameFeatures {
    private let setup: FFTSetup
    private let logLength: vDSP_Length
    private let hann: [Float]
    private let bandIndices: [Int]
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var previousBands: [Float]?

    init() throws {
        let count = AudioFeatureSpec.frameLength
        logLength = vDSP_Length(count.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(logLength, FFTRadix(kFFTRadix2)) else {
            throw CocoaError(.featureUnsupported)
        }
        self.setup = setup
        hann = (0..<count).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(count - 1))) }
        let bandRatio = log(AudioFeatureSpec.bandHigh / AudioFeatureSpec.bandLow)
        let hzPerBin = AudioFeatureSpec.sampleRate / Double(count)
        bandIndices = (0...count / 2).map {
            let frequency = Double($0) * hzPerBin
            guard frequency >= AudioFeatureSpec.bandLow, frequency <= AudioFeatureSpec.bandHigh else { return -1 }
            return min(AudioFeatureSpec.bandCount - 1,
                       Int(log(frequency / AudioFeatureSpec.bandLow) / bandRatio * Double(AudioFeatureSpec.bandCount)))
        }
        windowed = [Float](repeating: 0, count: count)
        real = [Float](repeating: 0, count: count / 2)
        imaginary = real
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func reset() { previousBands = nil }

    /// `samples` points to exactly `AudioFeatureSpec.frameLength` mono Float32 samples.
    func vector(_ samples: UnsafePointer<Float>) -> [Float] {
        let count = AudioFeatureSpec.frameLength
        let half = count / 2
        vDSP_vmul(samples, 1, hann, 1, &windowed, 1, vDSP_Length(count))
        var spectrum = [Float](repeating: 0, count: half + 1)
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                guard let realBase = real.baseAddress, let imaginaryBase = imaginary.baseAddress else { return }
                var fft = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                windowed.withUnsafeBufferPointer { buffer in
                    buffer.baseAddress?.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &fft, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &fft, 1, logLength, FFTDirection(FFT_FORWARD))
                // The packed real FFT has DC and Nyquist in the first pair and 2x DFT scaling.
                spectrum[0] = 0.25 * real[0] * real[0]
                spectrum[half] = 0.25 * imaginary[0] * imaginary[0]
                for bin in 1..<half {
                    spectrum[bin] = 0.25 * (real[bin] * real[bin] + imaginary[bin] * imaginary[bin])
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
        if let previousBands {
            flux = sqrt(zip(bands, previousBands).reduce(0) { sum, pair in
                let delta = pair.0 - pair.1
                return sum + delta * delta
            })
        } else {
            flux = 0
        }
        previousBands = bands

        var output = bands.map { 10 * log10($0 + 1e-10) }
        let mean = output.reduce(0, +) / Float(output.count)
        for i in output.indices { output[i] -= mean }
        let length = sqrt(output.reduce(0) { $0 + $1 * $1 })
        if length > 0 {
            for i in output.indices { output[i] /= length }
        }

        let hzPerBin = Float(AudioFeatureSpec.sampleRate) / Float(count)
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
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        // Map -60 dBFS to 0 and 0 dBFS to 1; the spec comment omits the +1 offset.
        let rmsScale = min(1, max(0, 1 + 20 * log10(rms + 1e-10) / 60))
        var transitions = 0
        for i in 1..<count where (samples[i - 1] < 0) != (samples[i] < 0) { transitions += 1 }
        output.append(contentsOf: [flux, log2(centroid + 1), log2(Float(rolloff) * hzPerBin + 1),
                                   rmsScale, Float(transitions) / Float(count - 1)])
        return output
    }
}
