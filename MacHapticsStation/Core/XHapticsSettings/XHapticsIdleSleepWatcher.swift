import Foundation

/// App-side idle sleep. The engine's own `gripActiveHoldSec` is still written
/// through the settings PUT; this watcher covers the live session when that
/// timeout is missing, stale, or not applied until the next engine restart.
///
/// The engine treats `gripActiveHoldSec` 0 as auto-sleep disabled, so toggle
/// ON + wait 0 (instant sleep) is enforced here: poll the bridge quickly and
/// pause as soon as a sample is idle. Toggle OFF leaves the watcher idle.
///
/// Polls the xinput-bridge state file off the main actor. When the pad stays
/// idle for the configured wait, it pauses the realtime-audio lane through the
/// same global configuration API the settings page uses, then restores the
/// previous `enabled` flag (or lane gains) on the next input.
final class XHapticsIdleSleepWatcher: @unchecked Sendable {
    static let shared = XHapticsIdleSleepWatcher()

    private let queue = DispatchQueue(label: "local.machaptics.xhaptics.idle-sleep")
    private let client = XHapticsClient()
    private var timer: DispatchSourceTimer?
    private var running = false
    private var pausedByWatcher = false
    private var restoreEnabled = true
    private var restoreGripGain: Double?
    private var restoreTriggerGain: Double?
    private var pauseUsesEnabled = true
    private var idleSince: Date?
    private var lastButtons: UInt16 = 0
    private var lastLT: UInt8 = 0
    private var lastRT: UInt8 = 0
    private var lastLX: Int16 = 0
    private var lastLY: Int16 = 0
    private var lastRX: Int16 = 0
    private var lastRY: Int16 = 0
    private var haveSample = false
    private var busy = false
    private var scheduledPollInterval: TimeInterval = 0.75

    /// Cheap cadence while auto-sleep is off or waiting 1–300 s.
    private let normalPollInterval: TimeInterval = 0.75
    /// Instant mode (toggle ON + wait 0) needs a short poll so release → pause
    /// feels immediate. 125 ms sits in the requested 100–150 ms band.
    private let instantPollInterval: TimeInterval = 0.125
    /// Instant mode pauses on the first idle poll. No extra grace: the poll
    /// interval already ignores tap gaps shorter than ~125 ms, and a 100–200 ms
    /// hold-off would delay the release-to-stop the user asked for.
    private let instantIdleWait: TimeInterval = 0
    private let stickDeadzone: Int16 = 4000
    private let triggerDeadzone: UInt8 = 8
    private let staleMs: UInt64 = 2000

    private init() {}

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        queue.sync {
            stopLocked(resumeIfPaused: true)
        }
    }

    /// Settings just pushed the user's draft, which restores `enabled`. If the
    /// pad is still idle the next tick will pause again. Also pick up a wait
    /// change so instant mode can switch to the fast poll without waiting out
    /// a leftover 0.75 s timer.
    func noteConfigPushed() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pausedByWatcher = false
            self.reschedulePollIfNeededLocked()
        }
    }

    private func startLocked() {
        guard timer == nil else { return }
        running = true
        let interval = desiredPollInterval()
        scheduledPollInterval = interval
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        self.timer = timer
        timer.resume()
    }

    /// Instant sleep needs the fast poll; every other intent stays on 0.75 s.
    private func desiredPollInterval() -> TimeInterval {
        let intent = XHapticsAutoSleepIntent.current()
        if intent.autoSleep, intent.holdSec == 0 {
            return instantPollInterval
        }
        return normalPollInterval
    }

    private func reschedulePollIfNeededLocked() {
        let desired = desiredPollInterval()
        guard desired != scheduledPollInterval, let timer else { return }
        scheduledPollInterval = desired
        timer.schedule(deadline: .now() + desired, repeating: desired)
    }

    private func stopLocked(resumeIfPaused: Bool) {
        running = false
        timer?.cancel()
        timer = nil
        idleSince = nil
        haveSample = false
        if resumeIfPaused, pausedByWatcher, XHapticsLauncher.engineRunning() {
            Task {
                let resumed = await self.resumeEngine()
                self.queue.async {
                    if resumed { self.pausedByWatcher = false }
                }
            }
        } else {
            pausedByWatcher = false
        }
    }

    private func tick() {
        guard running else { return }
        reschedulePollIfNeededLocked()
        guard !busy else { return }
        guard XHapticsLauncher.engineRunning() else {
            idleSince = nil
            haveSample = false
            pausedByWatcher = false
            return
        }

        let intent = XHapticsAutoSleepIntent.current()
        // Toggle OFF: never sleep. Toggle ON + wait 0 stays enabled here so
        // instant mode can pause; the engine field is 0 in both of those cases.
        guard intent.autoSleep else {
            idleSince = nil
            if pausedByWatcher {
                busy = true
                Task {
                    let resumed = await self.resumeEngine()
                    self.queue.async {
                        if resumed { self.pausedByWatcher = false }
                        self.busy = false
                    }
                }
            }
            return
        }

        guard let sample = Self.readBridgeState() else {
            // Bridge file missing or unreadable: do not guess idle.
            return
        }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let fresh = nowMs >= sample.updatedMs && nowMs - sample.updatedMs < staleMs
        guard fresh else { return }

        let active = sampleIsActive(sample)
        if active {
            idleSince = nil
            if pausedByWatcher {
                busy = true
                Task {
                    let resumed = await self.resumeEngine()
                    self.queue.async {
                        if resumed { self.pausedByWatcher = false }
                        self.busy = false
                    }
                }
            }
            return
        }

        if idleSince == nil { idleSince = Date() }
        let idleFor = Date().timeIntervalSince(idleSince ?? Date())
        let wait = intent.holdSec <= 0 ? instantIdleWait : Double(intent.holdSec)
        if !pausedByWatcher, idleFor >= wait {
            busy = true
            Task {
                let paused = await self.pauseEngine()
                self.queue.async {
                    if paused { self.pausedByWatcher = true }
                    self.busy = false
                }
            }
        }
    }

    private func sampleIsActive(_ sample: BridgeSample) -> Bool {
        defer {
            lastButtons = sample.buttons
            lastLT = sample.lt
            lastRT = sample.rt
            lastLX = sample.lx
            lastLY = sample.ly
            lastRX = sample.rx
            lastRY = sample.ry
            haveSample = true
        }
        if sample.connected == 0 { return false }
        if sample.buttons != 0 { return true }
        if sample.lt > triggerDeadzone || sample.rt > triggerDeadzone { return true }
        if stickActive(sample.lx) || stickActive(sample.ly) { return true }
        if stickActive(sample.rx) || stickActive(sample.ry) { return true }
        if haveSample {
            if sample.buttons != lastButtons || sample.lt != lastLT || sample.rt != lastRT { return true }
            if sample.lx != lastLX || sample.ly != lastLY || sample.rx != lastRX || sample.ry != lastRY { return true }
        }
        return false
    }

    private func stickActive(_ value: Int16) -> Bool {
        Int32(value).magnitude > UInt32(stickDeadzone)
    }

    private func pauseEngine() async -> Bool {
        do {
            try await client.connect(timeout: 1.5)
            let path = "/api/v1/xhaptics/realtime-audio/configurations/global"
            let snap = try await client.get(path)
            guard var config = snap["config"] as? [String: Any] else { return false }
            let revision = snap["revision"] as? Int ?? 0
            restoreEnabled = XHapticsDraftMapping.bool(config["enabled"], true)
            restoreGripGain = XHapticsDraftMapping.double(
                XHapticsDraftMapping.lane(config, side: "grip", lane: "grip")["gain"],
                XHapticsDraftMapping.defaultGripGain
            )
            restoreTriggerGain = XHapticsDraftMapping.double(
                XHapticsDraftMapping.lane(config, side: "trigger", lane: "trigger")["gain"],
                XHapticsDraftMapping.defaultTriggerGain
            )
            if restoreEnabled {
                pauseUsesEnabled = true
                config["enabled"] = false
            } else {
                // User already disabled the lane; still drop gains so a later
                // enable does not keep feeding audio while idle.
                pauseUsesEnabled = false
                config = setLaneGain(config, side: "grip", lane: "grip", gain: 0)
                config = setLaneGain(config, side: "trigger", lane: "trigger", gain: 0)
            }
            config["id"] = "global"
            _ = try await put(path, config: config, revision: revision)
            return true
        } catch {
            return false
        }
    }

    private func resumeEngine() async -> Bool {
        do {
            try await client.connect(timeout: 1.5)
            let path = "/api/v1/xhaptics/realtime-audio/configurations/global"
            let snap = try await client.get(path)
            guard var config = snap["config"] as? [String: Any] else { return false }
            let revision = snap["revision"] as? Int ?? 0
            if pauseUsesEnabled {
                config["enabled"] = restoreEnabled
            }
            if let grip = restoreGripGain {
                config = setLaneGain(config, side: "grip", lane: "grip", gain: grip)
            }
            if let trigger = restoreTriggerGain {
                config = setLaneGain(config, side: "trigger", lane: "trigger", gain: trigger)
            }
            config["id"] = "global"
            _ = try await put(path, config: config, revision: revision)
            return true
        } catch {
            // Keep paused so the next active sample retries resume.
            return false
        }
    }

    private func put(_ path: String, config: [String: Any], revision: Int) async throws -> [String: Any] {
        do {
            return try await client.put(path, body: ["config": config, "expectedRevision": revision])
        } catch {
            let snap = try await client.get(path)
            let next = snap["revision"] as? Int ?? revision
            return try await client.put(path, body: ["config": config, "expectedRevision": next])
        }
    }

    private func setLaneGain(_ config: [String: Any], side: String, lane: String, gain: Double) -> [String: Any] {
        var sideObj = config[side] as? [String: Any] ?? [:]
        var mix = sideObj["mix"] as? [String: Any] ?? [:]
        var item = mix[lane] as? [String: Any] ?? [:]
        item["gain"] = gain
        mix[lane] = item
        sideObj["mix"] = mix
        var next = config
        next[side] = sideObj
        return next
    }

    private struct BridgeSample {
        var buttons: UInt16
        var lt: UInt8
        var rt: UInt8
        var lx: Int16
        var ly: Int16
        var rx: Int16
        var ry: Int16
        var connected: UInt8
        var updatedMs: UInt64
    }

    private static func readBridgeState() -> BridgeSample? {
        let url = XHapticsInstallConfig.current.prefix.appending(path: "drive_c/flydigi-xinput.bin")
        guard let data = try? Data(contentsOf: url), data.count >= 30 else { return nil }
        let magic = data.prefix(4)
        guard magic.elementsEqual([0x46, 0x44, 0x58, 0x49]) else { return nil } // FDXI
        return data.withUnsafeBytes { raw -> BridgeSample? in
            guard raw.count >= 30 else { return nil }
            return BridgeSample(
                buttons: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self)),
                lt: raw.load(fromByteOffset: 10, as: UInt8.self),
                rt: raw.load(fromByteOffset: 11, as: UInt8.self),
                lx: Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: Int16.self)),
                ly: Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 14, as: Int16.self)),
                rx: Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: Int16.self)),
                ry: Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 18, as: Int16.self)),
                connected: raw.load(fromByteOffset: 20, as: UInt8.self),
                updatedMs: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 22, as: UInt64.self))
            )
        }
    }
}

/// Last auto-sleep choice from the settings page. Survives engine config
/// reloads that still report `gripActiveHoldSec` = 0, including toggle ON +
/// wait 0 (instant sleep), which the engine cannot distinguish from OFF.
enum XHapticsAutoSleepIntent {
    struct Snapshot: Equatable {
        var autoSleep: Bool
        var holdSec: Int
    }

    static var url: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacHapticsStation")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "xhaptics-autosleep.json")
    }

    static func load() -> Snapshot {
        current()
    }

    static func loadIfPresent() -> Snapshot? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let autoSleep = XHapticsDraftMapping.bool(obj["autoSleep"], true)
        let hold = XHapticsDraftMapping.clampHoldSec(
            XHapticsDraftMapping.int(obj["holdSec"], XHapticsDraftMapping.defaultHoldSec)
        )
        return Snapshot(autoSleep: autoSleep, holdSec: hold)
    }

    /// Settings-page intent if the user has saved one; otherwise the engine file.
    static func current() -> Snapshot {
        if let saved = loadIfPresent() { return saved }
        return fromEngineFile() ?? Snapshot(autoSleep: true, holdSec: XHapticsDraftMapping.defaultHoldSec)
    }

    static func fromEngineFile() -> Snapshot? {
        guard let root = XHapticsEngineDataRoot.url() else { return nil }
        let file = root.appending(path: "realtime-audio/configurations/global.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let config = (obj["config"] as? [String: Any]) ?? obj
        let hold = XHapticsDraftMapping.engineHoldSec(config)
        return Snapshot(autoSleep: hold > 0, holdSec: hold > 0 ? XHapticsDraftMapping.clampHoldSec(hold) : XHapticsDraftMapping.defaultHoldSec)
    }

    static func save(autoSleep: Bool, holdSec: Int) {
        let payload: [String: Any] = [
            "autoSleep": autoSleep,
            "holdSec": XHapticsDraftMapping.clampHoldSec(holdSec),
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
