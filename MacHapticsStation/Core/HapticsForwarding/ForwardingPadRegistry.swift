import Foundation
import GameController
import IOKit
import IOKit.hid

// MARK: - Pad routing
//
// Decides whether the compatibility layer should be active and which pads it
// drives, from the saved-controller list (Core/ControllerStore.swift) plus a
// live HID snapshot:
//
//   * active Flydigi pad only  → layer inactive; the engine's direct
//     vendor-HID path is unchanged.
//   * any live non-Flydigi *saved* pad → layer active; the engine's output
//     is forwarded to every such pad (or the most recently attached one,
//     per `multiPadPolicy`).
//
// Flydigi = vendor 0x37D7 (USB) / 0x3537 (Bluetooth), matching
// DetectedController.flydigiVendorIDs in Core/Contracts.swift.

struct LivePadIdentity: Equatable {
    var vendorID: Int
    var productID: Int
    var serial: String
    var transport: ControllerTransport
    /// Higher = attached more recently (IORegistry entry id proxy).
    var recencyRank: Int

    var id: String { ControllerDetector.makeID(vendorID: vendorID, productID: productID, serial: serial) }
    var isFlydigi: Bool { DetectedController.flydigiVendorIDs.contains(vendorID) }
}

struct LivePad {
    var identity: LivePadIdentity
    var device: IOHIDDevice
}

struct ForwardingTarget: Equatable {
    /// SavedController id (VID:PID:SERIAL).
    var savedID: String
    var identity: LivePadIdentity
}

struct ForwardingRoutingDecision: Equatable {
    var activate: Bool
    var targets: [ForwardingTarget]
    var reason: String

    static let inactive = ForwardingRoutingDecision(activate: false, targets: [], reason: "")
}

enum ForwardingRouter {
    /// Pure routing decision — unit-tested without any I/O.
    static func decide(
        saved: [SavedController],
        live: [LivePadIdentity],
        config: HapticsForwardingConfig
    ) -> ForwardingRoutingDecision {
        guard config.enabled else {
            return ForwardingRoutingDecision(activate: false, targets: [], reason: "forwarding disabled in config")
        }

        let liveByID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        var flydigiLive: [LivePadIdentity] = []
        var candidates: [ForwardingTarget] = []

        for controller in saved {
            guard let vendorID = controller.vendorID else { continue }
            let serial = (controller.serialNumber ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let id = ControllerDetector.makeID(vendorID: vendorID, productID: controller.productID ?? 0, serial: serial)
            guard let pad = liveByID[id] else { continue }
            if DetectedController.flydigiVendorIDs.contains(vendorID) {
                flydigiLive.append(pad)
                continue
            }
            // Bluetooth-only saves that never enumerated as HID cannot be
            // driven by any output path; skip them explicitly.
            if controller.isBluetoothOnly { continue }
            candidates.append(ForwardingTarget(savedID: controller.id, identity: pad))
        }

        guard !candidates.isEmpty else {
            if !flydigiLive.isEmpty {
                return ForwardingRoutingDecision(
                    activate: false,
                    targets: [],
                    reason: "only Flydigi pads are live; direct engine path unchanged"
                )
            }
            return ForwardingRoutingDecision(
                activate: false,
                targets: [],
                reason: "no live non-Flydigi saved pad"
            )
        }

        var targets = candidates
        if config.multiPadPolicy == .mostRecent {
            targets = [candidates.max { $0.identity.recencyRank < $1.identity.recencyRank }!]
        }

        let names = targets.map { String(format: "%04X:%04X", $0.identity.vendorID, $0.identity.productID) }
        return ForwardingRoutingDecision(
            activate: true,
            targets: targets,
            reason: "forwarding to \(names.joined(separator: ", "))"
                + (flydigiLive.isEmpty ? "" : " (Flydigi pad also live, engine drives it directly)")
        )
    }
}

// MARK: - Live HID enumeration

/// Snapshot of currently attached gamepads. Enumeration only — no device is
/// opened, so no Input Monitoring prompt can appear.
final class LivePadScanner {
    /// Usage-based + vendor-based matching, mirroring ControllerDetector's
    /// families so a saved pad is found regardless of interface persona.
    private static let gamepadUsageMatches: [[String: Any]] = {
        var matches: [[String: Any]] = []
        let usages: [Int] = [kHIDUsage_GD_Joystick, kHIDUsage_GD_GamePad, kHIDUsage_GD_MultiAxisController]
        for usage in usages {
            matches.append([
                kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey: usage,
            ])
            matches.append([
                kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDPrimaryUsageKey: usage,
            ])
        }
        return matches
    }()

    func scan(additionalVendorIDs: [Int]) -> [LivePad] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var matches = Self.gamepadUsageMatches
        for vendorID in additionalVendorIDs where vendorID != 0 {
            matches.append([kIOHIDVendorIDKey: vendorID])
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        // Schedule + brief spin on the *current* runloop (this runs on the
        // service queue, not main) so enumeration is populated before the
        // manager is torn down again — same pattern as
        // FlydigiRumbleOutput.matchingDevices.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, false)

        guard let copied = IOHIDManagerCopyDevices(manager) else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return []
        }
        let devices = (copied as NSSet).compactMap { $0 as! IOHIDDevice? }
        var byID: [String: LivePad] = [:]
        for device in devices {
            guard let pad = Self.identity(of: device) else { continue }
            // Composite pads expose several interfaces; collapse by identity
            // and keep the first (the registry rank keeps a stable order).
            if byID[pad.identity.id] == nil {
                byID[pad.identity.id] = pad
            }
        }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        return byID.values.sorted { $0.identity.recencyRank < $1.identity.recencyRank }
    }

    static func identity(of device: IOHIDDevice) -> LivePad? {
        guard let vendorID = intProperty(device, kIOHIDVendorIDKey),
              let productID = intProperty(device, kIOHIDProductIDKey) else { return nil }
        let serial = (stringProperty(device, kIOHIDSerialNumberKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let transportRaw = (stringProperty(device, kIOHIDTransportKey) ?? "").lowercased()
        let transport: ControllerTransport
        if transportRaw.contains("bluetooth") {
            transport = .bluetooth
        } else if transportRaw.contains("usb") {
            transport = .usb
        } else {
            transport = .unknown
        }
        var entryID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &entryID)
        let rank = Int(entryID)
        return LivePad(
            identity: LivePadIdentity(
                vendorID: vendorID,
                productID: productID,
                serial: serial,
                transport: transport,
                recencyRank: rank
            ),
            device: device
        )
    }

    static func intProperty(_ device: IOHIDDevice, _ key: String) -> Int? {
        guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        return nil
    }

    static func stringProperty(_ device: IOHIDDevice, _ key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }
}

// MARK: - GCController correlation

enum GameControllerCorrelator {
    /// Finds the GCController for a physical pad. GameController exposes no
    /// VID/PID, so correlation is: (1) `supportsHIDDevice` confirms GC drives
    /// the physical device, (2) product-category match by vendor, (3) unique
    /// fallback when only one controller is attached. Multiple same-model
    /// pads remain ambiguous — documented limitation; the FF sink takes
    /// over when engine construction fails.
    static func controller(for pad: LivePad, used: Set<ObjectIdentifier>) -> GCController? {
        let controllers = GCController.controllers().filter { !$0.isSnapshot && !used.contains(ObjectIdentifier($0)) }
        guard !controllers.isEmpty else { return nil }

        let expectedCategory = category(forVendor: pad.identity.vendorID)
        var candidates = controllers
        if GCController.supportsHIDDevice(pad.device) {
            let supported = candidates.filter { expectedCategory == nil || $0.productCategory == expectedCategory }
            if let only = supported.first, supported.count == 1 {
                return only
            }
            if !supported.isEmpty { candidates = supported }
        }
        if candidates.count == 1 { return candidates.first }
        // Name-token match as the last resort.
        let productName = (LivePadScanner.stringProperty(pad.device, kIOHIDProductKey) ?? "").lowercased()
        if !productName.isEmpty {
            return candidates.first {
                ($0.vendorName ?? "").lowercased().contains(productName)
                    || productName.contains(($0.vendorName ?? "").lowercased())
            }
        }
        return candidates.first
    }

    private static func category(forVendor vendorID: Int) -> String? {
        switch vendorID {
        case 0x054C: return GCProductCategoryDualSense
        case 0x045E: return GCProductCategoryXboxOne
        case 0x057E: return nil // Joy-Con / Pro Controller: no distinct category
        default: return GCProductCategoryHID
        }
    }
}
