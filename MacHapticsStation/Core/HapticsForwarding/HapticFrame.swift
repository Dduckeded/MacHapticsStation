import Foundation

// MARK: - Haptic frames & translation math
//
// The engine's live output (wave telemetry `waves` object, or Flydigi motor
// packets) is normalized into a `HapticFrame` of four channels — left/right
// trigger and left/right grip — each 0...1. Pure math below converts frames
// into per-pad actuator levels for every output path (GCController localities,
// IOKit force-feedback magnitude, DualSense rumble bytes).

/// One haptic output sample, engine semantics (trigger = index-finger motors,
/// grip = handle motors), all channels 0...1.
struct HapticFrame: Equatable, Sendable {
    var triggerLeft: Float
    var triggerRight: Float
    var gripLeft: Float
    var gripRight: Float

    static let zero = HapticFrame(triggerLeft: 0, triggerRight: 0, gripLeft: 0, gripRight: 0)

    /// True when every channel is below `threshold` (treated as silence).
    func isSilent(threshold: Float = 0.015) -> Bool {
        triggerLeft < threshold && triggerRight < threshold && gripLeft < threshold && gripRight < threshold
    }
}

/// A batch of engine wave samples (values nominally -1...1). Left/right
/// channels are preferred; the engine also emits mono `triggerOut`/`gripOut`
/// waves on some versions, kept as fallbacks.
struct WaveBatch: Equatable, Sendable {
    var triggerLeft: [Float]
    var triggerRight: [Float]
    var gripLeft: [Float]
    var gripRight: [Float]
    var triggerMono: [Float]?
    var gripMono: [Float]?

    var isEmpty: Bool {
        triggerLeft.isEmpty && triggerRight.isEmpty && gripLeft.isEmpty && gripRight.isEmpty
            && (triggerMono?.isEmpty ?? true) && (gripMono?.isEmpty ?? true)
    }
}

/// Per-pad actuator levels derived from a `HapticFrame`.
struct PadActuatorLevels: Equatable, Sendable {
    /// Coarse rumble motor (Xbox left motor, DualSense rumbleLeft, FF magnitude).
    var lowMotor: Float
    /// Fine rumble motor (Xbox right motor, DualSense rumbleRight).
    var highMotor: Float
    /// GameController per-locality intensities.
    var leftHandle: Float
    var rightHandle: Float
    var leftTrigger: Float
    var rightTrigger: Float
    /// Single-actuator devices (GC `.default` locality only).
    var combined: Float

    static let zero = PadActuatorLevels(
        lowMotor: 0, highMotor: 0, leftHandle: 0, rightHandle: 0, leftTrigger: 0, rightTrigger: 0, combined: 0
    )
}

/// Pure translation from engine wave batches / motor packets to frames and
/// per-pad actuator levels. No I/O — fully unit-testable.
struct HapticChannelTranslator {
    var gain: HapticsForwardingConfig.ChannelGains
    var gamma: Float
    var deadzone: Float

    init(
        gain: HapticsForwardingConfig.ChannelGains = .standard,
        gamma: Float = 0.75,
        deadzone: Float = 0.02
    ) {
        self.gain = gain
        self.gamma = max(0.2, min(3, gamma))
        self.deadzone = max(0, min(0.2, deadzone))
    }

    static let `default` = HapticChannelTranslator()

    // MARK: Wave batch → frame

    /// Converts one wave batch into a frame. Per channel the intensity is a
    /// 50/50 blend of RMS (sustained energy — what a rumble motor expresses)
    /// and peak (transients — what trigger texture rides on), then shaped by
    /// the gamma curve, per-channel gain, and deadzone.
    func frame(from batch: WaveBatch) -> HapticFrame {
        let tl = batch.triggerLeft.isEmpty ? (batch.triggerMono ?? []) : batch.triggerLeft
        let tr = batch.triggerRight.isEmpty ? (batch.triggerMono ?? []) : batch.triggerRight
        let gl = batch.gripLeft.isEmpty ? (batch.gripMono ?? []) : batch.gripLeft
        let gr = batch.gripRight.isEmpty ? (batch.gripMono ?? []) : batch.gripRight
        return HapticFrame(
            triggerLeft: shape(intensity: channelIntensity(tl), gain: gain.trigger),
            triggerRight: shape(intensity: channelIntensity(tr), gain: gain.trigger),
            gripLeft: shape(intensity: channelIntensity(gl), gain: gain.grip),
            gripRight: shape(intensity: channelIntensity(gr), gain: gain.grip)
        )
    }

    /// Flydigi 0x12 haptic packet (grip low/high motor bytes) → frame.
    func frame(lowMotor: UInt8, highMotor: UInt8) -> HapticFrame {
        // SDL's Flydigi driver feeds the packet's two bytes from the low/high
        // (coarse/fine) rumble values; on the APEX 6 they drive the two grip
        // motors. Map coarse → left grip, fine → right grip.
        HapticFrame(
            triggerLeft: 0,
            triggerRight: 0,
            gripLeft: shape(intensity: Float(lowMotor) / 255, gain: gain.grip),
            gripRight: shape(intensity: Float(highMotor) / 255, gain: gain.grip)
        )
    }

    /// 0...1 blend of RMS and peak magnitude of a sample window.
    func channelIntensity(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Double = 0
        var peak: Float = 0
        for raw in samples {
            let v = max(-1, min(1, raw.isFinite ? raw : 0))
            sumSquares += Double(v) * Double(v)
            peak = max(peak, v.magnitude)
        }
        let rms = Float((sumSquares / Double(samples.count)).squareRoot())
        return max(0, min(1, 0.5 * rms + 0.5 * peak))
    }

    /// Gain → gamma curve → deadzone, clamped to 0...1.
    func shape(intensity: Float, gain: Float) -> Float {
        var v = max(0, min(1, intensity)) * max(0, gain)
        if v < deadzone { return 0 }
        v = pow(v, gamma)
        return max(0, min(1, v))
    }

    // MARK: Frame → pad actuator levels

    func levels(for frame: HapticFrame) -> PadActuatorLevels {
        let gripAvg = 0.5 * (frame.gripLeft + frame.gripRight)
        let triggerAvg = 0.5 * (frame.triggerLeft + frame.triggerRight)
        return PadActuatorLevels(
            lowMotor: gripAvg,
            highMotor: triggerAvg,
            leftHandle: frame.gripLeft,
            rightHandle: frame.gripRight,
            leftTrigger: frame.triggerLeft,
            rightTrigger: frame.triggerRight,
            combined: max(frame.gripLeft, frame.gripRight, frame.triggerLeft, frame.triggerRight)
        )
    }

    // MARK: Output-path scalers

    /// IOKit ForceFeedback periodic magnitude (0...10000, DirectInput scale).
    /// Mirrors SDL's CONVERT_MAGNITUDE: full intensity → 10000.
    func ffMagnitude(intensity: Float) -> Int32 {
        Int32((max(0, min(1, intensity)) * 10000).rounded())
    }

    /// DualSense rumble byte with SDL's compatibility shift (>> 1) used for
    /// the rumble-emulation enable bits on unknown firmware versions.
    func dualSenseRumbleByte(intensity: Float) -> UInt8 {
        UInt8((max(0, min(1, intensity)) * 255).rounded()) >> 1
    }
}
