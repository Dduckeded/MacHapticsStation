import Foundation

// MARK: - Flydigi V2 motor packet parsing
//
// Wire format (SDL_hidapi_flydigi.c + the station's own FlydigiRumbleOutput):
//   [reportID 0x03, 0x5A, 0xA5, command, length, payload...]
// The APEX 6 (0x37D7:0x2502) uses *unnumbered* reports, so on the wire the
// leading 0x03 may be 0x00 or absent. The parser tolerates all three shapes.
//
// Known commands:
//   0x12 haptic (len 6): payload[0] = coarse/grip-left motor, payload[1] =
//        fine/grip-right motor, 0...255 — the same packet the station's
//        direct Flydigi path sends.
//   0x1C acquire (len 23): third-party takeover heartbeat; no haptic data.
//   0x53 motor mapping: engine-proprietary routing config; the engine expects
//        a 64-byte 0xA3 response echoing the active slot. Not emulated by
//        default — logged for protocol learning.
// Everything else is logged (rate-limited) so live captures can extend this
// table, in particular the trigger-motor command the engine uses.

struct FlydigiMotorPacket: Equatable {
    enum Kind: Equatable {
        case haptic(low: UInt8, high: UInt8)
        case acquire(on: Bool)
        case motorMapping
        case unknown(command: UInt8)
    }

    var kind: Kind
    /// Raw command payload after the 5-byte header, for logging/learning.
    var payload: [UInt8]

    /// Parses one output report body. `reportID` is the HID report ID the
    /// write came in on (0 for unnumbered reports).
    static func parse(reportID: UInt32, bytes: [UInt8]) -> FlydigiMotorPacket? {
        var body = bytes
        // Numbered reports carry the 0x03 command ID as the report ID byte
        // at the head of the buffer; unnumbered ones may carry 0x00 or the
        // magic directly.
        if body.first == 0x03 || body.first == 0x00 {
            body.removeFirst()
        } else if reportID != 0 && reportID != 0x03 && Int(reportID) != (bytes.first.map(Int.init) ?? -1) {
            // Unrelated report ID (e.g. DualSense-style 0x31): not ours.
            if body.first != 0x5A { return nil }
        }
        guard body.count >= 4, body[0] == 0x5A, body[1] == 0xA5 else { return nil }
        let command = body[2]
        let payload = Array(body.dropFirst(4))
        switch command {
        case 0x12:
            let low = payload.count > 0 ? payload[0] : 0
            let high = payload.count > 1 ? payload[1] : 0
            return FlydigiMotorPacket(kind: .haptic(low: low, high: high), payload: payload)
        case 0x1C:
            let on = payload.first.map { $0 != 0 } ?? false
            return FlydigiMotorPacket(kind: .acquire(on: on), payload: payload)
        case 0x53:
            return FlydigiMotorPacket(kind: .motorMapping, payload: payload)
        default:
            return FlydigiMotorPacket(kind: .unknown(command: command), payload: payload)
        }
    }

    /// Best-effort 64-byte 0xA3 response for a 0x53 motor-mapping write:
    /// echoes the request payload after the 0x5A 0xA5 0xA3 header. UNVERIFIED
    /// against real firmware — only used when
    /// `HapticsForwardingConfig.virtualPadEchoMapping` is on.
    static func mappingEchoResponse(to request: FlydigiMotorPacket) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 64)
        out[0] = 0x5A
        out[1] = 0xA5
        out[2] = 0xA3
        let n = min(request.payload.count, 60)
        if n > 0 {
            out.replaceSubrange(3..<(3 + n), with: request.payload.prefix(n))
        }
        return out
    }
}
