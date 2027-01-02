import Foundation
import IOKit
import IOKit.hid

// MARK: - Virtual Flydigi pad (capability-gated)
//
// Publishes a virtual Flydigi-identity HID device (APEX 6, 0x37D7:0x2502)
// exposing the pad's two vendor interfaces — usage page 0xFFA0 with 32-byte
// reports and 0xFFEE with 64-byte reports — so the patched winebus creates
// hidraw nodes and the engine has a target when no real Flydigi pad is
// attached. Motor packets the engine writes arrive as SetReport calls and
// are parsed (`FlydigiMotorPacket`) into haptic frames.
//
// IMPORTANT — entitlement gate: `IOHIDUserDeviceCreateWithProperties`
// requires the restricted `com.apple.developer.hid.virtual.device`
// entitlement (the same one OpenJoystickDriver ships a provisioning profile
// for). Mac Haptics Station is ad-hoc signed and does not carry it, so on
// current builds creation fails with kIOReturnNotPermitted and the layer
// logs "virtual pad unavailable" and falls back to wave telemetry only.
// The code is complete so a future entitled build gets the path for free;
// live behaviour (engine handshake 0x53/0xA3, motor command formats) is
// UNVERIFIED and must be captured with the logging below before trusting
// `virtualPadEchoMapping`.

final class FlydigiVirtualPad: @unchecked Sendable {
    static let flydigiVendorID = 0x37D7
    static let apex6ProductID = 0x2502

    struct Interface {
        let usagePage: Int
        let usage: Int
        let reportSize: Int
        var device: IOHIDUserDevice?
    }

    private var interfaces: [Interface] = []
    private let queue = DispatchQueue(label: "local.machaptics.forwarding.virtual-pad")
    private(set) var lastError: String?

    /// Called for every motor packet the engine writes.
    var onPacket: ((FlydigiMotorPacket) -> Void)?
    /// Rate-limited traffic log for protocol learning.
    var onLog: ((String) -> Void)?

    var isPublished: Bool { !interfaces.isEmpty && interfaces.allSatisfy { $0.device != nil } }

    // MARK: Report descriptors (pure, unit-tested)

    /// Minimal vendor-defined collection: one input + one output report of
    /// `bytes` bytes on `usagePage:usage`.
    static func reportDescriptor(usagePage: Int, usage: Int, bytes: Int) -> [UInt8] {
        var d: [UInt8] = []
        d += [0x05, UInt8(usagePage & 0xFF), UInt8((usagePage >> 8) & 0xFF)] // Usage Page (vendor)
        d += [0x09, UInt8(usage & 0xFF)]                                      // Usage
        d += [0xA1, 0x01]                                                     // Collection (Application)
        d += [0x15, 0x00]                                                     //   Logical Min 0
        d += [0x26, 0xFF, 0x00]                                               //   Logical Max 255
        d += [0x75, 0x08]                                                     //   Report Size 8
        d += [0x95, UInt8(bytes)]                                             //   Report Count
        d += [0x09, UInt8(usage & 0xFF)]                                      //   Usage
        d += [0x81, 0x02]                                                     //   Input (Data,Var,Abs)
        d += [0x09, UInt8(usage & 0xFF)]                                      //   Usage
        d += [0x91, 0x02]                                                     //   Output (Data,Var,Abs)
        d += [0xC0]                                                           // End Collection
        return d
    }

    static let ffa0Descriptor = reportDescriptor(usagePage: 0xFFA0, usage: 0x0001, bytes: 32)
    static let ffeeDescriptor = reportDescriptor(usagePage: 0xFFEE, usage: 0x0000, bytes: 64)

    // MARK: Lifecycle

    func publish(echoMapping: Bool) {
        queue.sync {
            guard interfaces.isEmpty else { return }
            let specs: [(descriptor: [UInt8], page: Int, usage: Int, size: Int)] = [
                (Self.ffa0Descriptor, 0xFFA0, 0x0001, 32),
                (Self.ffeeDescriptor, 0xFFEE, 0x0000, 64),
            ]
            var built: [Interface] = []
            for spec in specs {
                guard let device = Self.createDevice(descriptor: spec.descriptor) else {
                    let error = String(
                        format: "virtual pad unavailable: IOHIDUserDeviceCreateWithProperties failed for page 0x%04X (missing com.apple.developer.hid.virtual.device entitlement?)",
                        spec.page
                    )
                    lastError = error
                    onLog?(error)
                    for iface in built { Self.destroy(iface.device) }
                    return
                }
                let iface = Interface(usagePage: spec.page, usage: spec.usage, reportSize: spec.size, device: device)
                Self.registerCallbacks(iface: iface, owner: self, echoMapping: echoMapping)
                built.append(iface)
            }
            interfaces = built
            lastError = nil
            onLog?("virtual Flydigi pad published (FFA0 32B + FFEE 64B, 37D7:2502)")
        }
    }

    func unpublish() {
        queue.sync {
            for iface in interfaces {
                if let device = iface.device {
                    IOHIDUserDeviceCancel(device)
                    Self.destroy(device)
                }
            }
            interfaces = []
        }
    }

    private static func destroy(_ device: IOHIDUserDevice?) {
        // The dispatch-queue API releases the device after cancel via the
        // cancel handler; nothing else to do for a plain CFRelease here.
    }

    private static func createDevice(descriptor: [UInt8]) -> IOHIDUserDevice? {
        let data = Data(descriptor) as CFData
        let properties: [String: Any] = [
            kIOHIDReportDescriptorKey: data,
            kIOHIDVendorIDKey: flydigiVendorID,
            kIOHIDProductIDKey: apex6ProductID,
            kIOHIDVersionNumberKey: 0x0100,
            kIOHIDProductKey: "Flydigi APEX 6",
            kIOHIDManufacturerKey: "Flydigi",
            kIOHIDTransportKey: "USB",
            kIOHIDSerialNumberKey: "MHS-VIRTUAL-APEX6",
        ]
        return IOHIDUserDeviceCreateWithProperties(
            kCFAllocatorDefault,
            properties as CFDictionary,
            IOOptionBits(kIOHIDOptionsTypeNone)
        )
    }

    private static func registerCallbacks(iface: Interface, owner: FlydigiVirtualPad, echoMapping: Bool) {
        guard let device = iface.device else { return }
        IOHIDUserDeviceSetDispatchQueue(device, owner.queue)
        IOHIDUserDeviceRegisterSetReportBlock(device) { type, reportID, report, length in
            let bytes: [UInt8]
            if length > 0 {
                bytes = Array(UnsafeBufferPointer(start: report, count: length))
            } else {
                bytes = []
            }
            owner.handleSetReport(
                iface: iface,
                type: type,
                reportID: reportID,
                bytes: bytes,
                echoMapping: echoMapping
            )
            return kIOReturnSuccess
        }
        IOHIDUserDeviceRegisterGetReportBlock(device) { _, _, buffer, length in
            // No readable state: return zeroes.
            if length.pointee > 0 {
                for i in 0..<Int(length.pointee) { buffer[i] = 0 }
            }
            return kIOReturnSuccess
        }
        IOHIDUserDeviceActivate(device)
    }

    // MARK: Report handling

    private func handleSetReport(iface: Interface, type: IOHIDReportType, reportID: UInt32, bytes: [UInt8], echoMapping: Bool) {
        guard type == kIOHIDReportTypeOutput else { return }
        guard let packet = FlydigiMotorPacket.parse(reportID: reportID, bytes: bytes) else {
            logTraffic(iface: iface, reportID: reportID, bytes: bytes, note: "unrecognized")
            return
        }
        switch packet.kind {
        case .haptic:
            onPacket?(packet)
        case .acquire:
            logTraffic(iface: iface, reportID: reportID, bytes: bytes, note: "acquire")
        case .motorMapping:
            logTraffic(iface: iface, reportID: reportID, bytes: bytes, note: "motor-mapping")
            if echoMapping, let device = iface.device {
                let response = FlydigiMotorPacket.mappingEchoResponse(to: packet)
                let result: IOReturn = response.withUnsafeBufferPointer { raw in
                    IOHIDUserDeviceHandleReportWithTimeStamp(
                        device,
                        UInt64(Date().timeIntervalSince1970 * 1_000_000_000),
                        raw.baseAddress!,
                        CFIndex(response.count)
                    )
                }
                if result != kIOReturnSuccess {
                    onLog?(String(format: "motor-mapping echo failed (0x%08X)", result))
                }
            }
        case .unknown(let command):
            logTraffic(iface: iface, reportID: reportID, bytes: bytes, note: String(format: "unknown 0x%02X", command))
        }
    }

    private var lastTrafficLog = Date.distantPast
    private func logTraffic(iface: Interface, reportID: UInt32, bytes: [UInt8], note: String) {
        // Rate-limit to one line per second; full hex for short reports.
        let now = Date()
        guard now.timeIntervalSince(lastTrafficLog) >= 1 else { return }
        lastTrafficLog = now
        let hex = bytes.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
        onLog?(String(
            format: "virtual pad [page 0x%04X] %@ report id=%u len=%zd bytes=%@…",
            iface.usagePage, note, reportID, bytes.count, hex
        ))
    }
}
