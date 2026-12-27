import AVFoundation
import CoreAudio
import Foundation

// MARK: - Process / system-audio tap
//
// Captures playback audio through the CoreAudio Process Tap API (macOS 14.2+),
// following the same HAL setup as FlydigiLoopback/bridge.m:
//   CATapDescription → AudioHardwareCreateProcessTap
//   → private aggregate device that lists the tap
//   → IOProc on that aggregate device
//
// This path never opens an input / microphone stream. System-audio capture
// may still trigger the Audio Capture TCC prompt (NSAudioCaptureUsageDescription).

enum ProcessTapError: LocalizedError {
    case unsupportedOS
    case processNotFound(pid_t)
    case tapCreateFailed(OSStatus)
    case aggregateCreateFailed(OSStatus)
    case formatUnavailable(OSStatus)
    case ioProcFailed(OSStatus)
    case startFailed(OSStatus)
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "CoreAudio Process Tap requires macOS 14.2 or later"
        case .processNotFound(let pid):
            return "No CoreAudio process object for pid \(pid)"
        case .tapCreateFailed(let status):
            return "AudioHardwareCreateProcessTap failed (\(status))"
        case .aggregateCreateFailed(let status):
            return "AudioHardwareCreateAggregateDevice failed (\(status))"
        case .formatUnavailable(let status):
            return "Could not read tap audio format (\(status))"
        case .ioProcFailed(let status):
            return "AudioDeviceCreateIOProcID failed (\(status))"
        case .startFailed(let status):
            return "AudioDeviceStart failed (\(status))"
        case .alreadyRunning:
            return "Process tap is already running"
        }
    }
}

/// Live capture of a target process (or the default output mix) as 48 kHz mono Float32.
final class ProcessTap: @unchecked Sendable {
    /// Called on an internal serial queue with mono 48 kHz Float32 samples.
    var onAudio: (([Float]) -> Void)?

    private let queue = DispatchQueue(label: "local.machaptics.station.processtap")
    private let lock = NSLock()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var sourceFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var running = false

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    deinit {
        stop()
    }

    /// Tap a single process by POSIX pid. The pid must already be a CoreAudio client.
    func start(pid: pid_t) throws {
        let processObject = try Self.processObjectID(for: pid)
        try startTap(description: Self.makeProcessTap(processObject: processObject))
    }

    /// Tap the default output mix (every process except none), matching bridge.m.
    func startDefault() throws {
        try startTap(description: Self.makeGlobalTap())
    }

    func stop() {
        lock.lock()
        let proc = ioProcID
        let device = aggregateID
        let tap = tapID
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        running = false
        converter = nil
        sourceFormat = nil
        lock.unlock()

        if device != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(device, proc)
                AudioDeviceDestroyIOProcID(device, proc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
    }

    // MARK: - Start

    private func startTap(description: CATapDescription) throws {
        if #unavailable(macOS 14.2) {
            throw ProcessTapError.unsupportedOS
        }

        lock.lock()
        let already = running
        lock.unlock()
        if already { throw ProcessTapError.alreadyRunning }

        description.name = "Mac Haptics Station"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &newTap)
        guard tapStatus == noErr, newTap != kAudioObjectUnknown else {
            throw ProcessTapError.tapCreateFailed(tapStatus)
        }

        let tapUID = description.uuid.uuidString
        let aggregateUID = "local.machaptics.station.tap.\(tapUID)"
        let spec: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mac Haptics Station Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]

        var newAggregate = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(spec as CFDictionary, &newAggregate)
        guard aggStatus == noErr, newAggregate != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTap)
            throw ProcessTapError.aggregateCreateFailed(aggStatus)
        }

        let asbd: AudioStreamBasicDescription
        do {
            asbd = try Self.readTapFormat(tapID: newTap, aggregateID: newAggregate)
        } catch {
            AudioHardwareDestroyAggregateDevice(newAggregate)
            AudioHardwareDestroyProcessTap(newTap)
            throw error
        }

        guard let srcFormat = AVAudioFormat(streamDescription: withUnsafePointer(to: asbd) { $0 }) else {
            AudioHardwareDestroyAggregateDevice(newAggregate)
            AudioHardwareDestroyProcessTap(newTap)
            throw ProcessTapError.formatUnavailable(-1)
        }

        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, newAggregate, nil) {
            [weak self] _, inputData, _, _, _ in
            self?.handleIO(inputData: inputData)
        }
        guard ioStatus == noErr, let procID else {
            AudioHardwareDestroyAggregateDevice(newAggregate)
            AudioHardwareDestroyProcessTap(newTap)
            throw ProcessTapError.ioProcFailed(ioStatus)
        }

        lock.lock()
        tapID = newTap
        aggregateID = newAggregate
        ioProcID = procID
        sourceFormat = srcFormat
        converter = Self.makeConverter(from: srcFormat)
        running = true
        lock.unlock()

        let startStatus = AudioDeviceStart(newAggregate, procID)
        guard startStatus == noErr else {
            stop()
            throw ProcessTapError.startFailed(startStatus)
        }
    }

    // MARK: - IO

    private func handleIO(inputData: UnsafePointer<AudioBufferList>) {
        lock.lock()
        let format = sourceFormat
        let converter = self.converter
        let callback = onAudio
        let isRunning = running
        lock.unlock()
        guard isRunning, let format, let callback else { return }

        // Prefer a direct downmix from the HAL buffer list. The tap on this
        // machine is 48 kHz packed stereo Float32; going through AVAudioPCMBuffer
        // was dropping every callback.
        var mono48k = Self.downmixHAL(inputData, format: format)
        if format.sampleRate != AudioFeatureSpec.sampleRate,
           let converter,
           let sourceBuffer = Self.pcmBuffer(from: inputData, format: format),
           let converted = Self.convert(sourceBuffer, with: converter),
           !converted.isEmpty {
            mono48k = converted
        }

        guard !mono48k.isEmpty else { return }
        queue.async {
            callback(mono48k)
        }
    }

    /// Mix a HAL AudioBufferList down to mono Float32 without AVAudioPCMBuffer.
    private static func downmixHAL(_ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> [Float] {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = abl.first, first.mDataByteSize > 0, let raw = first.mData else { return [] }

        let channels = max(Int(format.channelCount), Int(first.mNumberChannels), 1)
        let isFloat = format.commonFormat == .pcmFormatFloat32
            || format.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0

        if isFloat {
            if format.isInterleaved || abl.count == 1 {
                let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                guard frames > 0 else { return [] }
                let samples = raw.assumingMemoryBound(to: Float.self)
                var mono = [Float](repeating: 0, count: frames)
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += samples[i * channels + c]
                    }
                    mono[i] = sum / Float(channels)
                }
                return mono
            }

            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard frames > 0 else { return [] }
            var mono = [Float](repeating: 0, count: frames)
            let bufCount = min(abl.count, channels)
            for c in 0..<bufCount {
                guard let data = abl[c].mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let n = min(frames, Int(abl[c].mDataByteSize) / MemoryLayout<Float>.size)
                for i in 0..<n {
                    mono[i] += samples[i]
                }
            }
            let denom = Float(max(bufCount, 1))
            for i in 0..<frames { mono[i] /= denom }
            return mono
        }

        if format.commonFormat == .pcmFormatInt16 {
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Int16>.size * channels)
            guard frames > 0 else { return [] }
            let samples = raw.assumingMemoryBound(to: Int16.self)
            var mono = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels {
                    sum += Float(samples[i * channels + c]) / 32768
                }
                mono[i] = sum / Float(channels)
            }
            return mono
        }
        return []
    }

    // MARK: - Format helpers

    private static func makeConverter(from source: AVAudioFormat) -> AVAudioConverter? {
        guard let dest = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioFeatureSpec.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return nil }
        return AVAudioConverter(from: source, to: dest)
    }

    private static func convert(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter) -> [Float]? {
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let outFrames = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: max(outFrames, 1)) else {
            return nil
        }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return samples(from: output)
    }

    private static func pcmBuffer(from list: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = abl.first, first.mDataByteSize > 0 else { return nil }

        let bytesPerFrame = max(Int(format.streamDescription.pointee.mBytesPerFrame), 1)
        let frameCount: AVAudioFrameCount
        if format.isInterleaved || abl.count == 1 {
            frameCount = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
        } else {
            frameCount = AVAudioFrameCount(Int(first.mDataByteSize) / MemoryLayout<Float>.size)
        }
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount

        let dest = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let count = min(abl.count, dest.count)
        for i in 0..<count {
            guard let src = abl[i].mData, let dst = dest[i].mData else { continue }
            let n = min(Int(abl[i].mDataByteSize), Int(dest[i].mDataByteSize))
            memcpy(dst, src, n)
            dest[i].mDataByteSize = UInt32(n)
        }
        return buffer
    }

    private static func samples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        if let channels = buffer.floatChannelData {
            if buffer.format.channelCount == 1 {
                return Array(UnsafeBufferPointer(start: channels[0], count: frames))
            }
            return downmixToMono(buffer)
        }
        return downmixToMono(buffer)
    }

    private static func downmixToMono(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return [] }

        var mono = [Float](repeating: 0, count: frames)
        let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        if buffer.format.commonFormat == .pcmFormatFloat32, let first = abl.first, let raw = first.mData {
            let samples = raw.assumingMemoryBound(to: Float.self)
            if buffer.format.isInterleaved || abl.count == 1 && channels > 1 {
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += samples[i * channels + c]
                    }
                    mono[i] = sum / Float(channels)
                }
            } else if let data = buffer.floatChannelData {
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += data[c][i]
                    }
                    mono[i] = sum / Float(channels)
                }
            }
            return mono
        }

        if let data = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let interleaved = data[0]
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += interleaved[i * channels + c]
                    }
                    mono[i] = sum / Float(channels)
                }
            } else {
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += data[c][i]
                    }
                    mono[i] = sum / Float(channels)
                }
            }
            return mono
        }

        // Integer PCM fallback: scale the first channel / mix.
        guard let raw = abl.first?.mData else { return mono }
        if buffer.format.commonFormat == .pcmFormatInt16 {
            let samples = raw.assumingMemoryBound(to: Int16.self)
            let stride = buffer.format.isInterleaved ? channels : 1
            for i in 0..<frames {
                var sum: Float = 0
                if buffer.format.isInterleaved {
                    for c in 0..<channels {
                        sum += Float(samples[i * stride + c]) / 32768
                    }
                    mono[i] = sum / Float(channels)
                } else {
                    mono[i] = Float(samples[i]) / 32768
                }
            }
        }
        return mono
    }

    // MARK: - HAL helpers

    private static func makeGlobalTap() -> CATapDescription {
        CATapDescription(stereoGlobalTapButExcludeProcesses: [] as [AudioObjectID])
    }

    private static func makeProcessTap(processObject: AudioObjectID) -> CATapDescription {
        CATapDescription(stereoMixdownOfProcesses: [processObject])
    }

    static func processObjectID(for pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier = pid
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &qualifier,
            &size,
            &processObject
        )
        guard status == noErr, processObject != kAudioObjectUnknown else {
            throw ProcessTapError.processNotFound(pid)
        }
        return processObject
    }

    private static func readTapFormat(tapID: AudioObjectID, aggregateID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        var tapAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let tapStatus = AudioObjectGetPropertyData(tapID, &tapAddress, 0, nil, &size, &asbd)
        if tapStatus == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 {
            return asbd
        }

        var deviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let deviceStatus = AudioObjectGetPropertyData(aggregateID, &deviceAddress, 0, nil, &size, &asbd)
        guard deviceStatus == noErr, asbd.mSampleRate > 0 else {
            throw ProcessTapError.formatUnavailable(tapStatus != noErr ? tapStatus : deviceStatus)
        }
        return asbd
    }
}
