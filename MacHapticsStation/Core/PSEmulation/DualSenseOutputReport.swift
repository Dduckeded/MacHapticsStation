import Foundation

/// Parsed DualSense host-to-pad output (`SetStateData`).
struct DualSenseOutputState: Equatable, Sendable {
    enum Transport: Equatable, Sendable {
        case usb
        case bluetooth
        case bare
    }

    var transport: Transport
    var reportID: UInt8?
    var validFlag0: UInt8
    var validFlag1: UInt8
    var validFlag2: UInt8
    /// Right / light rumble motor, 0...255 (`RumbleEmulationRight`).
    var rumbleRight: UInt8
    /// Left / heavy rumble motor, 0...255 (`RumbleEmulationLeft`).
    var rumbleLeft: UInt8
    var rightTrigger: DualSenseTriggerEffect
    var leftTrigger: DualSenseTriggerEffect
    var ledRed: UInt8
    var ledGreen: UInt8
    var ledBlue: UInt8
    var playerLEDs: UInt8
    var rawSetState: [UInt8]

    var enableRumbleEmulation: Bool { validFlag0 & 0x01 != 0 }
    var useRumbleNotHaptics: Bool { validFlag0 & 0x02 != 0 }
    var allowRightTriggerFFB: Bool { validFlag0 & 0x04 != 0 }
    var allowLeftTriggerFFB: Bool { validFlag0 & 0x08 != 0 }
    var allowLEDColor: Bool { validFlag1 & 0x04 != 0 }
    var allowPlayerIndicators: Bool { validFlag1 & 0x10 != 0 }
    var enableImprovedRumbleEmulation: Bool { validFlag2 & 0x04 != 0 }

    /// True when this report asks the pad to change rumble motors.
    var updatesRumble: Bool {
        enableRumbleEmulation || useRumbleNotHaptics || enableImprovedRumbleEmulation
            || rumbleLeft > 0 || rumbleRight > 0
    }
}

enum DualSenseOutputReportParser {
    enum ParseError: Error, Equatable {
        case tooShort
        case unrecognized
    }

    /// Parses a DualSense output report.
    ///
    /// Accepted layouts:
    /// - USB report `0x02` + 47-byte `SetStateData` (genuine DualSense)
    /// - USB report `0x02` + 62-byte payload (OJD 0.9.3 `DualSenseCompatible` descriptor)
    /// - Bluetooth report `0x31` (78 bytes with CRC, or shorter without)
    /// - Bare 47-byte `SetStateData`
    /// - Report ID `0x01` followed by a 47-byte set-state payload (some virtual HID stacks)
    static func parse(_ bytes: [UInt8]) throws -> DualSenseOutputState {
        guard !bytes.isEmpty else { throw ParseError.tooShort }

        if bytes[0] == DualSenseHID.usbOutputReportID, bytes.count >= 1 + DualSenseHID.setStateLength {
            return try parseSetState(Array(bytes.dropFirst()), transport: .usb, reportID: 0x02)
        }
        if bytes[0] == DualSenseHID.bluetoothOutputReportID {
            return try parseBluetooth(bytes)
        }
        if bytes[0] == DualSenseHID.usbInputReportID, bytes.count == 1 + DualSenseHID.setStateLength {
            // Some hosts deliver the 47-byte set-state block behind report ID 0x01.
            // USB input reports are 64 bytes, so a 48-byte 0x01 frame is treated as output.
            return try parseSetState(Array(bytes.dropFirst()), transport: .usb, reportID: 0x01)
        }
        // Bare SetStateData is 47 bytes (or 62 when a host pads like OJD's descriptor).
        // A 47-byte block can legally start with 0x02 as a flag bitfield, so length
        // decides; USB reports with an ID are 48+ bytes.
        if bytes.count == DualSenseHID.setStateLength || bytes.count == 62 {
            return try parseSetState(bytes, transport: .bare, reportID: nil)
        }
        throw ParseError.unrecognized
    }

    static func parse(_ data: Data) throws -> DualSenseOutputState {
        try parse([UInt8](data))
    }

    private static func parseBluetooth(_ bytes: [UInt8]) throws -> DualSenseOutputState {
        // 0x31 | tag | SetStateData[47] | pad | CRC32
        if bytes.count >= 2 + DualSenseHID.setStateLength {
            return try parseSetState(Array(bytes.dropFirst(2)), transport: .bluetooth, reportID: 0x31)
        }
        throw ParseError.tooShort
    }

    private static func parseSetState(_ payload: [UInt8], transport: DualSenseOutputState.Transport,
                                      reportID: UInt8?) throws -> DualSenseOutputState {
        guard payload.count >= DualSenseHID.setStateLength else { throw ParseError.tooShort }
        let state = Array(payload.prefix(DualSenseHID.setStateLength))
        let rightTrigger = DualSenseTriggerEffect.parse(state[10..<21])
        let leftTrigger = DualSenseTriggerEffect.parse(state[21..<32])
        return DualSenseOutputState(
            transport: transport,
            reportID: reportID,
            validFlag0: state[0],
            validFlag1: state[1],
            validFlag2: state[38],
            rumbleRight: state[2],
            rumbleLeft: state[3],
            rightTrigger: rightTrigger,
            leftTrigger: leftTrigger,
            ledRed: state[44],
            ledGreen: state[45],
            ledBlue: state[46],
            playerLEDs: state[43],
            rawSetState: state
        )
    }
}
