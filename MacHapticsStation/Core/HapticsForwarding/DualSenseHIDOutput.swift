import Foundation
import IOKit
import IOKit.hid

// MARK: - DualSense raw HID output reports
//
// Report layout from SDL_hidapi_ps5.c (verified copy on disk):
//   USB: 48 bytes, report ID 0x02, effects struct at offset 1.
//   BT:  78 bytes, report ID 0x31, [1] = tag/sequence, [2] = 0x10 magic,
//        effects at offset 3, CRC-32 (with a 0xA2 hidp header byte prepended)
//        over the first 74 bytes stored little-endian at [74...77].
// Effects struct: [0] enableBits1, [1] enableBits2, [2] rumbleRight (fine),
// [3] rumbleLeft (coarse), [10...20] right trigger effect, [21...31] left
// trigger effect, [38] enableBits3.
//
// Rumble uses the compatibility path (enableBits1 |= 0x03, values >> 1) that
// SDL uses for unknown firmware; adaptive-trigger effects are driven through
// GameController's GCDualSenseAdaptiveTrigger (vibration mode) whenever the
// pad is GC-visible, which is the normal case on macOS.

enum DualSenseOutputReport {
    /// Standard CRC-32 (reflected, poly 0xEDB88320, init/xor 0xFFFFFFFF) as
    /// used by SDL and the DualSense Bluetooth framing.
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }

    static func bluetoothReport(sequence: UInt8, rumbleLeft: UInt8, rumbleRight: UInt8) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: 78)
        data[0] = 0x31
        data[1] = sequence & 0x0F
        data[2] = 0x10
        fillEffects(&data, offset: 3, rumbleLeft: rumbleLeft, rumbleRight: rumbleRight)
        var crcInput = [0xA2] + data[0..<(78 - 4)]
        let crc = crc32(crcInput)
        crcInput.removeAll()
        withUnsafeBytes(of: crc.littleEndian) { raw in
            for (i, byte) in raw.enumerated() { data[74 + i] = byte }
        }
        return data
    }

    static func usbReport(rumbleLeft: UInt8, rumbleRight: UInt8) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: 48)
        data[0] = 0x02
        fillEffects(&data, offset: 1, rumbleLeft: rumbleLeft, rumbleRight: rumbleRight)
        return data
    }

    private static func fillEffects(_ data: inout [UInt8], offset: Int, rumbleLeft: UInt8, rumbleRight: UInt8) {
        // enableBits1: 0x01 rumble emulation, 0x02 disable audio haptics.
        data[offset] |= 0x03
        data[offset + 2] = rumbleRight
        data[offset + 3] = rumbleLeft
    }
}
