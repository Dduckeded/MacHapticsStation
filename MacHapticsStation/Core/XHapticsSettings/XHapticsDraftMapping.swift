import Foundation

/// Pure draft ↔ engine-JSON mapping for the simplified settings contract.
/// Unknown keys in the engine config are preserved when applying a draft.
enum XHapticsDraftMapping {
    static let defaultHoldSec = 300
    /// Wait range for the settings slider. 0 with the toggle ON means instant
    /// sleep (watcher-enforced); the engine field still treats 0 as self-sleep
    /// disabled. Toggle OFF also writes engine 0 and never sleeps.
    static let minHoldSec = 0
    static let maxHoldSec = 300
    static let holdSecStep = 1
    static let defaultGripMode = "grip_dsp/hpss-balanced"
    static let defaultTriggerMode = "trigger_dsp/hpss-punch"
    static let defaultGripGain = 0.3
    static let defaultTriggerGain = 0.5333

    static let fallbackGripModes = [
        "grip_dsp/hpss-balanced",
        "grip_dsp/hpss-full-texture",
        "grip_dsp/hpss-rounded",
        "grip_dsp/hpss-sensitive",
        "grip_dsp/hpss-sharp",
        "grip_dsp/v1-x-grip-textured-pulse-v2",
        "grip_dsp/v2-x-grip-wide-dynamic-v1.07",
    ]

    static let fallbackTriggerModes = [
        "trigger_dsp/hpss-punch",
        "trigger_dsp/hpss-sensitive",
        "trigger_dsp/hpss-vehicle",
    ]

    /// Official FlydigiLoopback default realtime-audio configuration.
    static func defaultEngineConfig() -> [String: Any] {
        [
            "autoGain": ["profile": "auto_gain/responsive"],
            "description": ["en": "", "zh": ""],
            "displayName": ["en": "Default configuration", "zh": "默认配置"],
            "enabled": true,
            "grip": ["mix": [
                "fusion": ["enabled": true, "gain": 0.8, "profile": "fusion_dsp/texture-high"],
                "grip": ["enabled": true, "gain": 0.3, "profile": "grip_dsp/hpss-balanced"],
                "handoverMs": 70,
            ]],
            "id": "global",
            "runtime": [
                "fusionReleaseMs": 100,
                "gripActiveHoldSec": 300,
                "triggerDuckGripPct": 20,
                "triggerDuckUserIndex": -1,
                "triggerMixCurve": 1,
                "triggerMixFullPct": 20,
                "triggerMixStartPct": 10,
            ],
            "schemaVersion": 3,
            "trigger": ["mix": [
                "fusion": ["enabled": true, "gain": 0.6667, "leftWeight": 0.2, "profile": "fusion_dsp/texture-high", "rightWeight": 0.8],
                "handoverMs": 70,
                "trigger": ["enabled": true, "gain": 0.5333, "profile": "trigger_dsp/hpss-punch"],
            ]],
            "voiceVad": ["enabled": true, "profile": "voice_vad/strict"],
        ]
    }

    static func draft(from config: [String: Any], preservingHoldSec: Int? = nil) -> XHapticsDraft {
        let gripLane = lane(config, side: "grip", lane: "grip")
        let triggerLane = lane(config, side: "trigger", lane: "trigger")
        let gripMode = string(gripLane["profile"]) ?? defaultGripMode
        let triggerMode = string(triggerLane["profile"]) ?? defaultTriggerMode
        let holdSec = int(value(config, ["runtime", "gripActiveHoldSec"]), defaultHoldSec)
        // Engine 0 is ambiguous (toggle OFF or instant wait 0). Callers that
        // have a saved intent overlay autoSleep / autoSleepHoldSec afterwards.
        let rememberedHold = clampHoldSec(preservingHoldSec ?? defaultHoldSec)
        return XHapticsDraft(
            enabled: bool(config["enabled"], true),
            gripMode: gripMode,
            gripGain: clampGain(double(gripLane["gain"], defaultGripGain)),
            triggerMode: triggerMode,
            triggerGain: clampGain(double(triggerLane["gain"], defaultTriggerGain)),
            voiceSuppression: bool(value(config, ["voiceVad", "enabled"]), true),
            autoSleep: holdSec > 0,
            autoSleepHoldSec: holdSec > 0 ? clampHoldSec(holdSec) : rememberedHold
        )
    }

    /// Writes the simplified draft fields into a full engine config, leaving
    /// every other key (mix enables, fusion lanes, VAD profile, …) unchanged.
    static func apply(_ draft: XHapticsDraft, to config: [String: Any]) -> [String: Any] {
        var next = config
        next["enabled"] = draft.enabled
        next = setLane(next, side: "grip", lane: "grip", gain: clampGain(draft.gripGain), profile: nonempty(draft.gripMode))
        next = setLane(next, side: "trigger", lane: "trigger", gain: clampGain(draft.triggerGain), profile: nonempty(draft.triggerMode))
        next = write(next, ["voiceVad", "enabled"], draft.voiceSuppression)
        // The engine has no separate auto-sleep flag: 0 disables engine
        // self-sleep. Toggle OFF writes 0. Toggle ON + wait 0 also writes 0
        // because the engine cannot express instant; the app watcher pauses
        // on release. Toggle ON + wait 1–300 writes that many seconds.
        let hold = draft.autoSleep ? clampHoldSec(draft.autoSleepHoldSec) : 0
        next = write(next, ["runtime", "gripActiveHoldSec"], hold)
        return next
    }

    static func configsEqual(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        NSDictionary(dictionary: lhs).isEqual(to: rhs)
    }

    static func engineHoldSec(_ config: [String: Any]) -> Int {
        int(value(config, ["runtime", "gripActiveHoldSec"]), defaultHoldSec)
    }

    /// Gain drags are debounced. Auto-sleep wait changes use their own debounce
    /// so a drag does not PUT on every tick; the toggle stays immediate.
    static func onlySlidersChanged(from old: XHapticsDraft, to new: XHapticsDraft) -> Bool {
        var neutralizedOld = old
        var neutralizedNew = new
        neutralizedOld.gripGain = 0
        neutralizedOld.triggerGain = 0
        neutralizedNew.gripGain = 0
        neutralizedNew.triggerGain = 0
        return neutralizedOld == neutralizedNew && old != new
    }

    /// True when the only draft field that moved is the auto-sleep wait.
    /// The master toggle is not neutralized, so on/off stays on the immediate path.
    static func onlyWaitSliderChanged(from old: XHapticsDraft, to new: XHapticsDraft) -> Bool {
        guard old.autoSleepHoldSec != new.autoSleepHoldSec else { return false }
        var neutralizedOld = old
        var neutralizedNew = new
        neutralizedOld.autoSleepHoldSec = 0
        neutralizedNew.autoSleepHoldSec = 0
        return neutralizedOld == neutralizedNew
    }

    static func clampGain(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    /// Keep a wait inside the slider range, including 0 for instant sleep.
    /// Toggle OFF still writes engine 0 separately in `apply`.
    static func clampHoldSec(_ value: Int) -> Int {
        min(maxHoldSec, max(minHoldSec, value))
    }

    // MARK: - JSON helpers

    static func lane(_ config: [String: Any], side: String, lane: String) -> [String: Any] {
        (((config[side] as? [String: Any])?["mix"] as? [String: Any])?[lane] as? [String: Any]) ?? [:]
    }

    static func value(_ config: [String: Any], _ path: [String]) -> Any? {
        var current: Any = config
        for key in path {
            guard let dict = current as? [String: Any], let next = dict[key] else { return nil }
            current = next
        }
        return current
    }

    static func write(_ dict: [String: Any], _ path: [String], _ value: Any) -> [String: Any] {
        guard let head = path.first else { return dict }
        var next = dict
        if path.count == 1 {
            next[head] = value
        } else {
            let child = dict[head] as? [String: Any] ?? [:]
            next[head] = write(child, Array(path.dropFirst()), value)
        }
        return next
    }

    static func bool(_ any: Any?, _ fallback: Bool) -> Bool {
        if let value = any as? Bool { return value }
        if let number = any as? NSNumber { return number.boolValue }
        return fallback
    }

    static func int(_ any: Any?, _ fallback: Int) -> Int {
        if let value = any as? Int { return value }
        if let value = any as? Double { return Int(value) }
        if let number = any as? NSNumber { return number.intValue }
        return fallback
    }

    static func double(_ any: Any?, _ fallback: Double) -> Double {
        if let value = any as? Double { return value }
        if let value = any as? Int { return Double(value) }
        if let number = any as? NSNumber { return number.doubleValue }
        return fallback
    }

    static func string(_ any: Any?) -> String? {
        guard let value = any as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func nonempty(_ value: String) -> String? {
        value.isEmpty ? nil : value
    }

    private static func setLane(_ config: [String: Any], side: String, lane: String, gain: Double, profile: String?) -> [String: Any] {
        var sideObj = config[side] as? [String: Any] ?? [:]
        var mix = sideObj["mix"] as? [String: Any] ?? [:]
        var item = mix[lane] as? [String: Any] ?? [:]
        item["gain"] = gain
        if let profile { item["profile"] = profile }
        mix[lane] = item
        sideObj["mix"] = mix
        var next = config
        next[side] = sideObj
        return next
    }
}
