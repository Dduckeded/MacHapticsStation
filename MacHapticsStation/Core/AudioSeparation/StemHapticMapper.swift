import Foundation

// MARK: - Stem → haptic mapping
//
// DOCUMENTED MAPPING (the design the future UI will expose):
//
//   Stem     | Low motor | High motor | Attack | Release | Character
//   ---------+-----------+------------+--------+---------+------------------
//   drums    |   0.55    |   0.95     |  6 ms  | 120 ms  | sharp impacts —
//            |           |            |        |         | broadband transients
//            |           |            |        |         | (also catches
//            |           |            |        |         | gunshots/impacts)
//   bass     |   0.85    |   0.15     | 30 ms  | 250 ms  | sustained grip
//   vocals   |   0.10    |   0.10     | 80 ms  | 300 ms  | suppressed (further
//            |           |            |        |         | attenuated by
//            |           |            |        |         | vocalSuppression)
//   other    |   0.35    |   0.40     | 20 ms  | 200 ms  | balanced
//
// Envelope: each stem has its own attack/release follower over its level
// (0…1). The drums follower additionally reacts to the transient (onset)
// strength — that is what makes hits feel sharp rather than smeared:
//   drumsTarget = max(level, transient)
//
// Combination: per motor, the stem layer takes the MAX over stems of
// gain·envelope (max, not sum, so simultaneous stems can't clip the
// motors), multiplied by masterGain and the per-stem user gains.
//
// Layering with the existing whole-mix path: HapticOutput combines
//   motor = max(categoryEnvelope·categoryGains, stemLayer)
// so the classifier pipeline keeps working unchanged and the stem layer
// can only add, never mute, the existing behavior (additive, not
// replacement — see HapticOutput.setStemLayer).

/// Receives the stem layer's final motor intensities. HapticOutput
/// conforms; test harnesses use their own sink.
protocol StemHapticSink: AnyObject {
    func setStemLayer(low: Float, high: Float)
    func clearStemLayer()
}

struct StemHapticProfile: Sendable {
    struct StemMapping {
        var lowGain: Float
        var highGain: Float
        var attack: Float
        var release: Float
    }

    var drums = StemMapping(lowGain: 0.55, highGain: 0.95, attack: 0.006, release: 0.12)
    var bass = StemMapping(lowGain: 0.85, highGain: 0.15, attack: 0.03, release: 0.25)
    var vocals = StemMapping(lowGain: 0.10, highGain: 0.10, attack: 0.08, release: 0.30)
    var other = StemMapping(lowGain: 0.35, highGain: 0.40, attack: 0.02, release: 0.20)

    func mapping(for stem: AudioStem) -> StemMapping {
        switch stem {
        case .drums: return drums
        case .bass: return bass
        case .vocals: return vocals
        case .other: return other
        }
    }

    static let `default` = StemHapticProfile()
}

/// Stateful per-stem envelope followers → motor intensities.
/// Update once per stem energy sample (10.67 ms hop).
final class StemHapticMapper {
    private let profile: StemHapticProfile
    private var envelopes: [AudioStem: Float] = [:]
    private var lowMotor: Float = 0
    private var highMotor: Float = 0

    /// User settings applied on top of the profile.
    private let masterGain: Float
    private let stemGains: [AudioStem: Float]
    private let vocalSuppression: Float

    init(
        profile: StemHapticProfile = .default,
        masterGain: Float = 1,
        stemGains: [AudioStem: Float] = [:],
        vocalSuppression: Float = 0.85
    ) {
        self.profile = profile
        self.masterGain = masterGain
        self.stemGains = stemGains
        self.vocalSuppression = vocalSuppression
    }

    /// Process one hop; returns the stem-layer motor intensities 0…1.
    @discardableResult
    func update(_ sample: StemEnergySample, dt: TimeInterval) -> (low: Float, high: Float) {
        let dt = Float(max(dt, 1.0 / 48000))
        var low: Float = 0
        var high: Float = 0

        for stem in AudioStem.allCases {
            var target = sample.levels[stem] ?? 0
            if stem == .vocals {
                target *= (1 - vocalSuppression)
            }
            if stem == .drums {
                target = max(target, sample.transients[stem] ?? 0)
            }
            target = min(1, max(0, target))

            let mapping = profile.mapping(for: stem)
            let current = envelopes[stem] ?? 0
            let step: Float
            if target > current {
                step = dt / max(mapping.attack, 0.001)
            } else {
                step = dt / max(mapping.release, 0.001)
            }
            var envelope = current
            if target > envelope {
                envelope = min(target, envelope + step)
            } else {
                envelope = max(target, envelope - step)
            }
            envelopes[stem] = envelope

            let userGain = stemGains[stem] ?? 1
            let effective = envelope * userGain * masterGain
            low = max(low, mapping.lowGain * effective)
            high = max(high, mapping.highGain * effective)
        }

        lowMotor = min(1, low)
        highMotor = min(1, high)
        return (lowMotor, highMotor)
    }

    var currentLevels: (low: Float, high: Float) {
        (lowMotor, highMotor)
    }

    func reset() {
        envelopes.removeAll()
        lowMotor = 0
        highMotor = 0
    }
}
