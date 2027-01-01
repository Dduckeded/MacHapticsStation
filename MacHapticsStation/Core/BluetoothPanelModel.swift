import AppKit
import Foundation
import IOBluetooth
import IOKit

/// One paired Bluetooth device. The picker only lists controller-like rows.
struct BluetoothPairedDevice: Identifiable, Equatable {
    var id: String { address }
    let address: String
    let name: String
    let isConnected: Bool
    let classOfDevice: UInt32
    let classInfo: BluetoothClassInfo

    var isClearlyIrrelevant: Bool { classInfo.isClearlyIrrelevant }

    /// Gamepads, controller-named devices, and misidentified pads such as
    /// Flydigi Dinput (pointing+digitizer CoD). Keyboards, mice, and headsets
    /// never qualify unless the name itself looks like a controller.
    var isControllerLike: Bool {
        if BluetoothClassDecoder.nameLooksLikeController(name) { return true }
        let lowered = name.lowercased()
        if lowered.contains("dinput") { return true }
        if classInfo.isGamepadLike { return true }
        // Digitizer / pointing+digitizer is how Flydigi Dinput shows up.
        // Real Apple trackpads stay out of the controller list.
        if classInfo.isPossibleMislabeledPad, classInfo.label == "触控板" {
            if lowered.contains("magic") || lowered.contains("trackpad") || lowered.contains("触控板") {
                return false
            }
            return true
        }
        return false
    }
}

enum BluetoothRowActivity: Equatable {
    case idle
    case connecting
}

/// Lists paired IOBluetooth devices, connects controller-like pads on demand,
/// and auto-connects saved Bluetooth controllers. IOBluetooth callbacks arrive
/// on arbitrary run-loop threads and are marshalled onto the main actor.
@MainActor
final class BluetoothPanelModel: ObservableObject {
    @Published private(set) var devices: [BluetoothPairedDevice] = []
    @Published private(set) var bluetoothPoweredOn = true
    @Published private(set) var activity: [String: BluetoothRowActivity] = [:]
    @Published private(set) var errors: [String: String] = [:]

    /// Paired devices that belong in the unified 选择手柄 list.
    var controllerLikeDevices: [BluetoothPairedDevice] {
        devices.filter(\.isControllerLike)
    }

    private let store: BluetoothReconnectStore
    private let connectQueue = DispatchQueue(label: "local.machaptics.bluetooth.connect", qos: .userInitiated)
    private var started = false
    private var sink: BluetoothNotificationSink?
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var wakeTask: Task<Void, Never>?
    private var savedAddressProvider: () -> [String] = { [] }
    /// Fired after the paired-device snapshot changes so saved controllers can
    /// pick up Bluetooth addresses by name.
    var onDevicesChanged: (() -> Void)?
    private var lastAutoConnectAttempt: [String: Date] = [:]
    /// Modest retry cadence so a pad that was off at launch can still come up
    /// later without paging the radio every poll tick.
    private let autoConnectCooldown: TimeInterval = 25
    /// ~15 s page timeout, matching the feasibility study's observed connect window.
    /// HCI page timeout is in 0.625 ms slots (`BluetoothGetSlotsFromSeconds` is a C macro).
    private nonisolated static let pageTimeoutSlots = BluetoothHCIPageTimeout(24_000)
    private nonisolated static let connectTimeoutMessage = "连接超时，请确认手柄已开机并处于蓝牙模式"
    /// `kIOBluetoothConnectionAlreadyExists` is a C macro Swift does not import.
    private nonisolated static let connectionAlreadyExists = IOReturn(bitPattern: 0xE002_0002)

    init(store: BluetoothReconnectStore = BluetoothReconnectStore()) {
        self.store = store
    }

    /// Supplies Bluetooth addresses of saved controllers for auto-connect.
    func bindSavedAddresses(_ provider: @escaping () -> [String]) {
        savedAddressProvider = provider
    }

    func start() {
        guard !started else { return }
        started = true
        let sink = BluetoothNotificationSink(model: self)
        self.sink = sink
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: sink,
            selector: #selector(BluetoothNotificationSink.deviceConnected(_:device:))
        )
        observeWorkspace()
        startPoll()
        refresh()
        autoConnectSavedControllers()
    }

    func stop() {
        guard started else { return }
        started = false
        wakeTask?.cancel()
        wakeTask = nil
        pollTimer?.invalidate()
        pollTimer = nil
        connectNotification?.unregister()
        connectNotification = nil
        disconnectNotifications.values.forEach { $0.unregister() }
        disconnectNotifications.removeAll()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        sink = nil
    }

    func refresh() {
        bluetoothPoweredOn = Self.hostPoweredOn()
        let snapshot = Self.snapshotPairedDevices()
        let changed = snapshot != devices
        if changed {
            devices = snapshot
        }
        reregisterDisconnectNotifications()
        // Drop errors for devices that are now connected.
        for device in snapshot where device.isConnected {
            errors[device.address] = nil
        }
        if changed {
            onDevicesChanged?()
        }
        autoConnectSavedControllers()
    }

    /// Called when the 选择手柄 page appears.
    func noteControllerPageAppeared() {
        refresh()
        autoConnectSavedControllers()
    }

    func activity(for address: String) -> BluetoothRowActivity {
        activity[BluetoothReconnectStore.normalize(address)] ?? .idle
    }

    func error(for address: String) -> String? {
        errors[BluetoothReconnectStore.normalize(address)]
    }

    /// User checked a disconnected pad in the picker. Always allowed, including
    /// while the USB pad is in use. Failures surface on the row.
    func connect(address: String) {
        performConnect(address: address, reportErrors: true)
    }

    /// Best-effort match of a live-detected controller to a paired BT device.
    func addressMatching(_ detected: DetectedController) -> String? {
        if let serialAddress = BluetoothReconnectStore.address(fromSerial: detected.serialNumber) {
            return serialAddress
        }
        let name = detected.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        let matches = controllerLikeDevices.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name
        }
        if matches.count == 1 { return matches[0].address }
        if detected.transport == .bluetooth || detected.transport == .unknown {
            let connected = matches.filter(\.isConnected)
            if connected.count == 1 { return connected[0].address }
        }
        return nil
    }

    /// True when a live detection already represents this paired device.
    func isRepresented(_ device: BluetoothPairedDevice, by detected: [DetectedController]) -> Bool {
        detected.contains { addressMatching($0) == device.address }
    }

    fileprivate func handleRadioEvent() {
        refresh()
    }

    // MARK: - Connect

    private func performConnect(address: String, reportErrors: Bool) {
        let normalized = BluetoothReconnectStore.normalize(address)
        guard activity[normalized] == nil || activity[normalized] == .idle else { return }
        if devices.first(where: { $0.address == normalized })?.isConnected == true {
            return
        }
        // Auto-connect must not page a mouse, keyboard, or headset even if a
        // stale address somehow lands in the saved set.
        if !reportErrors {
            guard let device = devices.first(where: { $0.address == normalized }),
                  device.isControllerLike else { return }
        }

        activity[normalized] = .connecting
        if reportErrors {
            errors[normalized] = nil
        }

        connectQueue.async { [weak self] in
            let result = Self.openConnection(address: normalized)
            Task { @MainActor in
                guard let self else { return }
                self.activity[normalized] = .idle
                if result.success {
                    self.errors[normalized] = nil
                } else if reportErrors {
                    self.errors[normalized] = result.message ?? Self.connectTimeoutMessage
                }
                self.refresh()
            }
        }
    }

    /// Runs on `connectQueue`. `openConnection` is synchronous and may take ~15 s.
    private nonisolated static func openConnection(address: String) -> (success: Bool, message: String?) {
        guard let device = IOBluetoothDevice(addressString: address) else {
            return (false, "找不到该蓝牙设备")
        }
        if device.isConnected() {
            return (true, nil)
        }
        let status = device.openConnection(
            nil,
            withPageTimeout: pageTimeoutSlots,
            authenticationRequired: false
        )
        if status == kIOReturnSuccess || device.isConnected() {
            return (true, nil)
        }
        if status == connectionAlreadyExists {
            return (true, nil)
        }
        return (false, connectFailureMessage(status: status))
    }

    private nonisolated static func connectFailureMessage(status: IOReturn) -> String {
        if status == kIOReturnTimeout || status == kIOReturnNoDevice {
            return connectTimeoutMessage
        }
        // HCI page timeout is commonly surfaced as a generic I/O error after ~15 s.
        return "连接失败，请确认手柄已开机并处于蓝牙模式"
    }

    // MARK: - Auto-connect saved controllers

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        let wake = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleWakeReconnect()
            }
        }
        workspaceObservers = [wake]
    }

    private func scheduleWakeReconnect() {
        wakeTask?.cancel()
        lastAutoConnectAttempt.removeAll()
        wakeTask = Task { [weak self] in
            // Give the Bluetooth stack a moment to come back after sleep.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    /// Best-effort `openConnection` for saved Bluetooth controllers that are
    /// currently disconnected. Silent: a timeout just leaves the pad 未连接.
    private func autoConnectSavedControllers() {
        guard started, bluetoothPoweredOn else { return }
        let usbActive = BluetoothUSBGuard.isUSBControllerActive()
        let now = Date()
        for address in autoConnectAddresses() {
            guard let device = devices.first(where: { $0.address == address }) else { continue }
            if device.isConnected { continue }
            if usbActive && shouldSkipAutoReconnect(device) { continue }
            if activity(for: address) != .idle { continue }
            if let last = lastAutoConnectAttempt[address], now.timeIntervalSince(last) < autoConnectCooldown {
                continue
            }
            lastAutoConnectAttempt[address] = now
            performConnect(address: address, reportErrors: false)
        }
    }

    /// Saved-controller addresses, plus leftover panel-connected addresses that
    /// still look like controllers (migration from the old reconnect file).
    private func autoConnectAddresses() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let saved = savedAddressProvider().map(BluetoothReconnectStore.normalize).filter { !$0.isEmpty }
        let legacy = store.load()
        for address in saved + legacy {
            guard seen.insert(address).inserted else { continue }
            if let device = devices.first(where: { $0.address == address }), !device.isControllerLike {
                continue
            }
            result.append(address)
        }
        return result
    }

    /// Auto-reconnect only: do not open a Bluetooth personality of the pad
    /// while 37D7:2502 is on USB.
    private func shouldSkipAutoReconnect(_ device: BluetoothPairedDevice) -> Bool {
        if device.isControllerLike { return true }
        if device.classInfo.isControllerRelevant { return true }
        if BluetoothClassDecoder.nameLooksLikeController(device.name) { return true }
        return false
    }

    // MARK: - Snapshot / notifications

    private func startPoll() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func reregisterDisconnectNotifications() {
        guard let sink else { return }
        let live = Set(devices.map(\.address))
        for (address, token) in disconnectNotifications where !live.contains(address) {
            token.unregister()
            disconnectNotifications[address] = nil
        }
        for device in devices where disconnectNotifications[device.address] == nil {
            guard let btDevice = IOBluetoothDevice(addressString: device.address) else { continue }
            if let token = btDevice.register(
                forDisconnectNotification: sink,
                selector: #selector(BluetoothNotificationSink.deviceDisconnected(_:device:))
            ) {
                disconnectNotifications[device.address] = token
            }
        }
    }

    private static func hostPoweredOn() -> Bool {
        guard let controller = IOBluetoothHostController.default() else { return false }
        return controller.powerState == kBluetoothHCIPowerStateON
    }

    private static func snapshotPairedDevices() -> [BluetoothPairedDevice] {
        let raw = IOBluetoothDevice.pairedDevices() ?? []
        let devices = raw.compactMap { $0 as? IOBluetoothDevice }
        return devices.compactMap { device -> BluetoothPairedDevice? in
            let address = BluetoothReconnectStore.normalize(device.addressString ?? "")
            guard !address.isEmpty else { return nil }
            let name = (device.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? (device.nameOrAddress ?? address)
            let classOfDevice = UInt32(device.classOfDevice)
            return BluetoothPairedDevice(
                address: address,
                name: name,
                isConnected: device.isConnected(),
                classOfDevice: classOfDevice,
                classInfo: BluetoothClassDecoder.info(classOfDevice: classOfDevice, name: name)
            )
        }
        .sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected && !rhs.isConnected }
            if lhs.isControllerLike != rhs.isControllerLike {
                return lhs.isControllerLike && !rhs.isControllerLike
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.address < rhs.address
        }
    }
}

// MARK: - IOBluetooth notification sink
//
// Selectors are invoked on IOBluetooth's run-loop thread. Hop to the main actor
// before touching published state.

private final class BluetoothNotificationSink: NSObject {
    weak var model: BluetoothPanelModel?

    init(model: BluetoothPanelModel) {
        self.model = model
    }

    @objc func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        Task { @MainActor in
            self.model?.handleRadioEvent()
        }
    }

    @objc func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        Task { @MainActor in
            self.model?.handleRadioEvent()
        }
    }
}
