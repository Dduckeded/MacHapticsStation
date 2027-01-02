import Foundation

// Unit tests for the haptics forwarding layer (Core/HapticsForwarding/).
// Pure logic only — no HID device is opened, no virtual pad published, no
// rumble sent. Run:
//
//   xcrun swiftc -parse-as-library -O -target arm64-apple-macosx14.2 \
//     -framework GameController -framework IOKit -framework CoreHaptics -framework ForceFeedback \
//     Tools/test-forwarding.swift \
//     MacHapticsStation/Core/Contracts.swift \
//     MacHapticsStation/Core/ControllerStore.swift \
//     MacHapticsStation/Core/BluetoothReconnectStore.swift \
//     MacHapticsStation/Core/ControllerDetector.swift \
//     MacHapticsStation/Core/HapticsForwarding/*.swift \
//     -o /tmp/mhs-test-forwarding && /tmp/mhs-test-forwarding

@main
struct TestForwarding {
    static var failures = 0

    static func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        if condition {
            print("ok   \(name)")
        } else {
            failures += 1
            print("FAIL \(name) \(detail())")
        }
    }

    static func approx(_ a: Float, _ b: Float, eps: Float = 0.002) -> Bool {
        abs(a - b) <= eps
    }

    static func main() {
        testTranslator()
        testLevelsAndScalers()
        testFlydigiPacketParsing()
        testVirtualPadDescriptors()
        testDualSenseReports()
        testRouting()
        testWaveParsing()
        testConfigRoundTrip()
        testMappingEcho()

        if failures == 0 {
            print("all forwarding tests passed")
            exit(0)
        }
        print("\(failures) forwarding test(s) failed")
        exit(1)
    }

    // MARK: Translator

    static func testTranslator() {
        let t = HapticChannelTranslator()

        // samples [0, 1]: rms = √0.5 ≈ 0.7071, peak = 1 → 0.8536 → ^0.75 ≈ 0.888
        let frame = t.frame(from: WaveBatch(
            triggerLeft: [0, 1], triggerRight: [0.5, -0.5],
            gripLeft: [0.25], gripRight: [1, 1, 1], triggerMono: nil, gripMono: nil
        ))
        check("triggerLeft blend+gamma", approx(frame.triggerLeft, 0.888), "got \(frame.triggerLeft)")
        // [0.5,-0.5]: rms 0.5, peak 0.5 → 0.5 → 0.5^0.75 ≈ 0.5946
        check("triggerRight symmetric", approx(frame.triggerRight, 0.5946), "got \(frame.triggerRight)")
        // [0.25]: 0.25^0.75 ≈ 0.3536
        check("gripLeft small", approx(frame.gripLeft, 0.3536), "got \(frame.gripLeft)")
        check("gripRight clamps to 1", approx(frame.gripRight, 1.0), "got \(frame.gripRight)")

        // Deadzone: below 0.02 intensity → 0.
        let quiet = t.frame(from: WaveBatch(
            triggerLeft: [0.01], triggerRight: [], gripLeft: [0.005], gripRight: [], triggerMono: nil, gripMono: nil
        ))
        check("deadzone silences quiet channels", quiet.triggerLeft == 0 && quiet.gripLeft == 0)

        // Non-finite samples are treated as 0, not NaN.
        let nan = t.frame(from: WaveBatch(
            triggerLeft: [Float.nan], triggerRight: [], gripLeft: [], gripRight: [],
            triggerMono: nil, gripMono: nil
        ))
        check("nan samples → zero", nan.triggerLeft == 0)

        // Motor packet frame: 0x80 coarse → (128/255)^0.75 ≈ 0.597
        let packetFrame = t.frame(lowMotor: 0x80, highMotor: 0xFF)
        check("packet gripLeft", approx(packetFrame.gripLeft, 0.597), "got \(packetFrame.gripLeft)")
        check("packet gripRight full", approx(packetFrame.gripRight, 1.0))
        check("packet triggers empty", packetFrame.triggerLeft == 0 && packetFrame.triggerRight == 0)
    }

    static func testLevelsAndScalers() {
        let t = HapticChannelTranslator()
        let frame = HapticFrame(triggerLeft: 0.6, triggerRight: 0.2, gripLeft: 0.8, gripRight: 0.4)
        let levels = t.levels(for: frame)
        check("lowMotor grip average", approx(levels.lowMotor, 0.6), "got \(levels.lowMotor)")
        check("highMotor trigger average", approx(levels.highMotor, 0.4), "got \(levels.highMotor)")
        check("leftHandle", approx(levels.leftHandle, 0.8))
        check("rightTrigger", approx(levels.rightTrigger, 0.2))
        check("combined max", approx(levels.combined, 0.8))

        check("ff magnitude full", t.ffMagnitude(intensity: 1) == 10_000)
        check("ff magnitude half", t.ffMagnitude(intensity: 0.5) == 5_000)
        check("ff magnitude clamps", t.ffMagnitude(intensity: 2) == 10_000)
        check("dualsense byte full >> 1", t.dualSenseRumbleByte(intensity: 1) == 127)
        check("dualsense byte zero", t.dualSenseRumbleByte(intensity: 0) == 0)
    }

    // MARK: Flydigi packets

    static func testFlydigiPacketParsing() {
        // Numbered report: [0x03, 5A A5, 12, 06, low, high, …]
        let numbered = FlydigiMotorPacket.parse(
            reportID: 0x03,
            bytes: [0x03, 0x5A, 0xA5, 0x12, 0x06, 0x80, 0x40, 0, 0, 0]
        )
        check("numbered haptic packet", numbered?.kind == .haptic(low: 0x80, high: 0x40), "got \(String(describing: numbered?.kind))")

        // Unnumbered: leading 0x00, magic follows.
        let unnumbered = FlydigiMotorPacket.parse(
            reportID: 0,
            bytes: [0x00, 0x5A, 0xA5, 0x12, 0x06, 0x10, 0x20]
        )
        check("unnumbered haptic packet", unnumbered?.kind == .haptic(low: 0x10, high: 0x20))

        // Magic-only body (no leading report byte at all).
        let bare = FlydigiMotorPacket.parse(reportID: 0, bytes: [0x5A, 0xA5, 0x1C, 23, 1, 0x53, 0x44, 0x4C])
        check("bare acquire packet", bare?.kind == .acquire(on: true), "got \(String(describing: bare?.kind))")

        // Motor mapping is recognized and kept for learning.
        let mapping = FlydigiMotorPacket.parse(reportID: 0, bytes: [0x5A, 0xA5, 0x53, 10, 1, 2, 3])
        check("motor mapping packet", mapping?.kind == .motorMapping)

        // Unknown command is surfaced, not dropped.
        let unknown = FlydigiMotorPacket.parse(reportID: 0, bytes: [0x5A, 0xA5, 0x77, 1, 9])
        check("unknown command kept", unknown?.kind == .unknown(command: 0x77))

        // Garbage is rejected.
        check("garbage rejected", FlydigiMotorPacket.parse(reportID: 0, bytes: [1, 2, 3, 4]) == nil)
        check("empty rejected", FlydigiMotorPacket.parse(reportID: 0, bytes: []) == nil)
    }

    static func testMappingEcho() {
        let request = FlydigiMotorPacket.parse(reportID: 0, bytes: [0x5A, 0xA5, 0x53, 4, 0xAA, 0xBB])!
        let echo = FlydigiMotorPacket.mappingEchoResponse(to: request)
        check("echo length 64", echo.count == 64)
        check("echo header", echo[0] == 0x5A && echo[1] == 0xA5 && echo[2] == 0xA3)
        check("echo payload mirrors request", echo[3] == 0xAA && echo[4] == 0xBB)
    }

    // MARK: Virtual pad descriptors

    static func testVirtualPadDescriptors() {
        let ffa0 = FlydigiVirtualPad.ffa0Descriptor
        let expectedFFA0: [UInt8] = [
            0x05, 0xA0, 0xFF, 0x09, 0x01, 0xA1, 0x01,
            0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x20,
            0x09, 0x01, 0x81, 0x02, 0x09, 0x01, 0x91, 0x02, 0xC0,
        ]
        check("FFA0 descriptor bytes", ffa0 == expectedFFA0, "got \(ffa0.map { String(format: "%02X", $0) })")

        let ffee = FlydigiVirtualPad.ffeeDescriptor
        check("FFEE page", ffee[1] == 0xEE && ffee[2] == 0xFF)
        check("FFEE report count 64", ffee.contains(0x95) && ffee[ffee.firstIndex(of: 0x95)! + 1] == 64)
        // Balanced input/output usage pairs.
        let inputs = ffee.filter { $0 == 0x81 }.count
        let outputs = ffee.filter { $0 == 0x91 }.count
        check("FFEE has one input and one output", inputs == 1 && outputs == 1)
    }

    // MARK: DualSense reports

    static func testDualSenseReports() {
        // Standard CRC-32 test vector.
        let vector = Array("123456789".utf8)
        check("crc32 vector", DualSenseOutputReport.crc32(vector) == 0xCBF43926,
              String(format: "got %08X", DualSenseOutputReport.crc32(vector)))

        let usb = DualSenseOutputReport.usbReport(rumbleLeft: 0x40, rumbleRight: 0x80)
        check("usb report length", usb.count == 48)
        check("usb report id 0x02", usb[0] == 0x02)
        check("usb enable bits", usb[1] == 0x03)
        check("usb rumble right at effects[2]", usb[3] == 0x80)
        check("usb rumble left at effects[3]", usb[4] == 0x40)

        let bt = DualSenseOutputReport.bluetoothReport(sequence: 7, rumbleLeft: 0x11, rumbleRight: 0x22)
        check("bt report length", bt.count == 78)
        check("bt report id 0x31", bt[0] == 0x31)
        check("bt sequence", bt[1] == 0x07)
        check("bt magic 0x10", bt[2] == 0x10)
        check("bt rumble bytes", bt[5] == 0x22 && bt[6] == 0x11)
        // CRC must verify against 0xA2 || report[0...73].
        let crc = DualSenseOutputReport.crc32([0xA2] + Array(bt[0..<74]))
        let stored = UInt32(bt[74]) | UInt32(bt[75]) << 8 | UInt32(bt[76]) << 16 | UInt32(bt[77]) << 24
        check("bt crc verifies", crc == stored, String(format: "computed %08X stored %08X", crc, stored))
    }

    // MARK: Routing

    static func savedPad(vid: Int, pid: Int, serial: String = "abc", btOnly: Bool = false) -> SavedController {
        SavedController(
            id: btOnly ? SavedController.bluetoothOnlyID(address: "AA:BB:CC:DD:EE:FF")
                : ControllerDetector.makeID(vendorID: vid, productID: pid, serial: serial),
            name: "pad",
            vendorID: vid,
            productID: pid,
            serialNumber: btOnly ? nil : serial
        )
    }

    static func livePad(vid: Int, pid: Int, serial: String = "abc", rank: Int = 1) -> LivePadIdentity {
        LivePadIdentity(vendorID: vid, productID: pid, serial: serial, transport: .usb, recencyRank: rank)
    }

    static func testRouting() {
        let config = HapticsForwardingConfig()

        // Non-Flydigi saved + live → active.
        let xbox = savedPad(vid: 0x045E, pid: 0x0B12)
        let active = ForwardingRouter.decide(
            saved: [xbox], live: [livePad(vid: 0x045E, pid: 0x0B12)], config: config
        )
        check("xbox pad activates", active.activate && active.targets.count == 1, active.reason)

        // Flydigi-only → inactive, direct path.
        let flydigi = savedPad(vid: 0x37D7, pid: 0x2502)
        let flydigiOnly = ForwardingRouter.decide(
            saved: [flydigi], live: [livePad(vid: 0x37D7, pid: 0x2502)], config: config
        )
        check("flydigi-only stays direct", !flydigiOnly.activate, flydigiOnly.reason)

        // Mixed: engine drives the Flydigi pad, forwarding also targets Xbox.
        let mixed = ForwardingRouter.decide(
            saved: [flydigi, xbox],
            live: [livePad(vid: 0x37D7, pid: 0x2502), livePad(vid: 0x045E, pid: 0x0B12)],
            config: config
        )
        check("mixed activates for non-flydigi", mixed.activate && mixed.targets.count == 1, mixed.reason)

        // Saved but not live → inactive.
        let absent = ForwardingRouter.decide(saved: [xbox], live: [], config: config)
        check("absent pad inactive", !absent.activate, absent.reason)

        // Unsaved live pad is not a target.
        let unsaved = ForwardingRouter.decide(saved: [flydigi], live: [livePad(vid: 0x045E, pid: 0x0B12)], config: config)
        check("unsaved live pad not forwarded", !unsaved.activate, unsaved.reason)

        // Multi-pad: all vs most recent.
        let ds4 = savedPad(vid: 0x054C, pid: 0x09CC, serial: "ds")
        let allPads = ForwardingRouter.decide(
            saved: [xbox, ds4],
            live: [livePad(vid: 0x045E, pid: 0x0B12, rank: 5), livePad(vid: 0x054C, pid: 0x09CC, serial: "ds", rank: 9)],
            config: config
        )
        check("allActive forwards both", allPads.activate && allPads.targets.count == 2, allPads.reason)

        var recentOnly = config
        recentOnly.multiPadPolicy = .mostRecent
        let mostRecent = ForwardingRouter.decide(
            saved: [xbox, ds4],
            live: [livePad(vid: 0x045E, pid: 0x0B12, rank: 5), livePad(vid: 0x054C, pid: 0x09CC, serial: "ds", rank: 9)],
            config: recentOnly
        )
        check("mostRecent picks newest", mostRecent.activate && mostRecent.targets.count == 1
              && mostRecent.targets.first?.identity.vendorID == 0x054C, mostRecent.reason)

        // Disabled config → inactive.
        var off = config
        off.enabled = false
        let disabled = ForwardingRouter.decide(saved: [xbox], live: [livePad(vid: 0x045E, pid: 0x0B12)], config: off)
        check("disabled config inactive", !disabled.activate)

        // Bluetooth-only saves can't be driven.
        let btOnly = savedPad(vid: 0x054C, pid: 0x09CC, serial: "x", btOnly: true)
        let bt = ForwardingRouter.decide(saved: [btOnly], live: [], config: config)
        check("bluetooth-only save skipped", !bt.activate, bt.reason)

        // Flydigi Bluetooth vendor id counts as Flydigi.
        let btFlydigi = savedPad(vid: 0x3537, pid: 0x2502)
        let btDecision = ForwardingRouter.decide(
            saved: [btFlydigi], live: [livePad(vid: 0x3537, pid: 0x2502)], config: config
        )
        check("flydigi bt vendor id direct", !btDecision.activate, btDecision.reason)
    }

    // MARK: Wave parsing

    static func testWaveParsing() {
        let waves: [String: Any] = [
            "audioIn": [0.1, -0.2],
            "triggerLeftOut": [0.0, 0.5, 1.0],
            "triggerRightOut": [-0.25],
            "gripLeftOut": [0.75],
            "gripRightOut": [0.0, 0.0],
        ]
        let batch = EngineWaveMonitor.parseWaves(waves)
        check("wave channels parsed",
              batch.triggerLeft.count == 3 && batch.triggerRight.count == 1
                  && batch.gripLeft.count == 1 && batch.gripRight.count == 2)
        check("wave values", batch.triggerLeft == [0.0, 0.5, 1.0] && batch.gripLeft == [0.75])
        check("wave not empty", !batch.isEmpty)

        // Legacy mono channels.
        let mono = EngineWaveMonitor.parseWaves(["triggerOut": [0.4], "gripOut": [0.8]])
        check("mono fallback", mono.triggerMono == [0.4] && mono.gripMono == [0.8])
        let monoFrame = HapticChannelTranslator().frame(from: mono)
        check("mono frame fills both sides",
              approx(monoFrame.triggerLeft, monoFrame.triggerRight) && approx(monoFrame.gripLeft, monoFrame.gripRight))

        // Non-numeric junk is dropped.
        let junk = EngineWaveMonitor.parseWaves(["triggerLeftOut": [0.5, "x", NSNull(), 0.25]])
        check("junk samples dropped", junk.triggerLeft.count == 2, "got \(junk.triggerLeft)")
    }

    // MARK: Config

    static func testConfigRoundTrip() {
        var config = HapticsForwardingConfig()
        config.enabled = false
        config.gamma = 1.2
        config.gains.trigger = 0.7
        config.multiPadPolicy = .mostRecent
        config.source = .virtualPadPackets
        config.dualSenseTriggerFrequency = 0.6

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        guard let data = try? encoder.encode(config),
              let decoded = try? decoder.decode(HapticsForwardingConfig.self, from: data) else {
            check("config round trip", false, "encode/decode threw")
            return
        }
        check("config round trip", decoded == config, "\(decoded) != \(config)")

        // Defaults decode from an empty object (forward compatibility).
        guard let empty = try? decoder.decode(HapticsForwardingConfig.self, from: Data("{}".utf8)) else {
            check("config defaults from empty json", false)
            return
        }
        check("config defaults from empty json",
              empty.enabled && empty.source == .waveTelemetry && empty.multiPadPolicy == .allActive)
    }
}
