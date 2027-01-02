import Foundation

/// DualSense USB / Bluetooth identity and HID report constants.
///
/// USB identity matches a genuine DualSense (`054C:0CE6`) and OJD 0.9.3's
/// `DualSenseCompatible` virtual-device file. Bluetooth PID `0x0CE7` is accepted
/// when parsing reports from a wireless pad; OJD publishes the USB persona.
enum DualSenseHID {
    static let sonyVendorID = 0x054C
    static let usbProductID = 0x0CE6
    static let bluetoothProductID = 0x0CE7
    static let edgeUSBProductID = 0x0DF2
    static let usbProductName = "DualSense Wireless Controller"
    static let usbManufacturer = "Sony Interactive Entertainment"

    /// USB input report: ID `0x01` + 63-byte `USBGetStateData`.
    static let usbInputReportID: UInt8 = 0x01
    static let usbInputPayloadLength = 63

    /// USB output report: ID `0x02` + 47-byte `SetStateData` (genuine DualSense).
    static let usbOutputReportID: UInt8 = 0x02
    static let setStateLength = 47

    /// Bluetooth full output report: ID `0x31` + tag + 47-byte state + CRC-32.
    static let bluetoothOutputReportID: UInt8 = 0x31
    static let bluetoothOutputLength = 78

    /// Genuine USB HID descriptor length used by strict DualSense titles.
    static let genuineUSBDescriptorLength = 273

    static func isSonyPlayStationPad(vendorID: Int?, productID: Int?) -> Bool {
        guard vendorID == sonyVendorID, let productID else { return false }
        switch productID {
        case usbProductID, bluetoothProductID, edgeUSBProductID, 0x05C4, 0x09CC, 0x0BA0:
            return true
        default:
            return false
        }
    }

    static func isDualSenseFamily(vendorID: Int?, productID: Int?) -> Bool {
        guard vendorID == sonyVendorID, let productID else { return false }
        return productID == usbProductID || productID == bluetoothProductID || productID == edgeUSBProductID
    }
}

/// One 11-byte DualSense adaptive-trigger effect block.
struct DualSenseTriggerEffect: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case off
        case feedback
        case weapon
        case vibration
        case unknown(UInt8)
    }

    var kind: Kind
    var rawMode: UInt8
    /// Bytes 1...10 of the effect block (mode-specific parameters).
    var parameters: [UInt8]

    var isActive: Bool {
        switch kind {
        case .off: return false
        default: return true
        }
    }

    /// 0...1 strength used when a pad has no adaptive-trigger motor.
    var translatedIntensity: Float {
        switch kind {
        case .off:
            return 0
        case .feedback:
            // Feedback / resistance: start in low nibble of packed zones, force in the next.
            let force = parameters.first.map { Float($0 & 0x0F) / 8.0 } ?? 0.4
            return min(1, max(0.12, force == 0 ? 0.35 : force))
        case .weapon:
            let force = parameters.dropFirst().first.map { Float($0 & 0x0F) / 8.0 } ?? 0.5
            return min(1, max(0.2, force == 0 ? 0.55 : force))
        case .vibration:
            // Vibration: amplitude is typically the second parameter byte, 0...8 or 0...255.
            let amplitudeByte = parameters.dropFirst().first ?? parameters.first ?? 0
            let amplitude = amplitudeByte > 8 ? Float(amplitudeByte) / 255.0 : Float(amplitudeByte) / 8.0
            return min(1, max(0.15, amplitude))
        case .unknown:
            return 0.25
        }
    }

    static func parse(_ block: ArraySlice<UInt8>) -> DualSenseTriggerEffect {
        let bytes = Array(block)
        let mode = bytes.first ?? 0
        let parameters = Array(bytes.dropFirst().prefix(10))
        let kind: Kind
        switch mode {
        case 0x00, 0x05:
            kind = .off
        case 0x01, 0x11, 0x21:
            kind = .feedback
        case 0x02, 0x12, 0x25:
            kind = .weapon
        case 0x06, 0x26:
            kind = .vibration
        default:
            kind = mode == 0 ? .off : .unknown(mode)
        }
        return DualSenseTriggerEffect(kind: kind, rawMode: mode, parameters: parameters)
    }
}
