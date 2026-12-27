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

    // MARK: - HID matching

    /// Vendors that mostly ship game controllers. Their USB receivers and
    /// firmware modes often enumerate as keyboard, mouse, or vendor-defined HID,
    /// so a matching vendor ID is enough to treat the device as a controller.
    /// 0x3537 is shared by Flydigi Bluetooth firmware and GameSir.
    private static let gamepadOnlyVendorIDs: Set<Int> = [
        0x37D7, // Flydigi (USB)
        0x3537, // Flydigi (Bluetooth) / GameSir
        0x2DC8, // 8BitDo
        0x0F0D, // HORI
        0x28DE, // Valve
        0x11C0, // BetOP
        0x20D6, // PowerA
        0x0E6F, // PDP
        0x24C6, // Aftermarket Xbox-licensed pads (PowerA / PDP)
        0x0738, // Mad Catz
        0x146B, // Bigben / Nacon
        0x0079, // DragonRise (generic USB pads / Mayflash-style adapters)
        0x2563, // ShanWan
        0x18D1, // Google (Stadia)
        0x0955  // NVIDIA (Shield)
    ]

    /// Vendors that also sell keyboards, mice, or other HID gear. A device from
    /// these IDs is kept only when it looks like a pad (see `isGameController`).
    private static let mixedProductVendorIDs: Set<Int> = [
        0x045E, // Microsoft (Xbox pads, plus keyboards/mice)
        0x057E, // Nintendo
        0x054C, // Sony
        0x046D, // Logitech
        0x044F, // Thrustmaster
        0x1532, // Razer
        0x1038, // SteelSeries
        0x1B1C, // Corsair
        0x0951, // HyperX / Kingston
        0x0B05, // ASUS
        0x06A3, // Saitek (Logitech flight sticks / wheels)
        0x10F5  // Turtle Beach
    ]

    private static var knownControllerVendorIDs: Set<Int> {
        gamepadOnlyVendorIDs.union(mixedProductVendorIDs)
    }

    /// Product / manufacturer tokens used to recognise pads from mixed-product vendors.
    private static let controllerNameKeywords: [String] = [
        "controller",
        "gamepad",
        "game pad",
        "joystick",
        "手柄",
        "xbox",
        "dualshock",
        "dualsense",
        "joy-con",
        "joycon",
        "joy con"
    ]

    private func startHIDMonitoring() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = manager

        // Two matching families:
        // 1. Usage-based: Generic Desktop joystick (0x04) / gamepad (0x05), plus
        //    multi-axis controller (0x08) for wheels and flight sticks.
        // 2. Vendor-based: curated game-controller manufacturers. Receivers and
        //    some firmware modes advertise non-standard usages, so usage matching
        //    alone misses them. Non-controllers from mixed vendors are filtered
        //    later in `isGameController`.
        var matches: [[String: Any]] = []
        let gamepadUsages: [Int] = [
            kHIDUsage_GD_Joystick,
            kHIDUsage_GD_GamePad,
            kHIDUsage_GD_MultiAxisController
        ]
        for usage in gamepadUsages {
            matches.append([
                kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey: usage
            ])
            matches.append([
                kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDPrimaryUsageKey: usage
            ])
        }
        for vendorID in Self.knownControllerVendorIDs.sorted() {
            matches.append([kIOHIDVendorIDKey: vendorID])
        }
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
        var recordsByID: [String: HIDDeviceRecord] = [:]

        for device in devices {
            guard isGameController(device) else { continue }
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
            let record = HIDDeviceRecord(
                device: device,
                id: id,
                vendorID: vendorID,
                productID: productID,
                serial: serial,
                productName: (productName?.isEmpty == false) ? productName : nil,
                manufacturer: (manufacturer?.isEmpty == false) ? manufacturer : nil,
                transport: detectTransport(device)
            )
            // Composite dongles expose one HID interface per usage. Collapse them
            // by VID:PID:serial and keep the interface that yields a product name.
            if let existing = recordsByID[id] {
                recordsByID[id] = mergeHIDRecords(existing, record)
            } else {
                recordsByID[id] = record
            }
        }
        return Array(recordsByID.values)
    }

    /// Prefer the interface that has a product name; fill in any missing fields
    /// from the other interface of the same physical device.
    private func mergeHIDRecords(_ lhs: HIDDeviceRecord, _ rhs: HIDDeviceRecord) -> HIDDeviceRecord {
        let lhsHasName = lhs.productName != nil
        let rhsHasName = rhs.productName != nil
        let preferred = (!lhsHasName && rhsHasName) ? rhs : lhs
        let other = preferred.id == lhs.id && preferred.device === lhs.device ? rhs : lhs
        return HIDDeviceRecord(
            device: preferred.device,
            id: preferred.id,
            vendorID: preferred.vendorID ?? other.vendorID,
            productID: preferred.productID ?? other.productID,
            serial: preferred.serial.isEmpty ? other.serial : preferred.serial,
            productName: preferred.productName ?? other.productName,
            manufacturer: preferred.manufacturer ?? other.manufacturer,
            transport: preferred.transport != .unknown ? preferred.transport : other.transport
        )
    }

    /// Decide whether a HID interface is a game controller.
    ///
    /// Filter rules:
    /// 1. Generic Desktop joystick (0x04), gamepad (0x05), or multi-axis
    ///    controller (0x08) on PrimaryUsage, DeviceUsage, or DeviceUsagePairs
    ///    is always a controller, regardless of vendor.
    /// 2. Gamepad-only vendors (Flydigi, 8BitDo, GameSir, HORI, Valve, BetOP,
    ///    and the other IDs in `gamepadOnlyVendorIDs`) are accepted by vendor
    ///    ID alone. Their 2.4G receivers commonly enumerate as keyboard
    ///    (GD usage 0x06), mouse, or vendor-defined HID.
    /// 3. Mixed-product vendors (Microsoft, Nintendo, Sony, Logitech, Razer,
    ///    Thrustmaster, and the other IDs in `mixedProductVendorIDs`) also
    ///    ship keyboards and mice. Those devices are kept only when rule 1
    ///    matches, or when the product / manufacturer string contains a
    ///    controller keyword (`controller`, `gamepad`, `joystick`, `手柄`,
    ///    plus `xbox` / `dualshock` / `dualsense` / `joy-con`).
    /// 4. Keyboard (GD 0x06) and mouse (GD 0x02) interfaces from mixed vendors
    ///    are dropped unless the product-string check in rule 3 matches.
    /// 5. Anything else that IOHIDManager returned is dropped.
    private func isGameController(_ device: IOHIDDevice) -> Bool {
        if hasGamepadUsage(device) {
            return true
        }

        let vendorID = hidIntProperty(device, key: kIOHIDVendorIDKey)
        if let vendorID, Self.gamepadOnlyVendorIDs.contains(vendorID) {
            return true
        }

        if let vendorID, Self.mixedProductVendorIDs.contains(vendorID) {
            return productLooksLikeController(device)
        }

        return false
    }

    /// True when any reported usage is a Generic Desktop pad / stick / wheel.
    private func hasGamepadUsage(_ device: IOHIDDevice) -> Bool {
        let pairs: [(String, String)] = [
            (kIOHIDPrimaryUsagePageKey, kIOHIDPrimaryUsageKey),
            (kIOHIDDeviceUsagePageKey, kIOHIDDeviceUsageKey)
        ]
        for (pageKey, usageKey) in pairs {
            guard let usagePage = hidIntProperty(device, key: pageKey),
                  let usage = hidIntProperty(device, key: usageKey) else { continue }
            if isGamepadUsage(page: usagePage, usage: usage) {
                return true
            }
        }
        if let rawPairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) {
            let array = rawPairs as? [[String: Any]] ?? (rawPairs as? NSArray)?.compactMap { $0 as? [String: Any] } ?? []
            for pair in array {
                let page = intFromAny(pair[kIOHIDDeviceUsagePageKey])
                let usage = intFromAny(pair[kIOHIDDeviceUsageKey])
                if let page, let usage, isGamepadUsage(page: page, usage: usage) {
                    return true
                }
            }
        }
        return false
    }

    private func isGamepadUsage(page: Int, usage: Int) -> Bool {
        guard page == kHIDPage_GenericDesktop else { return false }
        return usage == kHIDUsage_GD_Joystick
            || usage == kHIDUsage_GD_GamePad
            || usage == kHIDUsage_GD_MultiAxisController
    }

    private func productLooksLikeController(_ device: IOHIDDevice) -> Bool {
        let product = hidStringProperty(device, key: kIOHIDProductKey) ?? ""
        let manufacturer = hidStringProperty(device, key: kIOHIDManufacturerKey) ?? ""
        let haystack = (product + " " + manufacturer).lowercased()
        return Self.controllerNameKeywords.contains { haystack.contains($0) }
    }

    /// USB covers both a wired cable and a 2.4G receiver dongle. Bluetooth
    /// (including BLE) is reported separately. Unknown when the registry has
    /// no Transport property.
    private func detectTransport(_ device: IOHIDDevice) -> ControllerTransport {
        if let raw = hidStringProperty(device, key: kIOHIDTransportKey) {
            let classified = classifyTransport(raw)
            if classified != .unknown { return classified }
        }

        let service = IOHIDDeviceGetService(device)
        guard service != 0 else { return .unknown }

        let key = kIOHIDTransportKey as CFString
        let searchOptions = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        if let found = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            key,
            kCFAllocatorDefault,
            searchOptions
        ) {
            if let raw = found as? String {
                return classifyTransport(raw)
            }
        }
        if let created = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0) {
            if let raw = created.takeRetainedValue() as? String {
                return classifyTransport(raw)
            }
        }
        return .unknown
    }

    private func classifyTransport(_ raw: String) -> ControllerTransport {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.contains("bluetooth") {
            return .bluetooth
        }
        if value.contains("usb") {
            return .usb
        }
        return .unknown
    }

    private func hidIntProperty(_ device: IOHIDDevice, key: String) -> Int? {
        guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        return intFromAny(value)
    }

    private func intFromAny(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let intValue = value as? Int {
            return intValue
        }
        let cfValue = value as CFTypeRef
        if CFGetTypeID(cfValue) == CFNumberGetTypeID() {
            var intValue: Int32 = 0
            let ok = CFNumberGetValue((cfValue as! CFNumber), .sInt32Type, &intValue)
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
            serialNumber: hid.serial.isEmpty ? nil : hid.serial,
            transport: hid.transport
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
            serialNumber: serial.isEmpty ? nil : serial,
            transport: .unknown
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
    let transport: ControllerTransport
}

private struct GCControllerRecord {
    let controller: GCController
    let vendorName: String?
    let productCategory: String?
    let vendorID: Int?
    let productID: Int?
    let serial: String?
}
