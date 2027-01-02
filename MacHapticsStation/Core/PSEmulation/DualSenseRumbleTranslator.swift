import Foundation

/// Maps a parsed DualSense output report onto two grip-rumble intensities.
///
/// DualSense adaptive-trigger motors and voice-coil haptics do not exist on a
/// typical Flydigi / Xbox-style pad, so trigger effects are folded into the
/// matching grip motor. Another worker owns `Core/HapticsForwarding/`; this
/// translator stays inside PSEmulation so the two can be merged later.
enum DualSenseRumbleTranslator {
    struct Intensities: Equatable, Sendable {
        /// Left / heavy motor, 0...1.
        var low: Float
        /// Right / light motor, 0...1.
        var high: Float

        static let zero = Intensities(low: 0, high: 0)

        var isSilent: Bool { low < 0.01 && high < 0.01 }
    }

    struct Options: Equatable, Sendable {
        /// Mix adaptive-trigger effects into grip rumble.
        var translateTriggersToRumble = true
        /// Honour DualSense `EnableRumbleEmulation` (compatible rumble is often halved).
        var applyCompatibleRumbleHalving = true
        var masterGain: Float = 1

        static let `default` = Options()
    }

    static func translate(_ state: DualSenseOutputState,
                          options: Options = .default) -> Intensities {
        var left = Float(state.rumbleLeft) / 255.0
        var right = Float(state.rumbleRight) / 255.0

        if options.applyCompatibleRumbleHalving,
           state.enableRumbleEmulation,
           !state.enableImprovedRumbleEmulation {
            left *= 0.5
            right *= 0.5
        }

        if options.translateTriggersToRumble {
            if state.allowLeftTriggerFFB || state.leftTrigger.isActive {
                left = max(left, state.leftTrigger.translatedIntensity)
            }
            if state.allowRightTriggerFFB || state.rightTrigger.isActive {
                right = max(right, state.rightTrigger.translatedIntensity)
            }
        }

        let gain = min(1, max(0, options.masterGain))
        return Intensities(
            low: min(1, max(0, left * gain)),
            high: min(1, max(0, right * gain))
        )
    }
}
