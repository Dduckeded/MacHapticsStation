import Foundation
import GameController
import IOKit
import IOKit.hid

/// Detects game controllers by merging IOKit HID enumeration with the
/// GameController framework. All change callbacks are delivered on the main thread.
final class ControllerDetector: ControllerDetecting {
    var onControllersChanged: (([DetectedController]) -> Void)?

    private var started = false
    private var hidManager: IOHIDManager?
    private var notificationObservers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var lastEmitted: [DetectedController]?

    func start() {
        let work = { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.startHIDMonitoring()
            self.startGameControllerMonitoring()
            self.startSafetyPoll()
            self.refreshAndEmit()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    func stop() {
        let work = { [weak self] in
            guard let self, self.started else { return }
            self.started = false
            self.stopSafetyPoll()
            self.stopGameControllerMonitoring()
            self.stopHIDMonitoring()
            self.lastEmitted = nil
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    deinit {
        if started {
            // Best-effort cleanup if the owner forgot to call stop().
            pollTimer?.invalidate()
            notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
            if let hidManager {
                IOHIDManagerRegisterDeviceMatchingCallback(hidManager, nil, nil)
                IOHIDManagerRegisterDeviceRemovalCallback(hidManager, nil, nil)
                IOHIDManagerUnscheduleFromRunLoop(
                    hidManager,
                    CFRunLoopGetMain(),
                    CFRunLoopMode.defaultMode.rawValue
                )
                IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            GCController.stopWirelessControllerDiscovery()
        }
    }

    // MARK: - HID

    private func startHIDMonitoring() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = manager

        // Match both DeviceUsage and PrimaryUsage so odd descriptors still enumerate.
        let matches: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey: kHIDUsage_GD_Joystick
            ],
            [
                kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey: kHIDUsage_GD_GamePad
            ],
            [
                kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDPrimaryUsageKey: kHIDUsage_GD_Joystick
            ],
            [
                kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDPrimaryUsageKey: kHIDUsage_GD_GamePad
            ]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, hidDeviceCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, hidDeviceCallback, context)
        IOHIDManagerScheduleWithRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )

        // Opening can fail without Input Monitoring permission; keep going so
        // GameController discovery and later polls can still populate the list.
        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult != kIOReturnSuccess {
            // Non-fatal: enumeration may still succeed for some devices.
        }
    }

    private func stopHIDMonitoring() {
        guard let manager = hidManager else { return }
        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = nil
    }

    fileprivate func handleHIDEvent() {
        scheduleRefresh()
    }

    private func enumerateHIDDevices() -> [HIDDeviceRecord] {
        guard let manager = hidManager else { return [] }
        guard let copied = IOHIDManagerCopyDevices(manager) else { return [] }
        let devices = (copied as NSSet).compactMap { $0 as! IOHIDDevice? }
        var records: [HIDDeviceRecord] = []
        var seenIDs = Set<String>()

        for device in devices {
            guard isJoystickOrGamepad(device) else { continue }
            let vendorID = hidIntProperty(device, key: kIOHIDVendorIDKey)
            let productID = hidIntProperty(device, key: kIOHIDProductIDKey)
            let serial = (hidStringProperty(device, key: kIOHIDSerialNumberKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let productName = hidStringProperty(device, key: kIOHIDProductKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let manufacturer = hidStringProperty(device, key: kIOHIDManufacturerKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let id = Self.makeID(vendorID: vendorID, productID: productID, serial: serial)
            if seenIDs.contains(id) { continue }
            seenIDs.insert(id)
            records.append(
                HIDDeviceRecord(
                    device: device,
                    id: id,
                    vendorID: vendorID,
                    productID: productID,
                    serial: serial,
                    productName: (productName?.isEmpty == false) ? productName : nil,
                    manufacturer: (manufacturer?.isEmpty == false) ? manufacturer : nil
                )
            )
        }
        return records
    }

    /// Extra usage check so odd matching results never leak keyboards or mice.
    private func isJoystickOrGamepad(_ device: IOHIDDevice) -> Bool {
        let pairs: [(String, String)] = [
            (kIOHIDPrimaryUsagePageKey, kIOHIDPrimaryUsageKey),
            (kIOHIDDeviceUsagePageKey, kIOHIDDeviceUsageKey)
        ]
        var sawUsage = false
        for (pageKey, usageKey) in pairs {
            guard let usagePage = hidIntProperty(device, key: pageKey),
                  let usage = hidIntProperty(device, key: usageKey) else { continue }
            sawUsage = true
            if usagePage == kHIDPage_GenericDesktop
                && (usage == kHIDUsage_GD_Joystick || usage == kHIDUsage_GD_GamePad) {
                return true
            }
        }
        // If usage cannot be read, trust the manager match rather than dropping the device.
        return !sawUsage
    }

    private func hidIntProperty(_ device: IOHIDDevice, key: String) -> Int? {
        guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        if let number = value as? NSNumber {
            return number.intValue
        }
        if CFGetTypeID(value) == CFNumberGetTypeID() {
            var intValue: Int32 = 0
            let ok = CFNumberGetValue((value as! CFNumber), .sInt32Type, &intValue)
            return ok ? Int(intValue) : nil
        }
        return nil
    }

    private func hidStringProperty(_ device: IOHIDDevice, key: String) -> String? {
        guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        if let string = value as? String {
            return string
        }
        if CFGetTypeID(value) == CFStringGetTypeID() {
            return value as? String
        }
        return nil
    }

    // MARK: - GameController

    private func startGameControllerMonitoring() {
        GCController.shouldMonitorBackgroundEvents = true
        let center = NotificationCenter.default
        let connect = center.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRefresh()
        }
        let disconnect = center.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRefresh()
        }
        notificationObservers = [connect, disconnect]
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
    }

    private func stopGameControllerMonitoring() {
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        notificationObservers.removeAll()
        GCController.stopWirelessControllerDiscovery()
    }

    private func enumerateGameControllers() -> [GCControllerRecord] {
        GCController.controllers().compactMap { controller in
            guard !controller.isSnapshot else { return nil }
            let vendorName = controller.vendorName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let category = controller.productCategory
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return GCControllerRecord(
                controller: controller,
                vendorName: (vendorName?.isEmpty == false) ? vendorName : nil,
                productCategory: category.isEmpty ? nil : category,
                vendorID: gcIntValue(controller, keys: ["vendorID", "VendorID"]),
                productID: gcIntValue(controller, keys: ["productID", "ProductID"]),
                serial: gcStringValue(controller, keys: ["serialNumber", "SerialNumber"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            )
        }
    }

    /// Reads an optional KVC integer if the runtime object actually exposes it.
    private func gcIntValue(_ controller: GCController, keys: [String]) -> Int? {
        for key in keys {
            let getter = NSSelectorFromString(key)
            guard controller.responds(to: getter) else { continue }
            guard let value = controller.value(forKey: key) else { continue }
            if let number = value as? NSNumber { return number.intValue }
            if let intValue = value as? Int { return intValue }
        }
        return nil
    }

    private func gcStringValue(_ controller: GCController, keys: [String]) -> String? {
        for key in keys {
            let getter = NSSelectorFromString(key)
            guard controller.responds(to: getter) else { continue }
            if let value = controller.value(forKey: key) as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    // MARK: - Merge

    private func mergedControllers() -> [DetectedController] {
        let hidDevices = enumerateHIDDevices()
        let gcControllers = enumerateGameControllers()
        var usedHID = Set<String>()
        var usedGC = Set<ObjectIdentifier>()
        var merged: [DetectedController] = []

        // Pair GameController entries with HID devices that represent the same hardware.
        for gc in gcControllers {
            guard let hid = hidDevices.first(where: { candidate in
                !usedHID.contains(candidate.id) && devicesMatch(hid: candidate, gc: gc)
            }) else { continue }
            usedHID.insert(hid.id)
            usedGC.insert(ObjectIdentifier(gc.controller))
            merged.append(makeDetected(fromHID: hid, fallbackGC: gc))
        }

        for hid in hidDevices where !usedHID.contains(hid.id) {
            merged.append(makeDetected(fromHID: hid, fallbackGC: nil))
        }

        for gc in gcControllers where !usedGC.contains(ObjectIdentifier(gc.controller)) {
            merged.append(makeDetected(fromGC: gc))
        }

        return merged.sorted { lhs, rhs in
            if lhs.name.localizedCaseInsensitiveCompare(rhs.name) != .orderedSame {
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    private func devicesMatch(hid: HIDDeviceRecord, gc: GCControllerRecord) -> Bool {
        if GCController.supportsHIDDevice(hid.device) {
            return true
        }
        if let gcSerial = gc.serial, !gcSerial.isEmpty, !hid.serial.isEmpty, gcSerial == hid.serial {
            return true
        }
        if let gcVendor = gc.vendorID, let gcProduct = gc.productID,
           let hidVendor = hid.vendorID, let hidProduct = hid.productID,
           gcVendor == hidVendor, gcProduct == hidProduct {
            return true
        }
        // Last-resort name match when IDs are unavailable on the GCController side.
        if gc.vendorID == nil, gc.productID == nil, (gc.serial ?? "").isEmpty {
            let hidNames = [hid.productName, hid.manufacturer].compactMap { $0?.lowercased() }
            let gcNames = [gc.vendorName, gc.productCategory].compactMap { $0?.lowercased() }
            if hidNames.contains(where: { hidName in gcNames.contains(where: { $0 == hidName || hidName.contains($0) || $0.contains(hidName) }) }) {
                return true
            }
        }
        return false
    }

    private func makeDetected(fromHID hid: HIDDeviceRecord, fallbackGC: GCControllerRecord?) -> DetectedController {
        let name: String
        if let product = hid.productName, !product.isEmpty {
            name = product
        } else if let gcName = fallbackGC.flatMap({ readableName(from: $0) }) {
            name = gcName
        } else if let manufacturer = hid.manufacturer, !manufacturer.isEmpty {
            name = manufacturer
        } else {
            name = "Game Controller"
        }
        return DetectedController(
            id: hid.id,
            name: name,
            vendorID: hid.vendorID,
            productID: hid.productID,
            serialNumber: hid.serial.isEmpty ? nil : hid.serial
        )
    }

    private func makeDetected(fromGC gc: GCControllerRecord) -> DetectedController {
        let serial = gc.serial ?? ""
        let id = Self.makeID(vendorID: gc.vendorID, productID: gc.productID, serial: serial)
        return DetectedController(
            id: id,
            name: readableName(from: gc) ?? "Game Controller",
            vendorID: gc.vendorID,
            productID: gc.productID,
            serialNumber: serial.isEmpty ? nil : serial
        )
    }

    private func readableName(from gc: GCControllerRecord) -> String? {
        if let vendorName = gc.vendorName, !vendorName.isEmpty {
            return vendorName
        }
        if let category = gc.productCategory, !category.isEmpty {
            return category
        }
        return nil
    }

    static func makeID(vendorID: Int?, productID: Int?, serial: String) -> String {
        let vid = String(format: "%04X", vendorID ?? 0)
        let pid = String(format: "%04X", productID ?? 0)
        return "\(vid):\(pid):\(serial.lowercased())"
    }

    // MARK: - Polling / emission

    private func startSafetyPoll() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshAndEmit()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopSafetyPoll() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func scheduleRefresh() {
        if Thread.isMainThread {
            refreshAndEmit()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshAndEmit()
            }
        }
    }

    private func refreshAndEmit() {
        guard started else { return }
        let snapshot = mergedControllers()
        if let lastEmitted, lastEmitted == snapshot {
            return
        }
        lastEmitted = snapshot
        let callback = onControllersChanged
        if Thread.isMainThread {
            callback?(snapshot)
        } else {
            DispatchQueue.main.async {
                callback?(snapshot)
            }
        }
    }
}

// MARK: - HID callback

private let hidDeviceCallback: IOHIDDeviceCallback = { context, _, _, _ in
    guard let context else { return }
    let detector = Unmanaged<ControllerDetector>.fromOpaque(context).takeUnretainedValue()
    detector.handleHIDEvent()
}

// MARK: - Internal records

private struct HIDDeviceRecord {
    let device: IOHIDDevice
    let id: String
    let vendorID: Int?
    let productID: Int?
    let serial: String
    let productName: String?
    let manufacturer: String?
}

private struct GCControllerRecord {
    let controller: GCController
    let vendorName: String?
    let productCategory: String?
    let vendorID: Int?
    let productID: Int?
    let serial: String?
}
